#!/usr/bin/env bash
# Supervise a non-interactive Claude hand-over without replacing context management.
# Auto-compact and the proxy clamp/retry remain authoritative; this script only
# bounds a dead process, resumes its persisted session, and records each attempt.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -f "${ROOT}/.env" ]] && { set -a; source "${ROOT}/.env"; set +a; }
CWD="${CLAUDE_BRIDGE_CWD:-/home/test1/demos/FuelCellConrolAI}"
MAX_RETRIES="${CLAUDE_SUPERVISE_MAX_RETRIES:-3}"
BACKOFF_SECONDS="${CLAUDE_SUPERVISE_BACKOFF_SECONDS:-5}"
ATTEMPT_TIMEOUT_SECONDS="${CLAUDE_SUPERVISE_ATTEMPT_TIMEOUT_SECONDS:-3600}"
KILL_AFTER_SECONDS="${CLAUDE_SUPERVISE_KILL_AFTER_SECONDS:-30}"
DRY_RUN=0

usage() {
  echo "usage: $0 [--dry-run] <prompt-file> <session-log-dir>" >&2
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

print_command() {
  printf '  '
  printf '%q ' "$@"
  printf '\n'
}

append_command() {
  printf 'command:'
  printf ' %q' "$@"
  printf '\n'
}

if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
  shift
fi
if (( $# != 2 )); then
  usage
  exit 1
fi

PROMPT_FILE="$1"
LOG_DIR="$2"
[[ -f "${PROMPT_FILE}" ]] || die "Prompt file not found: ${PROMPT_FILE}"
grep -q '[^[:space:]]' "${PROMPT_FILE}" || die "Prompt file is empty: ${PROMPT_FILE}"
[[ -d "${CWD}" ]] || die "Claude working directory not found: ${CWD}"
[[ "${MAX_RETRIES}" =~ ^[0-9]+$ ]] || die "CLAUDE_SUPERVISE_MAX_RETRIES must be a non-negative integer."
[[ "${BACKOFF_SECONDS}" =~ ^[0-9]+$ ]] || die "CLAUDE_SUPERVISE_BACKOFF_SECONDS must be a non-negative integer."
[[ "${ATTEMPT_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || die "CLAUDE_SUPERVISE_ATTEMPT_TIMEOUT_SECONDS must be a positive integer."
[[ "${KILL_AFTER_SECONDS}" =~ ^[1-9][0-9]*$ ]] || die "CLAUDE_SUPERVISE_KILL_AFTER_SECONDS must be a positive integer."
command -v timeout >/dev/null || die "GNU timeout is required."
[[ -r /proc/sys/kernel/random/uuid ]] || die "Cannot generate a Claude session UUID."

if [[ "${LOG_DIR}" != /* ]]; then
  LOG_DIR="${PWD}/${LOG_DIR}"
fi
PROMPT="$(<"${PROMPT_FILE}")"
read -r SESSION_ID < /proc/sys/kernel/random/uuid
SESSION_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_FILE="${LOG_DIR}/claude-supervise-${SESSION_STAMP}-${SESSION_ID}.log"
MAX_ATTEMPTS=$((MAX_RETRIES + 1))
RESUME_PROMPT="The previous process ended before returning a usable final message. Resume the existing session, preserve completed work, and continue the handed-over task to completion."

build_claude_command() {
  local attempt="$1"
  CLAUDE_COMMAND=(
    "${ROOT}/scripts/claude-hybrid.sh"
    --print
    --dangerously-skip-permissions
    --output-format text
  )
  if (( attempt == 1 )); then
    CLAUDE_COMMAND+=(--session-id "${SESSION_ID}" "${PROMPT}")
  else
    CLAUDE_COMMAND+=(--resume "${SESSION_ID}" "${RESUME_PROMPT}")
  fi
  ATTEMPT_COMMAND=(
    timeout
    --signal=TERM
    --kill-after="${KILL_AFTER_SECONDS}s"
    "${ATTEMPT_TIMEOUT_SECONDS}s"
    "${CLAUDE_COMMAND[@]}"
  )
}

if (( DRY_RUN )); then
  echo "DRY RUN: no commands executed"
  echo "session_id=${SESSION_ID}"
  echo "log_file=${LOG_FILE}"
  print_command mkdir -p -- "${LOG_DIR}"
  print_command cd "${CWD}"
  for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
    if (( attempt > 1 )); then
      delay=$((BACKOFF_SECONDS * (attempt - 1)))
      echo "on retriable failure from attempt $((attempt - 1)):"
      print_command sleep "${delay}"
    fi
    build_claude_command "${attempt}"
    echo "attempt ${attempt}/${MAX_ATTEMPTS}:"
    print_command "${ATTEMPT_COMMAND[@]}"
  done
  echo "HTTP 400 with max_tokens or max_completion_tokens: abort without retry"
  exit 0
fi

mkdir -p -- "${LOG_DIR}"
TMP_STDOUT=""
TMP_STDERR=""
cleanup() {
  rm -f -- "${TMP_STDOUT}" "${TMP_STDERR}"
}
trap cleanup EXIT
TMP_STDOUT="$(mktemp "${LOG_DIR}/.claude-supervise-${SESSION_ID}.stdout.XXXXXX")"
TMP_STDERR="$(mktemp "${LOG_DIR}/.claude-supervise-${SESSION_ID}.stderr.XXXXXX")"

{
  echo "started_at=${SESSION_STAMP}"
  echo "session_id=${SESSION_ID}"
  echo "prompt_file=${PROMPT_FILE}"
  echo "cwd=${CWD}"
  echo "max_retries=${MAX_RETRIES}"
  echo "attempt_timeout_seconds=${ATTEMPT_TIMEOUT_SECONDS}"
  echo "kill_after_seconds=${KILL_AFTER_SECONDS}"
  echo "backoff_seconds=${BACKOFF_SECONDS} (linear base)"
} >>"${LOG_FILE}"

cd "${CWD}"
for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
  build_claude_command "${attempt}"
  : >"${TMP_STDOUT}"
  : >"${TMP_STDERR}"
  attempt_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if "${ATTEMPT_COMMAND[@]}" >"${TMP_STDOUT}" 2>"${TMP_STDERR}"; then
    status=0
  else
    status=$?
  fi

  empty_final=0
  if ! grep -q '[^[:space:]]' "${TMP_STDOUT}"; then
    empty_final=1
  fi
  max_tokens_400=0
  if grep -Eiq 'API[[:space:]]+Error:?[[:space:]]*400|HTTP[^[:digit:]]*400|status(_code)?[=:[:space:]]+400' "${TMP_STDOUT}" "${TMP_STDERR}" &&
     grep -Eiq 'max_tokens|max_completion_tokens' "${TMP_STDOUT}" "${TMP_STDERR}"; then
    max_tokens_400=1
  fi

  if (( max_tokens_400 )); then
    verdict="FATAL_MAX_TOKENS"
  elif (( status == 0 && ! empty_final )); then
    verdict="SUCCESS"
  elif (( status == 124 || status == 137 )); then
    verdict="RETRY_TIMEOUT"
  elif (( empty_final )); then
    verdict="RETRY_EMPTY_FINAL"
  else
    verdict="RETRY_NONZERO_EXIT"
  fi

  {
    printf '\n===== attempt %d/%d =====\n' "${attempt}" "${MAX_ATTEMPTS}"
    echo "started_at=${attempt_started}"
    append_command "${ATTEMPT_COMMAND[@]}"
    echo "exit_status=${status}"
    echo "empty_final=${empty_final}"
    echo "verdict=${verdict}"
    echo "----- stdout -----"
    cat "${TMP_STDOUT}"
    printf '\n----- stderr -----\n'
    cat "${TMP_STDERR}"
    printf '\n===== end attempt %d =====\n' "${attempt}"
  } >>"${LOG_FILE}"

  printf 'attempt %d/%d: %s exit=%d log=%s\n' \
    "${attempt}" "${MAX_ATTEMPTS}" "${verdict}" "${status}" "${LOG_FILE}"

  if [[ "${verdict}" == "SUCCESS" ]]; then
    exit 0
  fi
  if [[ "${verdict}" == "FATAL_MAX_TOKENS" ]]; then
    echo "ERROR: HTTP 400 max_tokens failure; refusing a silent retry. See ${LOG_FILE}" >&2
    exit 1
  fi
  if (( attempt == MAX_ATTEMPTS )); then
    echo "ERROR: Claude did not complete after ${MAX_ATTEMPTS} attempts. See ${LOG_FILE}" >&2
    exit 1
  fi

  delay=$((BACKOFF_SECONDS * attempt))
  sleep "${delay}"
done
