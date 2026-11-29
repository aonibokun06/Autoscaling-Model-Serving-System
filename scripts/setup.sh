#!/usr/bin/env bash
#
# Brings the whole platform up on a local minikube cluster from nothing.
# Safe to re-run: every step is idempotent.
#
#   ./scripts/setup.sh
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="llm-platform"
GATEWAY_IMAGE="gateway:v1"
# The CPU build, not vllm/vllm-openai (which is CUDA-only and will not start
# without a GPU). The -arm64 tag targets Apple Silicon.
VLLM_IMAGE="vllm/vllm-openai-cpu:latest-arm64"
# Autoscales the gateway on in-flight requests. 2.21 supports Kubernetes
# 1.34-1.36; check https://keda.sh/docs/latest/operate/cluster/ before bumping.
KEDA_VERSION="2.21.1"

log()  { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m[warn]\033[0m %s\n" "$*"; }
die()  { printf "\033[1;31m[error]\033[0m %s\n" "$*" >&2; exit 1; }

# --- prerequisites ------------------------------------------------------------
log "Checking prerequisites"
for cmd in docker minikube kubectl; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found. Install it and re-run."
  echo "  ok: $cmd"
done

docker info >/dev/null 2>&1 || die "Docker daemon is not running. Start Docker Desktop and re-run."

# --- cluster ------------------------------------------------------------------
if minikube status --format '{{.Host}}' 2>/dev/null | grep -q Running; then
  log "minikube already running"
else
  log "Starting minikube"
  # --memory is a hard cap on the node container, even though kubectl reports
  # the whole Docker Desktop VM's memory. The default fits OPT-125M; the
  # optional Gemma setup needs 9216 (see scripts/use-gemma.sh).
  minikube start --driver=docker --cpus=4 --memory="${MINIKUBE_MEMORY:-6144}" --disk-size=40g
fi

log "Enabling metrics-server (powers kubectl top, used to record gateway CPU)"
minikube addons enable metrics-server

# Server-side apply because KEDA's CRDs exceed the size limit of the
# annotation that client-side apply writes.
log "Installing KEDA ${KEDA_VERSION}"
kubectl apply --server-side \
  -f "https://github.com/kedacore/keda/releases/download/v${KEDA_VERSION}/keda-${KEDA_VERSION}.yaml" >/dev/null
kubectl wait --for=condition=available --timeout=240s deployment --all -n keda

# --- images -------------------------------------------------------------------
# Built inside minikube's own Docker daemon rather than built on the host and
# side-loaded: `minikube image load` silently keeps an existing image with the
# same tag, so a rebuilt gateway:v1 never reached the cluster.
log "Building gateway image inside minikube"
minikube image build -t "$GATEWAY_IMAGE" "$REPO_ROOT/gateway"

if ! docker image inspect "$VLLM_IMAGE" >/dev/null 2>&1; then
  log "Pulling vLLM CPU image (~0.9GB compressed, one time)"
  docker pull "$VLLM_IMAGE"
fi

# minikube keeps its own image store, so images must be side-loaded. Skipped
# when already present, since the vLLM transfer moves ~3.6GB and takes minutes.
log "Loading vLLM image into minikube"
if minikube image ls 2>/dev/null | grep -q "$(echo "$VLLM_IMAGE" | sed 's/^docker.io\///')"; then
  echo "  already in cluster: $VLLM_IMAGE"
else
  minikube image load "$VLLM_IMAGE"
fi

# --- manifests ----------------------------------------------------------------
log "Applying manifests"
kubectl apply -f "$REPO_ROOT/k8s/namespace.yaml"
kubectl apply -f "$REPO_ROOT/k8s/vllm/"
kubectl apply -f "$REPO_ROOT/k8s/gateway/"
kubectl apply -f "$REPO_ROOT/k8s/prometheus/" 2>/dev/null || warn "k8s/prometheus/ not present yet, skipping"
kubectl apply -f "$REPO_ROOT/k8s/grafana/" 2>/dev/null || warn "k8s/grafana/ not present yet, skipping"

# Ensure the gateway picks up any rebuilt image or changed Secret.
kubectl rollout restart deployment/gateway -n "$NAMESPACE"

# --- wait ---------------------------------------------------------------------
log "Waiting for vLLM (model load + kernel compilation, ~65s)"
kubectl wait --for=condition=available --timeout=420s deployment/vllm -n "$NAMESPACE" \
  || die "vLLM did not become ready. Check: kubectl describe pod -n $NAMESPACE -l app=vllm"

log "Waiting for gateway"
kubectl wait --for=condition=available --timeout=120s deployment/gateway -n "$NAMESPACE" \
  || die "gateway did not become ready. Check: kubectl describe pod -n $NAMESPACE -l app=gateway"

# --- summary ------------------------------------------------------------------
log "Cluster state"
kubectl get pods,svc,hpa -n "$NAMESPACE"

cat <<EOF

$(printf "\033[1;32mPlatform is up.\033[0m")

Expose the gateway on localhost:8080:

    kubectl port-forward -n $NAMESPACE svc/gateway-service 8080:80

Then, in another terminal:

    curl -X POST http://localhost:8080/generate \\
      -H "X-API-Key: sk-load-local-dev" \\
      -H "Content-Type: application/json" \\
      -d '{"prompt":"Hello","max_tokens":32}'

Dashboards and metrics:

    kubectl port-forward -n $NAMESPACE svc/grafana-service 3000:3000     # Grafana
    kubectl port-forward -n $NAMESPACE svc/prometheus-service 9090:9090  # Prometheus

Watch autoscaling during a load test:

    kubectl get hpa -n $NAMESPACE -w

Tear everything down:

    ./scripts/teardown.sh

EOF
