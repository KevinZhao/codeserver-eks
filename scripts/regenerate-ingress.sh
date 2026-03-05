#!/bin/bash
# Regenerate Ingress from existing users/ directories
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
INGRESS_FILE="${PROJECT_DIR}/base/ingress.yaml"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
fi

NAMESPACE="${CODESERVER_NAMESPACE:-codeserver}"
DOMAIN="${CODESERVER_DOMAIN:?Set CODESERVER_DOMAIN in config.env}"
CERT_ARN="${ACM_CERT_ARN:?Set ACM_CERT_ARN in config.env}"

# Collect usernames
USERS=()
for user_dir in "$PROJECT_DIR"/users/*/; do
  [ -d "$user_dir" ] || continue
  USERS+=("$(basename "$user_dir")")
done

# Common annotations block
write_annotations() {
  cat <<EOF
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/certificate-arn: "${CERT_ARN}"
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS":443}]'
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-2021-06
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "30"
    alb.ingress.kubernetes.io/healthcheck-timeout-seconds: "5"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "3"
    alb.ingress.kubernetes.io/load-balancer-attributes: "idle_timeout.timeout_seconds=3600"
    alb.ingress.kubernetes.io/target-group-attributes: "stickiness.enabled=true,stickiness.type=lb_cookie,stickiness.lb_cookie.duration_seconds=86400,deregistration_delay.timeout_seconds=30"
    alb.ingress.kubernetes.io/success-codes: "200,302"
    alb.ingress.kubernetes.io/tags: "Environment=dev,Project=codeserver"
EOF
}

if [ ${#USERS[@]} -eq 0 ]; then
  echo "No users found. Deleting Ingress if exists."
  kubectl delete ingress codeserver -n "$NAMESPACE" --ignore-not-found

  cat > "$INGRESS_FILE" <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: codeserver
  namespace: ${NAMESPACE}
$(write_annotations)
spec:
  ingressClassName: alb
  rules:
    - host: ${DOMAIN}
      http:
        paths: []
EOF
  exit 0
fi

# Build path entries
PATHS=""
for user in "${USERS[@]}"; do
  PATHS+="          - path: /${user}
            pathType: Prefix
            backend:
              service:
                name: codeserver-${user}
                port:
                  number: 8080
"
done

cat > "$INGRESS_FILE" <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: codeserver
  namespace: ${NAMESPACE}
$(write_annotations)
spec:
  ingressClassName: alb
  rules:
    - host: ${DOMAIN}
      http:
        paths:
${PATHS}
EOF

# Apply ingress
kubectl apply -f "$INGRESS_FILE"
echo "Ingress updated with users: ${USERS[*]}"
