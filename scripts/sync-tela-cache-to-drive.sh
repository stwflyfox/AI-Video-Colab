#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM before stopping session:
# Persist any newly downloaded non-symlink model files from local SSD cache
# back to Google Drive (/content/drive/MyDrive/AI-Studio/models/) without overwriting existing files.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
DRIVE_MODELS="${AI_STUDIO}/models"
SYNC_MODE="${SYNC_MODE:-manual}"
MIN_FILE_AGE_SEC="${MIN_FILE_AGE_SEC:-0}"

if [[ ! -d "$DRIVE_MODELS" ]]; then
  [[ "$SYNC_MODE" != "background" ]] && echo "[SYNC->DRIVE] Drive models directory not mounted at $DRIVE_MODELS; skip."
  exit 0
fi

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$DRIVE_MODELS" "$TELA_DIR" "${AI_STUDIO}/Tela-Studio/config" "$SYNC_MODE" "$MIN_FILE_AGE_SEC" "${CACHE_ROOT:-/content/model-cache/models}" "${TELA_VIEW_ROOT:-/content/tela-model-cache}" << 'PYEOF'
import fcntl
import json
import os
import shutil
import struct
import sys
import time
from pathlib import Path

drive_models = sys.argv[1]
tela_dir = Path(sys.argv[2])
drive_cfg_dir = Path(sys.argv[3])
sync_mode = (sys.argv[4] or "manual").strip().lower()
min_age_sec = max(0, int(sys.argv[5] or "0"))
is_bg = (sync_mode == "background")

# Exclusive lock prevents concurrent background ticks and ensures shutdown waits for any active copy
lock_fh = open("/tmp/tela-sync-drive.lock", "w", encoding="utf-8")
try:
    flags = fcntl.LOCK_EX | (fcntl.LOCK_NB if is_bg else 0)
    fcntl.flock(lock_fh.fileno(), flags)
except BlockingIOError:
    sys.exit(0)

cache_roots = [sys.argv[6], sys.argv[7]]
subdirs = (
    "diffusion_models",
    "text_encoders",
    "vae",
    "vae_approx",
    "loras",
    "latent_upscale_models",
    "upscale_models",
    "model_patches",
    "controlnet",
    "refmods",
)
skip_suffixes = (".part", ".tmp", ".lock", ".aria2", ".download", ".crdownload")
valid_exts = (".safetensors", ".pt", ".pth", ".bin", ".gguf", ".ckpt", ".refmod")
min_bytes = 1024 * 1024  # Ignore < 1MB non-model artifacts (except refmods)

# 0. Safeguard: persist any Tela JSON config files back to Drive if local symlink was broken
drive_cfg_dir.mkdir(parents=True, exist_ok=True)
cfg_synced = 0
for cfg_name in ("studio_config.json", "studio_recipes.json", "studio_prompts.json", "studio_task_history.json"):
    local_cfg = tela_dir / cfg_name
    drive_cfg = drive_cfg_dir / cfg_name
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
            local_cfg.unlink()
            local_cfg.symlink_to(drive_cfg)
            cfg_synced += 1
            print(f"[SYNC->DRIVE] 已回写保存 Tela 配置: {cfg_name}", flush=True)
        except Exception as e:
            print(f"[SYNC->DRIVE WARN] Failed syncing config {cfg_name}: {e}", flush=True)
if cfg_synced == 0 and not is_bg:
    print("[SYNC->DRIVE] Tela 配置文件已通过 Drive 持久化，无需额外回写。", flush=True)

def verify_safetensors(path):
    try:
        sz = os.path.getsize(path)
        if sz < 16:
            return False
        with open(path, "rb") as fh:
            header_len = struct.unpack("<Q", fh.read(8))[0]
            if header_len <= 0 or header_len > 100_000_000:
                return False
            json.loads(fh.read(header_len).decode("utf-8"))
        return True
    except Exception:
        return False

synced_count = 0
for root in cache_roots:
    if not os.path.isdir(root):
        continue
    for sub in subdirs:
        src_dir = os.path.join(root, sub)
        if not os.path.isdir(src_dir):
            continue
        dst_dir = os.path.join(drive_models, sub)
        os.makedirs(dst_dir, exist_ok=True)
        for fname in sorted(os.listdir(src_dir)):
            low = fname.lower()
            if fname.startswith(".") or low.endswith(skip_suffixes) or not low.endswith(valid_exts):
                continue
            src = os.path.join(src_dir, fname)
            if os.path.islink(src) or not os.path.isfile(src):
                continue
            if min_age_sec > 0 and (time.time() - os.path.getmtime(src)) < min_age_sec:
                continue
            sz = os.path.getsize(src)
            req_min = 1024 if sub == "refmods" else min_bytes
            if sz < req_min:
                continue
            dst = os.path.join(dst_dir, fname)
            if os.path.exists(dst):
                continue
            if fname.endswith(".safetensors") and not verify_safetensors(src):
                print(f"[SYNC->DRIVE WARN] Skip corrupted/incomplete safetensors: {sub}/{fname}", flush=True)
                continue
            drive_free = shutil.disk_usage(drive_models).free
            if drive_free < sz + 1 * (1024 ** 3):
                print(f"[SYNC->DRIVE WARN] Insufficient Drive free space for {sub}/{fname}", flush=True)
                continue

            part = dst + ".part"
            try:
                print(f"[SYNC->DRIVE] Persisting new model {sub}/{fname} ({sz / (1024**3):.2f} GiB) -> Drive...", flush=True)
                shutil.copy2(src, part)
                os.replace(part, dst)
                synced_count += 1
                print(f"[SYNC->DRIVE] 已回写保存新模型: {sub}/{fname} ({sz / (1024**3):.2f} GiB)", flush=True)
            except Exception as e:
                print(f"[SYNC->DRIVE WARN] Failed syncing {sub}/{fname}: {e}", flush=True)
                try:
                    if os.path.exists(part):
                        os.remove(part)
                except OSError:
                    pass

if synced_count == 0:
    if not is_bg:
        print("[SYNC->DRIVE] 本地高速缓存中无新增未入库模型。", flush=True)
else:
    print(f"[SYNC->DRIVE] 共安全回写 {synced_count} 个新模型到 Google Drive。", flush=True)
PYEOF
