#!/usr/bin/env bash
#
# Tears the platform down. By default removes the application but leaves the
# minikube cluster and its cached images intact, so the next setup.sh is fast.
#
#   ./scripts/teardown.sh              remove the namespace, keep the cluster
#   ./scripts/teardown.sh --stop       also stop minikube (preserves state)
#   ./scripts/teardown.sh --delete     also delete the cluster entirely
#
set -euo pipefail

NAMESPACE="llm-platform"
MODE="${1:-}"

log() { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }

# Port-forwards survive the objects they point at; leaving them running makes
# the next session's "connection refused" confusing to debug.
log "Stopping any port-forwards"
pkill -f "port-forward.*gateway-service" 2>/dev/null || true
pkill -f "port-forward.*prometheus" 2>/dev/null || true

log "Deleting namespace $NAMESPACE"
kubectl delete namespace "$NAMESPACE" --ignore-not-found=true --timeout=120s

case "$MODE" in
  --delete)
    log "Deleting the minikube cluster (removes cached images; next setup re-downloads ~4GB)"
    minikube delete
    ;;
  --stop)
    log "Stopping minikube (cluster and cached images preserved)"
    minikube stop
    ;;
  "")
    log "Cluster left running. Use --stop to power it down, --delete to remove it."
    ;;
  *)
    printf "\033[1;31munknown option: %s\033[0m\n" "$MODE" >&2
    exit 1
    ;;
esac

log "Done"
