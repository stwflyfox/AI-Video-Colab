#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: start ComfyUI bound strictly to 127.0.0.1:8188,
# with Manager enabled and Drive-backed user/input/output/model directories.

COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
PROJECT_NAME="${1:-}"
PORT="${PORT:-8188}"
LISTEN_HOST="127.0.0.1"
LOG_FILE="/content/logs/comfyui.log"
PID_FILE="/content/logs/comfyui.pid"

if [[ ! -d "$AI_STUDIO" ]]; then
  echo "[ERROR] Drive AI-Studio not mounted at $AI_STUDIO" >&2
  exit 2
fi

if [[ -n "$PROJECT_NAME" ]]; then
  if [[ ! "$PROJECT_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "[ERROR] Invalid project name: $PROJECT_NAME" >&2
    exit 1
  fi
  INPUT_DIR="${AI_STUDIO}/projects/${PROJECT_NAME}/input"
  OUTPUT_DIR="${AI_STUDIO}/projects/${PROJECT_NAME}/output"
else
  INPUT_DIR="${AI_STUDIO}/assets"
  OUTPUT_DIR="${AI_STUDIO}/output"
fi

USER_DIR="${AI_STUDIO}/ComfyUI/user"
EXTRA_PATHS="${COMFY_DIR}/extra_model_paths.yaml"

mkdir -p "$INPUT_DIR" "$OUTPUT_DIR" "$USER_DIR" /content/logs

# Stop existing managed ComfyUI instance cleanly if running
if [[ -f "$PID_FILE" ]]; then
  OLD_PID="$(cat "$PID_FILE" || true)"
  if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
    echo "[INFO] Stopping existing ComfyUI process ($OLD_PID)..."
    kill "$OLD_PID" || true
    sleep 3
  fi
fi

cd "$COMFY_DIR"
VENV_PY="${COMFY_DIR}/.venv/bin/python"

nohup "$VENV_PY" main.py \
  --listen "$LISTEN_HOST" \
  --port "$PORT" \
  --enable-manager \
  --input-directory "$INPUT_DIR" \
  --output-directory "$OUTPUT_DIR" \
  --user-directory "$USER_DIR" \
  --extra-model-paths-config "$EXTRA_PATHS" \
  > "$LOG_FILE" 2>&1 &

NEW_PID=$!
echo "$NEW_PID" > "$PID_FILE"
echo "[INFO] Started ComfyUI PID=$NEW_PID on http://${LISTEN_HOST}:${PORT}"
echo "[INFO] input=$INPUT_DIR | output=$OUTPUT_DIR | user=$USER_DIR"

for i in $(seq 1 45); do
  if curl -fsS "http://${LISTEN_HOST}:${PORT}/system_stats" >/dev/null 2>&1; then
    echo "[INFO] ComfyUI API is ready!"
    exit 0
  fi
  if ! kill -0 "$NEW_PID" 2>/dev/null; then
    echo "[ERROR] ComfyUI exited prematurely. Tail log:" >&2
    tail -n 50 "$LOG_FILE" >&2
    exit 1
  fi
  sleep 2
done

echo "[ERROR] Timed out waiting for ComfyUI API on ${LISTEN_HOST}:${PORT}" >&2
tail -n 50 "$LOG_FILE" >&2
exit 1
