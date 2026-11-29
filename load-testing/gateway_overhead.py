"""Measure the latency the gateway adds per request, from inside the cluster.

Run from a temporary pod (the vLLM image already has Python):

    kubectl run overhead-probe -n llm-platform --restart=Never \
      --image=vllm/vllm-openai-cpu:latest-arm64 --image-pull-policy=IfNotPresent \
      --command -- sleep 900
    kubectl exec -i -n llm-platform overhead-probe -- \
      env LD_PRELOAD= python3 - < load-testing/gateway_overhead.py
    kubectl delete pod -n llm-platform overhead-probe

Alternates identical 1-token requests sent straight to vLLM and through the
gateway, so both paths see the same model state and background load. Run it
on an idle cluster: under load, queueing in vLLM swamps the difference.
"""
import json
import statistics
import time
import urllib.request

PAIRS = 300
PROMPT = "Kubernetes autoscaling is"
DIRECT = ("http://vllm-service:8000/v1/completions",
          {"model": "facebook/opt-125m", "prompt": PROMPT, "max_tokens": 1, "temperature": 0},
          {"Content-Type": "application/json"})
GATEWAY = ("http://gateway-service/generate",
           {"prompt": PROMPT, "max_tokens": 1, "temperature": 0},
           {"Content-Type": "application/json", "X-API-Key": "sk-load-local-dev"})


def timed(url, body, headers):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=headers)
    start = time.perf_counter()
    with urllib.request.urlopen(req, timeout=30) as r:
        r.read()
        assert r.status == 200
    return (time.perf_counter() - start) * 1000


for _ in range(20):  # warm both paths
    timed(*DIRECT), timed(*GATEWAY)

direct, gateway, diffs = [], [], []
for i in range(PAIRS):
    pair = (DIRECT, GATEWAY) if i % 2 == 0 else (GATEWAY, DIRECT)
    t = {id(p): timed(*p) for p in pair}
    d, g = t[id(DIRECT)], t[id(GATEWAY)]
    direct.append(d), gateway.append(g), diffs.append(g - d)


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(len(xs) * p))]


for name, xs in (("direct to vLLM", direct), ("through gateway", gateway), ("added by gateway", diffs)):
    print(f"{name:17s} p50={pct(xs, .5):6.1f}ms  p95={pct(xs, .95):6.1f}ms  p99={pct(xs, .99):6.1f}ms  mean={statistics.mean(xs):6.1f}ms")
print(f"pairs={PAIRS}")
