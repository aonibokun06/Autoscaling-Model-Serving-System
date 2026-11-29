# Autoscaling Model Serving System

An LLM serving platform on Kubernetes:

- A Go API gateway handles authentication and per-client rate limiting.
- vLLM runs real inference.
- Prometheus scrapes both the gateway and vLLM.
- KEDA autoscales the gateway on in-flight requests.

The project is about **autoscaling and the platform layer** around an inference
engine: admission control, observability, and scaling on the right signal. It
does not try to make inference fast. Everything runs on a laptop, and the most
useful results are about *how* scaling behaved, not raw latency.

```
                    ┌──────────────────────────────────────────────┐
                    │  Kubernetes namespace: llm-platform          │
                    │                                              │
   your machine ───▶│  ┌────────────┐        ┌──────────────────┐  │
   (NodePort /      │  │  gateway   │───────▶│  vllm-service    │  │
    port-forward)   │  │  1–5 pods  │        │  (ClusterIP)     │  │
                    │  │  Go + Gin  │        │        │         │  │
                    │  └─────┬──────┘        │  ┌─────▼───────┐ │  │
                    │        ▲               │  │  vLLM 0.26  │ │  │
                    │        │ scales        │  │  OPT-125M   │ │  │
                    │   ┌────┴─────┐         │  └─────┬───────┘ │  │
                    │   │  KEDA    │         └────────┼─────────┘  │
                    │   │ in-flight│◀── query ──┐     │            │
                    │   │ requests │   ┌────────┴─────▼─────────┐  │
                    │   └──────────┘   │  Prometheus (:9090)    │  │
                    │                  │  scrapes both /metrics │  │
                    │                  └───────────┬────────────┘  │
                    │                  ┌───────────▼────────────┐  │
                    │                  │  Grafana (:3000)       │  │
                    │                  └────────────────────────┘  │
                    └──────────────────────────────────────────────┘
```

vLLM is `ClusterIP`, so nothing outside the cluster can reach it. Every request
has to pass through the gateway. That's why the API key check and the rate limit
are real enforcement.

## Components

| Component | Purpose |
|---|---|
| [`gateway/`](gateway/) | Go and Gin. API-key auth, a per-client token bucket, proxying to vLLM, Prometheus metrics, a `/health` endpoint for probes, and a connection-age cap. |
| [`k8s/vllm/`](k8s/vllm/) | vLLM 0.26 CPU backend serving `facebook/opt-125m`, as a single fixed replica. |
| [`k8s/gateway/`](k8s/gateway/) | Deployment, NodePort Service, ConfigMap, Secret, and the KEDA `ScaledObject`. |
| [`k8s/prometheus/`](k8s/prometheus/) | Pod-level service discovery, scraping the gateway and vLLM every 15s. |
| [`k8s/grafana/`](k8s/grafana/) | A provisioned datasource and a 9-panel dashboard, both version-controlled. |
| [`k8s/gemma/`](k8s/gemma/) | Optional overlay to serve Gemma 3 270M instead (see [Optional: Gemma 3 270M](#optional-gemma-3-270m)). |
| [`load-testing/`](load-testing/) | Locust suite (mixed prompt lengths, four load levels) and a gateway overhead benchmark. |

## Quickstart

Requires Docker Desktop, minikube, and kubectl. `setup.sh` also installs KEDA
2.21.1.

```bash
./scripts/setup.sh                                          # ~5 min cold
kubectl port-forward -n llm-platform svc/gateway-service 8080:80
```

```bash
curl -X POST http://localhost:8080/generate \
  -H "X-API-Key: sk-load-local-dev" \
  -H "Content-Type: application/json" \
  -d '{"prompt":"Kubernetes autoscaling is","max_tokens":40}'
```

```bash
./scripts/teardown.sh --stop
```

## How the autoscaling evolved

This is the core of the project. It took three attempts to get scaling that
actually spread load.

| Attempt | Scaling signal | Heavy-load gateway pods | Did added pods serve traffic? |
|---|---|---|---|
| 1. CPU-based HPA | 50% CPU | 1 (never scaled) | none were added |
| 2. KEDA | in-flight requests | 1 → 4 | **No**: the added pods served 0 requests |
| 3. KEDA + connection-age cap | in-flight requests | 2 → 5 | **Yes**: 62 to 113 requests each in the last 4 min |

**1. CPU was the wrong signal.** The first version used a standard
HorizontalPodAutoscaler targeting 50% CPU. Under 20 concurrent users the gateway
sat at 1–3% CPU while up to 20 requests were in flight on a single pod, so it
never scaled. A proxy in front of an LLM spends almost all of each request
*waiting* on the model, not computing. CPU stays flat while concurrency climbs.

**2. Scaling on in-flight requests.** The gateway already exported
`gateway_active_requests`, a gauge of requests in progress. KEDA reads it from
Prometheus:

```
sum(avg_over_time(gateway_active_requests{app="gateway"}[1m]))
```

KEDA turns that into an ordinary HPA (`keda-hpa-gateway`) with a target of 4
in-flight requests per pod, so desired pods = ceil(total in flight ÷ 4). Scale-up
can at most double the pods, or add 2, every 30s. Scale-down waits 300s and then
removes 1 pod a minute. See
[`k8s/gateway/scaledobject.yaml`](k8s/gateway/scaledobject.yaml).

This scaled the gateway from 1 to 4 pods, but the new pods received **no
traffic**.

**3. Keep-alive connections pinned clients to old pods.** kube-proxy load
balances per *TCP connection*, not per request. The load-test clients open
keep-alive connections at the start and reuse them. Every request kept going to
the pods that existed when the connections opened, and pods added later were
never chosen.

The fix is in the gateway ([`capConnAge` in `main.go`](gateway/main.go)). It
records when each connection opened. Once a connection is older than
`MAX_CONN_AGE` (30s), the gateway answers with `Connection: close`, and the
client reconnects. kube-proxy then picks a pod for the new connection, which may
be a new pod. After that change, every added pod served traffic.

**What scaling the gateway did and didn't buy.** Throughput stayed at about 2.1
requests per second no matter how many gateway pods ran, because every request
still goes to the single vLLM pod. The gateway was never the bottleneck: at
peak, all of its pods together used about 12 millicores of CPU. Running several
replicas does give availability: a crash or rolling deploy doesn't take the API
down. The broader lesson is to **scale the layer that's actually saturated**.
Here, that's the model server.

## Design decisions

**Go for the gateway.** It sits on the hot path of every request. Static
compilation with `CGO_ENABLED=0` produces a binary that needs no libc, which
allows a `distroless/static` base image: **8.5 MB compressed**, with no shell or
package manager. A Python equivalent would ship an interpreter and its
packages.

**vLLM stays at one replica on this machine.** Each vLLM replica loads its own
copy of the model, and on GPUs each one usually needs its own GPU. On a laptop,
a second replica would compete for the same CPU cores and memory for little
gain. The production approach is to scale vLLM on queue length
(`vllm:num_requests_waiting`, which this setup already scrapes) with KEDA on GPU
nodes. That's listed under [Future work](#future-work).

**Per-client rate limiting, not global.** With a single shared bucket, one
greedy caller can starve everyone else. Keying the limiter by API key
identifies *who* is calling, so each caller's budget can be enforced fairly. Two
keys are configured: a generous one for load tests and a tight one to
demonstrate rejection on demand.

**`startupProbe` rather than a long `initialDelaySeconds`.** vLLM needs about
65s to load weights and compile kernels. A startupProbe allows that once, then
hands off to fast readiness (10s) and liveness (30s) checks. A 120s liveness
delay would also slow detection of a pod that hangs later on.

## Measured results

Local minikube (Docker driver) on an Apple M3 MacBook Air with 16 GB RAM.
Docker Desktop is given 10 GB; the minikube node is capped at 6 GiB by default.

| Metric | Value |
|---|---|
| Gateway overhead (idle, 300 paired 1-token requests) | p50 0.3 ms, p95 0.8 ms, p99 2.2 ms |
| Gateway image | 8.5 MB compressed / 22 MB on disk |
| Gateway CPU at peak load (all pods combined) | ~12 millicores |
| vLLM cold start to ready | ~65 s |
| vLLM steady-state memory | ~3.4 GiB (limit 5 GiB) |

Gateway overhead is measured by
[`load-testing/gateway_overhead.py`](load-testing/gateway_overhead.py). It sends
each request once directly to vLLM and once through the gateway, alternating,
from inside the cluster, and compares the pairs.

### Load test results

Final run, with KEDA and the connection-age cap, from
`./scripts/run-load-test.sh`:

| Scenario | Users | Duration | Requests | Failures | RPS | P50 | P95 | P99 | Gateway pods |
|---|---|---|---|---|---|---|---|---|---|
| Baseline | 1 | 3 min | 52 | 0 | 0.29 | 1.0 s | 2.9 s | 3.6 s | 1 |
| Light | 5 | 3 min | 240 | 0 | 1.34 | 1.7 s | 3.3 s | 3.8 s | 1 |
| Medium | 10 | 5 min | 627 | 0 | 2.10 | 2.5 s | 5.2 s | 6.8 s | 1 → 2 |
| Heavy | 20 | 5 min | 637 | 1 | 2.13 | 5.9 s | 15 s | 17 s | 2 → 5 |

How to read it:

- **Throughput levels off at about 2.1 RPS** from medium onward. That's the
  capacity of one CPU vLLM pod. Beyond it, extra users only add queueing, which
  shows up as latency.
- **Latency numbers vary from run to run.** Heavy-load P50 ranged from 4.0 to
  5.9 s across runs with no relevant change, likely because the fanless laptop
  heats up. Treat the latency columns as rough.
- **The one failure** was a 502 ("upstream vLLM unavailable") at peak load.
- **No requests were rate limited** (the load-test key's limit is set well above
  this traffic).
- **Heavy started on 2 pods** because medium's second pod was still inside the
  300s scale-down window.

## Dashboards

```bash
kubectl port-forward -n llm-platform svc/grafana-service 3000:3000
```

Open <http://localhost:3000>. Anonymous access is enabled for local use, so
there is no login, and it opens on the platform dashboard.

The Prometheus datasource and the dashboard are both **provisioned from
ConfigMaps**, not built in the UI. Grafana's own storage is an `emptyDir`, so
anything created through the UI is lost when the pod restarts. Declaring them as
files means a fresh pod comes up fully configured. Editing
[`k8s/grafana/dashboards-configmap.yaml`](k8s/grafana/dashboards-configmap.yaml)
and re-applying updates the dashboard within 30s.

Nine panels across two rows:

| Row | Panels |
|---|---|
| Gateway | replica count, request rate by status (stacked), in-flight requests, latency p50/p95/p99, request rate per API key |
| vLLM | prompt and generation tokens/sec, time-to-first-token p50/p95, scheduler queue (running vs waiting), KV cache utilization |

The replica-count panel is `count(gateway_active_requests)`. Prometheus scrapes
each pod separately, so there is one series per pod and counting them gives the
live replica count. That only works because Prometheus discovers pods instead
of scraping through the Service. The same is true of the KEDA query, which sums
across pods.

Prometheus's own UI is still available at
`kubectl port-forward -n llm-platform svc/prometheus-service 9090:9090` and is
the better tool for ad-hoc PromQL and checking scrape target health.

## Load testing

```bash
pip install -r load-testing/requirements.txt
./scripts/run-load-test.sh              # all four scenarios, ~20 min
./scripts/run-load-test.sh medium       # one scenario
COOLDOWN=300 ./scripts/run-load-test.sh # full scale-down between runs
```

Traffic is a weighted mix of prompt sizes, with 1–3s think time per user:

- 50% short (~15 tokens)
- 35% medium (~75)
- 15% long (~175)

Prompt plus completion always fits vLLM's `--max-model-len=512`.

Locust cannot see Kubernetes, so the runner samples the KEDA-managed HPA every
10s in parallel. It records ready pods, in-flight requests per pod, desired
replicas, and gateway CPU to `<scenario>_hpa.log` next to each stats CSV. That
log is the source of the pod counts in the results table.

The suite reaches the gateway through `minikube service`, **not**
`kubectl port-forward`. `port-forward svc/...` picks one pod at startup and
tunnels to it for its whole life. Its traffic never goes through the Service, so
kube-proxy's load balancing never runs. Once the gateway scaled out, every
request would still hit the pod chosen at the start, and nothing in the results
would show it. `minikube service` tunnels to the NodePort instead, and NodePort
traffic does go through kube-proxy. (The connection-age cap above solves a
related problem that remains even when traffic does go through kube-proxy.)

Set `GATEWAY_HOST` to point the suite anywhere else, such as a real
LoadBalancer address:

```bash
GATEWAY_HOST=http://34.12.5.9 ./scripts/run-load-test.sh
```

Two further caveats:

- **Verify the load actually spread.** After a run,
  `sum by (pod) (rate(gateway_requests_total[1m]))` should show one series per
  gateway pod at comparable rates. A single busy pod alongside idle ones means
  the scaling numbers are misleading. This check is what caught the keep-alive
  problem.
- **The scale-down window is 300s.** With the default 60s cooldown, each
  scenario inherits the previous one's pods, so pod counts carry over between
  scenarios. Set `COOLDOWN=300` for independent starting conditions at the cost
  of a much longer suite.

A 429 counts as a Locust failure but is the platform working as designed. The
failure breakdown in `<scenario>_failures.csv` reports `rate_limited` separately
from genuine errors.

## Tuning the rate limit

The `load` key was originally 600 rpm (10 rps). In an early in-cluster burst, it
produced **38,529 rate-limited responses against 1,548 successful ones**. The
CPU-based autoscaler of the time was scaling on the CPU cost of *rejecting*
traffic, not serving it. The limit was raised to 6000 rpm, so it is never the
binding constraint during load tests. Rate limiting is demonstrated separately
through the tight `demo` key.

## Optional: Gemma 3 270M

The load tests use OPT-125M. [`scripts/use-gemma.sh`](scripts/use-gemma.sh)
switches a running platform to `google/gemma-3-270m`. It works, but it's slow on
CPU: about 6 s per 64 tokens. Most of that time goes to the output layer over
Gemma's 262k-token vocabulary.

It needs:

- the model's license accepted on Hugging Face
- a read token stored as the `hf-token` Kubernetes Secret (the script's header
  shows how to create it without writing the token to a file)
- Docker Desktop with at least 10 GB of memory, and the minikube node raised to
  9 GiB

It also patches a torch.compile incompatibility with a small `sitecustomize.py`
shim ([`k8s/gemma/patches-configmap.yaml`](k8s/gemma/patches-configmap.yaml)).

## Known limitations

- **vLLM is a single replica**, so the platform has no more inference capacity
  than one CPU pod (about 2.1 RPS here).
- **Rate limiter state is per-pod.** Each replica keeps its own in-memory token
  buckets, so at 5 replicas the effective ceiling is roughly 5× the configured
  limit. The production fix is a shared store (Redis) or limiting at the ingress
  layer.
- **CPU inference.** OPT-125M on CPU stands in for a GPU deployment. Latency
  numbers describe this setup, not production LLM serving.
- **Secrets are committed in plaintext.** `k8s/gateway/secret.yaml` holds
  throwaway local keys. A real deployment would use Sealed Secrets, External
  Secrets Operator, or a cloud secret manager.
- **Single node.** Multi-node scheduling, pod anti-affinity, and zone awareness
  are not exercised.

## Future work

- **Autoscale vLLM on GPUs.** Run on a GPU cloud VM (Lambda Labs, RunPod) or GKE
  with GPU nodes, and have KEDA scale vLLM on `vllm:num_requests_waiting`. On
  GPUs, adding replicas adds real inference capacity, and vLLM's cold start
  becomes a real trade-off in how early to scale.
- **Cluster autoscaling.** On managed Kubernetes, let the cluster autoscaler add
  nodes when new pods don't fit, as a second layer of scaling.
- **Load-aware routing.** With several vLLM pods, have the gateway send each
  request to the pod with the fewest requests in flight, instead of kube-proxy's
  random choice.

## Notes for anyone reproducing this

These cost real time and are not obvious:

1. **`vllm/vllm-openai` is CUDA-only.** It publishes an arm64 tag, but that
   targets Jetson/GH200 and won't start without a GPU. The CPU build is in a
   separate repository: `vllm/vllm-openai-cpu:latest-arm64`.
2. **A tmpfs `emptyDir` counts against the container memory limit.** Mounting
   `/dev/shm` with `medium: Memory` at 2 Gi alongside a 2 Gi KV cache
   OOMKilled the pod under a 4 Gi limit. Docker never showed this, because
   `--shm-size` comes from the host and the container had no limit.
3. **`runAsNonRoot` requires a numeric UID.** A Dockerfile `USER nonroot` fails
   with `CreateContainerConfigError`, because Kubernetes doesn't read the
   image's `/etc/passwd` and can't prove the user isn't root. Use
   `USER 65532:65532`.
4. **`minikube image load` silently keeps an existing image with the same
   tag.** A rebuilt `gateway:v1` never reached the cluster, so a test ran old
   code. `setup.sh` now builds the gateway inside minikube with
   `minikube image build`. That also means the Dockerfile can't be listed in
   `.dockerignore`.
5. **Pin vLLM's CPU threads.** By default vLLM sizes its thread pool from the
   node's CPUs, not the pod's limit, and the pod was CPU-throttled in over half
   of its scheduling periods. `VLLM_CPU_OMP_THREADS_BIND=0-1` fixes that.
6. **Turn off macOS Low Power Mode** before measuring. It made inference several
   times slower. Use `caffeinate -i` during long runs so the Mac doesn't sleep.
7. **minikube's `--memory` is a hard cap** on the node container, even though
   `kubectl` reports all of Docker Desktop's memory as allocatable.
