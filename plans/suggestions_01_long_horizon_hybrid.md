# Suggestions bridge — Plan 01 (Long-horizon hybrid lane)

## Standing Rules (always binding — do not tick, they never expire)

- Read `plans/01_long_horizon_hybrid.md` and this file's **Open Directives**
  before writing any code. On conflict, the directive wins.
- **No git. No docker. No systemctl. No service restarts.** Your working-tree
  edits are your entire output. The reviewer restarts services, measures
  memory, runs probes, commits.
- **Golden rule:** never break the existing co-resident profile. Additive,
  reversible changes only. Never rewrite a whole file to add one symbol.
- Do NOT touch `models/**`. The tree already has pre-existing
  `models/*.parked` deletions that are not part of this plan.
- Keep `set -euo pipefail` and the existing rollback trap semantics in any
  shell script you modify.
- Shell style: match the existing scripts (bash, `ROOT=` resolution,
  `${VAR:-default}` indirection, `curl -sf --max-time 3` health probes).
- Python style: `anthropic-vllm-proxy.py` is stdlib-only. Keep it stdlib-only.
- No hardcoded token counts in new code. Derive from the server or from an
  environment variable with a documented default.
- List EVERY touched file in your acknowledgement. The reviewer diffs
  `git status` against your list.
- STOP after the phase you were prompted for. Do not start the next phase.

## Open Directives

- [x] **P1 — Long-horizon profile.** Add a documented, reversible long-horizon
      lane so Qwen gets the pure-Qwen budget back.
      Required behavior:
      1. New script `scripts/start-longhorizon.sh` (do NOT rewrite
         `start-hybrid.sh`; you may add a thin `--long-horizon` flag that
         delegates to it, if the flag keeps the default path byte-identical in
         behavior).
      2. It must stop the GLM pin (`systemctl --user stop
         colibri-glm52.service` — emit the command, do NOT run it) and start
         vLLM with `VLLM_MAX_MODEL_LEN=262144`,
         `VLLM_GPU_MEMORY_UTILIZATION=0.70`, `VLLM_MAX_NUM_SEQS=4`, i.e. the
         `docker-compose.yml` defaults, overridable via
         `LONGHORIZON_VLLM_*` env vars.
      3. Because you cannot run docker/systemctl, structure the script so the
         reviewer can execute it: real commands in the script file, and a
         `--dry-run` mode that prints the exact plan and the pre/post
         `free -g` checkpoints without executing.
      4. GLM review must be deferred, not lost: document in the script header
         and in `README.md` that `glm-review` jobs queue and are serviced when
         the co-resident profile is restored via `start-hybrid.sh`.
      5. Add a matching `scripts/stop-longhorizon.sh` (or a documented path
         back through `start-hybrid.sh`) so the co-resident profile is
         restorable.
      6. Document both profiles in `README.md` with the measured numbers from
         the plan's problem table, and add the new `LONGHORIZON_VLLM_*` vars to
         `.env.example`.
      Allowed writes for P1: `scripts/start-longhorizon.sh`,
      `scripts/stop-longhorizon.sh`, `scripts/start-hybrid.sh` (flag delegation
      only), `README.md`, `.env.example`,
      `plans/01_long_horizon_hybrid.md` (checkboxes + Progress Log),
      this bridge (acknowledgements only). NOTHING else.

- [x] **P2 — Stop hardcoding the window; derive it from the live server.**
      The long-horizon lane is now live and serving `max_model_len=262144`
      (verified by the reviewer), but Claude still self-limits to 64K because
      the literal `65536` survives in three places:
      - `scripts/claude-hybrid.sh:13` —
        `VLLM_MAX_MODEL_LEN="${VLLM_MAX_MODEL_LEN:-${HYBRID_VLLM_MAX_MODEL_LEN:-65536}}"`
      - `docs/claude-settings-hybrid.json:10` —
        `"CLAUDE_CODE_MAX_CONTEXT_TOKENS": "65536"`
      - `scripts/anthropic-vllm-proxy.py:41` — `or "65536"` fallback
      Required behavior:
      1. Add a **probe** that reads the live window:
         `GET http://127.0.0.1:8000/v1/models` → `data[0].max_model_len`.
         Use it as the source of truth. Put the probe in ONE place and reuse
         it; do not duplicate the logic in both the shell script and Python.
         `curl -sf --max-time 3` in shell, stdlib `urllib` in Python.
      2. Precedence must be: explicit `VLLM_MAX_MODEL_LEN` env var > live
         probe > documented literal fallback. Never let the literal win when
         the server is reachable. Keep a literal only as the
         server-unreachable path, and log which source was used to stderr.
      3. `CLAUDE_CODE_MAX_OUTPUT_TOKENS` / `VLLM_MAX_COMPLETION_TOKENS` at 2048
         was a 64K-era concession. Scale it with the resolved window instead of
         pinning 2048: keep 2048 as a floor, allow up to
         `VLLM_MAX_COMPLETION_TOKENS_CAP` (default 8192) when the window is
         large. The proxy's existing clamp/retry must remain the backstop —
         do not remove it.
      4. `docs/claude-settings-hybrid.json` must stop asserting a fixed
         `CLAUDE_CODE_MAX_CONTEXT_TOKENS`. Either drop that key so the
         launcher's exported value governs, or document plainly that the
         launcher overrides it. Whichever you choose, the two must not be able
         to disagree.
      5. Verify by running the probe yourself (the server IS reachable from
         your sandbox — `curl -s http://127.0.0.1:8000/v1/models` is allowed
         and expected for this phase) and by `bash -n` on changed scripts.
         Show that the resolved value is 262144 right now, and that forcing
         `VLLM_MAX_MODEL_LEN=65536` still yields 65536.
      Allowed writes for P2: `scripts/claude-hybrid.sh`,
      `scripts/anthropic-vllm-proxy.py`, `docs/claude-settings-hybrid.json`,
      `.env.example`, `README.md`,
      `plans/01_long_horizon_hybrid.md` (checkboxes + Progress Log), this
      bridge (acknowledgements only). NOTHING else. Do NOT revert P1.
      Do NOT touch `scripts/start-longhorizon.sh` or `scripts/start-hybrid.sh`.

- [x] **P3 — Continuous operation (hand-over durability).** The window is now
      wide and correctly propagated, but a handed-over task still dies the way
      the FuelCell `/init` session did: the TUI goes idle and nobody notices.
      Close that gap.
      Required behavior:
      1. New script `scripts/claude-supervise.sh` — a supervisor that runs a
         handed-over task to completion without a human at the keyboard:
         - Takes a prompt file and a session log directory.
         - Runs Claude in non-interactive print mode (see
           `scripts/claude-bridge-exec.sh` for the existing invocation shape,
           including how it splits permissions between `--print` and `--bg`).
         - On a non-zero exit or an empty final message, **resume** rather than
           restart cold: use `claude --continue` / `--resume` so accumulated
           work is not lost. Cap retries via
           `CLAUDE_SUPERVISE_MAX_RETRIES` (default 3) with a backoff, and never
           loop forever.
         - Treat an HTTP 400 containing `max_tokens` as a distinct, reportable
           failure class — after P1+P2 it should no longer occur, so if it does,
           the supervisor must surface it loudly instead of silently retrying.
         - Append every attempt to a timestamped log under the session log dir
           and print a one-line verdict per attempt.
      2. `--dry-run` that prints the exact command sequence without running it.
      3. Do NOT re-implement context management. Auto-compact
         (`autoCompactEnabled` + `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`) and the
         proxy clamp/retry are already the mechanism; the supervisor only
         handles process death and idling.
      4. Document it in `README.md` under a "Handing over a long task" heading
         with a copy-pasteable example, and add the new
         `CLAUDE_SUPERVISE_*` vars to `.env.example`.
      Allowed writes for P3: `scripts/claude-supervise.sh`, `README.md`,
      `.env.example`, `plans/01_long_horizon_hybrid.md` (checkboxes + Progress
      Log), this bridge (acknowledgements only). NOTHING else. Do not modify
      any script from P1 or P2.

## Reviewer decisions (dated blocks, appended per milestone)

- 2026-08-19: Bridge opened. Baseline `d945e1c`. Pre-existing dirty files
  (`.env.example`, `docs/claude-settings-hybrid.json`, `models/*.parked`
  deletions) predate this plan; `.env.example` and
  `docs/claude-settings-hybrid.json` are in-scope for edits, `models/**` is
  not. Executor is Codex CLI (`codex exec`, sandbox `workspace-write`) — it is
  blind to docker/systemd, so the reviewer runs every service action.
  Live facts for the executor to rely on: container args are
  `--max-model-len 65536 --gpu-memory-utilization 0.30 --max-num-seqs 1`;
  `free -g` shows 121 total / 23 available; GLM pin is
  `CUDA_EXPERT_GB=32 RAM_GB=20 PIN_GB=all COLI_CTX=8192`.
- 2026-08-19: **P1 gate GREEN (reviewer, executed on live hardware).** Ran
  `./scripts/start-longhorizon.sh --dry-run` (correct resolved budget) then
  `./scripts/start-longhorizon.sh` (exit 0, 219 s). Every assumption the
  executor flagged as unverifiable is now confirmed:
  - GLM release freed the predicted memory: available **23 → 75 GiB**
    (`used` 98 → 45) after `systemctl --user stop colibri-glm52.service`.
  - Docker recreated the container with
    `--max-model-len 262144 --gpu-memory-utilization 0.70 --max-num-seqs 4`.
  - Post-start memory is 26 GiB available, so the 0.70 allocation fits with
    headroom and did not OOM.
  - `GET /v1/models` reports `max_model_len=262144`; proxy `:8002/health` OK.
  Both new scripts pass `bash -n` and are `+x`. `scripts/start-hybrid.sh` shows
  a 1-line diff (`--ensure --restart`) that is a **pre-existing reviewer
  change**, not executor scope creep. Executor correctly avoided `models/**`.
  Nothing to revert. Next: P2, because the win does not yet reach Claude —
  `claude-hybrid.sh` and `claude-settings-hybrid.json` still pin 65536, which
  would cap a 256K server at 64K and auto-compact at 72% of the wrong number.
- 2026-08-19: **P2 gate GREEN (reviewer, verified independently).** Precedence
  chain confirmed against the live server with a clean environment:

  | Case | Resolved | Source |
  |---|---:|---|
  | no override | `262144` / out `8192` | `live-probe` / `scaled-window` |
  | `VLLM_MAX_MODEL_LEN=65536` | `65536` / out `2048` | `VLLM_MAX_MODEL_LEN` |
  | upstream port 9999 | `65536` / out `2048` | `fallback` |

  Single probe lives in `anthropic-vllm-proxy.py` (`--print-config`) and
  `claude-hybrid.sh` consumes it, so shell and Python cannot disagree.
  `CLAUDE_CODE_MAX_CONTEXT_TOKENS` is gone from
  `docs/claude-settings-hybrid.json`; the launcher now governs. `bash -n`,
  `py_compile`, and `json.tool` all pass. Reviewer restarted the proxy
  (`--ensure --restart`), `:8002/health` OK.

  **Caveat found during verification, not an executor fault:** the reviewer's
  own shell had a stale `VLLM_MAX_MODEL_LEN=65536` exported, which made the
  no-override case *look* broken. It was correct precedence acting on a real
  override. Operational lesson worth keeping: a stale `VLLM_MAX_MODEL_LEN` in a
  shell or in `.env` silently re-caps the lane to 64K. The stderr
  `source=` line is what exposes it — do not remove that logging.

  **End-to-end proof that the original failure is fixed.** Sent a single
  request through the proxy that is far past the old ceiling:
  `input_tokens=120018`, `max_tokens=4096`, HTTP **200** in 241 s, correct
  reply. The pre-fix session died at `input_tokens=61583`. Prefill throughput
  is roughly 500 tok/s because `--enforce-eager` is still required on driver
  580.x, so very large prompts are slow but no longer fatal.
  Next: P3, hand-over durability.

- 2026-08-19: **P3 gate GREEN and P4 closed — plan DONE (reviewer).**
  Verified `scripts/claude-supervise.sh` against the installed CLI: `--print`,
  `--output-format`, `--session-id <uuid>`, and `-r/--resume [value]` all exist
  as used, so the resume path is real and not guessed. `--dry-run` shows the
  intended shape: attempt 1 opens a generated session UUID, attempts 2-4
  `--resume` that same UUID under linear backoff (5/10/15 s), and a 400 on
  `max_tokens` aborts instead of retrying silently. `bash -n` passes.
  **Live unattended hand-over (the actual acceptance test):** handed
  FuelCellConrolAI a genuine multi-step task (inspect the LFS pointer, run
  pytest, trace each failure to its gating function, run all four CLI commands,
  write a report). Result: `attempt 1/4: SUCCESS exit=0` in 166 s, no retry
  needed, no idle TUI. Deliverable
  `reports/generated/archive_blockage_report.md` (63 lines) is factually
  correct: pointer `oid sha256:1b1a26a7…` / `size 62234703` matches, both
  failing tests are attributed to real functions, and all 15 capability-gate
  names it lists were cross-checked present in
  `src/fchev_ems/capabilities.py`. It wrote only the report — `git status`
  confirms no `src/`, `tests/`, or `plans/` modifications, and no commit.
  Nothing to revert; no further executor run for this plan.

## Claude Acknowledgements

(executor appends here — keep this heading name; executor-agnostic tooling
parses it)

- 2026-08-19 — P1 executed.
  - Files touched: `scripts/start-longhorizon.sh`,
    `scripts/stop-longhorizon.sh`, `README.md`, `.env.example`,
    `plans/01_long_horizon_hybrid.md`, and
    `plans/suggestions_01_long_horizon_hybrid.md`.
  - Live-hardware assumptions for reviewer verification: stopping
    `colibri-glm52.service` releases its approximately 52 GiB pin; Docker
    Compose recreates `onprem-vllm` with resolved arguments 262144/0.70/4;
    the resulting process is healthy within 360 seconds; memory remains safe
    at every printed `free -g` checkpoint; queued `glm-review` jobs persist
    while its worker is stopped and resume after `start-hybrid.sh` restores
    the co-resident profile.

- 2026-08-19 — P2 executed.
  - Files touched: `scripts/claude-hybrid.sh`,
    `scripts/anthropic-vllm-proxy.py`,
    `docs/claude-settings-hybrid.json`, `.env.example`, `README.md`,
    `plans/01_long_horizon_hybrid.md`, and
    `plans/suggestions_01_long_horizon_hybrid.md`.
  - Precedence: explicit `VLLM_MAX_MODEL_LEN` environment value, then live
    `GET /v1/models` → `data[0].max_model_len`, then the documented 65536
    server-unreachable fallback. The launcher obtains this from the proxy's
    shared resolver and exports the identical value to Claude and the proxy.
  - Reviewer verification required: restart the compatibility proxy so its
  new resolver and scaled clamp ceiling take effect, then start a new Claude
  session through `scripts/claude-hybrid.sh` so it inherits the resolved
  context and output budgets. No service was restarted by the executor.

- 2026-08-19 — P3 executed.
  - Files touched: `scripts/claude-supervise.sh`, `README.md`, `.env.example`,
    `plans/01_long_horizon_hybrid.md`, and
    `plans/suggestions_01_long_horizon_hybrid.md`.
  - Retry/resume semantics: the first non-interactive print-mode attempt gets
    an explicit generated session UUID; a non-zero exit, process-level
    timeout, or empty final stdout resumes that exact UUID with a continuation
    prompt. `CLAUDE_SUPERVISE_MAX_RETRIES` defaults to three retries after the
    initial attempt, with configurable linear backoff. An HTTP 400 containing
    `max_tokens` or `max_completion_tokens` is logged as
    `FATAL_MAX_TOKENS`, surfaced on stderr, and not retried.
  - Flags verified from installed `claude --help`: `-p, --print` selects
    non-interactive output; `--output-format <format>` accepts `text`;
    `--dangerously-skip-permissions` is the print-mode permission flag;
    `--session-id <uuid>` selects the initial session ID; `-c, --continue`
    continues the most recent conversation in the current directory; and
    `-r, --resume [value]` resumes a conversation by session ID. The
    supervisor deliberately uses `--resume <uuid>` instead of `--continue`.
  - Reviewer verification required: use a real long-task prompt in the target
    repository; confirm normal print-mode completion and timestamped logging;
    force one process timeout or non-zero exit and confirm the next attempt
    resumes the same UUID; force an empty final message and confirm it resumes;
    and inject a representative HTTP 400 `max_tokens` error and confirm the
    supervisor emits `FATAL_MAX_TOKENS` and stops without another attempt.
