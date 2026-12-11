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
VENV_PIP="${COMFY_DIR}/.venv/bin/pip"

# Fast dependency sanity check & self-heal (e.g. after plugin dependency downgrade)
"$VENV_PY" - "$VENV_PIP" "$COMFY_DIR" "$AI_STUDIO" << 'PYEOF'
import glob
import importlib.metadata
import json
import os
import re
import subprocess
import sys

pip_bin, comfy_dir, ai_studio = sys.argv[1:4]

try:
    import transformers  # noqa: F401
except ImportError as exc:
    print(f"[INFO] Healing transformers runtime dependency ({exc})...", flush=True)
    subprocess.run([pip_bin, "install", "--no-deps", "--upgrade", "huggingface-hub>=2.4.0,<3.0"], check=True)

try:
    pb_ver = importlib.metadata.version("protobuf")
    parts = [int(x) for x in re.findall(r"\d+", pb_ver)[:3]]
    while len(parts) < 3:
        parts.append(0)
    if tuple(parts) < (4, 25, 8):
        print(f"[INFO] Healing downgraded protobuf ({pb_ver} -> >=4.25.8)...", flush=True)
        subprocess.run([pip_bin, "install", "--no-deps", "--upgrade", "protobuf>=4.25.8"], check=True)
except importlib.metadata.PackageNotFoundError:
    pass

try:
    import torchaudio  # noqa: F401
except Exception as exc:
    print(f"[INFO] Healing mismatched torchaudio ({exc})...", flush=True)
    subprocess.run([pip_bin, "install", "--no-deps", "--ignore-installed", "torchaudio"], check=True)

prism_dir = os.path.join(comfy_dir, "custom_nodes", "Comfyui-Prism-T8")
if os.path.isdir(prism_dir):
    try:
        from diffusers import AutoencoderKLWan  # noqa: F401
    except Exception as exc:
        print(f"[INFO] Healing diffusers for Comfyui-Prism-T8 ({exc})...", flush=True)
        subprocess.run([pip_bin, "install", "--no-deps", "--upgrade", "diffusers>=0.38"], check=True)
    media_py = os.path.join(prism_dir, "prism", "media.py")
    if os.path.isfile(media_py):
        with open(media_py, "r", encoding="utf-8") as mf:
            media_src = mf.read()
        old_link = "        os.link(temporary, path)"
        new_link = (
            "        try:\n"
            "            os.link(temporary, path)\n"
            "        except OSError:\n"
            "            if path.exists():\n"
            "                raise FileExistsError(path)\n"
            "            shutil.move(str(temporary), str(path))"
        )
        if old_link in media_src and "shutil.move(str(temporary), str(path))" not in media_src:
            with open(media_py, "w", encoding="utf-8") as mf:
                mf.write(media_src.replace(old_link, new_link, 1))
            print("[INFO] Patched Comfyui-Prism-T8/prism/media.py for Google Drive FUSE (os.link fallback)", flush=True)
    wf_glob = os.path.join(ai_studio, "ComfyUI", "user", "default", "workflows", "Prism", "0[6-9]_*.json")
    for wf_path in sorted(glob.glob(wf_glob)):
        try:
            with open(wf_path, "r", encoding="utf-8") as wf:
                data = json.load(wf)
            changed = False
            for node in data.get("nodes", []):
                if node.get("type") == "PrismAcceleratedSampler":
                    wv = node.get("widgets_values")
                    if isinstance(wv, list) and len(wv) >= 12:
                        if float(wv[10]) == 18.0:
                            wv[10] = 72.0
                            changed = True
                        if float(wv[11]) in (20.0, 128.0):
                            wv[11] = 96.0
                            changed = True
            if changed:
                with open(wf_path, "w", encoding="utf-8") as wf:
                    json.dump(data, wf, ensure_ascii=False, indent=2)
                print(f"[INFO] Tuned FreeVideo memory budget (72G VRAM / 96G RAM): {os.path.basename(wf_path)}", flush=True)
        except Exception as exc:
            print(f"[WARN] Skipped FreeVideo budget tune for {wf_path}: {exc}", flush=True)
PYEOF

# Avoid CUDA graph capture rollback crash under cudaMallocAsync in Prism FreeVideo audio_graph
export PRISM_AUDIO_GRAPH="${PRISM_AUDIO_GRAPH:-0}"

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
