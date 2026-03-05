#!/bin/bash
# Create shared infrastructure: ALB + Security Groups
# Usage: ./scripts/setup-infra.sh
# Idempotent: skips resources that already exist
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "${PROJECT_DIR}/config.env"

INFRA_ENV="${PROJECT_DIR}/infra.env"
VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --query 'Vpcs[0].CidrBlock' --output text --region "${AWS_REGION}")
IFS=',' read -ra SUBNET_ARRAY <<< "$PRIVATE_SUBNETS"

echo "=== Setting up shared infrastructure ==="

# --- 1. ALB Security Group ---
echo "--- Creating ALB Security Group ---"
ALB_SG_ID=$(aws ec2 describe-security-groups --region "${AWS_REGION}" \
  --filters "Name=group-name,Values=codeserver-alb-sg" "Name=vpc-id,Values=${VPC_ID}" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None")

if [ "$ALB_SG_ID" = "None" ] || [ -z "$ALB_SG_ID" ]; then
  ALB_SG_ID=$(aws ec2 create-security-group --region "${AWS_REGION}" \
    --group-name "codeserver-alb-sg" \
    --description "Code Server Internal ALB" \
    --vpc-id "${VPC_ID}" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=codeserver-alb-sg},{Key=Project,Value=codeserver}]" \
    --query 'GroupId' --output text)
  echo "Created ALB SG: ${ALB_SG_ID}"

  # Inbound: HTTPS from VPC
  aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" \
    --group-id "${ALB_SG_ID}" \
    --protocol tcp --port 443 --cidr "${VPC_CIDR}" >/dev/null
  echo "  Added ingress: 443 from ${VPC_CIDR}"
else
  echo "ALB SG exists: ${ALB_SG_ID}"
fi

# --- 2. EC2 Security Group ---
echo "--- Creating EC2 Security Group ---"
EC2_SG_ID=$(aws ec2 describe-security-groups --region "${AWS_REGION}" \
  --filters "Name=group-name,Values=codeserver-ec2-sg" "Name=vpc-id,Values=${VPC_ID}" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None")

if [ "$EC2_SG_ID" = "None" ] || [ -z "$EC2_SG_ID" ]; then
  EC2_SG_ID=$(aws ec2 create-security-group --region "${AWS_REGION}" \
    --group-name "codeserver-ec2-sg" \
    --description "Code Server EC2 instances" \
    --vpc-id "${VPC_ID}" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=codeserver-ec2-sg},{Key=Project,Value=codeserver}]" \
    --query 'GroupId' --output text)
  echo "Created EC2 SG: ${EC2_SG_ID}"

  # Inbound: 8080 from ALB SG
  aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" \
    --group-id "${EC2_SG_ID}" \
    --protocol tcp --port 8080 --source-group "${ALB_SG_ID}" >/dev/null
  echo "  Added ingress: 8080 from ALB SG"

  # Inbound: SSH from VPC
  aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" \
    --group-id "${EC2_SG_ID}" \
    --protocol tcp --port 22 --cidr "${VPC_CIDR}" >/dev/null
  echo "  Added ingress: 22 from ${VPC_CIDR}"

  # Add EC2 SG to Bedrock VPC Endpoint SG (allow 443 outbound to Bedrock)
  BEDROCK_VPCE_SG=$(aws ec2 describe-vpc-endpoints --region "${AWS_REGION}" \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=service-name,Values=com.amazonaws.${AWS_REGION}.bedrock-runtime" \
    --query 'VpcEndpoints[0].Groups[0].GroupId' --output text 2>/dev/null || echo "None")
  if [ "$BEDROCK_VPCE_SG" != "None" ] && [ -n "$BEDROCK_VPCE_SG" ]; then
    aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" \
      --group-id "${BEDROCK_VPCE_SG}" \
      --protocol tcp --port 443 --source-group "${EC2_SG_ID}" >/dev/null 2>&1 || true
    echo "  Added EC2 SG to Bedrock VPC Endpoint SG: ${BEDROCK_VPCE_SG}"
  fi
else
  echo "EC2 SG exists: ${EC2_SG_ID}"
fi

# --- 3. Internal ALB ---
echo "--- Creating Internal ALB ---"
ALB_ARN=$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
  --names "codeserver-internal-alb" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || echo "None")

if [ "$ALB_ARN" = "None" ] || [ -z "$ALB_ARN" ]; then
  ALB_ARN=$(aws elbv2 create-load-balancer --region "${AWS_REGION}" \
    --name "codeserver-internal-alb" \
    --scheme internal \
    --type application \
    --security-groups "${ALB_SG_ID}" \
    --subnets "${SUBNET_ARRAY[@]}" \
    --tags Key=Project,Value=codeserver \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  echo "Created ALB: ${ALB_ARN}"

  # Set idle timeout for WebSocket
  aws elbv2 modify-load-balancer-attributes --region "${AWS_REGION}" \
    --load-balancer-arn "${ALB_ARN}" \
    --attributes Key=idle_timeout.timeout_seconds,Value=3600 >/dev/null
  echo "  Set idle timeout: 3600s"
else
  echo "ALB exists: ${ALB_ARN}"
fi

ALB_DNS=$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
  --load-balancer-arns "${ALB_ARN}" \
  --query 'LoadBalancers[0].DNSName' --output text)
ALB_ZONE_ID=$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
  --load-balancer-arns "${ALB_ARN}" \
  --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)
echo "ALB DNS: ${ALB_DNS}"

# --- 4. HTTPS Listener ---
echo "--- Creating HTTPS Listener ---"
CERT_ARN="${INTERNAL_ACM_CERT_ARN}"
if [ -z "$CERT_ARN" ]; then
  # Re-source in case setup-cert.sh updated it
  source "${PROJECT_DIR}/config.env"
  CERT_ARN="${INTERNAL_ACM_CERT_ARN}"
fi

if [ -z "$CERT_ARN" ]; then
  echo "Error: INTERNAL_ACM_CERT_ARN is empty. Run setup-cert.sh first."
  exit 1
fi

LISTENER_ARN=$(aws elbv2 describe-listeners --region "${AWS_REGION}" \
  --load-balancer-arn "${ALB_ARN}" \
  --query "Listeners[?Port==\`443\`].ListenerArn | [0]" --output text 2>/dev/null || echo "None")

if [ "$LISTENER_ARN" = "None" ] || [ -z "$LISTENER_ARN" ]; then
  LISTENER_ARN=$(aws elbv2 create-listener --region "${AWS_REGION}" \
    --load-balancer-arn "${ALB_ARN}" \
    --protocol HTTPS --port 443 \
    --certificates CertificateArn="${CERT_ARN}" \
    --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
    --default-actions Type=fixed-response,FixedResponseConfig="{StatusCode=404,ContentType=text/plain,MessageBody=Not Found}" \
    --query 'Listeners[0].ListenerArn' --output text)
  echo "Created HTTPS listener: ${LISTENER_ARN}"
else
  echo "HTTPS listener exists: ${LISTENER_ARN}"
fi

# --- 5. Save infra.env ---
cat > "${INFRA_ENV}" <<EOF
# Generated by setup-infra.sh — do not edit manually
export ALB_SG_ID="${ALB_SG_ID}"
export EC2_SG_ID="${EC2_SG_ID}"
export ALB_ARN="${ALB_ARN}"
export ALB_DNS="${ALB_DNS}"
export ALB_ZONE_ID="${ALB_ZONE_ID}"
export LISTENER_ARN="${LISTENER_ARN}"
EOF

echo ""
echo "=== Infrastructure ready ==="
echo "ALB SG:    ${ALB_SG_ID}"
echo "EC2 SG:    ${EC2_SG_ID}"
echo "ALB ARN:   ${ALB_ARN}"
echo "ALB DNS:   ${ALB_DNS}"
echo "Listener:  ${LISTENER_ARN}"
echo "Saved to:  ${INFRA_ENV}"
