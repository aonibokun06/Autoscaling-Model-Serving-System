#!/usr/bin/env bash
#
# Runs the four load-test scenarios in sequence, sampling HPA state throughout
# so the replica count can be correlated with latency.
#
#   ./scripts/run-load-test.sh                 all four scenarios
#   ./scripts/run-load-test.sh medium          just one
#   COOLDOWN=300 ./scripts/run-load-test.sh    full scale-down between runs
#
# Results land in load-testing/results/<scenario>_*.csv plus a matching
# <scenario>_hpa.log.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="llm-platform"
RESULTS_DIR="$REPO_ROOT/load-testing/results"
# Resolved at runtime from `minikube service` unless overridden. Set this to
# point the suite at any other reachable gateway, e.g. a LoadBalancer address:
#   GATEWAY_HOST=http://34.12.5.9 ./scripts/run-load-test.sh
GATEWAY_HOST="${GATEWAY_HOST:-}"

# Seconds between scenarios. The HPA's scale-down stabilization window is 300s,
# so anything shorter means each scenario inherits the previous one's replicas.
# The default trades strict isolation for a suite that finishes in ~20 minutes;
# set COOLDOWN=300 for independent starting conditions.
COOLDOWN="${COOLDOWN:-60}"

# name : users : spawn-rate : duration
SCENARIOS=(
  "baseline:1:1:3m"
  "light:5:1:3m"
  "medium:10:2:5m"
  "heavy:20:2:5m"
)

log()  { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m[warn]\033[0m %s\n" "$*"; }
die()  { printf "\033[1;31m[error]\033[0m %s\n" "$*" >&2; exit 1; }

TUNNEL_PID=""
SAMPLER_PID=""
TUNNEL_OUT="$(mktemp -t gwtunnel)"
cleanup() {
  [[ -n "$SAMPLER_PID" ]] && kill "$SAMPLER_PID" 2>/dev/null || true
  [[ -n "$TUNNEL_PID" ]] && kill "$TUNNEL_PID" 2>/dev/null || true
  rm -f "$TUNNEL_OUT"
}
trap cleanup EXIT INT TERM

# --- preflight ----------------------------------------------------------------
command -v locust >/dev/null 2>&1 \
  || die "locust not found. Install: pip install -r load-testing/requirements.txt"
command -v kubectl >/dev/null 2>&1 || die "kubectl not found"

kubectl get deployment gateway -n "$NAMESPACE" >/dev/null 2>&1 \
  || die "gateway not deployed. Run ./scripts/setup.sh first."

# KEDA creates and manages this HPA from k8s/gateway/scaledobject.yaml.
HPA_NAME="keda-hpa-gateway"
kubectl get hpa "$HPA_NAME" -n "$NAMESPACE" >/dev/null 2>&1 \
  || warn "$HPA_NAME not found (is KEDA installed?); replica counts will not change"

# metrics-server is no longer what drives scaling, but the sampler still
# records gateway CPU, to show that CPU stays flat while the pod count rises.
if ! kubectl top pods -n "$NAMESPACE" >/dev/null 2>&1; then
  die "metrics-server is not serving. Run: minikube addons enable metrics-server"
fi

mkdir -p "$RESULTS_DIR"

# --- reaching the gateway -----------------------------------------------------
# Deliberately NOT `kubectl port-forward`.
#
# The Kubernetes API only exposes a pod-scoped port-forward endpoint
# (/api/v1/namespaces/{ns}/pods/{pod}/portforward), so `port-forward svc/...`
# resolves the Service to its endpoints, picks ONE pod at startup, and tunnels
# to that pod for the rest of its life. Packets never reach the Service's
# ClusterIP, so kube-proxy's per-connection load balancing never runs.
#
# Under this suite that would be silently fatal: once the HPA scales to 5
# replicas, every request would still land on the single pod chosen at startup.
# The results table would report 5 pods next to latency that never improved,
# and nothing would log an error explaining why.
#
# `minikube service` instead tunnels to the NodePort, and NodePort traffic does
# traverse kube-proxy, so requests genuinely spread across every replica.
if [[ -z "$GATEWAY_HOST" ]]; then
  command -v minikube >/dev/null 2>&1 \
    || die "minikube not found. Set GATEWAY_HOST to a load-balanced gateway address."

  log "Opening NodePort tunnel to gateway-service"
  # Holds the tunnel open for its lifetime on the docker driver; on drivers
  # where the node IP is directly routable it prints a URL and exits, which is
  # equally fine since that URL stays valid.
  minikube service gateway-service -n "$NAMESPACE" --url >"$TUNNEL_OUT" 2>/dev/null &
  TUNNEL_PID=$!

  for _ in $(seq 1 30); do
    GATEWAY_HOST=$(grep -m1 '^http' "$TUNNEL_OUT" 2>/dev/null || true)
    [[ -n "$GATEWAY_HOST" ]] && break
    sleep 1
  done
  [[ -n "$GATEWAY_HOST" ]] || die "could not obtain a gateway URL from minikube service"
fi

HOST="$GATEWAY_HOST"
echo "  gateway url: $HOST"

curl -sf -m 10 -o /dev/null "${HOST}/health" \
  || die "gateway /health unreachable at ${HOST}. Is the pod ready?"
echo "  gateway reachable"

# --- sampler ------------------------------------------------------------------
# Locust knows nothing about Kubernetes, so replica count has to be captured
# separately and correlated by timestamp afterwards.
sample_hpa() {
  local out="$1"
  echo "timestamp,ready_pods,inflight_per_pod,hpa_desired,gateway_cpu_millicores" > "$out"
  while true; do
    local ts pods hpa inflight desired cpu
    ts=$(date +%H:%M:%S)
    pods=$(kubectl get pods -n "$NAMESPACE" -l app=gateway --no-headers 2>/dev/null \
           | grep -c "1/1" || true)
    # jsonpath rather than column positions: the TARGETS column contains
    # spaces, which shifts every field after it.
    hpa=$(kubectl get hpa "$HPA_NAME" -n "$NAMESPACE" -o \
          jsonpath='{.status.currentMetrics[0].external.current.averageValue} {.status.desiredReplicas}' 2>/dev/null || true)
    read -r inflight desired <<< "$hpa"
    cpu=$(kubectl top pods -n "$NAMESPACE" --no-headers 2>/dev/null \
          | awk '/gateway/ {gsub(/m/,"",$2); s+=$2} END {print s+0}')
    echo "${ts},${pods:-0},${inflight:-NA},${desired:-NA},${cpu}" >> "$out"
    sleep 10
  done
}

# --- run ----------------------------------------------------------------------
run_scenario() {
  local name="$1" users="$2" rate="$3" duration="$4"
  local prefix="${RESULTS_DIR}/${name}"

  log "Scenario: ${name} — ${users} users, ${duration}"

  sample_hpa "${prefix}_hpa.log" &
  SAMPLER_PID=$!

  # --headless runs without the web UI; --csv writes stats_history.csv and
  # failures.csv alongside the summary, which is what fills the results table.
  locust -f "$REPO_ROOT/load-testing/locustfile.py" \
    --host "$HOST" \
    --headless \
    --users "$users" \
    --spawn-rate "$rate" \
    --run-time "$duration" \
    --csv "$prefix" \
    --only-summary \
    || warn "locust exited non-zero for ${name}"

  kill "$SAMPLER_PID" 2>/dev/null || true
  SAMPLER_PID=""

  local max_pods
  max_pods=$(awk -F, 'NR>1 {if ($2>m) m=$2} END {print m+0}' "${prefix}_hpa.log")
  echo "  peak gateway pods during ${name}: ${max_pods}"
}

TARGET="${1:-all}"
matched=0
for entry in "${SCENARIOS[@]}"; do
  IFS=: read -r name users rate duration <<< "$entry"
  if [[ "$TARGET" == "all" || "$TARGET" == "$name" ]]; then
    matched=1
    run_scenario "$name" "$users" "$rate" "$duration"
    if [[ "$TARGET" == "all" && "$name" != "heavy" ]]; then
      log "Cooldown ${COOLDOWN}s"
      sleep "$COOLDOWN"
    fi
  fi
done
[[ "$matched" == 1 ]] || die "unknown scenario '$TARGET' (baseline|light|medium|heavy|all)"

# --- summary ------------------------------------------------------------------
log "Results"
printf "%-10s %8s %8s %8s %8s %8s %8s\n" SCENARIO REQS FAIL% RPS P50ms P95ms PODS
for entry in "${SCENARIOS[@]}"; do
  IFS=: read -r name _ _ _ <<< "$entry"
  f="${RESULTS_DIR}/${name}_stats.csv"
  [[ -f "$f" ]] || continue
  pods=$(awk -F, 'NR>1 {if ($2>m) m=$2} END {print m+0}' "${RESULTS_DIR}/${name}_hpa.log" 2>/dev/null || echo "-")
  # The Aggregated row carries totals across all three prompt profiles.
  awk -F, -v n="$name" -v p="$pods" '
    $1=="" || $2=="Aggregated" {
      reqs=$3; fails=$4; p50=$12; p95=$17; rps=$10;
      printf "%-10s %8s %8.1f %8.2f %8s %8s %8s\n", n, reqs, (reqs?fails/reqs*100:0), rps, p50, p95, p
    }' "$f" | head -1
done

cat <<EOF

CSVs and HPA logs: load-testing/results/

Verify load actually spread across replicas — this should report one series per
running gateway pod, with comparable rates. If only one pod shows traffic while
the HPA reports several, the requests were not load balanced and the scaling
numbers are meaningless:

    sum by (pod) (rate(gateway_requests_total[1m]))

Cross-check latency against what the gateway itself measured:

    histogram_quantile(0.95, sum(rate(gateway_request_duration_seconds_bucket[1m])) by (le))

A large gap between that and Locust's P95 points at the tunnel or the client,
not the platform.

EOF
