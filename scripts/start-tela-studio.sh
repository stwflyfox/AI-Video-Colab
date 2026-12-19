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

TELA_OUTPUTS_DRIVE="${AI_STUDIO}/Tela-Studio/outputs"
mkdir -p \
  /content/logs \
  "${TELA_OUTPUTS_DRIVE}/videos" \
  "${TELA_OUTPUTS_DRIVE}/images" \
  "${TELA_OUTPUTS_DRIVE}/swaps" \
  "${TELA_OUTPUTS_DRIVE}/upscales" \
  "${TELA_OUTPUTS_DRIVE}/uploads" \
  "${TELA_OUTPUTS_DRIVE}/cache" \
  "${AI_STUDIO}/Tela-Studio/config"

# Ensure Tela studio/core/context.py (v0.5.5+) or legacy studio/app.py writes configs directly to Drive (TELA_CONFIG_DIR)
"${TELA_DIR}/.venv/bin/python" - "${TELA_DIR}" "${AI_STUDIO}/Tela-Studio/config" << 'PYEOF'
import json
import os
import sys
from pathlib import Path

tela_dir = Path(sys.argv[1])
drive_cfg_dir = Path(sys.argv[2])
drive_cfg_dir.mkdir(parents=True, exist_ok=True)

patched_cfg = False
ctx_py = tela_dir / "studio" / "core" / "context.py"
if ctx_py.is_file():
    src = ctx_py.read_text(encoding="utf-8")
    if "TELA_CONFIG_DIR" in src:
        patched_cfg = True
    else:
        old_ctx = (
            '        out_dir = r_dir / "outputs"\n'
            '        return cls(\n'
            '            STUDIO_DIR=s_dir,\n'
            '            ROOT_DIR=r_dir,\n'
            '            BIN_DIR=b_dir,\n'
            '            TELA_EXE=resolve_tela_executable(root_dir=r_dir, bin_dir=b_dir),\n'
            '            OUTPUT_DIR=out_dir,\n'
            '            UPLOAD_DIR=out_dir / "uploads",\n'
            '            CONFIG_FILE=r_dir / "studio_config.json",\n'
            '            RECIPES_FILE=r_dir / "studio_recipes.json",\n'
            '            PROMPTS_FILE=r_dir / "studio_prompts.json",\n'
            '            TASK_HISTORY_FILE=r_dir / "studio_task_history.json",'
        )
        new_ctx = (
            '        out_dir = r_dir / "outputs"\n'
            '        _cfg_env = os.environ.get("TELA_CONFIG_DIR", "").strip()\n'
            '        cfg_root = Path(_cfg_env) if _cfg_env else r_dir\n'
            '        cfg_root.mkdir(parents=True, exist_ok=True)\n'
            '        return cls(\n'
            '            STUDIO_DIR=s_dir,\n'
            '            ROOT_DIR=r_dir,\n'
            '            BIN_DIR=b_dir,\n'
            '            TELA_EXE=resolve_tela_executable(root_dir=r_dir, bin_dir=b_dir),\n'
            '            OUTPUT_DIR=out_dir,\n'
            '            UPLOAD_DIR=out_dir / "uploads",\n'
            '            CONFIG_FILE=cfg_root / "studio_config.json",\n'
            '            RECIPES_FILE=cfg_root / "studio_recipes.json",\n'
            '            PROMPTS_FILE=cfg_root / "studio_prompts.json",\n'
            '            TASK_HISTORY_FILE=cfg_root / "studio_task_history.json",'
        )
        if old_ctx in src:
            ctx_py.write_text(src.replace(old_ctx, new_ctx, 1), encoding="utf-8")
            patched_cfg = True
            print("[INFO] Patched studio/core/context.py to honor TELA_CONFIG_DIR for Drive persistence.", flush=True)

app_py = tela_dir / "studio" / "app.py"
if not patched_cfg and app_py.is_file():
    src = app_py.read_text(encoding="utf-8")
    if "TELA_CONFIG_DIR" in src:
        patched_cfg = True
    else:
        old = (
            'CONFIG_FILE = ROOT_DIR / "studio_config.json"\n'
            'RECIPES_FILE = ROOT_DIR / "studio_recipes.json"\n'
            'PROMPTS_FILE = ROOT_DIR / "studio_prompts.json"\n'
            'TASK_HISTORY_FILE = ROOT_DIR / "studio_task_history.json"'
        )
        new = (
            '_CFG_ROOT = Path(os.environ.get("TELA_CONFIG_DIR", "").strip()) if os.environ.get("TELA_CONFIG_DIR", "").strip() else ROOT_DIR\n'
            '_CFG_ROOT.mkdir(parents=True, exist_ok=True)\n'
            'CONFIG_FILE = _CFG_ROOT / "studio_config.json"\n'
            'RECIPES_FILE = _CFG_ROOT / "studio_recipes.json"\n'
            'PROMPTS_FILE = _CFG_ROOT / "studio_prompts.json"\n'
            'TASK_HISTORY_FILE = _CFG_ROOT / "studio_task_history.json"'
        )
        if old in src:
            app_py.write_text(src.replace(old, new, 1), encoding="utf-8")
            patched_cfg = True
            print("[INFO] Patched studio/app.py to honor TELA_CONFIG_DIR for Drive persistence.", flush=True)

if not patched_cfg:
    print("[WARN] Could not locate CONFIG_FILE block in studio/core/context.py or studio/app.py; using symlink + stop-sync fallback.", flush=True)

defaults = {
    "studio_config.json": {"models_dir": "/content/drive/MyDrive/AI-Studio/models"},
    "studio_recipes.json": [],
    "studio_prompts.json": [],
    "studio_task_history.json": [],
}

for cfg_name, default_val in defaults.items():
    drive_cfg = drive_cfg_dir / cfg_name
    local_cfg = tela_dir / cfg_name

    if local_cfg.is_file() and not local_cfg.is_symlink():
        try:
            local_data = json.loads(local_cfg.read_text(encoding="utf-8"))
            if cfg_name == "studio_config.json" and isinstance(local_data, dict):
                merged = {}
                if drive_cfg.is_file():
                    try:
                        old_drive = json.loads(drive_cfg.read_text(encoding="utf-8"))
                        if isinstance(old_drive, dict):
                            merged.update(old_drive)
                    except Exception:
                        pass
                for k, v in local_data.items():
                    if k == "llm_api_key" and not str(v or "").strip() and str(merged.get(k) or "").strip():
                        continue
                    merged[k] = v
                out_data = merged
            else:
                out_data = local_data
            part = drive_cfg.with_suffix(".json.part")
            part.write_text(json.dumps(out_data, ensure_ascii=False, indent=2), encoding="utf-8")
            os.replace(part, drive_cfg)
            print(f"[INFO] Synced local {cfg_name} -> Drive.", flush=True)
        except Exception as e:
            print(f"[WARN] Failed syncing local {cfg_name}: {e}", flush=True)

    if not drive_cfg.is_file():
        part = drive_cfg.with_suffix(".json.part")
        part.write_text(json.dumps(default_val, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(part, drive_cfg)

    if local_cfg.is_symlink():
        if os.readlink(local_cfg) != str(drive_cfg):
            local_cfg.unlink()
            local_cfg.symlink_to(drive_cfg)
    else:
        if local_cfg.exists():
            local_cfg.unlink()
        local_cfg.symlink_to(drive_cfg)
PYEOF

# Link entire outputs/ directory directly to Drive so realpath/resolve() passes StaticFiles and canvas export checks
if [[ -L "${TELA_DIR}/outputs" ]]; then
  if [[ "$(readlink "${TELA_DIR}/outputs")" != "${TELA_OUTPUTS_DRIVE}" ]]; then
    rm -f "${TELA_DIR}/outputs"
    ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
  fi
elif [[ -d "${TELA_DIR}/outputs" ]]; then
  shopt -s dotglob nullglob
  for entry in "${TELA_DIR}/outputs"/*; do
    base="$(basename "$entry")"
    if [[ -L "$entry" ]]; then
      rm -f "$entry"
    elif [[ -d "$entry" ]]; then
      mkdir -p "${TELA_OUTPUTS_DRIVE}/${base}"
      cp -an "${entry}/." "${TELA_OUTPUTS_DRIVE}/${base}/" 2>/dev/null || true
      rm -rf "$entry"
    elif [[ -f "$entry" ]]; then
      cp -an "$entry" "${TELA_OUTPUTS_DRIVE}/${base}" 2>/dev/null || true
      rm -f "$entry"
    fi
  done
  shopt -u dotglob nullglob
  rmdir "${TELA_DIR}/outputs" 2>/dev/null || rm -rf "${TELA_DIR}/outputs"
  ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
else
  ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
fi

# Apply Drive-cached Infinite Canvas patch (idempotent, skips download when cached in Drive)
if [[ -f /content/tela-scripts/apply-tela-canvas-patch.sh ]]; then
  TELA_DIR="${TELA_DIR}" AI_STUDIO="${AI_STUDIO}" bash /content/tela-scripts/apply-tela-canvas-patch.sh
fi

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
export TELA_CONFIG_DIR="${AI_STUDIO}/Tela-Studio/config"
export PATH="${TELA_DIR}/bin:${PATH}"
export LD_LIBRARY_PATH="${TELA_DIR}/lib:${TELA_DIR}/bin:${LD_LIBRARY_PATH:-}"

nohup "${TELA_DIR}/.venv/bin/python" run_tela.py > "$LOG_FILE" 2>&1 &
NEW_PID=$!
echo "$NEW_PID" > "$PID_FILE"
echo "[INFO] Started Tela-H3-Studio PID=$NEW_PID on http://127.0.0.1:${PORT} (models_dir=${TELA_MODELS})"

for i in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    echo "[INFO] Tela-H3-Studio Web UI is ready!"
    # Start lightweight background watcher to auto-persist newly downloaded models to Google Drive
    SYNC_PID_FILE="/content/logs/tela-model-sync.pid"
    SYNC_LOG_FILE="/content/logs/tela-model-sync.log"
    MODEL_SYNC_INTERVAL="${MODEL_SYNC_INTERVAL:-120}"
    if [[ -f "$SYNC_PID_FILE" ]]; then
      OLD_SYNC_PID="$(cat "$SYNC_PID_FILE" || true)"
      if [[ -n "$OLD_SYNC_PID" ]] && kill -0 "$OLD_SYNC_PID" 2>/dev/null; then
        kill "$OLD_SYNC_PID" 2>/dev/null || true
      fi
    fi
    if [[ -f /content/tela-scripts/sync-tela-cache-to-drive.sh ]]; then
      nohup bash -c "while true; do sleep ${MODEL_SYNC_INTERVAL}; SYNC_MODE=background MIN_FILE_AGE_SEC=15 AI_STUDIO=\"${AI_STUDIO}\" TELA_DIR=\"${TELA_DIR}\" bash /content/tela-scripts/sync-tela-cache-to-drive.sh || true; done" >> "$SYNC_LOG_FILE" 2>&1 &
      echo "$!" > "$SYNC_PID_FILE"
      echo "[INFO] Started background model-to-Drive auto-sync watcher (interval=${MODEL_SYNC_INTERVAL}s, log=${SYNC_LOG_FILE})."
    fi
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
