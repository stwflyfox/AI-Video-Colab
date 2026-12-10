#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install ComfyUI custom nodes in batches (core first, then extended)
# without letting any plugin downgrade core PyTorch/CUDA/ComfyUI dependencies.

COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
VERSIONS_JSON="${VERSIONS_JSON:-/content/ai-video-configs/versions.json}"
BATCH="${1:-all}" # core | extended | prism | all | comma-separated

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
import re
import subprocess
import sys
from datetime import datetime, timezone

versions_path, nodes_dir, pip_bin, manifest_out, batch = sys.argv[1:6]
with open(versions_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

groups = ["core", "extended"] if batch == "all" else [g.strip() for g in batch.split(",") if g.strip()]
results = []

# Snapshot core package versions so plugins do not silently downgrade torch/transformers/CUDA packages
def get_core_versions():
    out = subprocess.check_output([pip_bin, "list", "--format=json"], text=True)
    pkgs = {p["name"].lower().replace("_", "-"): p["version"] for p in json.loads(out)}
    return {
        k: pkgs.get(k)
        for k in (
            "torch",
            "torchvision",
            "torchaudio",
            "safetensors",
            "transformers",
            "huggingface-hub",
            "tokenizers",
            "protobuf",
            "diffusers",
            "comfy-kitchen",
            "comfy-aimdo",
        )
    }

before_core = get_core_versions()
locked_core_names = {k for k, v in before_core.items() if v}
constraints_file = "/tmp/comfy_core_constraints.txt"
relaxed_constraints_file = "/tmp/comfy_core_constraints_no_protobuf.txt"
with open(constraints_file, "w", encoding="utf-8") as cf, open(relaxed_constraints_file, "w", encoding="utf-8") as rcf:
    for pkg, ver in before_core.items():
        if ver:
            # Strip local version tag like +cu132 for pip constraint compatibility
            clean_ver = ver.split("+")[0]
            line_spec = f"{pkg}=={clean_ver}\n"
            cf.write(line_spec)
            if pkg != "protobuf":
                rcf.write(line_spec)

def install_requirements_safe(req_path, group_name):
    cmd = [pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", constraints_file, "-r", req_path]
    try:
        subprocess.run(cmd, check=True)
    except subprocess.CalledProcessError:
        if group_name != "prism":
            raise
        # Filter out locked core packages if plugin specifies tighter upper bound (e.g. transformers<5)
        filtered = "/tmp/prism_filtered_reqs.txt"
        remaining_reqs = []
        with open(req_path, "r", encoding="utf-8") as rf, open(filtered, "w", encoding="utf-8") as wf:
            for raw in rf:
                line = raw.strip()
                if not line or line.startswith("#") or line.startswith("-"):
                    continue
                pkg_name = re.split(r"[<>=!~;\s\[]", line, maxsplit=1)[0].lower().replace("_", "-")
                if pkg_name in locked_core_names:
                    print(f"[INFO] Preserving core package {pkg_name}, skip plugin pin: {line}", flush=True)
                    continue
                remaining_reqs.append((pkg_name, line))
                wf.write(line + "\n")
        if os.path.getsize(filtered) > 0:
            try:
                subprocess.run(
                    [pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", constraints_file, "-r", filtered],
                    check=True,
                )
            except subprocess.CalledProcessError:
                for pkg_name, line in remaining_reqs:
                    try:
                        subprocess.run(
                            [pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", constraints_file, line],
                            check=True,
                        )
                    except subprocess.CalledProcessError:
                        if pkg_name == "diffusers":
                            try:
                                subprocess.run(
                                    [pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", constraints_file, "diffusers"],
                                    check=True,
                                )
                                continue
                            except subprocess.CalledProcessError:
                                pass
                        try:
                            subprocess.run(
                                [pip_bin, "install", "--upgrade-strategy", "only-if-needed", "-c", relaxed_constraints_file, line],
                                check=True,
                            )
                        except subprocess.CalledProcessError:
                            print(f"[INFO] Retrying {line} with --no-deps to preserve core constraints", flush=True)
                            subprocess.run([pip_bin, "install", "--no-deps", line], check=True)
    if group_name == "prism":
        current_core = get_core_versions()
        for pkg in ("huggingface-hub", "protobuf", "tokenizers", "safetensors", "transformers", "diffusers"):
            orig_ver = before_core.get(pkg)
            cur_ver = current_core.get(pkg)
            if orig_ver and cur_ver != orig_ver:
                orig_clean_ver = orig_ver.split("+")[0]
                print(f"[INFO] Restoring core package {pkg}: {cur_ver} -> {orig_clean_ver}", flush=True)
                subprocess.run(
                    [pip_bin, "install", "--no-deps", "--force-reinstall", f"{pkg}=={orig_clean_ver}"],
                    check=True,
                )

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
                install_requirements_safe(req, group)

            entry["status"] = "INSTALLED"
        except Exception as e:
            entry["error"] = str(e)
            if group == "extended":
                entry["status"] = "DEFERRED"
        results.append(entry)

merged = {}
if os.path.isfile(manifest_out):
    try:
        with open(manifest_out, "r", encoding="utf-8") as mf:
            old_data = json.load(mf)
        for old_item in old_data.get("nodes", []):
            merged[(old_item.get("group"), old_item.get("name"))] = old_item
    except Exception:
        pass
for r in results:
    merged[(r["group"], r["name"])] = r

after_core = get_core_versions()
manifest = {
    "updated_at": datetime.now(timezone.utc).isoformat(),
    "core_packages_before": before_core,
    "core_packages_after": after_core,
    "nodes": list(merged.values()),
}
with open(manifest_out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)

print(json.dumps(manifest, indent=2, ensure_ascii=False))
failed_required = [r for r in results if r["group"] in ("core", "prism") and r["status"] != "INSTALLED"]
if failed_required:
    sys.exit(1)
PYEOF
