FROM codercom/code-server:latest

USER root

# Install Node.js 20+ (required for Claude Code)
RUN curl -fsSL https://deb.nodesource.com/setup_20.x | bash - && \
    apt-get install -y nodejs git curl jq wget unzip make gcc g++ python3 python3-pip && \
    rm -rf /var/lib/apt/lists/*

# Install Claude Code CLI globally
RUN npm install -g @anthropic-ai/claude-code

# Install AWS CLI v2
RUN ARCH=$(uname -m) && \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${ARCH}.zip" -o /tmp/awscliv2.zip && \
    unzip -q /tmp/awscliv2.zip -d /tmp && \
    /tmp/aws/install && \
    rm -rf /tmp/aws /tmp/awscliv2.zip

# Switch to coder user for extension installation
USER 1000

# Configure code-server to use Microsoft VS Code Marketplace (for Claude Code extension)
ENV EXTENSIONS_GALLERY='{"serviceUrl":"https://marketplace.visualstudio.com/_apis/public/gallery","itemUrl":"https://marketplace.visualstudio.com/items","controlUrl":"","recommendationsUrl":""}'

# Install Claude Code VS Code extension
RUN code-server --install-extension anthropic.claude-code || \
    echo "Warning: Claude Code extension install failed, can be installed manually later"

WORKDIR /home/coder

ENTRYPOINT ["dumb-init", "code-server", "--bind-addr", "0.0.0.0:8080"]
