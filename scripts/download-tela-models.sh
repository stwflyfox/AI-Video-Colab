#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: verify/download MiniMax H3 weights for Tela-H3-Studio
# by GPU tier (L4 -> INT4, G4 -> INT8) into shared Google Drive AI-Studio/models/,
# skipping any valid files already on Drive.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
VERSIONS_JSON="${VERSIONS_JSON:-/content/tela-configs/tela-versions.json}"
INCLUDE_OPTIONAL="${INCLUDE_OPTIONAL:-false}"
H3_LICENSE_ACCEPTED="${H3_LICENSE_ACCEPTED:-false}"
MODEL_TIER="${MODEL_TIER:-auto}"

if [[ "$H3_LICENSE_ACCEPTED" != "true" ]]; then
  echo "[ERROR] H3_LICENSE_ACCEPTED!=true. Refusing to download MiniMax H3 weights." >&2
  exit 3
fi

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[ERROR] Drive models directory not found at ${AI_STUDIO}/models" >&2
  exit 2
fi

VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

echo "[INFO] Drive free space before Tela H3 model check:"
df -h "$AI_STUDIO"

"$VENV_PY" - "$VERSIONS_JSON" "${AI_STUDIO}/models" "${AI_STUDIO}/Tela-Studio/manifests/tela-models-manifest.json" "$INCLUDE_OPTIONAL" "$MODEL_TIER" << 'PYEOF'
import json
import os
import shutil
import struct
import subprocess
import sys
from datetime import datetime, timezone
from huggingface_hub import HfApi, hf_hub_download

versions_path, models_root, manifest_path, include_opt_str, requested_tier = sys.argv[1:6]
include_optional = include_opt_str.lower() == "true"

def detect_gpu_info():
    try:
        out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits"],
            text=True,
            timeout=5,
        ).strip().splitlines()[0]
        parts = [p.strip() for p in out.split(",")]
        return parts[0], int(float(parts[1]))
    except Exception:
        return "Unknown", 0

gpu_name, vram_mib = detect_gpu_info()
req_lower = (requested_tier or "auto").strip().lower()
if req_lower in ("g4", "int8"):
    active_tier = "g4"
elif req_lower in ("l4", "int4"):
    active_tier = "l4"
else:
    active_tier = "g4" if vram_mib >= 38000 else "l4"

precision_label = "INT8 (int8_convrot)" if active_tier == "g4" else "INT4 (W4A8)"
print(f"[MODEL TIER] GPU={gpu_name} ({vram_mib / 1024:.1f} GiB VRAM) -> {active_tier.upper()} / {precision_label}", flush=True)

with open(versions_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

models_cfg = cfg["models"]
api = HfApi()
repo_sizes_cache = {}

def get_remote_sizes(repo_id):
    if repo_id not in repo_sizes_cache:
        info = api.model_info(repo_id=repo_id, files_metadata=True)
        repo_sizes_cache[repo_id] = {s.rfilename: s.size for s in info.siblings}
    return repo_sizes_cache[repo_id]

def verify_safetensors(path, expected_size=None, min_bytes=0):
    if not os.path.isfile(path):
        return False, "missing"
    sz = os.path.getsize(path)
    if expected_size and sz != expected_size:
        return False, f"size mismatch {sz} != {expected_size}"
    if min_bytes and sz < min_bytes:
        return False, f"size {sz} < min_bytes {min_bytes}"
    try:
        with open(path, "rb") as fh:
            header_len = struct.unpack("<Q", fh.read(8))[0]
            if header_len <= 0 or header_len > 100_000_000:
                return False, f"invalid safetensors header length {header_len}"
            json.loads(fh.read(header_len).decode("utf-8"))
        return True, "ok"
    except Exception as e:
        return False, f"safetensors check failed: {e}"

stage_dir = "/content/model-cache/hf_staging_tela"
os.makedirs(stage_dir, exist_ok=True)
os.makedirs(os.path.dirname(manifest_path), exist_ok=True)

entries = []
for key, item in models_cfg.items():
    item_tier = str(item.get("tier", "all")).strip().lower()
    if item_tier not in ("all", active_tier):
        continue
    if not item.get("required", False) and not include_optional:
        continue
    repo_id = item["repo_id"]
    rfilename = item["rfilename"]
    subdir = item["target_subdir"]
    target_name = item.get("target_name") or os.path.basename(rfilename)
    min_bytes = item.get("min_bytes", 0)

    dest_dir = os.path.join(models_root, subdir)
    os.makedirs(dest_dir, exist_ok=True)
    dest_path = os.path.join(dest_dir, target_name)

    remote_sizes = get_remote_sizes(repo_id)
    expected_size = remote_sizes.get(rfilename)

    valid, reason = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes)
    if valid:
        print(f"[SKIP] Already valid on Drive: {dest_path} ({os.path.getsize(dest_path)} bytes)", flush=True)
        entries.append({"key": key, "repo_id": repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_EXISTING"})
        continue

    print(f"[DOWNLOAD] {repo_id}/{rfilename} -> {dest_path} (reason: {reason})", flush=True)
    drive_free = shutil.disk_usage(models_root).free
    if expected_size and drive_free < expected_size + 2 * 1024**3:
        raise RuntimeError(f"Insufficient Drive space: free={drive_free}, needed={expected_size}")

    tmp_path = hf_hub_download(repo_id=repo_id, filename=rfilename, local_dir=stage_dir)
    ok, chk_msg = verify_safetensors(tmp_path, expected_size=expected_size, min_bytes=min_bytes)
    if not ok:
        raise RuntimeError(f"Downloaded file failed verification ({rfilename}): {chk_msg}")

    part_dest = dest_path + ".part"
    shutil.copy2(tmp_path, part_dest)
    os.replace(part_dest, dest_path)
    try:
        os.remove(tmp_path)
    except OSError:
        pass

    ok2, chk2 = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes)
    if not ok2:
        raise RuntimeError(f"Drive destination verification failed ({dest_path}): {chk2}")

    entries.append({"key": key, "repo_id": repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_DOWNLOADED"})

manifest = {
    "updated_at": datetime.now(timezone.utc).isoformat(),
    "target": f"tela-h3-studio-{active_tier}",
    "gpu": gpu_name,
    "tier": active_tier,
    "precision": "int8" if active_tier == "g4" else "int4",
    "files": entries,
}
with open(manifest_path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)
print("[INFO] Wrote Tela models manifest:", manifest_path)
PYEOF
