#!/bin/bash
# Build and push code-server + Claude Code image to ECR
# Usage: ./build-image.sh [tag]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

ACCOUNT_ID="${AWS_ACCOUNT_ID:?Set AWS_ACCOUNT_ID in config.env}"
REGION="${AWS_REGION:-ap-northeast-1}"
REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/codeserver-claude"
TAG="${1:-latest}"

echo "=== Building code-server + Claude Code image ==="
echo "Repository: ${REPO}:${TAG}"

# Login to ECR
aws ecr get-login-password --region "${REGION}" | \
  docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

# Create repo if not exists
aws ecr create-repository \
  --repository-name codeserver-claude \
  --region "${REGION}" \
  --image-scanning-configuration scanOnPush=true 2>/dev/null || true

# Build for arm64 (Graviton target)
echo "=== Building for linux/arm64 ==="
docker buildx build \
  --platform linux/arm64 \
  -t "${REPO}:${TAG}" \
  -f "${PROJECT_DIR}/base/Dockerfile" \
  --push \
  "${PROJECT_DIR}/base"

echo "=== Image pushed: ${REPO}:${TAG} ==="
