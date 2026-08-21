# onpremdgxsparkllm

Self-contained on-prem inference for NVIDIA DGX Spark (Blackwell GB10,
SM 12.1, 119 GiB usable unified memory). The supported agentic-coding profile
runs Qwen3-Coder as the interactive lane and GLM-5.2 as a bounded,
asynchronous verifier.

## Services

| Endpoint | Service | Model | Purpose |
|---|---|---|---|
| `http://127.0.0.1:8000/v1/chat/completions` | vLLM | `qwen3-coder-30b` FP8 | OpenAI clients |
| `http://127.0.0.1:8002/v1/messages` | Claude proxy → vLLM | `qwen3-coder-30b` FP8 | Claude Code |
| `http://127.0.0.1:8001/v1/messages` | Colibrì | `glm-5.2-colibri` int4 | Async review |
| `http://127.0.0.1:11434` | Ollama | embeddings and vision | RAG/OCR |

Claude Code must use port `8002`, not direct vLLM port `8000`. The proxy
normalizes hook-injected Anthropic system messages. GLM advice never blocks
the editing loop.

## Quick start

```bash
cp .env.example .env
./scripts/migrate_to_vllm.sh download
./scripts/install-hybrid-services.sh
./scripts/start-hybrid.sh
./scripts/hybrid-status.sh
```

The Qwen download is approximately 31 GB. GLM is a separate roughly 359 GB
int4 download; see [docs/COLIBRI_GLM52.md](docs/COLIBRI_GLM52.md).
`start-hybrid.sh` applies safe memory budgets, starts the proxy, waits for both
lanes, and rolls back if Qwen cannot initialize.

## Qwen memory profiles

The default co-resident profile remains unchanged. Use the long-horizon
profile when a Claude Code session needs Qwen's full native context window:

| Profile | Qwen max model length | GPU memory utilization | Max sequences | GLM review |
|---|---:|---:|---:|---|
| Co-resident (`start-hybrid.sh`) | 65536 | 0.30 | 1 | Asynchronous worker active |
| Long-horizon (`start-longhorizon.sh`) | 262144 | 0.70 | 4 | Deferred; jobs remain queued |

These are the measured running hybrid arguments and the existing pure-Qwen
defaults. On this 121 GiB host, `free -g` showed 23 GiB available while the
co-resident GLM profile pinned approximately 52 GiB
(`CUDA_EXPERT_GB=32`, `RAM_GB=20`, `PIN_GB=all`). The long-horizon transition
stops that pin before vLLM is recreated with the larger budget.

Preview the transition, then activate it:

```bash
./scripts/start-longhorizon.sh --dry-run
./scripts/start-longhorizon.sh
```

The script prints `free -g` before the transition, after releasing GLM, and
after vLLM starts. It accepts `LONGHORIZON_VLLM_MAX_MODEL_LEN`,
`LONGHORIZON_VLLM_GPU_MEMORY_UTILIZATION`, and
`LONGHORIZON_VLLM_MAX_NUM_SEQS` overrides. While this profile is active,
`glm-review` jobs continue to queue on disk; they are serviced after restoring
the co-resident profile:

```bash
./scripts/stop-longhorizon.sh
```

The restore command stops the high-memory vLLM instance before delegating to
the unchanged `start-hybrid.sh`, whose rollback trap remains authoritative.

## Claude Code

```bash
./scripts/claude-hybrid.sh
```

This verified launcher selects `qwen3-coder-30b`, uses only
`ANTHROPIC_AUTH_TOKEN`, and installs asynchronous GLM review hooks.
Interactive `/init`, tool use, file creation, and a second prompt in the same
session have been tested successfully.

The launcher derives Claude's context window from vLLM's live
`GET /v1/models` response. Resolution order is an explicit
`VLLM_MAX_MODEL_LEN`, then the live `data[0].max_model_len`, then a documented
65536 fallback if the server metadata cannot be read; the selected source is
logged to stderr. The completion budget scales as one thirty-second of the
resolved window, with a 2048 floor and `VLLM_MAX_COMPLETION_TOKENS_CAP=8192`
by default. `VLLM_MAX_COMPLETION_TOKENS` can explicitly select a value within
those bounds. The launcher exports both resolved values to Claude and the
proxy, while the proxy's request clamp and retry remain the final backstop.

## Handing over a long task

Use the supervisor when a task must run without anyone at the Claude TUI:

```bash
CLAUDE_BRIDGE_CWD=/home/test1/demos/FuelCellConrolAI \
  /home/test1/demos/onpremdgxsparkllm/scripts/claude-supervise.sh \
  /home/test1/demos/FuelCellConrolAI/long-task.md \
  /home/test1/demos/FuelCellConrolAI/.claude/supervise-logs
```

Preview the exact process-level command sequence without launching Claude by
adding `--dry-run` before the prompt path. The supervisor starts Claude with
`--print`, a new explicit session UUID, and the print-mode permission split
used by `claude-bridge-exec.sh`. If the process exits non-zero, times out, or
returns an empty final message, it resumes that UUID rather than starting the
task cold. Retries are finite and use linear backoff. Every attempt, including
stdout and stderr, is appended to the timestamped log named in each verdict.

An HTTP 400 that mentions `max_tokens` or `max_completion_tokens` is a fatal,
separately labelled regression and is not retried. Check the attempt log for
the launcher's `source=` diagnostic too: a stale `VLLM_MAX_MODEL_LEN` in the
calling shell or `.env` remains an intentional explicit override and can
silently re-cap the lane. Auto-compact and the proxy's token clamp/retry are
unchanged; this wrapper handles only process failure and idling.

For another laptop, follow
[docs/REMOTE_CLAUDE_QWEN.md](docs/REMOTE_CLAUDE_QWEN.md).

OpenAI-compatible clients use port `8000` directly:

```bash
curl http://127.0.0.1:8000/v1/models
```

## Asynchronous GLM review

The Claude `Stop` hook snapshots a bounded, redacted Git diff. The worker waits
for Qwen to become idle and for at least 10 GiB available memory, compacts the
packet with Qwen, asks GLM for an advisory review, and detects stale results.

```bash
./scripts/glm-review status
./scripts/glm-review show JOB_ID
./scripts/glm-review wait JOB_ID
```

Reports under `.claude/glm-reviews/` are ignored by Git.

## Measured hybrid performance

| Lane | Case | TTFT | Decode | Available memory |
|---|---:|---:|---:|---:|
| Qwen | approximate 20k | 3.535 s | 35.272 tok/s | 29.797 GiB |
| GLM | bounded 2k | 213.452 s | 0.831 tok/s | 18.338 GiB |

Qwen passed the interactive latency, memory, and 50/50 tool-call checks.
GLM passed its ten-minute TTFT and memory bounds but missed the 3 tok/s stretch
target, so it remains asynchronous.

## Repository layout

```text
.
|-- docker-compose.yml                     # vLLM and Ollama
|-- Dockerfile.vllm-patch                  # driver-580 / SM-121 fallback
|-- models/
|   |-- qwen3-coder-30b-a3b-instruct-fp8/  # interactive model
|   `-- glm52-colibri-int4/                # async verifier
|-- deploy/systemd/                        # user services and profiles
|-- scripts/
|   |-- start-hybrid.sh                    # safe co-resident startup
|   |-- start-longhorizon.sh               # full-context Qwen startup
|   |-- stop-longhorizon.sh                # restore co-resident profile
|   |-- claude-hybrid.sh                   # verified Claude launcher
|   |-- claude-supervise.sh                # finite unattended resume loop
|   |-- anthropic-vllm-proxy.py            # request normalizer
|   `-- glm_review.py                      # async queue
`-- docs/                                  # architecture and operations
```

## Operations

```bash
./scripts/hybrid-status.sh
./scripts/bench-edge.py --lane both --quick
./scripts/quality-tools.py --count 50
./scripts/stop-hybrid.sh
```

## Further reading

- [plan_ed.md](plan_ed.md) — design, gates, and measured outcome.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — hybrid and hardware architecture.
- [docs/REMOTE_CLAUDE_QWEN.md](docs/REMOTE_CLAUDE_QWEN.md) — remote laptop setup.
- [docs/COLIBRI_GLM52.md](docs/COLIBRI_GLM52.md) — GLM deployment.
- [docs/COLIBRI_GPU_AND_DIAGNOSTICS.md](docs/COLIBRI_GPU_AND_DIAGNOSTICS.md) — GLM tuning.
- [docs/VLLM_MIGRATION.md](docs/VLLM_MIGRATION.md) — standalone vLLM history.
