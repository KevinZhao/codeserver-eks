#!/bin/bash
# Set up EFS CSI driver IAM role via Pod Identity for eks-tokyo
# Usage: ./setup-efs-iam.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

REGION="${AWS_REGION:-ap-northeast-1}"
CLUSTER_NAME="${EKS_CLUSTER_NAME:-eks-cluster}"
ROLE_NAME="${CLUSTER_NAME}-efs-csi-driver-role"

echo "=== Setting up EFS CSI driver IAM for ${CLUSTER_NAME} ==="

# Check if role exists
if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "IAM role ${ROLE_NAME} already exists"
else
  echo "Creating IAM role: ${ROLE_NAME}"
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "pods.eks.amazonaws.com"},
        "Action": ["sts:AssumeRole", "sts:TagSession"]
      }]
    }' --output json

  aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy
  echo "Attached AmazonEFSCSIDriverPolicy"
fi

ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query "Role.Arn" --output text)

# Check if Pod Identity association exists
EXISTING=$(aws eks list-pod-identity-associations \
  --cluster-name "$CLUSTER_NAME" --region "$REGION" \
  --query "associations[?serviceAccount=='efs-csi-controller-sa']" --output text 2>/dev/null || echo "")

if [ -n "$EXISTING" ] && [ "$EXISTING" != "None" ]; then
  echo "Pod Identity association already exists"
else
  echo "Creating Pod Identity association..."
  aws eks create-pod-identity-association \
    --cluster-name "$CLUSTER_NAME" \
    --namespace kube-system \
    --service-account efs-csi-controller-sa \
    --role-arn "$ROLE_ARN" \
    --region "$REGION" --output json
  echo "Pod Identity association created"

  echo "Restarting EFS CSI controller..."
  kubectl rollout restart deployment efs-csi-controller -n kube-system
  echo "Waiting for rollout..."
  kubectl rollout status deployment efs-csi-controller -n kube-system --timeout=120s
fi

echo "=== EFS CSI IAM setup complete ==="
