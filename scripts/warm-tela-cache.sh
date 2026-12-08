#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: warm core L4 Tela H3 weights from Google Drive
# into fast local SSD (/content/tela-model-cache/) and symlink all other Drive models
# so Tela-H3-Studio sees 100% of models in one directory.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
CACHE_ROOT="${CACHE_ROOT:-/content/model-cache/models}"
CACHE_REF2VA="${CACHE_REF2VA:-false}"
MIN_FREE_BUFFER_GB="${MIN_FREE_BUFFER_GB:-20}"

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[WARN] Drive models directory not found; skipping Tela cache warm-up."
  exit 0
fi

VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$AI_STUDIO" "$TELA_DIR" "$CACHE_ROOT" "$CACHE_REF2VA" "$MIN_FREE_BUFFER_GB" << 'PYEOF'
import json
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

ai_studio, tela_dir, cache_root, cache_ref2va_str, buffer_gb_str = sys.argv[1:6]
cache_ref2va = cache_ref2va_str.lower() == "true"
buffer_bytes = int(buffer_gb_str) * (1024 ** 3)
drive_models = os.path.join(ai_studio, "models")

def detect_gpu_info():
    for query in ("name,memory.total,compute_cap", "name,memory.total"):
        try:
            out = subprocess.check_output(
                ["nvidia-smi", f"--query-gpu={query}", "--format=csv,noheader,nounits"],
                text=True,
                timeout=5,
            ).strip().splitlines()[0]
            parts = [p.strip() for p in out.split(",")]
            name = parts[0]
            vram = int(float(parts[1]))
            cc_str = parts[2] if len(parts) > 2 else "0"
            cc_major = int(float(cc_str.split(".")[0])) if cc_str else 0
            return name, vram, cc_major, cc_str
        except Exception:
            continue
    return "Unknown", 0, 0, "0"

gpu_name, vram_mib, cc_major, cc_str = detect_gpu_info()
use_high_precision = vram_mib >= 38000
skip_blackwell_nvfp4 = (0 < cc_major < 12)

fl2va_int8 = "diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors"
fl2va_int4 = "diffusion_models/minimax-h3-fl2va-int4.safetensors"
ref2va_int8 = "diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors"
ref2va_int4 = "diffusion_models/minimax-h3-ref2va-int4.safetensors"

if use_high_precision and os.path.isfile(os.path.join(drive_models, fl2va_int8)):
    fl2va_rel = fl2va_int8
    ref2va_rel = ref2va_int8 if os.path.isfile(os.path.join(drive_models, ref2va_int8)) else ref2va_int4
    tier_label = "高精度档 (int8_convrot)"
else:
    fl2va_rel = fl2va_int4
    ref2va_rel = ref2va_int4
    tier_label = "轻量档 (INT4)"

qwen_int4 = "text_encoders/qwen3vl_32b_minimax_h3_int4.safetensors"
qwen_int8 = "text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
if not use_high_precision and os.path.isfile(os.path.join(drive_models, qwen_int4)):
    qwen_rel = qwen_int4
elif os.path.isfile(os.path.join(drive_models, qwen_int8)):
    qwen_rel = qwen_int8
elif os.path.isfile(os.path.join(drive_models, qwen_int4)):
    qwen_rel = qwen_int4
else:
    qwen_rel = qwen_int8

print(f"[CACHE TIER] GPU={gpu_name} ({vram_mib / 1024:.1f} GiB VRAM) -> {tier_label} | TE={os.path.basename(qwen_rel)}", flush=True)

hot_rel_paths = [
    qwen_rel,
    fl2va_rel,
    "vae/minimax_h3_video_vae_int8_convrot.safetensors",
    "vae/minimax_h3_audio_vae_fp32.safetensors",
]
if cache_ref2va:
    hot_rel_paths.append(ref2va_rel)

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

for sub in ("diffusion_models", "text_encoders", "vae", "loras"):
    os.makedirs(os.path.join(cache_root, sub), exist_ok=True)

to_copy = []
needed_bytes = 0
cached_ok = 0

for rel in hot_rel_paths:
    src = os.path.join(drive_models, rel)
    dst = os.path.join(cache_root, rel)
    if not os.path.isfile(src):
        print(f"[CACHE SKIP] Missing on Drive: {rel}", flush=True)
        continue
    src_size = os.path.getsize(src)
    if verify_safetensors(dst, src_size):
        print(f"[CACHE HIT] {rel} ({src_size / (1024**3):.2f} GiB)", flush=True)
        cached_ok += 1
    else:
        to_copy.append((rel, src, dst, src_size))
        needed_bytes += src_size

use_cache_dir = True
disk_free = shutil.disk_usage("/content").free
if to_copy:
    if disk_free < needed_bytes + buffer_bytes:
        print(
            f"[CACHE WARN] Insufficient local SSD space "
            f"(free={disk_free / (1024**3):.1f} GiB, need={(needed_bytes + buffer_bytes) / (1024**3):.1f} GiB); "
            f"falling back to direct Drive models.",
            flush=True,
        )
        use_cache_dir = (cached_ok > 0)
    else:
        print(
            f"[CACHE WARM] Copying {len(to_copy)} core Tela model(s) ({needed_bytes / (1024**3):.2f} GiB) "
            f"to {cache_root} ...",
            flush=True,
        )

        progress_lock = threading.Lock()
        total_copied = 0

        def copy_one(item):
            global total_copied
            rel, src, dst, src_size = item
            name = os.path.basename(rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.islink(dst):
                os.unlink(dst)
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
            for fut in as_completed([pool.submit(copy_one, i) for i in to_copy]):
                rel, sz, elapsed, avg_mib = fut.result()
                cached_ok += 1
                print(
                    f"[CACHE READY] {rel} ({sz / (1024**3):.2f} GiB, 耗时 {elapsed:.1f}s, 均速 {avg_mib:.1f} MiB/s)",
                    flush=True,
                )

# Symlink all remaining Drive models (e.g. ref2va, int8, image, loras) into cache_root
if use_cache_dir:
    for sub in ("diffusion_models", "text_encoders", "vae", "loras"):
        sdir = os.path.join(drive_models, sub)
        ddir = os.path.join(cache_root, sub)
        if not os.path.isdir(sdir):
            continue
        for fname in os.listdir(sdir):
            if not fname.endswith(".safetensors"):
                continue
            src = os.path.join(sdir, fname)
            dst = os.path.join(ddir, fname)
            if skip_blackwell_nvfp4 and "nvfp4" in fname.lower():
                if os.path.islink(dst):
                    os.unlink(dst)
                print(f"[CACHE SKIP-ARCH] Skip Blackwell-only NVFP4 on sm_{cc_str.replace('.', '')}: {sub}/{fname}", flush=True)
                continue
            if os.path.isfile(dst) and not os.path.islink(dst):
                continue
            if os.path.islink(dst):
                if os.readlink(dst) == src:
                    continue
                os.unlink(dst)
            elif os.path.exists(dst):
                continue
            os.symlink(src, dst)

target_models_dir = cache_root if use_cache_dir else drive_models
cfg_path = os.path.join(tela_dir, "studio_config.json")
cfg = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception:
        cfg = {}
cfg["models_dir"] = target_models_dir
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
print(f"[CACHE CONFIG] Tela models_dir -> {target_models_dir}", flush=True)
PYEOF
