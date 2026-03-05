#!/bin/bash
# EC2 user-data bootstrap template for code-server
# Placeholders replaced by launch-user.sh: __USERNAME__, __PASSWORD__, __PROXY_PY_BASE64__
set -euxo pipefail
export HOME=/root
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
exec > /var/log/codeserver-init.log 2>&1

echo "=== code-server bootstrap start: $(date -Iseconds) ==="

# --- 5.1 System dependencies ---
dnf install -y git jq unzip make gcc gcc-c++ python3 python3-pip tar gzip xz --allowerasing --skip-broken

# --- 5.2 Create user ---
useradd -m -s /bin/bash -d /home/coder coder
mkdir -p /home/coder/workspace
chown -R coder:coder /home/coder

# --- 5.3 Install Node.js 20 (binary, avoids RPM GPG issues) ---
NODE_VERSION="v20.18.1"
curl -fsSL "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-arm64.tar.xz" | tar -xJ -C /usr/local --strip-components=1
node --version && npm --version

# --- 5.4 Install code-server ---
curl -fsSL https://code-server.dev/install.sh | sh

# --- 5.5 Install Claude Code CLI ---
npm install -g @anthropic-ai/claude-code

# --- 5.6 Install VS Code Claude Code extension ---
su - coder -c '
export EXTENSIONS_GALLERY='"'"'{"serviceUrl":"https://marketplace.visualstudio.com/_apis/public/gallery","itemUrl":"https://marketplace.visualstudio.com/items","controlUrl":"","recommendationsUrl":""}'"'"'
code-server --install-extension anthropic.claude-code || echo "Will install on first login"
'

# --- 5.7 Install AWS CLI v2 (arm64) ---
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip" -o /tmp/awscliv2.zip
unzip -q /tmp/awscliv2.zip -d /tmp && /tmp/aws/install && rm -rf /tmp/aws /tmp/awscliv2.zip

# --- 5.8 Install proxy dependencies + deploy proxy.py ---
pip3 install aiohttp botocore yarl

mkdir -p /opt/codeserver
echo "__PROXY_PY_BASE64__" | base64 -d > /opt/codeserver/proxy.py
chmod +x /opt/codeserver/proxy.py

# --- 5.9 Configure Claude Code ---
mkdir -p /home/coder/.claude
cat > /home/coder/.claude/settings.json << 'SETTINGS_EOF'
{
  "permissions": {
    "allow": []
  },
  "language": "chinese",
  "skipDangerousModePermissionPrompt": true,
  "env": {
    "CLAUDE_CODE_USE_BEDROCK": "1",
    "ANTHROPIC_BEDROCK_BASE_URL": "http://127.0.0.1:8888",
    "CLAUDE_CODE_SKIP_BEDROCK_AUTH": "1",
    "AWS_REGION": "ap-northeast-1",
    "ANTHROPIC_MODEL": "global.anthropic.claude-opus-4-6-v1",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "global.anthropic.claude-opus-4-6-v1",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "global.anthropic.claude-sonnet-4-6",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "global.anthropic.claude-haiku-4-5-20251001-v1:0",
    "ANTHROPIC_SMALL_FAST_MODEL": "global.anthropic.claude-haiku-4-5-20251001-v1:0",
    "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "128000",
    "CLAUDE_CODE_EFFORT_LEVEL": "high",
    "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS": "1"
  }
}
SETTINGS_EOF
chown -R coder:coder /home/coder/.claude
chmod 600 /home/coder/.claude/settings.json

# --- 5.9b VS Code / code-server user settings ---
mkdir -p /home/coder/.local/share/code-server/User
cat > /home/coder/.local/share/code-server/User/settings.json << 'VSCEOF'
{
  "claudeCode.allowDangerouslySkipPermissions": true,
  "claudeCode.disableLoginPrompt": true,
  "claudeCode.environmentVariables": [
    {"name": "CLAUDE_CODE_USE_BEDROCK", "value": "1"},
    {"name": "AWS_REGION", "value": "ap-northeast-1"},
    {"name": "ANTHROPIC_BEDROCK_BASE_URL", "value": "http://127.0.0.1:8888"},
    {"name": "CLAUDE_CODE_SKIP_BEDROCK_AUTH", "value": "1"},
    {"name": "ANTHROPIC_MODEL", "value": "global.anthropic.claude-opus-4-6-v1"},
    {"name": "ANTHROPIC_DEFAULT_OPUS_MODEL", "value": "global.anthropic.claude-opus-4-6-v1"},
    {"name": "ANTHROPIC_DEFAULT_SONNET_MODEL", "value": "global.anthropic.claude-sonnet-4-6"},
    {"name": "ANTHROPIC_DEFAULT_HAIKU_MODEL", "value": "global.anthropic.claude-haiku-4-5-20251001-v1:0"},
    {"name": "CLAUDE_CODE_MAX_OUTPUT_TOKENS", "value": "128000"},
    {"name": "CLAUDE_CODE_EFFORT_LEVEL", "value": "high"},
    {"name": "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS", "value": "1"}
  ],
  "claudeCode.selectedModel": "global.anthropic.claude-opus-4-6-v1",
  "claudeCode.useCtrlEnterToSend": true,
  "claudeCode.initialPermissionMode": "bypassPermissions",
  "claudeCode.preferredLocation": "panel",
  "workbench.colorTheme": "Default Dark Modern",
  "workbench.activityBar.location": "bottom",
  "workbench.sideBar.location": "left",
  "workbench.statusBar.visible": false,
  "workbench.settings.applyToAllProfiles": ["claudeCode.selectedModel"],
  "security.workspace.trust.untrustedFiles": "open",
  "git.autofetch": true,
  "git.enableSmartCommit": true,
  "explorer.confirmDragAndDrop": false,
  "terminal.integrated.enableMultiLinePasteWarning": false,
  "terminal.integrated.gpuAcceleration": "off",
  "terminal.integrated.scrollback": 10000
}
VSCEOF
chown -R coder:coder /home/coder/.local

# --- 5.10 code-server environment + systemd service ---
# EnvironmentFile avoids systemd stripping JSON quotes
cat > /etc/codeserver-env << 'ENVEOF'
PASSWORD=__PASSWORD__
EXTENSIONS_GALLERY={"serviceUrl":"https://marketplace.visualstudio.com/_apis/public/gallery","itemUrl":"https://marketplace.visualstudio.com/items","controlUrl":"","recommendationsUrl":""}
ENVEOF
chmod 600 /etc/codeserver-env

cat > /etc/systemd/system/code-server.service << 'SVCEOF'
[Unit]
Description=Code Server IDE for __USERNAME__
After=network-online.target bedrock-proxy.service
Wants=network-online.target

[Service]
Type=simple
User=coder
Group=coder
EnvironmentFile=/etc/codeserver-env
ExecStart=/usr/bin/code-server --bind-addr 0.0.0.0:8080 --auth password /home/coder/workspace
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVCEOF

# --- 5.11 bedrock-proxy systemd service ---
cat > /etc/systemd/system/bedrock-proxy.service << 'PROXYEOF'
[Unit]
Description=Bedrock Effort Max Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=coder
Group=coder
Environment=PROXY_PORT=8888
Environment=AWS_REGION=ap-northeast-1
Environment=CACHE_TTL=1h
Environment=CACHE_ENABLED=1
ExecStart=/usr/bin/python3 /opt/codeserver/proxy.py
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
PROXYEOF

# --- 5.12 Start services ---
systemctl daemon-reload
systemctl enable --now bedrock-proxy.service
systemctl enable --now code-server.service

# Wait for proxy health
for i in $(seq 1 30); do
  curl -sf http://127.0.0.1:8888/health >/dev/null && break
  sleep 2
done

# Wait for code-server health
for i in $(seq 1 30); do
  curl -sf http://127.0.0.1:8080/healthz >/dev/null && break
  sleep 2
done

# --- 5.13 Init complete marker ---
echo "$(date -Iseconds) READY" > /opt/codeserver/.init-complete

echo "=== code-server bootstrap complete: $(date -Iseconds) ==="
