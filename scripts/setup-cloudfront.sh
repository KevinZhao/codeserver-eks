#!/bin/bash
# Set up CloudFront distribution in front of ALB + restrict ALB security group
# Usage: ./setup-cloudfront.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

REGION="${AWS_REGION:-ap-northeast-1}"
DOMAIN_SUFFIX="${CODESERVER_DOMAIN_SUFFIX:?Set CODESERVER_DOMAIN_SUFFIX in config.env}"
CERT_ARN_REGIONAL="${ACM_CERT_ARN}"

# CloudFront requires ACM cert in us-east-1
echo "=== Step 1: Check/Create ACM certificate in us-east-1 ==="
CERT_ARN_GLOBAL=$(aws acm list-certificates --region us-east-1 \
  --query "CertificateSummaryList[?DomainName=='*.${DOMAIN_SUFFIX}'].CertificateArn" \
  --output text 2>/dev/null || echo "")

if [ -z "$CERT_ARN_GLOBAL" ] || [ "$CERT_ARN_GLOBAL" = "None" ]; then
  echo "Creating wildcard certificate *.${DOMAIN_SUFFIX} in us-east-1..."
  CERT_ARN_GLOBAL=$(aws acm request-certificate \
    --region us-east-1 \
    --domain-name "*.${DOMAIN_SUFFIX}" \
    --subject-alternative-names "${DOMAIN_SUFFIX}" \
    --validation-method DNS \
    --query CertificateArn --output text)
  echo "Certificate requested: ${CERT_ARN_GLOBAL}"
  echo "IMPORTANT: Validate the certificate via DNS before proceeding."
  echo "Waiting 30s for validation records to appear..."
  sleep 30

  # Get DNS validation records
  aws acm describe-certificate --certificate-arn "$CERT_ARN_GLOBAL" --region us-east-1 \
    --query "Certificate.DomainValidationOptions[0].ResourceRecord" --output table

  echo ""
  echo "Add the CNAME record above to your DNS, then re-run this script."
  echo "Or if using Route53, auto-validate:"
  echo "  aws acm wait certificate-validated --certificate-arn ${CERT_ARN_GLOBAL} --region us-east-1"
  exit 0
fi
echo "Using existing certificate: ${CERT_ARN_GLOBAL}"

# Check cert is ISSUED
CERT_STATUS=$(aws acm describe-certificate --certificate-arn "$CERT_ARN_GLOBAL" --region us-east-1 \
  --query "Certificate.Status" --output text)
if [ "$CERT_STATUS" != "ISSUED" ]; then
  echo "Error: Certificate status is ${CERT_STATUS}, not ISSUED. Please validate the certificate first."
  exit 1
fi

echo "=== Step 2: Find ALB DNS name ==="
ALB_DNS=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query "LoadBalancers[?contains(LoadBalancerName, 'codeserver')].DNSName" \
  --output text)
ALB_ARN=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query "LoadBalancers[?contains(LoadBalancerName, 'codeserver')].LoadBalancerArn" \
  --output text)

if [ -z "$ALB_DNS" ]; then
  echo "Error: ALB not found. Deploy Ingress resources first."
  exit 1
fi
echo "ALB: ${ALB_DNS}"

# Collect user hostnames from users/ directory
ALIASES=""
ALIAS_ITEMS=""
for user_dir in "$PROJECT_DIR"/users/*/; do
  [ -d "$user_dir" ] || continue
  USERNAME=$(basename "$user_dir")
  HOST="${USERNAME}.${DOMAIN_SUFFIX}"
  if [ -z "$ALIASES" ]; then
    ALIASES="\"${HOST}\""
  else
    ALIASES="${ALIASES},\"${HOST}\""
  fi
  ALIAS_ITEMS="${ALIAS_ITEMS}${HOST} "
done

if [ -z "$ALIASES" ]; then
  echo "Error: No users found in users/ directory"
  exit 1
fi
echo "Aliases: ${ALIAS_ITEMS}"

echo "=== Step 3: Create/Update CloudFront distribution ==="

# Check if distribution already exists
EXISTING_DIST=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?contains(Aliases.Items, '$(echo $ALIAS_ITEMS | awk '{print $1}')')].[Id,DomainName]" \
  --output text 2>/dev/null || echo "")

if [ -n "$EXISTING_DIST" ] && [ "$EXISTING_DIST" != "None" ]; then
  DIST_ID=$(echo "$EXISTING_DIST" | awk '{print $1}')
  DIST_DOMAIN=$(echo "$EXISTING_DIST" | awk '{print $2}')
  echo "CloudFront distribution already exists: ${DIST_ID} (${DIST_DOMAIN})"
else
  # Create CloudFront distribution
  CALLER_REF="codeserver-$(date +%s)"

  cat > /tmp/cf-distribution.json <<CFDIST
{
  "CallerReference": "${CALLER_REF}",
  "Aliases": {
    "Quantity": $(echo "$ALIAS_ITEMS" | wc -w),
    "Items": [${ALIASES}]
  },
  "DefaultRootObject": "",
  "Origins": {
    "Quantity": 1,
    "Items": [
      {
        "Id": "codeserver-alb",
        "DomainName": "${ALB_DNS}",
        "CustomOriginConfig": {
          "HTTPPort": 80,
          "HTTPSPort": 443,
          "OriginProtocolPolicy": "https-only",
          "OriginSslProtocols": {
            "Quantity": 1,
            "Items": ["TLSv1.2"]
          },
          "OriginReadTimeout": 60,
          "OriginKeepaliveTimeout": 60
        }
      }
    ]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "codeserver-alb",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": {
      "Quantity": 7,
      "Items": ["GET", "HEAD", "OPTIONS", "PUT", "PATCH", "POST", "DELETE"],
      "CachedMethods": {
        "Quantity": 2,
        "Items": ["GET", "HEAD"]
      }
    },
    "CachePolicyId": "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
    "OriginRequestPolicyId": "216adef6-5c7f-47e4-b989-5492eafa07d3",
    "Compress": true,
    "SmoothStreaming": false
  },
  "Comment": "Code Server instances",
  "Enabled": true,
  "ViewerCertificate": {
    "ACMCertificateArn": "${CERT_ARN_GLOBAL}",
    "SSLSupportMethod": "sni-only",
    "MinimumProtocolVersion": "TLSv1.2_2021",
    "CertificateSource": "acm"
  },
  "HttpVersion": "http2and3",
  "PriceClass": "PriceClass_200"
}
CFDIST

  echo "Creating CloudFront distribution..."
  CF_RESULT=$(aws cloudfront create-distribution \
    --distribution-config file:///tmp/cf-distribution.json \
    --output json)

  DIST_ID=$(echo "$CF_RESULT" | jq -r '.Distribution.Id')
  DIST_DOMAIN=$(echo "$CF_RESULT" | jq -r '.Distribution.DomainName')
  echo "CloudFront distribution created: ${DIST_ID}"
  echo "CloudFront domain: ${DIST_DOMAIN}"
  rm -f /tmp/cf-distribution.json
fi

echo "=== Step 4: Restrict ALB security group to CloudFront only ==="

# Get ALB security groups
ALB_SG=$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --region "$REGION" \
  --query "LoadBalancers[0].SecurityGroups[0]" --output text)
echo "ALB Security Group: ${ALB_SG}"

# Get CloudFront managed prefix list
CF_PREFIX_LIST=$(aws ec2 describe-managed-prefix-lists --region "$REGION" \
  --filters "Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing" \
  --query "PrefixLists[0].PrefixListId" --output text)
echo "CloudFront prefix list: ${CF_PREFIX_LIST}"

# Check if rule already exists
EXISTING_RULE=$(aws ec2 describe-security-group-rules --region "$REGION" \
  --filters "Name=group-id,Values=${ALB_SG}" \
  --query "SecurityGroupRules[?PrefixListId=='${CF_PREFIX_LIST}' && FromPort==\`443\`].SecurityGroupRuleId" \
  --output text 2>/dev/null || echo "")

if [ -n "$EXISTING_RULE" ] && [ "$EXISTING_RULE" != "None" ]; then
  echo "CloudFront prefix list rule already exists in SG"
else
  # Add CloudFront prefix list as inbound rule
  aws ec2 authorize-security-group-ingress --region "$REGION" \
    --group-id "$ALB_SG" \
    --ip-permissions "IpProtocol=tcp,FromPort=443,ToPort=443,PrefixListIds=[{PrefixListId=${CF_PREFIX_LIST},Description=CloudFront-origin-facing}]"
  echo "Added CloudFront prefix list rule to ALB SG"
fi

# Remove 0.0.0.0/0 rules if any (restrict to CloudFront only)
OPEN_RULES=$(aws ec2 describe-security-group-rules --region "$REGION" \
  --filters "Name=group-id,Values=${ALB_SG}" \
  --query "SecurityGroupRules[?CidrIpv4=='0.0.0.0/0' && IsEgress==\`false\`].SecurityGroupRuleId" \
  --output text 2>/dev/null || echo "")

if [ -n "$OPEN_RULES" ] && [ "$OPEN_RULES" != "None" ]; then
  for rule_id in $OPEN_RULES; do
    echo "Removing open inbound rule: ${rule_id}"
    aws ec2 revoke-security-group-ingress --region "$REGION" \
      --group-id "$ALB_SG" \
      --security-group-rule-ids "$rule_id"
  done
  echo "Removed open 0.0.0.0/0 inbound rules"
else
  echo "No open 0.0.0.0/0 inbound rules to remove"
fi

echo ""
echo "=== Setup Complete ==="
echo "CloudFront Distribution: ${DIST_ID}"
echo "CloudFront Domain: ${DIST_DOMAIN}"
echo "ALB: ${ALB_DNS} (restricted to CloudFront IPs only)"
echo ""
echo "Next steps:"
echo "  1. Create DNS CNAME records:"
for user_dir in "$PROJECT_DIR"/users/*/; do
  [ -d "$user_dir" ] || continue
  USERNAME=$(basename "$user_dir")
  echo "     ${USERNAME}.${DOMAIN_SUFFIX} -> ${DIST_DOMAIN}"
done
echo "  2. Wait for CloudFront deployment (may take 5-15 minutes)"
echo "  3. Test access at https://<username>.${DOMAIN_SUFFIX}/"
