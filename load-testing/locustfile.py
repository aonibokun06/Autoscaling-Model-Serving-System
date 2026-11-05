"""Locust load test for the LLM serving gateway.

Drives a realistic mix of prompt lengths at the gateway and records latency,
throughput, and the reason behind every non-200 response.

Run against a port-forwarded gateway:

    kubectl port-forward -n llm-platform svc/gateway-service 8080:80
    locust -f load-testing/locustfile.py --host http://localhost:8080

Or headless, as scripts/run-load-test.sh does:

    locust -f load-testing/locustfile.py --host http://localhost:8080 \
        --headless -u 10 -r 2 -t 5m --csv results/medium
"""

import os
import random

from locust import HttpUser, between, events, task

# The generous key. The tight "demo" key exists to show rate limiting on
# demand and is deliberately NOT used here -- a load test that spends its time
# being rejected measures the limiter, not the platform.
API_KEY = os.getenv("GATEWAY_API_KEY", "sk-load-local-dev")

# Locust's client timeout. Set above the gateway's own REQUEST_TIMEOUT (25s)
# so an upstream timeout surfaces as the gateway's 502 rather than as a
# client-side abort, which would tell us nothing about which layer failed.
REQUEST_TIMEOUT = 30

# vLLM runs with --max-model-len=512, so prompt tokens + max_tokens must stay
# under that ceiling or the request is rejected outright.
MAX_MODEL_LEN = 512


def _build_prompt(target_tokens: int) -> str:
    """Assemble a prompt of roughly target_tokens tokens.

    Rough but adequate: English averages ~1.3 tokens per word, so word count
    is scaled accordingly. Exactness does not matter here -- what matters is
    that the three buckets are consistently different sizes, since prompt
    length drives prefill cost and therefore time-to-first-token.
    """
    vocabulary = [
        "kubernetes", "inference", "latency", "throughput", "scheduler",
        "container", "autoscaling", "observability", "distributed", "cluster",
        "gateway", "orchestration", "deployment", "replica", "namespace",
        "attention", "transformer", "quantization", "batching", "tokenizer",
        "gradient", "embedding", "checkpoint", "parameter", "activation",
    ]
    word_count = max(1, int(target_tokens / 1.3))
    body = " ".join(random.choice(vocabulary) for _ in range(word_count))
    return f"Explain the relationship between {body}. Answer:"


# (name, prompt tokens, completion tokens). Completion sizes grow with prompt
# size so longer requests are genuinely more expensive on both phases.
PROMPT_PROFILES = {
    "short": (15, 32),
    "medium": (75, 64),
    "long": (175, 96),
}

for _name, (_p, _c) in PROMPT_PROFILES.items():
    assert _p + _c < MAX_MODEL_LEN, f"{_name} profile exceeds --max-model-len"


class LLMUser(HttpUser):
    """A single client issuing completion requests with human-like pacing."""

    # Think time between requests. Without this, users hammer as fast as the
    # server responds, which measures maximum throughput rather than behaviour
    # under a realistic concurrent load.
    wait_time = between(1, 3)

    def _generate(self, profile: str) -> None:
        prompt_tokens, max_tokens = PROMPT_PROFILES[profile]

        with self.client.post(
            "/generate",
            json={
                "prompt": _build_prompt(prompt_tokens),
                "max_tokens": max_tokens,
                "temperature": 0.7,
            },
            headers={
                "X-API-Key": API_KEY,
                "Content-Type": "application/json",
            },
            timeout=REQUEST_TIMEOUT,
            # Group all three profiles under distinct names so the stats table
            # breaks latency down by prompt size.
            name=f"/generate [{profile}]",
            catch_response=True,
        ) as response:
            if response.status_code == 200:
                response.success()
            elif response.status_code == 429:
                # Not an error in the usual sense -- the platform is behaving
                # as designed. Flagged distinctly so the failure breakdown
                # separates "we shed load" from "we broke".
                response.failure("rate_limited")
            elif response.status_code == 401:
                response.failure("unauthorized: check GATEWAY_API_KEY")
            elif response.status_code == 502:
                response.failure("upstream vLLM unavailable")
            else:
                response.failure(f"HTTP {response.status_code}")

    # Weights approximate a realistic production mix: most traffic is short
    # prompts, with a long tail of larger requests.
    @task(50)
    def short_prompt(self) -> None:
        self._generate("short")

    @task(35)
    def medium_prompt(self) -> None:
        self._generate("medium")

    @task(15)
    def long_prompt(self) -> None:
        self._generate("long")


@events.test_start.add_listener
def _on_start(environment, **_kwargs) -> None:
    print(f"\n  target : {environment.host}")
    print(f"  api key: {API_KEY[:12]}...")
    print(f"  mix    : 50% short / 35% medium / 15% long\n")


@events.test_stop.add_listener
def _on_stop(environment, **_kwargs) -> None:
    stats = environment.stats.total
    if not stats.num_requests:
        print("\n  no requests completed\n")
        return

    # Locust counts a 429 as a failure, so "failures" here means rate-limited
    # plus genuine errors. The CSV failure breakdown separates them.
    print("\n  ---- summary ----")
    print(f"  requests : {stats.num_requests}")
    print(f"  failures : {stats.num_failures} "
          f"({stats.num_failures / stats.num_requests * 100:.1f}%)")
    print(f"  rps      : {stats.total_rps:.2f}")
    print(f"  p50      : {stats.get_response_time_percentile(0.50):.0f} ms")
    print(f"  p95      : {stats.get_response_time_percentile(0.95):.0f} ms")
    print(f"  p99      : {stats.get_response_time_percentile(0.99):.0f} ms")
    print("  -----------------\n")
