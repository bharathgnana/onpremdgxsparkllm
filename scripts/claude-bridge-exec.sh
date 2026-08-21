#!/usr/bin/env bash
# Launch one Claude hybrid phase (aicommerce bridge style: fire-once exec).
# Usage: claude-bridge-exec.sh [--bg] <prompt-file> [extra claude args...]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CWD="${CLAUDE_BRIDGE_CWD:-/home/test1/demos/FuelCellConrolAI}"
MODE="--print"
if [[ "${1:-}" == "--bg" ]]; then
  MODE="--bg"
  shift
fi
PROMPT_FILE="${1:-}"
shift || true
if [[ -z "${PROMPT_FILE}" || ! -f "${PROMPT_FILE}" ]]; then
  echo "usage: $0 [--bg] <prompt-file> [claude args...]" >&2
  exit 1
fi
cd "${CWD}"
# --bg rejects bypassPermissions unless the interactive disclaimer was accepted.
# Print-mode runs stay unattended with --dangerously-skip-permissions.
PERMS=(--dangerously-skip-permissions)
if [[ "${MODE}" == "--bg" ]]; then
  PERMS=(--permission-mode acceptEdits --allowedTools Bash,Read,Edit,Write,Glob,Grep)
fi
exec "${ROOT}/scripts/claude-hybrid.sh" \
  "${MODE}" \
  "${PERMS[@]}" \
  --output-format text \
  "$@" \
  "$(cat "${PROMPT_FILE}")"
