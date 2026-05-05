FROM debian:bookworm-slim

# Install system dependencies (including bash for ardi-tick.sh shebang)
RUN apt-get update && apt-get install -y \
    bash \
    python3 \
    python3-pip \
    wget \
    curl \
    git \
    nodejs \
    npm \
    openssl \
    ca-certificates \
    procps \
    jq \
    && rm -rf /var/lib/apt/lists/*

# Set PATH globally so ardi-tick.sh and hermes.sh can find all binaries
ENV PATH="/usr/local/lib/hermes-agent/venv/bin:/usr/local/lib/hermes-agent:/usr/local/bin:/usr/bin:/bin:/root/.local/bin:/root/awp-wallet/node_modules/.bin:${PATH}"

WORKDIR /root

# 1. Install ardi-agent (official install script from awp-worknet/ardi-skill)
RUN curl -fsSL https://raw.githubusercontent.com/awp-worknet/ardi-skill/main/install.sh | sh && \
    ln -sf ~/.local/bin/ardi-agent /usr/local/bin/ardi-agent 2>/dev/null || true

# 2. Install awp-wallet (official Node.js wallet from awp-core/awp-wallet)
RUN git clone https://github.com/awp-core/awp-wallet /root/awp-wallet && \
    cd /root/awp-wallet && \
    npm install --no-audit --no-fund && \
    chmod +x scripts/wallet-cli.js && \
    ln -sf /root/awp-wallet/scripts/wallet-cli.js /usr/local/bin/awp-wallet && \
    # Patch gas fees to 600% of base fee (3x the default 200%)
    sed -i 's/baseFeePerGas \* 2n/baseFeePerGas \* 6n/g' /root/awp-wallet/scripts/lib/direct-tx.js && \
    sed -i 's/baseFee \* 2n/baseFee \* 6n/g' /root/awp-wallet/scripts/lib/raw-tx.js && \
    sed -i 's/baseFee \* 2n/baseFee \* 6n/g' /root/awp-wallet/scripts/lib/eip7702.js

# 3. Install hermes (official LLM runtime from NousResearch/hermes-agent)
RUN curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash && \
    ln -sf /usr/local/lib/hermes-agent/venv/bin/hermes /usr/local/bin/hermes 2>/dev/null || true

# Verify all binaries are accessible
RUN ardi-agent --version && hermes --version && which awp-wallet

# Deterministic mining script (replaces Hermes LLM orchestration)
COPY solve-and-mine.sh /opt/solve-and-mine.sh
RUN chmod +x /opt/solve-and-mine.sh

# Entrypoint script
COPY entrypoint.sh /root/entrypoint.sh
RUN chmod +x /root/entrypoint.sh

ENTRYPOINT ["/root/entrypoint.sh"]
