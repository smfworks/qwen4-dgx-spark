# shellcheck shell=bash
# Shared settings for every script in this repo. Sourced, not run.
#
# Order of precedence: the config file (if present) wins over the environment, and the
# environment wins over the defaults below. The config file is
#   ${QWEN4_SPARK_CONFIG:-$HOME/.config/qwen4-spark/qwen4-spark.env}
# and config/qwen4-spark.env.example documents every setting.
#
# The defaults are exactly what has run on our DGX Spark since 2026-12-04.

QWEN4_SPARK_CONFIG="${QWEN4_SPARK_CONFIG:-$HOME/.config/qwen4-spark/qwen4-spark.env}"
if [[ -f "$QWEN4_SPARK_CONFIG" ]]; then
  # shellcheck source=/dev/null
  source "$QWEN4_SPARK_CONFIG"
fi

# --- container and image -----------------------------------------------------------------
CONTAINER_NAME="${CONTAINER_NAME:-qwen4-35b-a3b-fp8}"
IMAGE="${IMAGE:-vllm/vllm-openai:qwen4}"
# Repo digest of the image we run (pulled 2026-12-04, arm64, vLLM 0.1.dev26393+gf247de72b).
IMAGE_DIGEST="${IMAGE_DIGEST:-sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286}"
# Space-separated container names that must NOT be running when ours starts (they would
# fight for the port and the unified memory). Empty by default; ours lists the old server.
CONFLICT_CONTAINERS="${CONFLICT_CONTAINERS:-}"

# --- model -------------------------------------------------------------------------------
HF_REPO="${HF_REPO:-Qwen/Qwen4-35B-A3B-FP8}"
HF_REVISION="${HF_REVISION:-4d35041fcd017a5608bd83bb65388757919d029c}"
HF_CACHE_DIR="${HF_CACHE_DIR:-$HOME/.cache/huggingface}"
VLLM_CACHE_DIR="${VLLM_CACHE_DIR:-$HOME/.cache/vllm-qwen4}"

# --- vLLM server -------------------------------------------------------------------------
SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-Qwen/Qwen4-35B-A3B-FP8}"
HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-8888}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-131072}"
MAX_NUM_SEQS="${MAX_NUM_SEQS:-3}"
KV_CACHE_DTYPE="${KV_CACHE_DTYPE:-fp8}"
INDEXER_KV_DTYPE="${INDEXER_KV_DTYPE:-fp8}"
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.75}"
NUM_SPECULATIVE_TOKENS="${NUM_SPECULATIVE_TOKENS:-3}"
TOOL_CALL_PARSER="${TOOL_CALL_PARSER:-qwen4}"
REASONING_PARSER="${REASONING_PARSER:-qwen4}"
ENGINE_READY_TIMEOUT_S="${ENGINE_READY_TIMEOUT_S:-1800}"
EXTRA_VLLM_ARGS="${EXTRA_VLLM_ARGS:-}"
READY_WAIT_SECS="${READY_WAIT_SECS:-1800}"

# --- safety (watchdog) -------------------------------------------------------------------
LIMIT_C="${LIMIT_C:-85}"
MEM_FLOOR_MIB="${MEM_FLOOR_MIB:-12700}"   # about 12.4 GiB
WATCH_INTERVAL="${WATCH_INTERVAL:-3}"
PAUSE_FILE="${PAUSE_FILE:-$HOME/.config/qwen4-spark/watchdog.pause}"
LOG_DIR="${LOG_DIR:-$HOME/.local/log/qwen4-spark}"

# Host path of the pinned model snapshot.
snapshot_dir() {
  echo "$HF_CACHE_DIR/hub/models--${HF_REPO//\//--}/snapshots/$HF_REVISION"
}
# The same snapshot as the container sees it (HF_CACHE_DIR is mounted at /root/.cache/huggingface).
container_snapshot_dir() {
  echo "/root/.cache/huggingface/hub/models--${HF_REPO//\//--}/snapshots/$HF_REVISION"
}
