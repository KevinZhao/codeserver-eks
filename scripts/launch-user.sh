#!/bin/bash
# Launch a code-server EC2 instance for a user
# Usage: PASSWORD=xxx ./scripts/launch-user.sh <username>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "${PROJECT_DIR}/config.env"
source "${PROJECT_DIR}/infra.env" 2>/dev/null || { echo "Error: infra.env not found. Run setup-infra.sh first."; exit 1; }

USERNAME="${1:?Usage: PASSWORD=xxx $0 <username>}"

# --- Validate username ---
if ! [[ "$USERNAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "Error: Invalid username. Use lowercase alphanumeric and hyphens only."
  exit 1
fi
if [ ${#USERNAME} -gt 20 ]; then
  echo "Error: Username too long (max 20 characters for TG name limit)"
  exit 1
fi

# --- Read password ---
if [ -z "${PASSWORD:-}" ]; then
  read -s -p "Enter password for ${USERNAME}: " PASSWORD
  echo
fi
if [ -z "$PASSWORD" ]; then
  echo "Error: Password is required"
  exit 1
fi

USER_HOST="${USERNAME}.${INTERNAL_DOMAIN_SUFFIX}"
USER_DIR="${PROJECT_DIR}/users/${USERNAME}"
IFS=',' read -ra SUBNET_ARRAY <<< "$PRIVATE_SUBNETS"

# Check if user already exists
EXISTING_INSTANCE=$(aws ec2 describe-instances --region "${AWS_REGION}" \
  --filters "Name=tag:User,Values=${USERNAME}" "Name=tag:Project,Values=codeserver" \
            "Name=instance-state-name,Values=running,pending" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text 2>/dev/null || echo "None")

if [ "$EXISTING_INSTANCE" != "None" ] && [ -n "$EXISTING_INSTANCE" ]; then
  echo "Error: User '${USERNAME}' already has running instance ${EXISTING_INSTANCE}"
  exit 1
fi

echo "=== Launching user: ${USERNAME} ==="
echo "Host: ${USER_HOST}"
echo "Instance: ${INSTANCE_TYPE}"

# --- Generate user-data ---
echo "--- Generating user-data ---"
USERDATA_TMP=$(mktemp)
USERDATA_GZ=$(mktemp)
trap "rm -f ${USERDATA_TMP} ${USERDATA_GZ}" EXIT

# Read template
cp "${PROJECT_DIR}/base/user-data.sh" "$USERDATA_TMP"

# Encode proxy.py as base64 (avoids heredoc issues with embedded Python)
PROXY_B64=$(base64 -w0 "${PROJECT_DIR}/base/proxy.py")

# Replace all placeholders
python3 << PYEOF
import os
tpl = open('${USERDATA_TMP}').read()
tpl = tpl.replace('__PROXY_PY_BASE64__', '${PROXY_B64}')
tpl = tpl.replace('__USERNAME__', '${USERNAME}')
tpl = tpl.replace('__PASSWORD__', os.environ.get('PASSWORD', ''))
open('${USERDATA_TMP}', 'w').write(tpl)
PYEOF

# Gzip user-data (EC2 cloud-init decompresses automatically)
gzip -c "$USERDATA_TMP" > "$USERDATA_GZ"
USERDATA_SIZE=$(wc -c < "$USERDATA_GZ")
echo "User-data: ${USERDATA_SIZE} bytes (gzipped)"

# --- Select subnet (round-robin based on username hash) ---
HASH=$(echo -n "$USERNAME" | md5sum | cut -c1-4)
HASH_INT=$((16#${HASH}))
SUBNET_INDEX=$((HASH_INT % ${#SUBNET_ARRAY[@]}))
SUBNET_ID="${SUBNET_ARRAY[$SUBNET_INDEX]}"
echo "Subnet: ${SUBNET_ID} (index ${SUBNET_INDEX})"

# --- Launch EC2 instance ---
echo "--- Launching EC2 instance ---"
INSTANCE_ID=$(aws ec2 run-instances --region "${AWS_REGION}" \
  --image-id "${AMI_ID}" \
  --instance-type "${INSTANCE_TYPE}" \
  --key-name "${KEY_NAME}" \
  --subnet-id "${SUBNET_ID}" \
  --security-group-ids "${EC2_SG_ID}" \
  --iam-instance-profile Name=codeserver-ec2-role \
  --user-data "fileb://${USERDATA_GZ}" \
  --block-device-mappings "[{
    \"DeviceName\": \"/dev/xvda\",
    \"Ebs\": {
      \"VolumeSize\": ${EBS_SIZE},
      \"VolumeType\": \"gp3\",
      \"Iops\": ${EBS_IOPS},
      \"Throughput\": ${EBS_THROUGHPUT},
      \"Encrypted\": true,
      \"DeleteOnTermination\": true
    }
  }]" \
  --tag-specifications "ResourceType=instance,Tags=[
    {Key=Name,Value=codeserver-${USERNAME}},
    {Key=User,Value=${USERNAME}},
    {Key=Project,Value=codeserver}
  ]" "ResourceType=volume,Tags=[
    {Key=Name,Value=codeserver-${USERNAME}-vol},
    {Key=User,Value=${USERNAME}},
    {Key=Project,Value=codeserver}
  ]" \
  --metadata-options "HttpTokens=required,HttpPutResponseHopLimit=2,HttpEndpoint=enabled" \
  --query 'Instances[0].InstanceId' --output text)

echo "Instance launched: ${INSTANCE_ID}"

# --- Wait for instance running ---
echo "--- Waiting for instance to be running ---"
aws ec2 wait instance-running --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}"
echo "Instance running"

PRIVATE_IP=$(aws ec2 describe-instances --region "${AWS_REGION}" \
  --instance-ids "${INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
echo "Private IP: ${PRIVATE_IP}"

# --- Create Target Group ---
echo "--- Creating target group ---"
TG_ARN=$(aws elbv2 create-target-group --region "${AWS_REGION}" \
  --name "codeserver-${USERNAME}-tg" \
  --protocol HTTP --port 8080 \
  --vpc-id "${VPC_ID}" \
  --target-type instance \
  --health-check-protocol HTTP \
  --health-check-path "/healthz" \
  --health-check-interval-seconds 30 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 3 \
  --matcher '{"HttpCode":"200,302"}' \
  --tags Key=User,Value="${USERNAME}" Key=Project,Value=codeserver \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
echo "Target group: ${TG_ARN}"

# Enable stickiness
aws elbv2 modify-target-group-attributes --region "${AWS_REGION}" \
  --target-group-arn "${TG_ARN}" \
  --attributes Key=stickiness.enabled,Value=true Key=stickiness.type,Value=lb_cookie Key=stickiness.lb_cookie.duration_seconds,Value=86400 >/dev/null

# Register target
aws elbv2 register-targets --region "${AWS_REGION}" \
  --target-group-arn "${TG_ARN}" \
  --targets Id="${INSTANCE_ID}"
echo "Registered ${INSTANCE_ID} to TG"

# --- Create Listener Rule ---
echo "--- Creating listener rule ---"
# Get next priority
MAX_PRIORITY=$(aws elbv2 describe-rules --region "${AWS_REGION}" \
  --listener-arn "${LISTENER_ARN}" \
  --query 'Rules[?!IsDefault].Priority | sort(@) | [-1]' --output text 2>/dev/null || echo "0")
if [ "$MAX_PRIORITY" = "None" ] || [ -z "$MAX_PRIORITY" ]; then
  MAX_PRIORITY=0
fi
NEXT_PRIORITY=$((MAX_PRIORITY + 1))

RULE_ARN=$(aws elbv2 create-rule --region "${AWS_REGION}" \
  --listener-arn "${LISTENER_ARN}" \
  --priority "${NEXT_PRIORITY}" \
  --conditions "Field=host-header,Values=${USER_HOST}" \
  --actions Type=forward,TargetGroupArn="${TG_ARN}" \
  --tags Key=User,Value="${USERNAME}" Key=Project,Value=codeserver \
  --query 'Rules[0].RuleArn' --output text)
echo "Listener rule: ${RULE_ARN} (priority ${NEXT_PRIORITY})"

# --- Create Route53 DNS record ---
echo "--- Creating DNS record ---"
aws route53 change-resource-record-sets --hosted-zone-id "${INTERNAL_ZONE_ID}" \
  --change-batch "{
    \"Changes\": [{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${USER_HOST}\",
        \"Type\": \"A\",
        \"AliasTarget\": {
          \"DNSName\": \"${ALB_DNS}\",
          \"HostedZoneId\": \"${ALB_ZONE_ID}\",
          \"EvaluateTargetHealth\": false
        }
      }
    }]
  }" >/dev/null
echo "DNS: ${USER_HOST} -> ${ALB_DNS}"

# --- Save user info ---
mkdir -p "$USER_DIR"
cat > "$USER_DIR/info.env" <<EOF
# User: ${USERNAME}
# Created: $(date -Iseconds)
export USER_INSTANCE_ID="${INSTANCE_ID}"
export USER_PRIVATE_IP="${PRIVATE_IP}"
export USER_SUBNET_ID="${SUBNET_ID}"
export USER_TG_ARN="${TG_ARN}"
export USER_RULE_ARN="${RULE_ARN}"
export USER_HOST="${USER_HOST}"
EOF

echo ""
echo "=== User '${USERNAME}' launched ==="
echo "Instance:  ${INSTANCE_ID} (${PRIVATE_IP})"
echo "URL:       https://${USER_HOST}/"
echo "SSH:       ssh -i ~/.ssh/${KEY_NAME}.pem ec2-user@${PRIVATE_IP}"
echo ""
echo "Note: code-server needs ~3-5 min to bootstrap. Check progress:"
echo "  ssh ec2-user@${PRIVATE_IP} 'tail -f /var/log/codeserver-init.log'"
echo "  ssh ec2-user@${PRIVATE_IP} 'cat /opt/codeserver/.init-complete'"
