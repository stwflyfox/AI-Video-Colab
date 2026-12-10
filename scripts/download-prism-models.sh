#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: download verified Tencent Prism ComfyUI weights
# (t8star/Prism-Comfy, MIT) into Google Drive AI-Studio/models/ and sync example workflows.

AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
VERSIONS_JSON="${VERSIONS_JSON:-/content/ai-video-configs/versions.json}"
COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"

if [[ ! -d "${AI_STUDIO}/models" ]]; then
  echo "[ERROR] Drive models directory not found at ${AI_STUDIO}/models" >&2
  exit 2
fi

VENV_PY="${COMFY_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

echo "[INFO] Drive free space before Tencent Prism download:"
df -h "$AI_STUDIO"

"$VENV_PY" - "$VERSIONS_JSON" "${AI_STUDIO}/models" "${AI_STUDIO}/ComfyUI/manifests/prism-models-manifest.json" << 'PYEOF'
import hashlib
import json
import os
import shutil
import struct
import sys
from datetime import datetime, timezone
from huggingface_hub import HfApi, hf_hub_download

versions_path, models_root, manifest_path = sys.argv[1:4]

with open(versions_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

prism = cfg["prism_models"]
repo_id = prism["repo_id"]

api = HfApi()

def verify_safetensors(path, expected_size=None, min_bytes=0, expected_sha256=None):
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
        if expected_sha256:
            h = hashlib.sha256()
            with open(path, "rb") as fh:
                while True:
                    chunk = fh.read(8 * 1024 * 1024)
                    if not chunk:
                        break
                    h.update(chunk)
            actual = h.hexdigest()
            if actual != expected_sha256:
                return False, f"sha256 mismatch {actual} != {expected_sha256}"
        return True, "ok"
    except Exception as e:
        return False, f"safetensors check failed: {e}"

stage_dir = "/content/model-cache/hf_staging_prism"
os.makedirs(stage_dir, exist_ok=True)
os.makedirs(os.path.dirname(manifest_path), exist_ok=True)

def sync_repo_files(src_repo_id, files_map, revision=None):
    info = api.model_info(repo_id=src_repo_id, revision=revision, files_metadata=True)
    remote_sizes = {s.rfilename: s.size for s in info.siblings}
    entries = []
    for key, item in files_map.items():
        if not item.get("required", True):
            continue
        rfilename = item["rfilename"]
        subdir = item["target_subdir"]
        expected_size = remote_sizes.get(rfilename)
        min_bytes = item.get("min_bytes", 0)
        expected_sha = item.get("sha256")
        dest_dir = os.path.join(models_root, subdir)
        os.makedirs(dest_dir, exist_ok=True)
        dest_path = os.path.join(dest_dir, os.path.basename(rfilename))

        valid, reason = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes, expected_sha256=expected_sha)
        if valid:
            print(f"[SKIP] Already valid on Drive: {dest_path} ({os.path.getsize(dest_path)} bytes)", flush=True)
            entries.append({"key": key, "repo_id": src_repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_EXISTING"})
            continue

        print(f"[DOWNLOAD] {src_repo_id}/{rfilename} -> {dest_path} (reason: {reason})", flush=True)
        drive_free = shutil.disk_usage(models_root).free
        if expected_size and drive_free < expected_size + 2 * 1024**3:
            raise RuntimeError(f"Insufficient Drive space: free={drive_free}, needed={expected_size}")

        os.environ["HF_HUB_ENABLE_HF_TRANSFER"] = "1"
        dl_kwargs = {"repo_id": src_repo_id, "filename": rfilename, "local_dir": stage_dir}
        if revision:
            dl_kwargs["revision"] = revision
        tmp_path = hf_hub_download(**dl_kwargs)
        ok, chk_msg = verify_safetensors(tmp_path, expected_size=expected_size, min_bytes=min_bytes, expected_sha256=expected_sha)
        if not ok:
            raise RuntimeError(f"Downloaded file failed verification ({rfilename}): {chk_msg}")

        part_dest = dest_path + ".part"
        shutil.copy2(tmp_path, part_dest)
        os.replace(part_dest, dest_path)
        try:
            os.remove(tmp_path)
        except OSError:
            pass

        ok2, chk2 = verify_safetensors(dest_path, expected_size=expected_size, min_bytes=min_bytes, expected_sha256=expected_sha)
        if not ok2:
            raise RuntimeError(f"Drive destination verification failed ({dest_path}): {chk2}")

        entries.append({"key": key, "repo_id": src_repo_id, "rfilename": rfilename, "path": dest_path, "size": os.path.getsize(dest_path), "status": "VERIFIED_DOWNLOADED"})
    return entries

manifest_entries = sync_repo_files(repo_id, prism["files"])
distill = prism.get("distill_loras")
if distill and distill.get("files"):
    manifest_entries.extend(
        sync_repo_files(distill["repo_id"], distill["files"], revision=distill.get("revision"))
    )

manifest = {
    "updated_at": datetime.now(timezone.utc).isoformat(),
    "repo_id": repo_id,
    "profile": prism["default_profile"],
    "files": manifest_entries,
}
with open(manifest_path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)
print("[INFO] Wrote Prism manifest:", manifest_path)
PYEOF

# Sync official Prism ComfyUI example workflows & reference image into Drive (preserve existing files)
PRISM_EXAMPLES="${COMFY_DIR}/custom_nodes/Comfyui-Prism-T8/examples"
if [[ -d "$PRISM_EXAMPLES" ]]; then
  WF_DEST="${AI_STUDIO}/ComfyUI/user/default/workflows/Prism"
  mkdir -p "$WF_DEST" "${AI_STUDIO}/assets"
  shopt -s nullglob
  for wf in "${PRISM_EXAMPLES}"/0[1-9]_*.json; do
    base_wf="$(basename "$wf")"
    if [[ ! -f "${WF_DEST}/${base_wf}" ]]; then
      "$VENV_PY" - "$wf" "${WF_DEST}/${base_wf}" << 'PYEOF'
import json
import os
import re
import sys

src_path, dst_path = sys.argv[1:3]
stem = os.path.splitext(os.path.basename(dst_path))[0]
with open(src_path, "r", encoding="utf-8") as f:
    data = json.load(f)
for node in data.get("nodes", []):
    ntype = node.get("type")
    wv = node.get("widgets_values")
    if ntype == "PrismSaveVideo" and isinstance(wv, list) and len(wv) >= 2:
        wv[1] = f"video/Prism_{stem}"
    elif ntype == "PrismSparseOptions" and isinstance(wv, list) and len(wv) >= 5:
        wv[0] = False
        wv[2] = "fixed"
        if isinstance(wv[4], str):
            wv[4] = re.sub(r'"enable_bsa_v2a"\s*:\s*true', '"enable_bsa_v2a": false', wv[4])
    elif ntype == "PrismNativeSampler" and isinstance(wv, list) and len(wv) >= 17:
        if stem.startswith("04_"):
            wv[4], wv[5], wv[6], wv[8] = 1280, 720, 121, 30
        elif stem.startswith("05_"):
            wv[4], wv[5], wv[6], wv[8] = 848, 480, 49, 25
        else:
            wv[4], wv[5], wv[6], wv[8] = 832, 480, 81, 25
        wv[14] = "none"
        wv[16] = "kitchen"
    elif ntype == "PrismAcceleratedSampler" and isinstance(wv, list) and len(wv) >= 12:
        wv[10] = 72.0
        wv[11] = 96.0
with open(dst_path, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
PYEOF
      echo "[WORKFLOW] Synced ${base_wf} -> ${WF_DEST}/ (output -> video/Prism_${base_wf%.json})"
    fi
  done
  shopt -u nullglob
  if [[ -f "${PRISM_EXAMPLES}/prism_official_case5.png" ]] && [[ ! -f "${AI_STUDIO}/assets/prism_official_case5.png" ]]; then
    cp -f "${PRISM_EXAMPLES}/prism_official_case5.png" "${AI_STUDIO}/assets/prism_official_case5.png"
    echo "[ASSET] Synced prism_official_case5.png -> ${AI_STUDIO}/assets/"
  fi
fi
