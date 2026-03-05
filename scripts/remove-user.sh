#!/bin/bash
# Remove a code-server user
# Usage: ./remove-user.sh <username> [--delete-pvc]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

USERNAME="${1:?Usage: $0 <username> [--delete-pvc]}"
DELETE_PVC="${2:-}"
NAMESPACE="${CODESERVER_NAMESPACE:-codeserver}"
USER_DIR="${PROJECT_DIR}/users/${USERNAME}"

echo "=== Removing user: ${USERNAME} ==="

# Delete K8s resources
kubectl delete ingress "codeserver-${USERNAME}" -n "$NAMESPACE" --ignore-not-found
kubectl delete deployment "codeserver-${USERNAME}" -n "$NAMESPACE" --ignore-not-found
kubectl delete service "codeserver-${USERNAME}" -n "$NAMESPACE" --ignore-not-found
kubectl delete secret "codeserver-${USERNAME}" -n "$NAMESPACE" --ignore-not-found

if [ "$DELETE_PVC" = "--delete-pvc" ]; then
  kubectl delete pvc "codeserver-${USERNAME}" -n "$NAMESPACE" --ignore-not-found
  echo "PVC deleted for ${USERNAME}"
else
  echo "PVC retained for ${USERNAME}. Use --delete-pvc to also remove storage."
fi

# Remove local manifests
rm -rf "$USER_DIR"

echo "=== User '${USERNAME}' removed ==="
