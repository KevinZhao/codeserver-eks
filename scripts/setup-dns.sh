#!/bin/bash
# Set up Route53 DNS records for code-server users
# Usage: ./setup-dns.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

DOMAIN_SUFFIX="${CODESERVER_DOMAIN_SUFFIX:?Set CODESERVER_DOMAIN_SUFFIX in config.env}"

# Find Route53 hosted zone
ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name "${DOMAIN_SUFFIX}" \
  --query "HostedZones[?Name=='${DOMAIN_SUFFIX}.'].Id" --output text | sed 's|/hostedzone/||')

if [ -z "$ZONE_ID" ] || [ "$ZONE_ID" = "None" ]; then
  echo "Error: Route53 hosted zone for ${DOMAIN_SUFFIX} not found"
  exit 1
fi
echo "Route53 Zone: ${ZONE_ID}"

# Find CloudFront distribution domain
CF_DOMAIN=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='Code Server instances'].DomainName" \
  --output text 2>/dev/null || echo "")

if [ -z "$CF_DOMAIN" ] || [ "$CF_DOMAIN" = "None" ]; then
  echo "Error: CloudFront distribution not found. Run setup-cloudfront.sh first."
  exit 1
fi
echo "CloudFront domain: ${CF_DOMAIN}"

# Create DNS records for each user
CHANGES=""
for user_dir in "$PROJECT_DIR"/users/*/; do
  [ -d "$user_dir" ] || continue
  USERNAME=$(basename "$user_dir")
  HOST="${USERNAME}.${DOMAIN_SUFFIX}"

  echo "Creating DNS record: ${HOST} -> ${CF_DOMAIN}"

  if [ -n "$CHANGES" ]; then
    CHANGES="${CHANGES},"
  fi
  CHANGES="${CHANGES}
    {
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${HOST}\",
        \"Type\": \"CNAME\",
        \"TTL\": 300,
        \"ResourceRecords\": [{\"Value\": \"${CF_DOMAIN}\"}]
      }
    }"
done

if [ -z "$CHANGES" ]; then
  echo "No users found."
  exit 0
fi

# Apply DNS changes
cat > /tmp/dns-changes.json <<EOF
{
  "Changes": [${CHANGES}]
}
EOF

aws route53 change-resource-record-sets \
  --hosted-zone-id "$ZONE_ID" \
  --change-batch file:///tmp/dns-changes.json \
  --output json

rm -f /tmp/dns-changes.json

echo ""
echo "=== DNS records created ==="
for user_dir in "$PROJECT_DIR"/users/*/; do
  [ -d "$user_dir" ] || continue
  USERNAME=$(basename "$user_dir")
  echo "  https://${USERNAME}.${DOMAIN_SUFFIX}/"
done
