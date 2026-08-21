#!/usr/bin/env bash
# Leave the long-horizon lane and safely restore the co-resident hybrid profile.
# start-hybrid.sh owns rollback if the co-resident restart cannot complete.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "Pre-restore memory checkpoint:"
free -g
cd "${ROOT}"
# Do not overlap the 0.70 vLLM allocation with the approximately 52 GiB GLM
# pin. The unchanged hybrid starter will recreate vLLM at 0.30 after GLM is up.
docker compose stop vllm
"${ROOT}/scripts/start-hybrid.sh"
echo "Post-restore memory checkpoint:"
free -g
echo "Long-horizon profile stopped; co-resident Qwen + GLM profile restored."
