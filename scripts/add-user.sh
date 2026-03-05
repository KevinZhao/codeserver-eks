#!/bin/bash
# Add a new code-server user (host-based routing: {username}.{domain})
# Usage: PASSWORD=xxx ./add-user.sh <username>
#    or: ./add-user.sh <username>  (will prompt interactively)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Load config
CONFIG_FILE="${PROJECT_DIR}/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
else
  echo "Warning: config.env not found, using defaults"
fi

USERNAME="${1:?Usage: $0 <username>}"

# Validate username
if ! [[ "$USERNAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "Error: Invalid username. Use lowercase alphanumeric and hyphens only."
  exit 1
fi
if [ ${#USERNAME} -gt 63 ]; then
  echo "Error: Username too long (max 63 characters)"
  exit 1
fi

# Read password from env or prompt
if [ -z "${PASSWORD:-}" ]; then
  read -s -p "Enter password for ${USERNAME}: " PASSWORD
  echo
fi

# Optional: Bedrock bearer token (shared or per-user)
BEDROCK_TOKEN="${AWS_BEARER_TOKEN_BEDROCK:-}"
if [ -z "$BEDROCK_TOKEN" ]; then
  read -s -p "Enter Bedrock bearer token (or press Enter to skip): " BEDROCK_TOKEN
  echo
fi

NAMESPACE="${CODESERVER_NAMESPACE:-codeserver}"
IMAGE="${CODESERVER_IMAGE:?Set CODESERVER_IMAGE in config.env}"
STORAGE_CLASS="${STORAGE_CLASS:-efs-sc}"
STORAGE_SIZE="${STORAGE_SIZE:-50Gi}"
DOMAIN_SUFFIX="${CODESERVER_DOMAIN_SUFFIX:?Set CODESERVER_DOMAIN_SUFFIX in config.env}"
CERT_ARN="${ACM_CERT_ARN:?Set ACM_CERT_ARN in config.env}"
BEDROCK_REGION="${CLAUDE_BEDROCK_REGION:-ap-northeast-1}"
USER_HOST="${USERNAME}.${DOMAIN_SUFFIX}"
USER_DIR="${PROJECT_DIR}/users/${USERNAME}"

if [ -d "$USER_DIR" ]; then
  echo "Error: User '${USERNAME}' already exists at ${USER_DIR}"
  exit 1
fi

echo "=== Creating user: ${USERNAME} ==="
echo "Host: ${USER_HOST}"
mkdir -p "$USER_DIR"

# Rollback on error
cleanup_on_error() {
  echo "Error occurred, rolling back..."
  kubectl delete -f "$USER_DIR/" --ignore-not-found 2>/dev/null || true
  rm -rf "$USER_DIR"
  exit 1
}
trap cleanup_on_error ERR

# --- secret.yaml ---
cat > "$USER_DIR/secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: codeserver-${USERNAME}
  namespace: ${NAMESPACE}
  labels:
    app: codeserver
    user: ${USERNAME}
type: Opaque
stringData:
  password: "${PASSWORD}"
  bedrock-token: "${BEDROCK_TOKEN}"
EOF

# --- pvc.yaml ---
cat > "$USER_DIR/pvc.yaml" <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: codeserver-${USERNAME}
  namespace: ${NAMESPACE}
  labels:
    app: codeserver
    user: ${USERNAME}
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: ${STORAGE_CLASS}
  resources:
    requests:
      storage: ${STORAGE_SIZE}
EOF

# --- deployment.yaml ---
cat > "$USER_DIR/deployment.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: codeserver-${USERNAME}
  namespace: ${NAMESPACE}
  labels:
    app: codeserver
    user: ${USERNAME}
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: codeserver
      user: ${USERNAME}
  template:
    metadata:
      labels:
        app: codeserver
        user: ${USERNAME}
    spec:
      nodeSelector:
        kubernetes.io/arch: arm64
      securityContext:
        runAsUser: 1000
        runAsNonRoot: true
        fsGroup: 1000
      initContainers:
        - name: init-workspace
          image: ${IMAGE}
          command:
            - sh
            - -c
            - |
              # Init Claude Code settings with bearer token injected
              mkdir -p /home/coder/.claude
              if [ ! -f /home/coder/.claude/settings.json ]; then
                # Read template and inject bearer token from secret
                TEMPLATE=\$(cat /claude-config/settings.json)
                TOKEN=\$(cat /bedrock-secret/bedrock-token)
                echo "\$TEMPLATE" | sed "s|__BEDROCK_TOKEN__|"\$TOKEN"|" > /home/coder/.claude/settings.json
                echo "Claude Code settings.json initialized with token"
              else
                echo "Claude Code settings.json already exists, skipping"
              fi
              # Install Claude Code VS Code extension if not present
              EXT_FOUND=\$(ls -d /home/coder/.local/share/code-server/extensions/anthropic.claude-code-* 2>/dev/null || true)
              if [ -z "\$EXT_FOUND" ]; then
                echo "Installing Claude Code extension..."
                export EXTENSIONS_GALLERY='{"serviceUrl":"https://marketplace.visualstudio.com/_apis/public/gallery","itemUrl":"https://marketplace.visualstudio.com/items","controlUrl":"","recommendationsUrl":""}'
                code-server --install-extension anthropic.claude-code --user-data-dir /home/coder/.local/share/code-server || echo "Extension install failed, can install manually"
              else
                echo "Claude Code extension already installed"
              fi
          env:
            - name: BEDROCK_TOKEN
              valueFrom:
                secretKeyRef:
                  name: codeserver-${USERNAME}
                  key: bedrock-token
          volumeMounts:
            - name: workspace
              mountPath: /home/coder
            - name: claude-config
              mountPath: /claude-config
            - name: bedrock-secret
              mountPath: /bedrock-secret
              readOnly: true
          securityContext:
            allowPrivilegeEscalation: false
      containers:
        - name: code-server
          image: ${IMAGE}
          imagePullPolicy: Always
          args:
            - "--auth"
            - "password"
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
          env:
            - name: PASSWORD
              valueFrom:
                secretKeyRef:
                  name: codeserver-${USERNAME}
                  key: password
            # Claude Code - Bedrock auth
            - name: CLAUDE_CODE_USE_BEDROCK
              value: "1"
            - name: AWS_REGION
              value: "${BEDROCK_REGION}"
            - name: AWS_BEARER_TOKEN_BEDROCK
              valueFrom:
                secretKeyRef:
                  name: codeserver-${USERNAME}
                  key: bedrock-token
            # Claude Code - model config
            - name: ANTHROPIC_MODEL
              value: "global.anthropic.claude-opus-4-6-v1[1m]"
            - name: ANTHROPIC_DEFAULT_OPUS_MODEL
              value: "global.anthropic.claude-opus-4-6-v1[1m]"
            - name: ANTHROPIC_DEFAULT_HAIKU_MODEL
              value: "global.anthropic.claude-haiku-4-5-20251001-v1:0"
            - name: ANTHROPIC_SMALL_FAST_MODEL
              value: "global.anthropic.claude-haiku-4-5-20251001-v1:0"
            - name: ANTHROPIC_BETAS
              value: "context-1m-2025-08-07"
            # Claude Code - behavior
            - name: CLAUDE_CODE_EFFORT_LEVEL
              value: "max"
            - name: CLAUDE_CODE_MAX_OUTPUT_TOKENS
              value: "128000"
            - name: CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS
              value: "1"
          resources:
            requests:
              cpu: "1"
              memory: 4Gi
            limits:
              cpu: "4"
              memory: 8Gi
          volumeMounts:
            - name: workspace
              mountPath: /home/coder
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 20
            periodSeconds: 10
            timeoutSeconds: 3
            failureThreshold: 3
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 60
            periodSeconds: 30
            timeoutSeconds: 5
            failureThreshold: 3
          securityContext:
            allowPrivilegeEscalation: false
      volumes:
        - name: workspace
          persistentVolumeClaim:
            claimName: codeserver-${USERNAME}
        - name: claude-config
          configMap:
            name: claude-code-config
        - name: bedrock-secret
          secret:
            secretName: codeserver-${USERNAME}
            items:
              - key: bedrock-token
                path: bedrock-token
      terminationGracePeriodSeconds: 30
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                labelSelector:
                  matchLabels:
                    app: codeserver
                topologyKey: kubernetes.io/hostname
EOF

# --- service.yaml ---
cat > "$USER_DIR/service.yaml" <<EOF
apiVersion: v1
kind: Service
metadata:
  name: codeserver-${USERNAME}
  namespace: ${NAMESPACE}
  labels:
    app: codeserver
    user: ${USERNAME}
spec:
  type: ClusterIP
  ports:
    - name: http
      port: 8080
      targetPort: 8080
      protocol: TCP
  selector:
    app: codeserver
    user: ${USERNAME}
EOF

# --- ingress.yaml (per-user, shared ALB via group.name) ---
cat > "$USER_DIR/ingress.yaml" <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: codeserver-${USERNAME}
  namespace: ${NAMESPACE}
  labels:
    app: codeserver
    user: ${USERNAME}
  annotations:
    alb.ingress.kubernetes.io/group.name: codeserver
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/certificate-arn: "${CERT_ARN}"
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS":443}]'
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-2021-06
    alb.ingress.kubernetes.io/healthcheck-path: /healthz
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "30"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "3"
    alb.ingress.kubernetes.io/load-balancer-attributes: "idle_timeout.timeout_seconds=3600"
    alb.ingress.kubernetes.io/target-group-attributes: "stickiness.enabled=true,stickiness.type=lb_cookie,stickiness.lb_cookie.duration_seconds=86400"
    alb.ingress.kubernetes.io/success-codes: "200,302"
    alb.ingress.kubernetes.io/tags: "Environment=dev,Project=codeserver"
spec:
  ingressClassName: alb
  rules:
    - host: ${USER_HOST}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: codeserver-${USERNAME}
                port:
                  number: 8080
EOF

echo "=== Manifests generated at ${USER_DIR}/ ==="

# Apply manifests
echo "=== Applying manifests ==="
kubectl apply -f "$USER_DIR/secret.yaml"
kubectl apply -f "$USER_DIR/pvc.yaml"
kubectl apply -f "$USER_DIR/deployment.yaml"
kubectl apply -f "$USER_DIR/service.yaml"
kubectl apply -f "$USER_DIR/ingress.yaml"

echo ""
echo "=== User '${USERNAME}' created ==="
echo "Access URL: https://${USER_HOST}/"
