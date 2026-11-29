#!/usr/bin/env bash
#
# Switches a running platform from the default OPT-125M to Gemma 3 270M.
# Run ./scripts/setup.sh first.
#
#   ./scripts/use-gemma.sh
#
# Gemma serves correctly on this CPU setup but slowly (about 6s for 64 tokens),
# so the load-test results in the README use OPT-125M.
#
# Needs, once:
#   1. The license accepted at https://huggingface.co/google/gemma-3-270m
#   2. A read token stored in the cluster (zsh):
#        read -s "HF_TOKEN?Paste token: "; echo
#        kubectl create secret generic hf-token -n llm-platform \
#          --from-literal=HF_TOKEN="$HF_TOKEN"; unset HF_TOKEN
#   3. Docker Desktop memory of at least 10GB, and a node capped at 9GiB:
#        docker update --memory=9g --memory-swap=9g minikube
#
# Switch back to OPT-125M:
#   kubectl apply -f k8s/vllm/deployment.yaml -f k8s/gateway/configmap.yaml
#   kubectl rollout restart deployment/gateway -n llm-platform
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="llm-platform"
MODEL="google/gemma-3-270m"
MIN_NODE_BYTES=$((9 * 1024 * 1024 * 1024))

die() { printf "\033[1;31m[error]\033[0m %s\n" "$*" >&2; exit 1; }

kubectl get secret hf-token -n "$NAMESPACE" >/dev/null 2>&1 \
  || die "Secret hf-token is missing. See the notes at the top of this script."

node_bytes=$(docker inspect minikube --format '{{.HostConfig.Memory}}') \
  || die "could not inspect the minikube container"
[[ "$node_bytes" -ge "$MIN_NODE_BYTES" ]] \
  || die "minikube is capped below 9GiB. See the notes at the top of this script."

kubectl apply -f "$REPO_ROOT/k8s/gemma/patches-configmap.yaml"

# Merge locally and apply the whole result, so that applying the base manifest
# later removes everything added here.
kubectl patch --local -f "$REPO_ROOT/k8s/vllm/deployment.yaml" \
  --patch-file "$REPO_ROOT/k8s/gemma/vllm-patch.yaml" -o yaml \
  | kubectl apply -f -

kubectl patch --local -f "$REPO_ROOT/k8s/gateway/configmap.yaml" \
  -p "{\"data\":{\"MODEL_NAME\":\"$MODEL\"}}" -o yaml \
  | kubectl apply -f -
kubectl rollout restart deployment/gateway -n "$NAMESPACE"

kubectl rollout status deployment/vllm -n "$NAMESPACE" --timeout=420s \
  || die "vLLM did not become ready. Check: kubectl logs -n $NAMESPACE deployment/vllm"
