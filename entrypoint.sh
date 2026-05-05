#!/bin/bash
set -e

# ── 1. Wallet Setup ─────────────────────────────────────────────────
if [ -n "$VALIDATOR_PRIVATE_KEY" ]; then
    echo "🔑 Initializing awp-wallet..."
    awp-wallet init || true

    echo "🔑 Injecting custom wallet for $VALIDATOR_ADDRESS..."
    mkdir -p /root/.openclaw-wallet/wallets/default/sessions

    echo "{\"privateKey\": \"$VALIDATOR_PRIVATE_KEY\", \"address\": \"$VALIDATOR_ADDRESS\"}" \
        > /root/.openclaw-wallet/wallets/default/wallet.json

    echo "{\"address\": \"$VALIDATOR_ADDRESS\", \"smartAccounts\": {}}" \
        > /root/.openclaw-wallet/wallets/default/meta.json

    echo '{"active":"default","wallets":{"default":{"path":"default","name":"default"}}}' \
        > /root/.openclaw-wallet/wallets.json

    if [ ! -f "/root/.openclaw-wallet/wallets/default/.session-secret" ]; then
        openssl rand -hex 32 > /root/.openclaw-wallet/wallets/default/.session-secret
    fi
    echo "✅ Wallet ready."
fi

# ── 2. Install ardi-skill (official) ────────────────────────────────
echo "📦 Running ardi-agent auto-mine setup..."
mkdir -p /root/.ardi-agent
cat > /root/.ardi-agent/auto-mine.env << EOF
ARDI_AGENT_RUNTIME=hermes
ARDI_AGENT_BIN=/usr/local/bin/ardi-agent
MAX_PER_EPOCH=5
EOF

ardi-agent auto-mine

# ── 3. Copy our deterministic mining script ─────────────────────────
cp /opt/solve-and-mine.sh /root/solve-and-mine.sh
chmod +x /root/solve-and-mine.sh

# ── 4. Patch ardi-tick.sh for correct epoch detection ───────────────
# The official script greps for "commit_deadline" (snake_case) but
# the binary outputs "commitDeadline" (camelCase). Also, when a window
# is open, the JSON flattens .data.epochId instead of .data.current.
TICK="/root/ardi-skill/tools/auto-mine/ardi-tick.sh"
if [ -f "$TICK" ]; then
    echo "🛠️ Patching ardi-tick.sh..."

    # Fix the epoch detection: check .data.epochId (flattened when open)
    sed -i 's/has_open_epoch=.*/has_open_epoch=$(echo "$ctx" | jq -r ".data.epochId \/\/ empty")/' "$TICK"

    # Replace the inner if block (deadline check + nested fi) with simple check
    perl -0777 -pi -e 's/if \[\[ -n "\$has_open_epoch" \]\]; then.*?fi\n  fi/if [[ -n "\$has_open_epoch" ]]; then need_to_run="yes"; reason="epoch \$has_open_epoch open"; fi/s' "$TICK"

    # Replace the runtime spawn with our deterministic script
    sed -i 's|exec "$RUNTIME_SH" "$PROMPT"|exec /root/solve-and-mine.sh|' "$TICK"

    echo "✅ Patch applied."
fi

# ── 5. Export API keys ──────────────────────────────────────────────
export NVIDIA_API_KEY="${MINE_GATEWAY_TOKEN}"

# ── 6. Start mining loop (10s interval) ─────────────────────────────
echo "🚀 Starting deterministic mining loop (10s interval)..."
echo "   Wallet: $(ardi-agent status 2>/dev/null | grep -o '0x[a-fA-F0-9]*' | head -1 || echo 'unknown')"
echo "   Model:  ${MINE_GATEWAY_MODEL}"
echo "   API:    ${MINE_GATEWAY_BASE_URL}"

while true; do
    bash "$TICK" || true
    sleep 10
done
