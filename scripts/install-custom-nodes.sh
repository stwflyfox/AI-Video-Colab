#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install ComfyUI custom nodes in batches (core first, then extended)
# without letting any plugin downgrade core PyTorch/CUDA/ComfyUI dependencies.

COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
VERSIONS_JSON="${VERSIONS_JSON:-/content/ai-video-configs/versions.json}"
BATCH="${1:-all}" # core | extended | all

VENV_PY="${COMFY_DIR}/.venv/bin/python"
VENV_PIP="${COMFY_DIR}/.venv/bin/pip"
CUSTOM_NODES_DIR="${COMFY_DIR}/custom_nodes"
if mountpoint -q /content/drive 2>/dev/null || [[ -d "${AI_STUDIO}/ComfyUI" ]]; then
  MANIFEST_OUT="${AI_STUDIO}/ComfyUI/manifests/custom-nodes-manifest.json"
  mkdir -p "${AI_STUDIO}/ComfyUI/manifests"
else
  MANIFEST_OUT="/content/logs/custom-nodes-manifest.json"
  mkdir -p /content/logs
fi

mkdir -p "$CUSTOM_NODES_DIR"

if [[ ! -f "$VERSIONS_JSON" ]]; then
  echo "[ERROR] versions.json not found at $VERSIONS_JSON" >&2
  exit 1
fi

"$VENV_PY" - "$VERSIONS_JSON" "$CUSTOM_NODES_DIR" "$VENV_PIP" "$MANIFEST_OUT" "$BATCH" << 'PYEOF'
import json
import os
import subprocess
import sys
from datetime import datetime, timezone

versions_path, nodes_dir, pip_bin, manifest_out, batch = sys.argv[1:6]
with open(versions_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

groups = ["core", "extended"] if batch == "all" else [batch]
results = []

# Snapshot core package versions so plugins do not silently downgrade torch/transformers
def get_core_versions():
    out = subprocess.check_output([pip_bin, "list", "--format=json"], text=True)
    pkgs = {p["name"].lower(): p["version"] for p in json.loads(out)}
    return {k: pkgs.get(k) for k in ("torch", "torchvision", "torchaudio", "safetensors", "transformers", "comfy-kitchen", "comfy-aimdo")}

before_core = get_core_versions()
constraints_file = "/tmp/comfy_core_constraints.txt"
with open(constraints_file, "w", encoding="utf-8") as cf:
    for pkg, ver in before_core.items():
        if ver:
            # Strip local version tag like +cu132 for pip constraint compatibility
            clean_ver = ver.split("+")[0]
            cf.write(f"{pkg}=={clean_ver}\n")

for group in groups:
    for item in cfg.get("custom_nodes", {}).get(group, []):
        name = item["name"]
        repo = item["repo"]
        branch = item.get("branch", "main")
        target = os.path.join(nodes_dir, name)
        entry = {
            "name": name,
            "group": group,
            "repo": repo,
            "branch": branch,
            "status": "FAILED",
            "commit": None,
            "error": None,
        }
        try:
            if not os.path.isdir(os.path.join(target, ".git")):
                subprocess.run(["git", "clone", "--depth", "1", "-b", branch, repo, target], check=True)
            else:
                subprocess.run(["git", "-C", target, "fetch", "--depth", "1", "origin", branch], check=True)
                subprocess.run(["git", "-C", target, "checkout", branch], check=True)
                subprocess.run(["git", "-C", target, "pull", "--ff-only", "origin", branch], check=True)

            commit = subprocess.check_output(["git", "-C", target, "rev-parse", "HEAD"], text=True).strip()
            entry["commit"] = commit

            req = os.path.join(target, "requirements.txt")
            if os.path.isfile(req):
                # Install requirements without downgrading core torch/transformers/comfy packages
                subprocess.run([pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", constraints_file, "-r", req], check=True)

            entry["status"] = "INSTALLED"
        except Exception as e:
            entry["error"] = str(e)
            if group == "extended":
                entry["status"] = "DEFERRED"
        results.append(entry)

after_core = get_core_versions()
manifest = {
    "updated_at": datetime.now(timezone.utc).isoformat(),
    "core_packages_before": before_core,
    "core_packages_after": after_core,
    "nodes": results,
}
with open(manifest_out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)

print(json.dumps(manifest, indent=2, ensure_ascii=False))
failed_core = [r for r in results if r["group"] == "core" and r["status"] != "INSTALLED"]
if failed_core:
    sys.exit(1)
PYEOF
