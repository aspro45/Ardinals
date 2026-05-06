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
            # Solve riddles in parallel
            riddle_count=$(echo "$ctx" | jq '.data.riddles | length')
            log "epoch has $riddle_count riddles, will attempt up to $slots_left"

            committed=0
            temp_dir=$(mktemp -d)
            pids=()

            for i in $(seq 0 $((riddle_count - 1))); do
                [ "$i" -ge "$slots_left" ] && break

                word_id=$(echo "$ctx" | jq -r ".data.riddles[$i].wordId")
                riddle=$(echo "$ctx" | jq -r ".data.riddles[$i].riddle")
                language=$(echo "$ctx" | jq -r ".data.riddles[$i].language")
                element=$(echo "$ctx" | jq -r ".data.riddles[$i].element")
                rarity=$(echo "$ctx" | jq -r ".data.riddles[$i].rarity")

                log "launching solver for word $word_id ($language/$element/$rarity)..."

                # Subshell for parallel execution
                (
                    solve_prompt="You are solving a riddle for the Ardinals protocol. The answer is ALWAYS a single word. The riddle is in language: $language.
Riddle: $riddle
Answer with EXACTLY ONE WORD."

                    # JSON encode safely
                    req_file="$temp_dir/req_$word_id.json"
                    python3 -c "import json, sys; print(json.dumps({'model': sys.argv[1], 'messages': [{'role': 'user', 'content': sys.argv[2]}], 'max_tokens': 20, 'temperature': 0.1}))" \
                        "$NVIDIA_MODEL" "$solve_prompt" > "$req_file"

                    # API call
                    resp_file="$temp_dir/resp_$word_id.json"
                    curl -s --connect-timeout 10 --max-time 30 -X POST "$NVIDIA_BASE_URL/chat/completions" \
                        -H "Authorization: Bearer $NVIDIA_API_KEY" \
                        -H "Content-Type: application/json" \
                        -d @"$req_file" > "$resp_file" 2>/dev/null || true
                ) &
                pids+=($!)
            done

            # Wait for all solvers to finish
            log "waiting for solvers to complete..."
            for pid in "${pids[@]}"; do wait "$pid"; done

            # Process answers and commit
            for i in $(seq 0 $((riddle_count - 1))); do
                [ "$i" -ge "$slots_left" ] && break
                word_id=$(echo "$ctx" | jq -r ".data.riddles[$i].wordId")
                resp_file="$temp_dir/resp_$word_id.json"

                [ ! -f "$resp_file" ] && continue
                response=$(cat "$resp_file")
                
                # Check for errors/rate limit
                if echo "$response" | grep -q '"status":429'; then
                    log "⚠️ Rate limited (429) for word $word_id"
                    continue
                fi

                answer=$(echo "$response" | jq -r '.choices[0].message.content // empty' | tr -d '[:space:]' | tr -d '"' | tr -d "'" | head -c 50)
                if [ -z "$answer" ]; then
                    log "no answer for word $word_id (response: $(echo "$response" | head -c 50))"
                    continue
                fi

                log "committing word $word_id: '$answer'..."
                commit_result=$($ARDI_AGENT commit --epoch "$epoch_id" --word-id "$word_id" --answer "$answer" 2>&1) || true
                commit_status=$(echo "$commit_result" | jq -r '.status // "error"' 2>/dev/null || echo "error")

                if [ "$commit_status" = "ok" ]; then
                    log "✅ committed word $word_id"
                    committed=$((committed + 1))
                else
                    error_msg=$(echo "$commit_result" | jq -r '.message // empty' 2>/dev/null || echo "$commit_result")
                    log "❌ commit failed for word $word_id: $error_msg"
                fi
            done
            rm -rf "$temp_dir"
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
