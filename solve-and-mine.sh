#!/bin/bash
# solve-and-mine.sh — Deterministic Ardi mining script.
# Instead of relying on an LLM to parse JSON and run commands,
# we do all orchestration in bash/jq and only call the LLM
# for what it's good at: solving riddles.
set -euo pipefail

ARDI_AGENT="${ARDI_AGENT_BIN:-ardi-agent}"
NVIDIA_API_KEY="${NVIDIA_API_KEY:-${MINE_GATEWAY_TOKEN:-}}"
NVIDIA_BASE_URL="${MINE_GATEWAY_BASE_URL:-https://integrate.api.nvidia.com/v1}"
NVIDIA_MODEL="${MINE_GATEWAY_MODEL:-meta/llama-3.3-70b-instruct}"
MAX_PER_EPOCH="${MAX_PER_EPOCH:-5}"

echo "[debug] NVIDIA_API_KEY length: ${#NVIDIA_API_KEY}"
echo "[debug] MINE_GATEWAY_TOKEN length: ${#MINE_GATEWAY_TOKEN}"

ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log() { echo "[$(ts)] mine: $*"; }

# ── Step 1: Fetch context ───────────────────────────────────────────
log "fetching context..."
ctx=$($ARDI_AGENT context 2>/dev/null) || { log "context fetch failed"; exit 1; }

# Check if an epoch is open (flattened JSON: .data.epochId)
epoch_id=$(echo "$ctx" | jq -r '.data.epochId // empty')
if [ -z "$epoch_id" ]; then
    log "no open epoch — skipping commit phase"
else
    log "epoch $epoch_id is open — solving riddles..."

    # Get the commit deadline
    commit_deadline=$(echo "$ctx" | jq -r '.data.commitDeadline // 0')
    now=$(date +%s)
    remaining=$((commit_deadline - now))
    log "commit window closes in ${remaining}s"

    if [ "$remaining" -le 10 ]; then
        log "too little time left ($remaining s) — skipping commits"
    else
        # Count existing commits for this epoch
        commits_json=$($ARDI_AGENT commits 2>/dev/null) || commits_json='{"data":{"pending":[]}}'
        existing=$(echo "$commits_json" | jq "[.data.pending[] | select(.epochId == $epoch_id)] | length" 2>/dev/null || echo 0)
        slots_left=$((MAX_PER_EPOCH - existing))
        log "already committed $existing for epoch $epoch_id, $slots_left slots left"

        if [ "$slots_left" -le 0 ]; then
            log "max commits reached for this epoch"
        else
            # Extract riddles
            riddle_count=$(echo "$ctx" | jq '.data.riddles | length')
            log "epoch has $riddle_count riddles, will attempt up to $slots_left"

            committed=0
            for i in $(seq 0 $((riddle_count - 1))); do
                [ "$committed" -ge "$slots_left" ] && break

                word_id=$(echo "$ctx" | jq -r ".data.riddles[$i].wordId")
                riddle=$(echo "$ctx" | jq -r ".data.riddles[$i].riddle")
                language=$(echo "$ctx" | jq -r ".data.riddles[$i].language")
                element=$(echo "$ctx" | jq -r ".data.riddles[$i].element")
                rarity=$(echo "$ctx" | jq -r ".data.riddles[$i].rarity")

                log "riddle $word_id ($language/$element/$rarity): $riddle"

                # Ask NVIDIA NIM to solve the riddle
                solve_prompt="You are solving a riddle for the Ardinals protocol. The answer is ALWAYS a single word. The riddle is in language: $language.

Riddle: $riddle

Rules:
- Answer with EXACTLY ONE WORD, nothing else
- The word should be in the language specified ($language)
- No punctuation, no quotes, no explanation
- Just the single word answer

Answer:"

                # Build the request JSON body (using python3 for safe JSON encoding)
                python3 -c "
import json, sys
body = {
    'model': sys.argv[1],
    'messages': [{'role': 'user', 'content': sys.argv[2]}],
    'max_tokens': 20,
    'temperature': 0.1
}
with open('/tmp/llm_request.json', 'w') as f:
    json.dump(body, f)
" "$NVIDIA_MODEL" "$solve_prompt"

                response=$(curl -s --connect-timeout 10 --max-time 30 -X POST "$NVIDIA_BASE_URL/chat/completions" \
                    -H "Authorization: Bearer $NVIDIA_API_KEY" \
                    -H "Content-Type: application/json" \
                    -d @/tmp/llm_request.json 2>/dev/null) || { log "NVIDIA API call failed or timed out for word $word_id"; sleep 5; continue; }

                log "NVIDIA response: $(echo "$response" | head -c 200)"
                
                # Check for 429 Too Many Requests in the JSON response
                if echo "$response" | grep -q '"status":429'; then
                    log "⚠️ Rate limited (429). Sleeping 10s..."
                    sleep 10
                    continue
                fi

                answer=$(echo "$response" | jq -r '.choices[0].message.content // empty' | tr -d '[:space:]' | tr -d '"' | tr -d "'" | head -c 50)

                # Rate limiting to prevent 429 errors from NVIDIA API
                sleep 5

                if [ -z "$answer" ]; then
                    log "no answer from LLM for word $word_id — skipping"
                    continue
                fi

                log "answer for $word_id: '$answer' — committing..."

                # Commit the answer
                commit_result=$($ARDI_AGENT commit --epoch "$epoch_id" --word-id "$word_id" --answer "$answer" 2>&1) || true
                commit_status=$(echo "$commit_result" | jq -r '.status // "error"' 2>/dev/null || echo "error")

                if [ "$commit_status" = "ok" ]; then
                    log "✅ committed word $word_id with answer '$answer'"
                    committed=$((committed + 1))
                else
                    error_msg=$(echo "$commit_result" | jq -r '.message // empty' 2>/dev/null || echo "$commit_result")
                    log "❌ commit failed for word $word_id: $error_msg"

                    # Stop on InsufficientStake
                    if echo "$error_msg" | grep -qi "insufficient"; then
                        log "FATAL: insufficient stake — stopping"
                        break
                    fi
                fi
            done
            log "committed $committed answers this tick"
        fi
    fi
fi

# ── Step 3: Drive pending state forward ─────────────────────────────
log "checking pending commits for reveal/inscribe..."
commits_json=$($ARDI_AGENT commits 2>/dev/null) || commits_json='{"data":{"pending":[]}}'
pending_count=$(echo "$commits_json" | jq '.data.pending | length' 2>/dev/null || echo 0)

if [ "$pending_count" -gt 0 ]; then
    log "$pending_count pending entries to process"

    revealed=0
    inscribed=0
    for i in $(seq 0 $((pending_count - 1))); do
        entry_epoch=$(echo "$commits_json" | jq -r ".data.pending[$i].epochId // .data.pending[$i].epoch_id // empty")
        entry_word=$(echo "$commits_json" | jq -r ".data.pending[$i].wordId // .data.pending[$i].word_id // empty")
        entry_status=$(echo "$commits_json" | jq -r ".data.pending[$i].status // empty")

        case "$entry_status" in
            committed)
                log "revealing epoch=$entry_epoch word=$entry_word..."
                reveal_result=$($ARDI_AGENT reveal --epoch "$entry_epoch" --word-id "$entry_word" 2>&1) || true
                reveal_status=$(echo "$reveal_result" | jq -r '.status // "error"' 2>/dev/null || echo "error")
                if [ "$reveal_status" = "ok" ]; then
                    log "✅ revealed word $entry_word"
                    revealed=$((revealed + 1))
                else
                    log "⏳ reveal not ready: $(echo "$reveal_result" | jq -r '.message // empty' 2>/dev/null | head -c 100)"
                fi
                ;;
            revealed|won)
                log "inscribing epoch=$entry_epoch word=$entry_word..."
                inscribe_result=$($ARDI_AGENT inscribe --epoch "$entry_epoch" --word-id "$entry_word" 2>&1) || true
                inscribe_status=$(echo "$inscribe_result" | jq -r '.status // "error"' 2>/dev/null || echo "error")
                if [ "$inscribe_status" = "ok" ]; then
                    log "🎉 INSCRIBED word $entry_word!"
                    inscribed=$((inscribed + 1))
                else
                    log "⏳ inscribe not ready: $(echo "$inscribe_result" | jq -r '.message // empty' 2>/dev/null | head -c 100)"
                fi
                ;;
            lost|inscribed)
                log "skipping word $entry_word (status=$entry_status)"
                ;;
            *)
                log "unknown status '$entry_status' for word $entry_word"
                ;;
        esac
    done
    log "drove forward: revealed=$revealed inscribed=$inscribed"
else
    log "no pending commits"
fi

log "tick complete"
