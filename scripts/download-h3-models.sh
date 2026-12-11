#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: download verified MiniMax H3 weights into Google Drive AI-Studio/models/
# Checks license flag, Drive free capacity, existing valid files (skip re-download), atomic temp staging,
# and writes models manifest to Drive.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
VERSIONS_JSON="${VERSIONS_JSON:-/content/ai-video-configs/versions.json}"
COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
INCLUDE_OPTIONAL="${INCLUDE_OPTIONAL:-false}"
H3_LICENSE_ACCEPTED="${H3_LICENSE_ACCEPTED:-false}"

if [[ "$H3_LICENSE_ACCEPTED" != "true" ]]; then
  echo "[ERROR] H3_LICENSE_ACCEPTED!=true. Refusing to download MiniMax H3 weights without license & territory verification." >&2
  exit 3
fi

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[ERROR] Drive models directory not found at ${AI_STUDIO}/models" >&2
  exit 2
fi

VENV_PY="${COMFY_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

echo "[INFO] Drive free space before H3 download:"
df -h "$AI_STUDIO"

"$VENV_PY" - "$VERSIONS_JSON" "${AI_STUDIO}/models" "${AI_STUDIO}/ComfyUI/manifests/h3-models-manifest.json" "$INCLUDE_OPTIONAL" << 'PYEOF'
import json
import os
import shutil
import struct
import sys
from datetime import datetime, timezone
from huggingface_hub import HfApi, hf_hub_download

versions_path, models_root, manifest_path, include_opt_str = sys.argv[1:5]
include_optional = include_opt_str.lower() == "true"

with open(versions_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

h3 = cfg["h3_models"]
repo_id = h3["repo_id"]

api = HfApi()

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
            header_raw = fh.read(header_len)
            json.loads(header_raw.decode("utf-8"))
        return True, "ok"
    except Exception as e:
        return False, f"safetensors check failed: {e}"

stage_dir = "/content/model-cache/hf_staging"
os.makedirs(stage_dir, exist_ok=True)
os.makedirs(os.path.dirname(manifest_path), exist_ok=True)

def sync_repo_files(src_repo_id, files_map):
    info = api.model_info(repo_id=src_repo_id, files_metadata=True)
    remote_sizes = {s.rfilename: s.size for s in info.siblings}
    entries = []
    for key, item in files_map.items():
        if not item.get("required", False) and not include_optional:
            continue
        rfilename = item["rfilename"]
        subdir = item["target_subdir"]
        expected_size = remote_sizes.get(rfilename)
        min_bytes = item.get("min_bytes", 0)
        dest_dir = os.path.join(models_root, subdir)
        os.makedirs(dest_dir, exist_ok=True)
        dest_path = os.path.join(dest_dir, os.path.basename(rfilename))

        valid, reason = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes)
        if valid:
            print(f"[SKIP] Already valid on Drive: {dest_path} ({os.path.getsize(dest_path)} bytes)", flush=True)
            entries.append({"key": key, "repo_id": src_repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_EXISTING"})
            continue

        print(f"[DOWNLOAD] {src_repo_id}/{rfilename} -> {dest_path} (reason: {reason})", flush=True)
        # Check local disk + Drive free space before downloading
        drive_free = shutil.disk_usage(models_root).free
        if expected_size and drive_free < expected_size + 2 * 1024**3:
            raise RuntimeError(f"Insufficient Drive space: free={drive_free}, needed={expected_size}")

        os.environ["HF_HUB_ENABLE_HF_TRANSFER"] = "1"
        tmp_path = hf_hub_download(
            repo_id=src_repo_id,
            filename=rfilename,
            local_dir=stage_dir,
        )
        ok, chk_msg = verify_safetensors(tmp_path, expected_size=expected_size, min_bytes=min_bytes)
        if not ok:
            raise RuntimeError(f"Downloaded file failed verification ({rfilename}): {chk_msg}")

        part_dest = dest_path + ".part"
        shutil.copy2(tmp_path, part_dest)
        os.replace(part_dest, dest_path)
        # Remove staging copy on local SSD after verified copy to Drive
        try:
            os.remove(tmp_path)
        except OSError:
            pass

        ok2, chk2 = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes)
        if not ok2:
            raise RuntimeError(f"Drive destination verification failed ({dest_path}): {chk2}")

        entries.append({"key": key, "repo_id": src_repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_DOWNLOADED"})
    return entries

manifest_entries = sync_repo_files(repo_id, h3["files"])
cn_prep = h3.get("controlnet_preprocessors")
if cn_prep and cn_prep.get("files"):
    manifest_entries.extend(sync_repo_files(cn_prep["repo_id"], cn_prep["files"]))

manifest = {
    "updated_at": datetime.now(timezone.utc).isoformat(),
    "repo_id": repo_id,
    "profile": h3["default_profile"],
    "files": manifest_entries,
}
with open(manifest_path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)
print("[INFO] Wrote manifest:", manifest_path)
PYEOF

# Sync official ControlNet sample pose video if missing (non-fatal)
DEMO_POSE_VIDEO="${AI_STUDIO}/assets/dancer_field_pose.mp4"
if [[ ! -s "$DEMO_POSE_VIDEO" ]]; then
  mkdir -p "${AI_STUDIO}/assets"
  if curl -fsSL --connect-timeout 15 --max-time 120 \
    "https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/dancer_field_pose.mp4" \
    -o "${DEMO_POSE_VIDEO}.part"; then
    mv -f "${DEMO_POSE_VIDEO}.part" "$DEMO_POSE_VIDEO"
    echo "[ASSET] Synced dancer_field_pose.mp4 -> ${DEMO_POSE_VIDEO}"
  else
    rm -f "${DEMO_POSE_VIDEO}.part"
    echo "[WARN] Optional sample video dancer_field_pose.mp4 download skipped."
  fi
fi
