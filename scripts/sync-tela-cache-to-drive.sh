#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM before stopping session:
# Persist any newly downloaded non-symlink model files from local SSD cache
# back to Google Drive (/content/drive/MyDrive/AI-Studio/models/) without overwriting existing files.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
DRIVE_MODELS="${AI_STUDIO}/models"

if [[ ! -d "$DRIVE_MODELS" ]]; then
  echo "[SYNC->DRIVE] Drive models directory not mounted at $DRIVE_MODELS; skip."
  exit 0
fi

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$DRIVE_MODELS" << 'PYEOF'
import json
import os
import shutil
import struct
import sys

drive_models = sys.argv[1]
cache_roots = ["/content/model-cache/models", "/content/tela-model-cache"]
subdirs = ("diffusion_models", "text_encoders", "vae", "loras")
min_bytes = 1024 * 1024  # Ignore < 1MB non-model artifacts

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
            if fname.endswith((".part", ".tmp", ".lock")):
                continue
            src = os.path.join(src_dir, fname)
            if os.path.islink(src) or not os.path.isfile(src):
                continue
            sz = os.path.getsize(src)
            if sz < min_bytes:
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
    print("[SYNC->DRIVE] 本地高速缓存中无新增未入库模型。", flush=True)
else:
    print(f"[SYNC->DRIVE] 共安全回写 {synced_count} 个新模型到 Google Drive。", flush=True)
PYEOF
