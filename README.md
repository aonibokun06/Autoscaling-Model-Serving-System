# Autoscaling Model Serving System (*Not Completed Yet*)

An LLM serving platform on Kubernetes: a Go API gateway handling authentication
and per-client rate limiting, vLLM running real inference, Prometheus scraping
both, and a CPU-based HorizontalPodAutoscaler scaling the gateway under load.

The point of the project is the **platform layer** — admission control,
observability, and autoscaling around an inference engine — not the inference
engine itself.

```
                    ┌──────────────────────────────────────────────┐
                    │  Kubernetes namespace: llm-platform          │
                    │                                              │
   your machine ───▶│  ┌────────────┐        ┌──────────────────┐  │
   (NodePort /      │  │  gateway   │───────▶│  vllm-service    │  │
    port-forward)   │  │  1–5 pods  │        │  (ClusterIP)     │  │
                    │  │  Go + Gin  │        │        │         │  │
                    │  └─────┬──────┘        │  ┌─────▼───────┐ │  │
                    │        │               │  │  vLLM 0.26  │ │  │
                    │        │  ▲            │  │  OPT-125M   │ │  │
                    │   ┌────▼──┴──┐         │  └─────┬───────┘ │  │
                    │   │   HPA    │         └────────┼─────────┘  │
                    │   │ cpu 50%  │                  │            │
                    │   └──────────┘   ┌──────────────▼─────────┐  │
                    │                  │  Prometheus (:9090)    │  │
                    │                  │  scrapes both /metrics │  │
                    │                  └───────────┬────────────┘  │
                    │                  ┌───────────▼────────────┐  │
                    │                  │  Grafana (:3000)       │  │
                    │                  └────────────────────────┘  │
                    └──────────────────────────────────────────────┘
```

vLLM is `ClusterIP`, so it is unreachable from outside the cluster. Every
request must pass through the gateway — which is what makes the API key check
and rate limiting actual enforcement rather than a suggestion.

## Components

| Component | Purpose |
|---|---|
| [`gateway/`](gateway/) | Go + Gin. API-key auth, per-client token bucket, proxy to vLLM, Prometheus metrics, `/health` for probes. |
| [`k8s/vllm/`](k8s/vllm/) | vLLM 0.26 CPU backend serving `facebook/opt-125m`. Single fixed replica. |
| [`k8s/gateway/`](k8s/gateway/) | Deployment, NodePort Service, ConfigMap, Secret, HPA. |
| [`k8s/prometheus/`](k8s/prometheus/) | Pod-level service discovery scraping both gateway and vLLM every 15s. |
| [`k8s/grafana/`](k8s/grafana/) | Provisioned datasource and a 9-panel dashboard, both version-controlled. |
| [`load-testing/`](load-testing/) | Locust suite: mixed prompt lengths across four load scenarios. |

## Quickstart

Requires Docker Desktop, minikube, and kubectl.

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

## Design decisions

**Go for the gateway.** It sits on the hot path of every request. Static
compilation with `CGO_ENABLED=0` produces a binary that needs no libc, which
allows a `distroless/static` base — **8.5 MB compressed**, with no shell or
package manager in the image. A Python equivalent ships an interpreter and
site-packages.

**Autoscale the gateway, not vLLM.** LLM inference is memory-bandwidth bound,
so vLLM's CPU stays low even at saturation — CPU is a poor proxy for inference
capacity. The gateway does genuine per-request CPU work (JSON decode, rate-limit
check, re-encode, forward), so CPU tracks its load honestly. Production would
scale vLLM on queue depth via KEDA, reading `vllm:num_requests_waiting`.

**Per-client rate limiting, not global.** A single shared bucket lets one
greedy caller starve everyone else. Keying the limiter by API key is what makes
the key earn its place: it identifies *who* is calling so the budget can be
enforced fairly. Two keys are configured — a generous one for load tests and a
tight one to demonstrate rejection on demand.

**`startupProbe` rather than a long `initialDelaySeconds`.** vLLM needs ~65s to
load weights and compile kernels. A startupProbe grants that budget once, then
hands off to fast readiness (10s) and liveness (30s) checks. Using a 120s
liveness delay instead would also delay detecting a pod that wedges later in
its life.

## Measured results

Local minikube on an M-series Mac (8 CPU, 7.65 GB allocatable to the node).

| Metric | Value |
|---|---|
| Gateway image | 8.5 MB compressed / 22 MB on disk |
| vLLM cold start to ready | ~65 s |
| vLLM steady-state memory | 4060 Mi (limit 5 Gi) |
| Single-request latency, 64 tokens | 344–1054 ms |
| HPA response | scaled 1 → 2 pods at 76% CPU |

### Load test results

Run with `./scripts/run-load-test.sh` (see [Load testing](#load-testing)).

*Not yet run — table below is the shape the suite produces.*

| Scenario | Users | P50 | P95 | P99 | RPS | Gateway pods | Rate limited |
|---|---|---|---|---|---|---|---|
| Baseline | 1 | | | | | | |
| Light | 5 | | | | | | |
| Medium | 10 | | | | | | |
| Heavy | 20 | | | | | | |

## Dashboards

```bash
kubectl port-forward -n llm-platform svc/grafana-service 3000:3000
```

Open <http://localhost:3000> — anonymous access is enabled for local use, so
there is no login, and it opens directly on the platform dashboard.

Both the Prometheus datasource and the dashboard are **provisioned from
ConfigMaps**, not clicked together in the UI. Grafana's own storage is an
`emptyDir`, so anything created through the UI is lost when the pod restarts;
declaring them as files means a fresh pod comes up fully configured. Editing
[`k8s/grafana/dashboards-configmap.yaml`](k8s/grafana/dashboards-configmap.yaml)
and re-applying updates the dashboard within 30s.

Nine panels across two rows:

| Row | Panels |
|---|---|
| Gateway | replica count, request rate by status (stacked), in-flight requests, latency p50/p95/p99, request rate per API key |
| vLLM | prompt and generation tokens/sec, time-to-first-token p50/p95, scheduler queue (running vs waiting), KV cache utilization |

The replica-count panel is `count(gateway_active_requests)` — one series exists
per scraped pod, so counting them *is* the live replica count. That only works
because Prometheus discovers pods rather than scraping through the Service.

Prometheus's own UI is still available at
`kubectl port-forward -n llm-platform svc/prometheus-service 9090:9090` and is
the better tool for ad-hoc PromQL and checking scrape target health.

## Load testing

```bash
pip install -r load-testing/requirements.txt
./scripts/run-load-test.sh              # all four scenarios, ~20 min
./scripts/run-load-test.sh medium       # one scenario
COOLDOWN=300 ./scripts/run-load-test.sh # full HPA scale-down between runs
```

Traffic is a weighted mix of prompt sizes — 50% short (~15 tokens), 35% medium
(~75), 15% long (~175) — with 1–3s think time per user, sized so prompt plus
completion always fits vLLM's `--max-model-len=512`.

Locust cannot see Kubernetes, so the runner samples the HPA every 10s in
parallel and writes `<scenario>_hpa.log` next to each stats CSV. That is what
makes the replica column in the results table real rather than anecdotal.

The suite reaches the gateway through `minikube service`, **not**
`kubectl port-forward`. This matters more than it sounds: the Kubernetes API
only exposes a pod-scoped port-forward endpoint, so `port-forward svc/...`
picks one pod at startup and tunnels to it for its whole life. Packets never
reach the Service's ClusterIP, so kube-proxy's load balancing never runs — and
once the HPA scaled out, every request would still hit the single pod chosen at
the start. The table would report 5 replicas beside latency that never
improved, with nothing logged to explain it. `minikube service` tunnels to the
NodePort instead, and NodePort traffic does traverse kube-proxy.

Set `GATEWAY_HOST` to point the suite anywhere else, such as a real
LoadBalancer address:

```bash
GATEWAY_HOST=http://34.12.5.9 ./scripts/run-load-test.sh
```

Two further caveats:

- **Verify the load actually spread.** After a run,
  `sum by (pod) (rate(gateway_requests_total[1m]))` should show one series per
  gateway pod at comparable rates. A single busy pod alongside several idle
  ones means the scaling numbers are not measuring what they appear to.
- **The HPA's scale-down window is 300s.** With the default 60s cooldown each
  scenario inherits the previous one's replicas, so pod counts are cumulative
  across an ascending run. Set `COOLDOWN=300` for independent starting
  conditions at the cost of a much longer suite.

A 429 is counted as a Locust failure but is the platform working as designed;
the failure breakdown in `<scenario>_failures.csv` separates `rate_limited`
from genuine errors.

## Tuning the rate limit

The `load` key was originally 600 rpm (10 rps). An in-cluster burst produced
**38,529 rate-limited responses against 1,548 successful ones** — the HPA was
scaling on the CPU cost of *rejecting* traffic, not serving it. Raised to
6000 rpm so the limiter is never the binding constraint during load tests, and
rate limiting is demonstrated separately through the tight `demo` key.

## Known limitations

- **Rate limiter state is per-pod.** Each replica holds its own in-memory token
  buckets, so at 5 replicas the effective ceiling is roughly 5× the configured
  limit. A shared store (Redis) or limiting at the ingress layer is the
  production answer; both are out of scope here.
- **CPU inference.** OPT-125M on CPU is a stand-in for a GPU deployment. Latency
  numbers characterise the platform, not production LLM serving.
- **Secrets are committed in plaintext.** `k8s/gateway/secret.yaml` holds
  throwaway local keys. A real deployment would use Sealed Secrets, External
  Secrets Operator, or a cloud secret manager.
- **Single node.** No multi-node scheduling, pod anti-affinity, or zone
  awareness is exercised.

## Notes for anyone reproducing this

Three things cost real time and are not obvious:

1. **`vllm/vllm-openai` is CUDA-only.** It publishes an arm64 tag, but that
   targets Jetson/GH200 and will not start without a GPU. The CPU build lives
   in a separate repository: `vllm/vllm-openai-cpu:latest-arm64`.
2. **A tmpfs `emptyDir` counts against the container memory limit.** Mounting
   `/dev/shm` with `medium: Memory` at 2 Gi alongside a 2 Gi KV cache
   OOMKilled the pod under a 4 Gi limit. Docker never showed this because
   `--shm-size` comes from the host and the container had no limit.
3. **`runAsNonRoot` requires a numeric UID.** A Dockerfile `USER nonroot`
   fails with `CreateContainerConfigError`, because Kubernetes does not read
   the image's `/etc/passwd` and cannot prove the user is not root. Use
   `USER 65532:65532`.
