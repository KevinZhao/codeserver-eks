#!/bin/bash
# Terminate a code-server EC2 user
# Usage: ./scripts/terminate-user.sh <username> [--keep-volume]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "${PROJECT_DIR}/config.env"
source "${PROJECT_DIR}/infra.env" 2>/dev/null || { echo "Error: infra.env not found. Run setup-infra.sh first."; exit 1; }

USERNAME="${1:?Usage: $0 <username> [--keep-volume]}"
KEEP_VOLUME="${2:-}"
USER_DIR="${PROJECT_DIR}/users/${USERNAME}"
USER_HOST="${USERNAME}.${INTERNAL_DOMAIN_SUFFIX}"

echo "=== Terminating user: ${USERNAME} ==="

# --- 1. Find EC2 instance ---
INSTANCE_ID=$(aws ec2 describe-instances --region "${AWS_REGION}" \
  --filters "Name=tag:User,Values=${USERNAME}" "Name=tag:Project,Values=codeserver" \
            "Name=instance-state-name,Values=running,stopped,pending" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text 2>/dev/null || echo "None")

if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  echo "Warning: No running EC2 instance found for user ${USERNAME}"
else
  echo "Found instance: ${INSTANCE_ID}"
fi

# --- 2. Delete Listener Rule ---
echo "--- Removing ALB listener rule ---"
RULE_ARNS=$(aws elbv2 describe-rules --region "${AWS_REGION}" \
  --listener-arn "${LISTENER_ARN}" \
  --query "Rules[?Conditions[?Values[?contains(@, '${USER_HOST}')]]] | [].RuleArn" \
  --output text 2>/dev/null || echo "")

for RULE_ARN in $RULE_ARNS; do
  if [ -n "$RULE_ARN" ] && [ "$RULE_ARN" != "None" ]; then
    aws elbv2 delete-rule --region "${AWS_REGION}" --rule-arn "$RULE_ARN" 2>/dev/null || true
    echo "  Deleted rule: ${RULE_ARN}"
  fi
done

# --- 3. Deregister target + delete Target Group ---
echo "--- Removing target group ---"
TG_ARN=$(aws elbv2 describe-target-groups --region "${AWS_REGION}" \
  --names "codeserver-${USERNAME}-tg" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || echo "None")

if [ "$TG_ARN" != "None" ] && [ -n "$TG_ARN" ]; then
  # Deregister all targets first
  TARGETS=$(aws elbv2 describe-target-health --region "${AWS_REGION}" \
    --target-group-arn "${TG_ARN}" \
    --query 'TargetHealthDescriptions[].Target.Id' --output text 2>/dev/null || echo "")
  for TARGET in $TARGETS; do
    aws elbv2 deregister-targets --region "${AWS_REGION}" \
      --target-group-arn "${TG_ARN}" \
      --targets Id="${TARGET}" 2>/dev/null || true
  done
  aws elbv2 delete-target-group --region "${AWS_REGION}" \
    --target-group-arn "${TG_ARN}" 2>/dev/null || true
  echo "  Deleted TG: ${TG_ARN}"
else
  echo "  No target group found"
fi

# --- 4. Optional: create EBS snapshot before termination ---
if [ "$KEEP_VOLUME" = "--keep-volume" ] && [ "$INSTANCE_ID" != "None" ] && [ -n "$INSTANCE_ID" ]; then
  echo "--- Creating EBS snapshot ---"
  VOLUME_ID=$(aws ec2 describe-instances --region "${AWS_REGION}" \
    --instance-ids "${INSTANCE_ID}" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' \
    --output text 2>/dev/null || echo "None")
  if [ "$VOLUME_ID" != "None" ] && [ -n "$VOLUME_ID" ]; then
    SNAPSHOT_ID=$(aws ec2 create-snapshot --region "${AWS_REGION}" \
      --volume-id "${VOLUME_ID}" \
      --description "codeserver-${USERNAME} backup $(date -Iseconds)" \
      --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=codeserver-${USERNAME}-backup},{Key=User,Value=${USERNAME}},{Key=Project,Value=codeserver}]" \
      --query 'SnapshotId' --output text)
    echo "  Snapshot: ${SNAPSHOT_ID} (from ${VOLUME_ID})"
  fi
fi

# --- 5. Terminate EC2 instance ---
if [ "$INSTANCE_ID" != "None" ] && [ -n "$INSTANCE_ID" ]; then
  echo "--- Terminating EC2 instance ---"
  aws ec2 terminate-instances --region "${AWS_REGION}" \
    --instance-ids "${INSTANCE_ID}" >/dev/null
  echo "  Terminated: ${INSTANCE_ID}"
fi

# --- 6. Delete Route53 DNS record ---
echo "--- Removing DNS record ---"
EXISTING_DNS=$(aws route53 list-resource-record-sets --hosted-zone-id "${INTERNAL_ZONE_ID}" \
  --query "ResourceRecordSets[?Name=='${USER_HOST}.'].Type" --output text 2>/dev/null || echo "")

if [ -n "$EXISTING_DNS" ]; then
  # Get full record details for deletion
  RECORD_JSON=$(aws route53 list-resource-record-sets --hosted-zone-id "${INTERNAL_ZONE_ID}" \
    --query "ResourceRecordSets[?Name=='${USER_HOST}.'] | [0]" --output json)
  RECORD_TYPE=$(echo "$RECORD_JSON" | jq -r '.Type')

  if [ "$RECORD_TYPE" = "A" ]; then
    # Alias record
    ALIAS_TARGET=$(echo "$RECORD_JSON" | jq -r '.AliasTarget.DNSName')
    ALIAS_ZONE=$(echo "$RECORD_JSON" | jq -r '.AliasTarget.HostedZoneId')
    aws route53 change-resource-record-sets --hosted-zone-id "${INTERNAL_ZONE_ID}" \
      --change-batch "{
        \"Changes\": [{
          \"Action\": \"DELETE\",
          \"ResourceRecordSet\": {
            \"Name\": \"${USER_HOST}\",
            \"Type\": \"A\",
            \"AliasTarget\": {
              \"DNSName\": \"${ALIAS_TARGET}\",
              \"HostedZoneId\": \"${ALIAS_ZONE}\",
              \"EvaluateTargetHealth\": false
            }
          }
        }]
      }" >/dev/null 2>&1 || true
  elif [ "$RECORD_TYPE" = "CNAME" ]; then
    CNAME_VALUE=$(echo "$RECORD_JSON" | jq -r '.ResourceRecords[0].Value')
    CNAME_TTL=$(echo "$RECORD_JSON" | jq -r '.TTL')
    aws route53 change-resource-record-sets --hosted-zone-id "${INTERNAL_ZONE_ID}" \
      --change-batch "{
        \"Changes\": [{
          \"Action\": \"DELETE\",
          \"ResourceRecordSet\": {
            \"Name\": \"${USER_HOST}\",
            \"Type\": \"CNAME\",
            \"TTL\": ${CNAME_TTL},
            \"ResourceRecords\": [{\"Value\": \"${CNAME_VALUE}\"}]
          }
        }]
      }" >/dev/null 2>&1 || true
  fi
  echo "  Deleted DNS: ${USER_HOST}"
else
  echo "  No DNS record found"
fi

# --- 7. Remove local user directory ---
if [ -d "$USER_DIR" ]; then
  rm -rf "$USER_DIR"
  echo "  Removed: ${USER_DIR}"
fi

echo ""
echo "=== User '${USERNAME}' terminated ==="
[ "$KEEP_VOLUME" = "--keep-volume" ] && echo "EBS snapshot preserved for recovery" || true
