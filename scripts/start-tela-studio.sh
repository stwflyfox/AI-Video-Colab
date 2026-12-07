#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: start Tela-H3-Studio bound strictly to 127.0.0.1:17860.

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
PORT="${PORT:-17860}"
LOG_FILE="/content/logs/tela-studio.log"
PID_FILE="/content/logs/tela-studio.pid"

if [[ ! -d "$AI_STUDIO" ]]; then
  echo "[ERROR] Drive AI-Studio not mounted at $AI_STUDIO" >&2
  exit 2
fi

if [[ ! -f "${TELA_DIR}/run_tela.py" ]] || [[ ! -x "${TELA_DIR}/bin/tela" ]]; then
  echo "[ERROR] Tela-H3-Studio or bin/tela not installed in ${TELA_DIR}" >&2
  exit 1
fi

mkdir -p /content/logs "${AI_STUDIO}/output/video" "${AI_STUDIO}/output/images" "${AI_STUDIO}/Tela-Studio/outputs/swaps" "${AI_STUDIO}/Tela-Studio/outputs/uploads" "${AI_STUDIO}/Tela-Studio/outputs/cache"

# Ensure Tela outputs/videos -> AI-Studio/output/video & outputs/images -> AI-Studio/output/images
if [[ -L "${TELA_DIR}/outputs" ]]; then
  rm -f "${TELA_DIR}/outputs"
fi
mkdir -p "${TELA_DIR}/outputs"
for pair in \
  "videos:${AI_STUDIO}/output/video" \
  "images:${AI_STUDIO}/output/images" \
  "swaps:${AI_STUDIO}/Tela-Studio/outputs/swaps" \
  "uploads:${AI_STUDIO}/Tela-Studio/outputs/uploads" \
  "cache:${AI_STUDIO}/Tela-Studio/outputs/cache"
do
  sub="${pair%%:*}"
  target="${pair#*:}"
  link_path="${TELA_DIR}/outputs/${sub}"
  if [[ -L "$link_path" ]]; then
    [[ "$(readlink "$link_path")" == "$target" ]] && continue
    rm -f "$link_path"
  elif [[ -d "$link_path" ]]; then
    cp -an "${link_path}/." "${target}/" 2>/dev/null || true
    rm -rf "$link_path"
  fi
  ln -s "$target" "$link_path"
done

# Stop existing managed Tela Studio process cleanly if running
if [[ -f "$PID_FILE" ]]; then
  OLD_PID="$(cat "$PID_FILE" || true)"
  if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
    echo "[INFO] Stopping existing Tela Studio process ($OLD_PID)..."
    pkill -P "$OLD_PID" 2>/dev/null || true
    kill "$OLD_PID" 2>/dev/null || true
    sleep 2
  fi
fi
pkill -f "run_tela\.py|studio\.app" 2>/dev/null || true
sleep 1

MODELS_DIR=""
if [[ -f "${TELA_DIR}/studio_config.json" ]]; then
  MODELS_DIR="$("${TELA_DIR}/.venv/bin/python" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("models_dir",""))' "${TELA_DIR}/studio_config.json" 2>/dev/null || true)"
fi
if [[ -z "$MODELS_DIR" ]] || [[ ! -d "$MODELS_DIR" ]]; then
  MODELS_DIR="${AI_STUDIO}/models"
fi

cd "$TELA_DIR"
export TELA_PORT="$PORT"
export TELA_NO_BROWSER=1
export TELA_MODELS="$MODELS_DIR"
export PATH="${TELA_DIR}/bin:${PATH}"
export LD_LIBRARY_PATH="${TELA_DIR}/lib:${TELA_DIR}/bin:${LD_LIBRARY_PATH:-}"

nohup "${TELA_DIR}/.venv/bin/python" run_tela.py > "$LOG_FILE" 2>&1 &
NEW_PID=$!
echo "$NEW_PID" > "$PID_FILE"
echo "[INFO] Started Tela-H3-Studio PID=$NEW_PID on http://127.0.0.1:${PORT} (models_dir=${TELA_MODELS})"

for i in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    echo "[INFO] Tela-H3-Studio Web UI is ready!"
    exit 0
  fi
  if ! kill -0 "$NEW_PID" 2>/dev/null; then
    echo "[ERROR] Tela-H3-Studio exited prematurely. Tail log:" >&2
    tail -n 50 "$LOG_FILE" >&2
    exit 1
  fi
  sleep 2
done

echo "[ERROR] Timed out waiting for Tela-H3-Studio on 127.0.0.1:${PORT}" >&2
tail -n 50 "$LOG_FILE" >&2
exit 1
