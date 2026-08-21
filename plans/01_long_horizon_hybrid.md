# Plan 01 — Restore long-horizon capacity to the hybrid lane

## Status

**DONE** (2026-08-19). Executor: **Codex CLI** via `codex exec`
(one phase per run). Reviewer: Cursor, steering through
`plans/suggestions_01_long_horizon_hybrid.md`. Cursor does not edit the
executor's in-flight work; it verifies, restarts services, and gates.

## Problem (measured, not assumed)

Long-horizon agent sessions worked on the pure-Qwen lane and now fail on the
hybrid lane. Cause is a context-window downgrade introduced when Colibrì/GLM
became co-resident:

| Setting | Pure Qwen (`scripts/start.sh` → `migrate_to_vllm.sh start`) | Hybrid (`scripts/start-hybrid.sh`) |
|---|---:|---:|
| `--max-model-len` | `262144` (256K, `docker-compose.yml` default) | `65536` (`HYBRID_VLLM_MAX_MODEL_LEN`) |
| `--gpu-memory-utilization` | `0.70` | `0.30` |
| `--max-num-seqs` | `4` | `1` |

Live container confirms hybrid is running `--max-model-len 65536`,
`--gpu-memory-utilization 0.30`, `--max-num-seqs 1`.

Memory ledger on this host (`free -g`): total 121 GiB, available **23 GiB**.
The GLM user service pins roughly 52 GiB (`CUDA_EXPERT_GB=32`, `RAM_GB=20`,
`PIN_GB=all` from `deploy/systemd/colibri-glm52.service.d/hybrid.conf`).
That pin is what forced Qwen down to a 64K window.

Observed failure signature (FuelCell `/init`, 2026-08-18):

```
API Error: 400 'max_tokens' or 'max_completion_tokens' is too large: 4096.
This model's maximum context length is 65536 tokens and your request has
61583 input tokens (4096 > 65536 - 61583).
```

vLLM enforces `input + max_tokens <= max-model-len`. At 64K a long agent
session reaches that ceiling; at 256K it did not.

## Goal

`claude-hybrid.sh` runs continuously like conventional Claude Code on a cloud
model: a long task can be handed to it and it keeps working without a manual
`/compact` or a dead-idle TUI.

## Hard constraints

- **No guessed numbers.** Every budget change must be justified from `free -g`
  before and after, and the container's actual args.
- Do not delete or re-download model weights.
- Do not touch `models/**` (the working tree already shows pre-existing
  `models/*.parked` deletions — NOT part of this plan).
- GLM review must stay advisory and never block the editing loop.
- Rollback must remain possible: `start-hybrid.sh` already has a rollback trap;
  keep that property in any new profile.
- Reviewer owns `git commit`, service restarts, and gate verdicts.

## Workstreams

- [x] **P1 — Long-horizon profile.** Add an explicit long-horizon lane that
      gives Qwen the pure-Qwen budget (256K / 0.70 / 4) by releasing the GLM
      pin, with GLM review deferred rather than lost. Must be a documented,
      reversible profile, not an edit that silently breaks the co-resident
      profile.
- [x] **P2 — Stop hardcoding the window.** `claude-hybrid.sh`,
      `docs/claude-settings-hybrid.json`, and `anthropic-vllm-proxy.py` must
      derive the context limit from the live server
      (`GET /v1/models` → `max_model_len`) instead of the literal `65536`, so
      Claude's `CLAUDE_CODE_MAX_CONTEXT_TOKENS` can never exceed or undershoot
      what vLLM actually serves.
- [x] **P3 — Continuous operation.** A handed-over task must survive
      compaction and transport hiccups: keep auto-compact on, keep the proxy's
      clamp/retry, and add a supervised resume so a finished or dropped session
      is resumed instead of idling at a prompt.
- [x] **P4 — Reviewer gate.** Cursor restarts the lane, measures memory, runs
      a long-context probe, and records the verdict.

## Verification commands (reviewer-owned)

```bash
./scripts/hybrid-status.sh
free -g
docker inspect onprem-vllm --format '{{json .Args}}' | python3 -m json.tool
curl -s http://127.0.0.1:8000/v1/models | python3 -m json.tool
```

## Out of scope

- Changing FuelCell product code.
- Driver upgrade / image swap to `nvcr.io/nvidia/vllm:25.12.post1-py3`.
- Making GLM synchronous (it missed the 3 tok/s target; stays async).

## Progress Log

- 2026-08-19 — Plan + bridge created. Root cause measured: hybrid pins Qwen to
  64K/0.30/1 vs pure-Qwen 256K/0.70/4 because the GLM service holds ~52 GiB.
- 2026-08-19 — P1 complete: added reversible long-horizon start/stop scripts,
  dry-run and memory checkpoints, documented profile switching and deferred
  GLM review, and exposed `LONGHORIZON_VLLM_*` overrides.
- 2026-08-19 — P2 complete: centralized live `/v1/models` window resolution
  in the stdlib proxy, made the Claude launcher reuse it, and scaled its output
  budget from a 2048 floor to the configurable 8192 default cap.
- 2026-08-19 — P3 complete: added a finite non-interactive supervisor with an
  explicit resumable session UUID, process-level timeout, linear retry
  backoff, timestamped attempt logs, and a fatal HTTP 400 `max_tokens` verdict.
- 2026-08-19 — **P4 reviewer gate GREEN. Plan DONE.** Long-horizon lane
  activated on live hardware; GLM release freed 23 → 75 GiB and vLLM recreated
  at `262144/0.70/4`. Window resolution verified in all three precedence cases.
  Long-context probe through `:8002` served `input_tokens=120018` with HTTP 200
  (the pre-fix session died at 61583). Real unattended hand-over on
  FuelCellConrolAI succeeded on attempt 1/4 in 166 s and produced
  `reports/generated/archive_blockage_report.md`; reviewer cross-checked all 15
  capability-gate names it cites against `src/fchev_ems/capabilities.py` — all
  present, no fabrication. Residual known limits: prefill is ~500 tok/s because
  `--enforce-eager` is still required on driver 580.x, and GLM review is
  deferred while the long-horizon profile is active.
