#!/bin/bash
# Create wildcard ACM certificate with DNS validation for internal domain
# Usage: ./scripts/setup-cert.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "${PROJECT_DIR}/config.env"

WILDCARD_DOMAIN="*.${INTERNAL_DOMAIN_SUFFIX}"
PUBLIC_ZONE_ID="${PUBLIC_ZONE_ID:?Set PUBLIC_ZONE_ID in config.env}"

echo "=== Creating ACM certificate for ${WILDCARD_DOMAIN} ==="

# Check if wildcard cert already exists
EXISTING_ARN=$(aws acm list-certificates --region "${AWS_REGION}" \
  --query "CertificateSummaryList[?DomainName=='${WILDCARD_DOMAIN}' && Status=='ISSUED'].CertificateArn | [0]" \
  --output text 2>/dev/null || echo "None")

if [ "$EXISTING_ARN" != "None" ] && [ -n "$EXISTING_ARN" ]; then
  echo "Certificate already exists: ${EXISTING_ARN}"
  # Update config.env
  sed -i "s|^export INTERNAL_ACM_CERT_ARN=.*|export INTERNAL_ACM_CERT_ARN=\"${EXISTING_ARN}\"|" "${PROJECT_DIR}/config.env"
  echo "Updated config.env with INTERNAL_ACM_CERT_ARN"
  exit 0
fi

# Also check PENDING_VALIDATION certs
PENDING_ARN=$(aws acm list-certificates --region "${AWS_REGION}" \
  --includes keyTypes=RSA_2048,EC_prime256v1 \
  --query "CertificateSummaryList[?DomainName=='${WILDCARD_DOMAIN}'].CertificateArn | [0]" \
  --output text 2>/dev/null || echo "None")

if [ "$PENDING_ARN" != "None" ] && [ -n "$PENDING_ARN" ]; then
  echo "Found existing certificate (may be pending): ${PENDING_ARN}"
  CERT_ARN="$PENDING_ARN"
else
  # Request new certificate
  echo "Requesting new certificate..."
  CERT_ARN=$(aws acm request-certificate --region "${AWS_REGION}" \
    --domain-name "${WILDCARD_DOMAIN}" \
    --subject-alternative-names "${INTERNAL_DOMAIN_SUFFIX}" \
    --validation-method DNS \
    --tags Key=Project,Value=codeserver \
    --query 'CertificateArn' --output text)
  echo "Certificate requested: ${CERT_ARN}"
  sleep 5
fi

# Get DNS validation records
echo "Waiting for validation info..."
for i in $(seq 1 10); do
  VALIDATION_JSON=$(aws acm describe-certificate --region "${AWS_REGION}" \
    --certificate-arn "${CERT_ARN}" \
    --query 'Certificate.DomainValidationOptions[0].ResourceRecord' \
    --output json 2>/dev/null || echo "null")
  if [ "$VALIDATION_JSON" != "null" ]; then
    break
  fi
  sleep 3
done

if [ "$VALIDATION_JSON" = "null" ]; then
  echo "Error: Could not get validation records"
  exit 1
fi

VALIDATION_NAME=$(echo "$VALIDATION_JSON" | jq -r '.Name')
VALIDATION_VALUE=$(echo "$VALIDATION_JSON" | jq -r '.Value')

echo "Validation CNAME: ${VALIDATION_NAME} -> ${VALIDATION_VALUE}"

# Add validation CNAME to PUBLIC zone (DNS validation requires public resolution)
echo "Adding validation record to public zone ${PUBLIC_ZONE_ID}..."
aws route53 change-resource-record-sets --hosted-zone-id "${PUBLIC_ZONE_ID}" \
  --change-batch "{
    \"Changes\": [{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${VALIDATION_NAME}\",
        \"Type\": \"CNAME\",
        \"TTL\": 300,
        \"ResourceRecords\": [{\"Value\": \"${VALIDATION_VALUE}\"}]
      }
    }]
  }" >/dev/null

echo "Waiting for certificate validation (this may take a few minutes)..."
aws acm wait certificate-validated --region "${AWS_REGION}" \
  --certificate-arn "${CERT_ARN}" 2>/dev/null || {
  echo "Timeout waiting for validation. Check ACM console."
  echo "Certificate ARN: ${CERT_ARN}"
  # Still update config so user can proceed once validated
  sed -i "s|^export INTERNAL_ACM_CERT_ARN=.*|export INTERNAL_ACM_CERT_ARN=\"${CERT_ARN}\"|" "${PROJECT_DIR}/config.env"
  exit 1
}

echo "Certificate ISSUED: ${CERT_ARN}"

# Update config.env
sed -i "s|^export INTERNAL_ACM_CERT_ARN=.*|export INTERNAL_ACM_CERT_ARN=\"${CERT_ARN}\"|" "${PROJECT_DIR}/config.env"
echo "Updated config.env with INTERNAL_ACM_CERT_ARN"
echo "=== Done ==="
