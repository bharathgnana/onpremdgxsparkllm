#!/usr/bin/env bash
# Start Qwen with its full long-horizon budget and defer GLM review.
#
# This profile stops the GLM service and review worker so Qwen can use the
# 256K / 0.70 / 4 pure-Qwen budget. glm-review jobs remain queued on disk and
# are serviced after scripts/start-hybrid.sh restores the co-resident profile.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="${ROOT}/models/qwen3-coder-30b-a3b-instruct-fp8"

MAX_MODEL_LEN="${LONGHORIZON_VLLM_MAX_MODEL_LEN:-262144}"
MAX_NUM_SEQS="${LONGHORIZON_VLLM_MAX_NUM_SEQS:-4}"
GPU_MEMORY_UTILIZATION="${LONGHORIZON_VLLM_GPU_MEMORY_UTILIZATION:-0.70}"

usage() {
  echo "Usage: $0 [--dry-run]"
}

dry_run=0
case "${1:-}" in
  "") ;;
  --dry-run) dry_run=1 ;;
  *)
    usage >&2
    exit 2
    ;;
esac
if (( $# > 1 )); then
  usage >&2
  exit 2
fi

if (( dry_run == 1 )); then
  echo "Long-horizon transition plan (no commands executed):"
  echo "[pre-transition memory checkpoint]"
  echo "  free -g"
  echo "[defer GLM review and release its approximately 52 GiB pin]"
  echo "  systemctl --user stop glm-review-worker.service"
  echo "  systemctl --user stop colibri-glm52.service"
  echo "[post-GLM-release memory checkpoint]"
  echo "  free -g"
  echo "[start Qwen vLLM with the resolved long-horizon budget]"
  printf '  export VLLM_MAX_MODEL_LEN=%q\n' "${MAX_MODEL_LEN}"
  printf '  export VLLM_MAX_NUM_SEQS=%q\n' "${MAX_NUM_SEQS}"
  printf '  export VLLM_GPU_MEMORY_UTILIZATION=%q\n' "${GPU_MEMORY_UTILIZATION}"
  printf '  cd %q\n' "${ROOT}"
  echo "  docker compose up -d vllm"
  echo "  ${ROOT}/scripts/anthropic-vllm-proxy.py --ensure --restart"
  echo "  docker inspect onprem-vllm --format '{{json .Args}}'"
  echo "[post-vLLM-start memory checkpoint]"
  echo "  free -g"
  echo "Rollback on failure: stop vLLM, then run ${ROOT}/scripts/start-hybrid.sh."
  echo "GLM review jobs stay queued until the co-resident profile is restored."
  exit 0
fi

if [[ ! -f "${MODEL}/.download_complete" ]]; then
  echo "ERROR: Qwen weights are missing. Run: ${ROOT}/scripts/migrate_to_vllm.sh download" >&2
  exit 1
fi

rollback() {
  code=$?
  trap - EXIT
  if (( code != 0 )); then
    echo "Long-horizon start failed; restoring the co-resident hybrid profile." >&2
    cd "${ROOT}"
    docker compose stop vllm >/dev/null 2>&1 || true
    "${ROOT}/scripts/start-hybrid.sh" || true
  fi
  exit "${code}"
}
trap rollback EXIT

echo "Pre-transition memory checkpoint:"
free -g
systemctl --user stop glm-review-worker.service 2>/dev/null || true
systemctl --user stop colibri-glm52.service
echo "Post-GLM-release memory checkpoint:"
free -g

cd "${ROOT}"
export VLLM_MAX_MODEL_LEN="${MAX_MODEL_LEN}"
export VLLM_MAX_NUM_SEQS="${MAX_NUM_SEQS}"
export VLLM_GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION}"
docker compose up -d vllm

echo "Waiting for long-horizon Qwen vLLM..."
for _ in $(seq 1 180); do
  curl -sf --max-time 3 http://127.0.0.1:8000/health >/dev/null && break
  docker ps --format '{{.Names}}' | grep -qx onprem-vllm || {
    docker logs onprem-vllm --tail 80
    exit 1
  }
  sleep 2
done
curl -sf --max-time 3 http://127.0.0.1:8000/health >/dev/null

"${ROOT}/scripts/anthropic-vllm-proxy.py" --ensure --restart
echo "Resolved vLLM container arguments:"
docker inspect onprem-vllm --format '{{json .Args}}'
echo "Post-vLLM-start memory checkpoint:"
free -g
trap - EXIT
echo "Long-horizon endpoints ready: Qwen :8000, Claude proxy :8002"
echo "GLM review is deferred; jobs remain queued until start-hybrid.sh restores co-residency."
echo "Launch Claude: ${ROOT}/scripts/claude-hybrid.sh"
