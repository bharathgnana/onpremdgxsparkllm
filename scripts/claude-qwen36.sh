#!/usr/bin/env bash
# Launch Claude Code against Qwen3.6 on the local DGX Spark.
# The normal `claude` command continues to use ~/.claude/settings.json (GLM).
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "${SCRIPT_PATH}")/.." && pwd)"
if [[ -f "${ROOT}/.env" ]]; then
  set -a
  source "${ROOT}/.env"
  set +a
fi

CLAUDE_BIN="${CLAUDE_BIN:-${HOME}/.local/bin/claude}"
PROXY="${ROOT}/scripts/anthropic-vllm-proxy.py"
MODEL_ALIAS="qwen3-coder-30b"

if [[ ! -x "${CLAUDE_BIN}" ]]; then
  echo "ERROR: Claude Code executable not found: ${CLAUDE_BIN}" >&2
  exit 1
fi
if ! curl -sf --max-time 3 http://127.0.0.1:8000/health >/dev/null; then
  echo "ERROR: Qwen3.6 vLLM is not healthy on :8000." >&2
  exit 1
fi
if ! curl -sf --max-time 3 http://127.0.0.1:8000/v1/models | grep -q "${MODEL_ALIAS}"; then
  echo "ERROR: vLLM is not serving the expected ${MODEL_ALIAS} API alias." >&2
  exit 1
fi

if ! RESOLVED_VLLM_CONFIG="$(
  env -u VLLM_MAX_MODEL_LEN -u VLLM_MAX_COMPLETION_TOKENS \
    "${PROXY}" --print-config
)"; then
  echo "ERROR: Could not resolve the live vLLM token budgets." >&2
  exit 1
fi
read -r VLLM_MAX_MODEL_LEN VLLM_MAX_COMPLETION_TOKENS \
  <<<"${RESOLVED_VLLM_CONFIG}"
export VLLM_MAX_MODEL_LEN VLLM_MAX_COMPLETION_TOKENS

"${PROXY}" --ensure
if ! curl -sf --max-time 3 http://127.0.0.1:8002/health >/dev/null; then
  echo "ERROR: Claude-to-vLLM proxy is not healthy on :8002." >&2
  exit 1
fi

# These process-local variables override the user-level GLM settings only for
# this launcher. The default `claude` command and ~/.claude/settings.json stay
# untouched.
export ANTHROPIC_BASE_URL="http://127.0.0.1:8002"
export ANTHROPIC_AUTH_TOKEN="${ANTHROPIC_AUTH_TOKEN:?Set ANTHROPIC_AUTH_TOKEN before running this launcher}"
unset ANTHROPIC_API_KEY
export ANTHROPIC_MODEL="${MODEL_ALIAS}"
export ANTHROPIC_DEFAULT_OPUS_MODEL="${MODEL_ALIAS}"
export ANTHROPIC_DEFAULT_SONNET_MODEL="${MODEL_ALIAS}"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="${MODEL_ALIAS}"

WORKING_CONTEXT="${CLAUDE_QWEN36_CONTEXT_TOKENS:-131072}"
if [[ "${WORKING_CONTEXT}" =~ ^[1-9][0-9]*$ ]] &&
   (( WORKING_CONTEXT < VLLM_MAX_MODEL_LEN )); then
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

echo "Claude Qwen3.6: proxy=:8002 model=${MODEL_ALIAS} server=${VLLM_MAX_MODEL_LEN} compact=${CLAUDE_CODE_MAX_CONTEXT_TOKENS} output=${CLAUDE_CODE_MAX_OUTPUT_TOKENS}" >&2

exec "${CLAUDE_BIN}" \
  --setting-sources project,local \
  --settings "${ROOT}/docs/claude-settings-hybrid.json" \
  "$@"
