#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: warm core Tela H3 weights from Google Drive
# into shared fast local SSD (/content/model-cache/models) by GPU tier (L4=INT4, G4=INT8),
# and build a GPU-tier-filtered symlink view (/content/tela-model-cache) for Tela-H3-Studio
# without duplicating SSD files or interfering with ComfyUI's shared model cache.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
CACHE_ROOT="${CACHE_ROOT:-/content/model-cache/models}"
TELA_VIEW_ROOT="${TELA_VIEW_ROOT:-/content/tela-model-cache}"
CACHE_REF2VA="${CACHE_REF2VA:-false}"
NO_COPY="${NO_COPY:-false}"
MIN_FREE_BUFFER_GB="${MIN_FREE_BUFFER_GB:-20}"

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[WARN] Drive models directory not found; skipping Tela cache warm-up."
  exit 0
fi

VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$AI_STUDIO" "$TELA_DIR" "$CACHE_ROOT" "$TELA_VIEW_ROOT" "$CACHE_REF2VA" "$NO_COPY" "$MIN_FREE_BUFFER_GB" << 'PYEOF'
import json
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

ai_studio, tela_dir, cache_root, tela_view_root, cache_ref2va_str, no_copy_str, buffer_gb_str = sys.argv[1:8]
cache_ref2va = cache_ref2va_str.lower() == "true"
no_copy = no_copy_str.lower() == "true"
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
qwen_int8 = "text_encoders/qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
qwen_int4 = "text_encoders/qwen3vl_32b_minimax_h3_int4.safetensors"

has_fl2va_int8 = os.path.isfile(os.path.join(drive_models, fl2va_int8))
has_fl2va_int4 = os.path.isfile(os.path.join(drive_models, fl2va_int4))
has_ref2va_int8 = os.path.isfile(os.path.join(drive_models, ref2va_int8))
has_ref2va_int4 = os.path.isfile(os.path.join(drive_models, ref2va_int4))
has_qwen_int8 = os.path.isfile(os.path.join(drive_models, qwen_int8))
has_qwen_int4 = os.path.isfile(os.path.join(drive_models, qwen_int4))

if use_high_precision:
    fl2va_rel = fl2va_int8 if has_fl2va_int8 else fl2va_int4
    ref2va_rel = ref2va_int8 if has_ref2va_int8 else ref2va_int4
    qwen_rel = qwen_int8 if has_qwen_int8 else qwen_int4
    tier_label = "G4 高精度档 (INT8)"
else:
    fl2va_rel = fl2va_int4 if has_fl2va_int4 else fl2va_int8
    ref2va_rel = ref2va_int4 if has_ref2va_int4 else ref2va_int8
    qwen_rel = qwen_int4 if has_qwen_int4 else qwen_int8
    tier_label = "L4 轻量档 (INT4)"

print(
    f"[CACHE TIER] GPU={gpu_name} ({vram_mib / 1024:.1f} GiB VRAM) -> {tier_label} | "
    f"DiT={os.path.basename(fl2va_rel)} | TE={os.path.basename(qwen_rel)}",
    flush=True,
)

hot_rel_paths = [
    qwen_rel,
    fl2va_rel,
    "vae/minimax_h3_video_vae_int8_convrot.safetensors",
    "vae/minimax_h3_audio_vae_fp32.safetensors",
    "vae/ostris_h3_image_vae_fp16.safetensors",
    "loras/pika_h3_flex_ref2va_v1_bf16.safetensors",
]
if use_high_precision and not skip_blackwell_nvfp4:
    hot_rel_paths.extend([
        "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
        "diffusion_models/minimax-h3-ref2va-nvfp4.safetensors",
    ])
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

all_model_subdirs = (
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
valid_model_exts = (".safetensors", ".pt", ".pth", ".bin", ".gguf", ".ckpt", ".refmod")

for sub in all_model_subdirs:
    os.makedirs(os.path.join(cache_root, sub), exist_ok=True)
    os.makedirs(os.path.join(tela_view_root, sub), exist_ok=True)

to_copy = []
needed_bytes = 0
cached_ok = 0

if not no_copy:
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

    disk_free = shutil.disk_usage(cache_root).free
    if to_copy:
        if disk_free < needed_bytes + buffer_bytes:
            print(
                f"[CACHE WARN] Insufficient local SSD space "
                f"(free={disk_free / (1024**3):.1f} GiB, need={(needed_bytes + buffer_bytes) / (1024**3):.1f} GiB); "
                f"falling back to direct Drive symlinks.",
                flush=True,
            )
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
else:
    print("[CACHE INFO] NO_COPY=true -> 跳过本地 SSD 拷贝，直接构建分档模型视图。", flush=True)

def should_expose_in_tela_view(sub, fname):
    low = fname.lower()
    if skip_blackwell_nvfp4 and "nvfp4" in low:
        return False, f"Blackwell-only NVFP4 on sm_{cc_str.replace('.', '')}"
    if sub == "text_encoders":
        if use_high_precision:
            # G4 (Blackwell sm_120): expose both INT8 and NVFP4; hide INT4
            if has_qwen_int8 and "int4" in low:
                return False, "G4 tier uses INT8/NVFP4 text encoder"
        else:
            # L4: enforce INT4 when available (hide 25GiB INT8 & NVFP4 to avoid 24GB VRAM OOM)
            if has_qwen_int4 and ("int8" in low or "nvfp4" in low):
                return False, "L4 tier uses INT4 text encoder"
    elif sub == "diffusion_models":
        if use_high_precision:
            # G4 (Blackwell sm_120): expose both INT8 and NVFP4; hide INT4
            if has_fl2va_int8 and "fl2va" in low and "int4" in low:
                return False, "G4 tier uses INT8/NVFP4 FL2VA DiT"
            if has_ref2va_int8 and "ref2va" in low and "int4" in low:
                return False, "G4 tier uses INT8/NVFP4 Ref2VA DiT"
        else:
            # L4: enforce INT4 DiT for fl2va/ref2va when available
            if has_fl2va_int4 and "fl2va" in low and ("int8" in low or "nvfp4" in low):
                return False, "L4 tier uses INT4 FL2VA DiT"
            if has_ref2va_int4 and "ref2va" in low and ("int8" in low or "nvfp4" in low):
                return False, "L4 tier uses INT4 Ref2VA DiT"
    return True, ""

# Build GPU-tier-filtered symlink view in TELA_VIEW_ROOT (/content/tela-model-cache)
# pointing to local SSD copies in CACHE_ROOT when valid, else Drive directly.
for sub in all_model_subdirs:
    sdir = os.path.join(drive_models, sub)
    cdir = os.path.join(cache_root, sub)
    vdir = os.path.join(tela_view_root, sub)
    os.makedirs(vdir, exist_ok=True)

    desired_links = {}
    if os.path.isdir(sdir):
        for fname in sorted(os.listdir(sdir)):
            low = fname.lower()
            if fname.startswith(".") or low.endswith((".part", ".tmp", ".lock")) or not low.endswith(valid_model_exts):
                continue
            drive_src = os.path.join(sdir, fname)
            if not os.path.isfile(drive_src):
                continue
            ok, reason = should_expose_in_tela_view(sub, fname)
            if not ok:
                print(f"[TELA VIEW HIDE] {sub}/{fname} ({reason})", flush=True)
                continue
            ssd_src = os.path.join(cdir, fname)
            if os.path.isfile(ssd_src) and not os.path.islink(ssd_src) and os.path.getsize(ssd_src) == os.path.getsize(drive_src):
                desired_links[fname] = ssd_src
            else:
                desired_links[fname] = drive_src

    # Remove stale symlinks no longer in desired_links (never delete real non-symlink files)
    for existing in list(os.listdir(vdir)):
        epath = os.path.join(vdir, existing)
        if os.path.islink(epath) and existing not in desired_links:
            os.unlink(epath)

    # Create or update symlinks
    for fname, target in desired_links.items():
        dst = os.path.join(vdir, fname)
        if os.path.isfile(dst) and not os.path.islink(dst):
            continue
        if os.path.islink(dst):
            if os.readlink(dst) == target:
                continue
            os.unlink(dst)
        elif os.path.exists(dst):
            continue
        os.symlink(target, dst)

target_models_dir = tela_view_root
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
print(f"[CACHE CONFIG] Tela models_dir -> {target_models_dir} ({tier_label})", flush=True)
PYEOF
