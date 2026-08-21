#!/usr/bin/env bash
# Interactive Qwen Claude Code lane with asynchronous GLM verification.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -f "${ROOT}/.env" ]] && { set -a; source "${ROOT}/.env"; set +a; }

if ! curl -sf --max-time 3 http://127.0.0.1:8000/health >/dev/null; then
  echo "ERROR: Qwen vLLM is not healthy on :8000." >&2
  echo "Run: ${ROOT}/scripts/start-hybrid.sh" >&2
  exit 1
fi

# Probe the live server. Do not let a stale shell VLLM_MAX_MODEL_LEN (often
# 65536 from the co-resident profile) cap a 256K long-horizon lane.
if ! RESOLVED_VLLM_CONFIG="$(
  env -u VLLM_MAX_MODEL_LEN -u VLLM_MAX_COMPLETION_TOKENS \
    "${ROOT}/scripts/anthropic-vllm-proxy.py" --print-config
)"; then
  echo "ERROR: Could not resolve the vLLM token budgets." >&2
  exit 1
fi
read -r VLLM_MAX_MODEL_LEN VLLM_MAX_COMPLETION_TOKENS <<<"${RESOLVED_VLLM_CONFIG}"
export VLLM_MAX_MODEL_LEN VLLM_MAX_COMPLETION_TOKENS
"${ROOT}/scripts/anthropic-vllm-proxy.py" --ensure
if ! curl -sf --max-time 3 http://127.0.0.1:8002/health >/dev/null; then
  echo "ERROR: Claude proxy is not healthy on :8002." >&2
  echo "Run: ${ROOT}/scripts/anthropic-vllm-proxy.py --ensure --restart" >&2
  exit 1
fi

# Force the Qwen proxy. ~/.claude/settings.json still points at GLM :8001,
# and the long-horizon profile stops GLM — that mix is what made launches
# hang or flip between models.
export ANTHROPIC_BASE_URL="http://127.0.0.1:8002"
export ANTHROPIC_AUTH_TOKEN="${QWEN_API_KEY:-local-qwen}"
unset ANTHROPIC_API_KEY
export ANTHROPIC_MODEL="${QWEN_MODEL_ID:-qwen3-coder-30b}"
export ANTHROPIC_DEFAULT_OPUS_MODEL="${ANTHROPIC_MODEL}"
export ANTHROPIC_DEFAULT_SONNET_MODEL="${ANTHROPIC_MODEL}"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="${ANTHROPIC_MODEL}"

# Compact against a working set, not the full server window. vLLM can serve
# 256K, but auto-compact at 72% of 256K (~188K) makes local Qwen slow and
# flaky. Proxy clamp still uses VLLM_MAX_MODEL_LEN as the hard ceiling.
WORKING_CONTEXT="${CLAUDE_WORKING_CONTEXT_TOKENS:-131072}"
if [[ "${WORKING_CONTEXT}" =~ ^[1-9][0-9]*$ ]] && (( WORKING_CONTEXT < VLLM_MAX_MODEL_LEN )); then
  export CLAUDE_CODE_MAX_CONTEXT_TOKENS="${WORKING_CONTEXT}"
else
  export CLAUDE_CODE_MAX_CONTEXT_TOKENS="${VLLM_MAX_MODEL_LEN}"
fi
export CLAUDE_CODE_MAX_OUTPUT_TOKENS="${VLLM_MAX_COMPLETION_TOKENS}"
export CLAUDE_AUTOCOMPACT_PCT_OVERRIDE="${CLAUDE_AUTOCOMPACT_PCT_OVERRIDE:-72}"
export CLAUDE_STREAM_IDLE_TIMEOUT_MS="${CLAUDE_STREAM_IDLE_TIMEOUT_MS:-600000}"
unset DISABLE_AUTO_COMPACT DISABLE_COMPACT

CLAUDE_HYBRID_PRINT=0
for arg in "$@"; do
  case "${arg}" in
    --print|-p) CLAUDE_HYBRID_PRINT=1 ;;
  esac
done
export CLAUDE_HYBRID_PRINT

echo "Claude hybrid: Qwen :8002  server=${VLLM_MAX_MODEL_LEN} compact=${CLAUDE_CODE_MAX_CONTEXT_TOKENS} output=${CLAUDE_CODE_MAX_OUTPUT_TOKENS}" >&2

# Skip user settings so GLM :8001 cannot override this lane. Keep project
# settings (FuelCell hooks) and the hybrid settings file.
exec claude \
  --setting-sources project,local \
  --settings "${ROOT}/docs/claude-settings-hybrid.json" \
  "$@"
