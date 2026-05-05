# 🏔️ Ardi WorkNet — Autonomous Mining Swarm

A fully autonomous, containerized mining swarm for the [Ardi WorkNet](https://www.ardinals.com) protocol. Solves riddles using any OpenAI-compatible LLM API and commits answers on-chain automatically.

## ✨ Features

- **3-Node Swarm** — Runs up to 3 independent miners in parallel
- **Multi-Provider LLM** — Works with NVIDIA NIM, Groq, LLM7, Venice, or any OpenAI-compatible API
- **Deterministic Script** — No LLM orchestration overhead; uses bash/jq for all logic
- **Auto Reveal & Inscribe** — Automatically progresses commits through reveal → inscribe pipeline
- **Rate Limit Handling** — Built-in 429 detection with exponential backoff
- **10s Polling Loop** — Reactive epoch detection, never misses a commit window

## 🚀 Quick Start

### Prerequisites
- [Docker](https://docs.docker.com/get-docker/) & [Docker Compose](https://docs.docker.com/compose/install/)
- At least one wallet with AWP stake on Base Mainnet
- An LLM API key (NVIDIA, Groq, LLM7, etc.)

### 1. Clone the repo
```bash
git clone https://github.com/YOUR_USERNAME/ardi-miner.git
cd ardi-miner
```

### 2. Configure your credentials
```bash
cp .env.example .env
nano .env   # or use any text editor
```

Fill in your wallet private keys, addresses, and LLM API keys. See `.env.example` for all supported providers.

### 3. Launch the swarm
```bash
docker-compose up -d --build
```

### 4. Monitor logs
```bash
# All miners
docker-compose logs -f

# Single miner
docker logs -f ardi-miner-1
```

## ⚙️ Configuration

Each miner needs 3 things:
| Variable | Description | Example |
|----------|-------------|---------|
| `WALLET_PRIVATE_KEY` | Your wallet's private key (with 0x prefix) | `0xabc123...` |
| `WALLET_ADDRESS` | Your wallet address | `0xYourAddr...` |
| `API_KEY` | LLM provider API key | `your-api-key` |
| `API_URL` | LLM provider base URL | `https://integrate.api.nvidia.com/v1` |
| `MODEL` | Model name | `meta/llama-3.3-70b-instruct` |

### Supported LLM Providers

| Provider | Base URL | Model | Free Tier |
|----------|----------|-------|-----------|
| **NVIDIA NIM** | `https://integrate.api.nvidia.com/v1` | `meta/llama-3.3-70b-instruct` | ✅ 1000 req/day |
| **Groq** | `https://api.groq.com/openai/v1` | `llama-3.3-70b-versatile` | ✅ Limited |
| **LLM7** | `https://api.llm7.io/v1` | `meta-llama/Llama-3.3-70B-Instruct` | ✅ Free |
| **Venice** | `https://api.venice.ai/api/v1` | `llama-3.3-70b` | ❌ Credits |

> 💡 **Tip**: Use different providers for each miner to avoid rate limits!

## 🛠️ How It Works

```
┌─────────────────────────────────────────────────┐
│                  entrypoint.sh                  │
│  1. awp-wallet init + inject private key        │
│  2. Install ardi-skill (official tools)         │
│  3. Patch ardi-tick.sh for deterministic mode    │
│  4. Start 10s polling loop                      │
└──────────────────────┬──────────────────────────┘
                       │
                       ▼ every 10s
┌─────────────────────────────────────────────────┐
│                ardi-tick.sh                      │
│  Checks if epoch is open or pending state       │
│  If yes → spawns solve-and-mine.sh              │
└──────────────────────┬──────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────┐
│              solve-and-mine.sh                   │
│  1. Fetch context (epoch, riddles)               │
│  2. For each riddle:                             │
│     - Build JSON prompt                          │
│     - Call LLM API (curl)                        │
│     - Extract single-word answer                 │
│     - ardi-agent commit                          │
│  3. Drive pending: reveal → inscribe             │
└─────────────────────────────────────────────────┘
```

## 🔧 Useful Commands

```bash
# Stop all miners
docker-compose down

# Restart a single miner
docker-compose restart ardi-1

# Check wallet status inside container
docker exec ardi-miner-1 awp-wallet status

# Clear stale pending commits (if accumulating failed tx)
docker exec ardi-miner-1 rm -f /root/.ardi-agent/state-*.json
docker-compose restart ardi-1

# Scale down to 1 miner (edit docker-compose.yml or just stop others)
docker stop ardi-miner-2 ardi-miner-3
```

## ⚠️ Common Issues

| Problem | Solution |
|---------|----------|
| `Config not found. Run 'awp-wallet init' first.` | Already handled by entrypoint — restart the container |
| `429 Too Many Requests` | Use different API providers per miner, or increase sleep time |
| `InsufficientStake` | Your wallet needs more AWP staked on Base Mainnet |
| `CommitWindowClosed` | The epoch window passed — normal, will catch the next one |
| Pending commits accumulating | Clear state: `docker exec <container> rm -f /root/.ardi-agent/state-*.json` then restart |

## 📄 License

MIT — Use at your own risk. Not affiliated with Ardinals or AWP.
