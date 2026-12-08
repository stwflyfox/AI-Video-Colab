#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: selectively warm core MiniMax H3 weights
# from Google Drive into fast local SSD (/content/model-cache/) when disk space allows.
# Drive remains the sole authoritative copy; local cache can be deleted safely anytime.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
CACHE_ROOT="${CACHE_ROOT:-/content/model-cache}"
COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
CACHE_REF2VA="${CACHE_REF2VA:-false}"
MIN_FREE_BUFFER_GB="${MIN_FREE_BUFFER_GB:-25}"

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[WARN] Drive models directory not found at ${AI_STUDIO}/models; skipping local cache warm-up."
  exit 0
fi

VENV_PY="${COMFY_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$AI_STUDIO" "$CACHE_ROOT" "$COMFY_DIR" "$CACHE_REF2VA" "$MIN_FREE_BUFFER_GB" << 'PYEOF'
import json
import os
import shutil
import struct
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

ai_studio, cache_root, comfy_dir, cache_ref2va_str, buffer_gb_str = sys.argv[1:6]
cache_ref2va = cache_ref2va_str.lower() == "true"
buffer_bytes = int(buffer_gb_str) * (1024 ** 3)

core_rel_paths = [
    "diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors",
    "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
    "vae/minimax_h3_video_vae_int8_convrot.safetensors",
    "vae/minimax_h3_audio_vae_fp32.safetensors",
]
if cache_ref2va:
    core_rel_paths.append("diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors")

def verify_safetensors(path, expected_size):
    if not os.path.isfile(path) or os.path.islink(path):
        return False
    if os.path.getsize(path) != expected_size:
        return False
    try:
        with open(path, "rb") as fh:
            header_len = struct.unpack("<Q", fh.read(8))[0]
            if header_len <= 0 or header_len > 100_000_000:
                return False
            json.loads(fh.read(header_len).decode("utf-8"))
        return True
    except Exception:
        return False

to_copy = []
cached_count = 0
needed_bytes = 0

for rel in core_rel_paths:
    src = os.path.join(ai_studio, "models", rel)
    dst = os.path.join(cache_root, "models", rel)
    if not os.path.isfile(src):
        print(f"[CACHE SKIP] Not found on Drive: {rel}", flush=True)
        continue
    src_size = os.path.getsize(src)
    if verify_safetensors(dst, src_size):
        print(f"[CACHE HIT] {rel} ({src_size / (1024**3):.2f} GiB)", flush=True)
        cached_count += 1
    else:
        to_copy.append((rel, src, dst, src_size))
        needed_bytes += src_size

os.makedirs("/content/model-cache/models", exist_ok=True)
disk_free = shutil.disk_usage("/content").free

if to_copy:
    if disk_free < needed_bytes + buffer_bytes:
        print(
            f"[CACHE WARN] Insufficient local SSD free space "
            f"(free={disk_free / (1024**3):.1f} GiB, need={(needed_bytes + buffer_bytes) / (1024**3):.1f} GiB); "
            f"using Drive directly.",
            flush=True,
        )
    else:
        print(
            f"[CACHE WARM] Copying {len(to_copy)} core weight(s) ({needed_bytes / (1024**3):.2f} GiB) "
            f"from Drive to {cache_root}/models/ ...",
            flush=True,
        )

        progress_lock = threading.Lock()
        total_copied = 0

        def copy_one(item):
            global total_copied
            rel, src, dst, src_size = item
            name = os.path.basename(rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            part = dst + ".part"
            file_start = time.monotonic()
            last_report = file_start
            file_copied = 0
            last_reported_bytes = 0
            print(f"[CACHE START] {name} ({src_size / (1024**3):.2f} GiB)", flush=True)
            try:
                with open(src, "rb") as fsrc, open(part, "wb") as fdst:
                    while True:
                        buf = fsrc.read(8 * 1024 * 1024)
                        if not buf:
                            break
                        fdst.write(buf)
                        n = len(buf)
                        file_copied += n
                        with progress_lock:
                            total_copied += n
                            overall_copied = total_copied
                        now = time.monotonic()
                        if now - last_report >= 5.0:
                            dt = now - last_report
                            speed_mib = (file_copied - last_reported_bytes) / (1024 ** 2) / dt
                            f_pct = (file_copied * 100.0 / src_size) if src_size else 100.0
                            t_pct = (overall_copied * 100.0 / needed_bytes) if needed_bytes else 100.0
                            print(
                                f"[CACHE PROGRESS] {name}: {file_copied / (1024**3):.2f}/{src_size / (1024**3):.2f} GiB "
                                f"({f_pct:.1f}%) | {speed_mib:.1f} MiB/s | "
                                f"总进度 {overall_copied / (1024**3):.2f}/{needed_bytes / (1024**3):.2f} GiB ({t_pct:.1f}%)",
                                flush=True,
                            )
                            last_report = now
                            last_reported_bytes = file_copied
                if not verify_safetensors(part, src_size):
                    raise RuntimeError(f"Cached file verification failed for {rel}")
                os.replace(part, dst)
                elapsed = max(0.01, time.monotonic() - file_start)
                avg_mib = (src_size / (1024 ** 2)) / elapsed
                return rel, src_size, elapsed, avg_mib
            except Exception:
                try:
                    if os.path.exists(part):
                        os.remove(part)
                except OSError:
                    pass
                raise

        with ThreadPoolExecutor(max_workers=2) as pool:
            futs = [pool.submit(copy_one, item) for item in to_copy]
            for fut in as_completed(futs):
                rel, sz, elapsed, avg_mib = fut.result()
                cached_count += 1
                print(
                    f"[CACHE READY] {rel} ({sz / (1024**3):.2f} GiB, 耗时 {elapsed:.1f}s, 均速 {avg_mib:.1f} MiB/s)",
                    flush=True,
                )

extra_yaml = os.path.join(comfy_dir, "extra_model_paths.yaml")
if cached_count > 0 and os.path.isfile(extra_yaml):
    with open(extra_yaml, "r", encoding="utf-8") as f:
        content = f.read()
    if "local_model_cache:" not in content:
        # Append with is_default: true so folder_paths.add_model_folder_path inserts it at index 0
        # ahead of ai_studio_drive while keeping all other Drive models discoverable.
        block = (
            "\nlocal_model_cache:\n"
            f"    base_path: {cache_root}/\n"
            "    is_default: true\n"
            "    diffusion_models: models/diffusion_models/\n"
            "    text_encoders: models/text_encoders/\n"
            "    vae: models/vae/\n"
        )
        with open(extra_yaml, "w", encoding="utf-8") as f:
            f.write(content.rstrip() + "\n" + block)
        print("[CACHE CONFIG] Enabled local_model_cache priority in /content/ComfyUI/extra_model_paths.yaml", flush=True)
PYEOF
