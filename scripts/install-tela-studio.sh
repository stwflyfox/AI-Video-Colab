#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install sfumato-ai/tela binary and panxxpan/Tela-H3-Studio
# on local SSD (/content/Tela-H3-Studio) with Drive-backed outputs & configs.

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
TELA_CFG="${TELA_CFG:-/content/tela-configs/tela-versions.json}"
EXPLICIT_ENGINE_TAG="${TELA_ENGINE_TAG:-}"
PINNED_ENGINE_TAG=""
AUTO_BEST_ENGINE="${TELA_AUTO_BEST_ENGINE:-}"
if [[ -f "$TELA_CFG" ]]; then
  PINNED_ENGINE_TAG="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); print(d.get("tela",{}).get("engine_tag",""))' "$TELA_CFG" 2>/dev/null || true)"
  if [[ -z "$AUTO_BEST_ENGINE" ]]; then
    AUTO_BEST_ENGINE="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); v=d.get("tela",{}).get("engine_auto_best_compatible", True); print("true" if v else "false")' "$TELA_CFG" 2>/dev/null || true)"
  fi
fi
if [[ -z "${TELA_CUDA:-}" ]] && [[ -f "$TELA_CFG" ]]; then
  TELA_CUDA="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); print(d.get("tela",{}).get("cuda_variant",""))' "$TELA_CFG" 2>/dev/null || true)"
fi
PINNED_ENGINE_TAG="${PINNED_ENGINE_TAG:-v0.5.25}"
AUTO_BEST_ENGINE="${AUTO_BEST_ENGINE:-true}"
STUDIO_REPO="${STUDIO_REPO:-https://github.com/panxxpan/Tela-H3-Studio.git}"
STUDIO_BRANCH="${STUDIO_BRANCH:-main}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
TELA_DRIVE="${AI_STUDIO}/Tela-Studio"

mkdir -p /content/logs /content/tela-model-cache

echo "[INFO] Checking ffmpeg, ffprobe, git, curl..."
if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg git curl tar
fi
ffmpeg -version | head -n 2

if [[ ! -d "${TELA_DIR}/.git" ]]; then
  echo "[INFO] Cloning Tela-H3-Studio (${STUDIO_BRANCH}) into ${TELA_DIR}..."
  git clone --branch "${STUDIO_BRANCH}" --depth 1 "${STUDIO_REPO}" "${TELA_DIR}"
else
  echo "[INFO] Updating Tela-H3-Studio at ${TELA_DIR}..."
  git -C "${TELA_DIR}" checkout -- studio/app.py studio/core/context.py studio/static/canvas/tela-canvas.js studio/static/canvas/tela-canvas.css 2>/dev/null || true
  git -C "${TELA_DIR}" fetch --depth 1 origin "${STUDIO_BRANCH}" || true
  git -C "${TELA_DIR}" checkout "${STUDIO_BRANCH}"
  git -C "${TELA_DIR}" pull --ff-only origin "${STUDIO_BRANCH}" || true
fi

# Resolve target tela engine tag: prefer Studio's BEST_TELA_VERSION when auto-tracking is enabled,
# with fallback to pinned engine_tag in tela-versions.json.
CANDIDATE_TAGS=()
if [[ -n "$EXPLICIT_ENGINE_TAG" ]]; then
  echo "[INFO] Using explicitly requested tela engine tag: ${EXPLICIT_ENGINE_TAG}"
  CANDIDATE_TAGS+=("$EXPLICIT_ENGINE_TAG")
elif [[ "${AUTO_BEST_ENGINE,,}" == "true" ]]; then
  BEST_ENGINE_VER="$(python3 - "${TELA_DIR}/studio/app.py" << 'PYEOF' 2>/dev/null || true
import re, sys
from pathlib import Path

app_py = Path(sys.argv[1])
if app_py.is_file():
    text = app_py.read_text(encoding="utf-8", errors="replace")
    m = re.search(r'^BEST_TELA_VERSION\s*=\s*["\']v?(\d+\.\d+\.\d+)["\']', text, re.MULTILINE)
    if m:
        print(m.group(1))
PYEOF
)"
  if [[ -n "$BEST_ENGINE_VER" ]]; then
    BEST_ENGINE_TAG="v${BEST_ENGINE_VER#v}"
    echo "[INFO] Detected Tela Studio BEST_TELA_VERSION=${BEST_ENGINE_TAG} (fallback=${PINNED_ENGINE_TAG})"
    CANDIDATE_TAGS+=("$BEST_ENGINE_TAG")
    if [[ "$BEST_ENGINE_TAG" != "$PINNED_ENGINE_TAG" ]]; then
      CANDIDATE_TAGS+=("$PINNED_ENGINE_TAG")
    fi
  else
    echo "[WARN] Could not parse BEST_TELA_VERSION from ${TELA_DIR}/studio/app.py; using fallback ${PINNED_ENGINE_TAG}" >&2
    CANDIDATE_TAGS+=("$PINNED_ENGINE_TAG")
  fi
else
  echo "[INFO] Engine auto best-compatible disabled; using pinned tag: ${PINNED_ENGINE_TAG}"
  CANDIDATE_TAGS+=("$PINNED_ENGINE_TAG")
fi

resolve_cuda_variant() {
  case "${TELA_CUDA:-auto}" in
    cu134|cu128)
      echo "$TELA_CUDA"
      ;;
    auto|"")
      if command -v nvidia-smi >/dev/null 2>&1; then
        local driver_cuda driver_major
        driver_cuda="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version:[[:space:]]*\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1 || true)"
        driver_major="${driver_cuda%%.*}"
        if [[ -n "$driver_major" ]] && [[ "$driver_major" -ge 13 ]]; then
          echo "cu134"
        else
          echo "cu128"
        fi
      else
        echo "cu128"
      fi
      ;;
    *)
      echo "[WARN] Unknown TELA_CUDA='${TELA_CUDA}', falling back to cu128" >&2
      echo "cu128"
      ;;
  esac
}

install_engine_tag() {
  local tag="$1"
  local expected_ver="${tag#v}"
  local need_engine=0

  if [[ ! -x "${TELA_DIR}/bin/tela" ]] || ! "${TELA_DIR}/bin/tela" --version 2>/dev/null | grep -q "${expected_ver}"; then
    need_engine=1
  elif [[ ! -f "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" ]] && [[ ! -f "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so" ]]; then
    need_engine=1
  fi

  if [[ "$need_engine" != "1" ]]; then
    echo "[INFO] tela ${tag} already installed."
    return 0
  fi

  local cuda_variant tmp_tela sha_url asset so_asset tar_url so_installed expected_so_sha so_url
  cuda_variant="$(resolve_cuda_variant)"
  tmp_tela="/tmp/tela-release-${tag}"
  rm -rf "$tmp_tela"
  mkdir -p "$tmp_tela"

  sha_url="https://github.com/sfumato-ai/tela/releases/download/${tag}/SHA256SUMS.txt"
  if ! curl -fsSL "$sha_url" -o "${tmp_tela}/SHA256SUMS.txt"; then
    rm -rf "$tmp_tela"
    return 1
  fi

  asset="tela-linux-x86_64-${cuda_variant}.tar.gz"
  so_asset="libtela_w4a4-linux-x86_64-${cuda_variant}.so"
  if ! awk -v f="$asset" '$2 == f {found=1} END {exit !found}' "${tmp_tela}/SHA256SUMS.txt"; then
    asset="tela-linux-x86_64.tar.gz"
    so_asset="libtela_w4a4-linux-x86_64.so"
  fi
  if ! awk -v f="$so_asset" '$2 == f {found=1} END {exit !found}' "${tmp_tela}/SHA256SUMS.txt"; then
    so_asset="libtela_w4a4-linux-x86_64.so"
  fi

  echo "[INFO] Downloading tela ${tag} (${asset})..."
  tar_url="https://github.com/sfumato-ai/tela/releases/download/${tag}/${asset}"
  if ! curl -fsSL "$tar_url" -o "${tmp_tela}/${asset}"; then
    rm -rf "$tmp_tela"
    return 1
  fi
  if ! (cd "$tmp_tela" && awk -v f="$asset" '$2 == f {print $1 "  " $2}' SHA256SUMS.txt | sha256sum -c -); then
    rm -rf "$tmp_tela"
    return 1
  fi

  # Remove any stale old-ABI libtela_w4a4 before extracting new engine
  rm -f "${TELA_DIR}/bin"/libtela_w4a4-linux-x86_64*.so "${TELA_DIR}/lib"/libtela_w4a4-linux-x86_64*.so
  if ! tar -xzf "${tmp_tela}/${asset}" -C "${TELA_DIR}"; then
    rm -rf "$tmp_tela"
    return 1
  fi

  so_installed=0
  expected_so_sha="$(awk -v f="$so_asset" '$2 == f {print $1; exit}' "${tmp_tela}/SHA256SUMS.txt" 2>/dev/null || true)"
  for candidate in "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"; do
    if [[ -f "$candidate" ]]; then
      if [[ -z "$expected_so_sha" ]] || [[ "$(sha256sum "$candidate" | awk '{print $1}')" == "$expected_so_sha" ]]; then
        so_installed=1
        break
      fi
    fi
  done
  if [[ "$so_installed" != "1" ]]; then
    echo "[INFO] Downloading & verifying ${so_asset} (${tag})..."
    so_url="https://github.com/sfumato-ai/tela/releases/download/${tag}/${so_asset}"
    if ! curl -fsSL "$so_url" -o "${tmp_tela}/${so_asset}"; then
      rm -rf "$tmp_tela"
      return 1
    fi
    if [[ -n "$expected_so_sha" ]]; then
      if ! (cd "$tmp_tela" && awk -v f="$so_asset" '$2 == f {print $1 "  " $2}' SHA256SUMS.txt | sha256sum -c -); then
        rm -rf "$tmp_tela"
        return 1
      fi
    fi
    mkdir -p "${TELA_DIR}/lib"
    mv -f "${tmp_tela}/${so_asset}" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"
  fi
  rm -rf "$tmp_tela"
  return 0
}

# Install/upgrade tela native C++/CUDA binary release into ${TELA_DIR}/bin & ${TELA_DIR}/lib
TELA_ENGINE_TAG=""
for cand_tag in "${CANDIDATE_TAGS[@]}"; do
  if install_engine_tag "$cand_tag"; then
    TELA_ENGINE_TAG="$cand_tag"
    break
  fi
  echo "[WARN] Failed installing tela ${cand_tag}; trying fallback if available..." >&2
done

if [[ -z "$TELA_ENGINE_TAG" ]]; then
  echo "[ERROR] Failed to install any candidate tela engine tag: ${CANDIDATE_TAGS[*]}" >&2
  exit 1
fi
export TELA_ENGINE_TAG
EXPECTED_VER="${TELA_ENGINE_TAG#v}"

chmod +x "${TELA_DIR}/bin/tela"
ln -sf "${TELA_DIR}/bin/tela" /usr/local/bin/tela
"${TELA_DIR}/bin/tela" --version
if ! "${TELA_DIR}/bin/tela" --version 2>/dev/null | grep -q "${EXPECTED_VER}"; then
  echo "[ERROR] Expected tela ${EXPECTED_VER}, got: $("${TELA_DIR}/bin/tela" --version 2>&1 || true)" >&2
  exit 1
fi

# Create dedicated Python venv for Tela-H3-Studio web backend
if [[ ! -d "${TELA_DIR}/.venv" ]]; then
  if command -v uv >/dev/null 2>&1; then
    uv venv "${TELA_DIR}/.venv" --python python3
  else
    python3 -m venv "${TELA_DIR}/.venv"
  fi
fi

VENV_PY="${TELA_DIR}/.venv/bin/python"
if command -v uv >/dev/null 2>&1; then
  uv pip install --python "$VENV_PY" -r "${TELA_DIR}/requirements.txt"
  uv pip install --python "$VENV_PY" --upgrade huggingface_hub hf_transfer
else
  "$VENV_PY" -m pip install --upgrade pip wheel
  "$VENV_PY" -m pip install -r "${TELA_DIR}/requirements.txt"
  "$VENV_PY" -m pip install --upgrade huggingface_hub hf_transfer
fi

# Persist outputs (whole-dir symlink) and configs to Google Drive AI-Studio/
if [[ -d "${AI_STUDIO}" ]]; then
  TELA_OUTPUTS_DRIVE="${TELA_DRIVE}/outputs"
  mkdir -p \
    "${AI_STUDIO}/models/diffusion_models" \
    "${AI_STUDIO}/models/text_encoders" \
    "${AI_STUDIO}/models/vae" \
    "${AI_STUDIO}/models/loras" \
    "${TELA_OUTPUTS_DRIVE}/videos" \
    "${TELA_OUTPUTS_DRIVE}/images" \
    "${TELA_OUTPUTS_DRIVE}/swaps" \
    "${TELA_OUTPUTS_DRIVE}/upscales" \
    "${TELA_OUTPUTS_DRIVE}/uploads" \
    "${TELA_OUTPUTS_DRIVE}/cache" \
    "${TELA_DRIVE}/config" \
    "${TELA_DRIVE}/manifests"

  # Link entire outputs/ directory to Drive so realpath/resolve() passes StaticFiles and canvas export checks
  if [[ -L "${TELA_DIR}/outputs" ]]; then
    if [[ "$(readlink "${TELA_DIR}/outputs")" != "${TELA_OUTPUTS_DRIVE}" ]]; then
      rm -f "${TELA_DIR}/outputs"
      ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
    fi
  elif [[ -d "${TELA_DIR}/outputs" ]]; then
    # Safely migrate any real local files/dirs (e.g. upscales/, latest_debug.log) without overwriting Drive or following old symlinks
    shopt -s dotglob nullglob
    for entry in "${TELA_DIR}/outputs"/*; do
      base="$(basename "$entry")"
      if [[ -L "$entry" ]]; then
        rm -f "$entry"
      elif [[ -d "$entry" ]]; then
        mkdir -p "${TELA_OUTPUTS_DRIVE}/${base}"
        cp -an "${entry}/." "${TELA_OUTPUTS_DRIVE}/${base}/" 2>/dev/null || true
        rm -rf "$entry"
      elif [[ -f "$entry" ]]; then
        cp -an "$entry" "${TELA_OUTPUTS_DRIVE}/${base}" 2>/dev/null || true
        rm -f "$entry"
      fi
    done
    shopt -u dotglob nullglob
    rmdir "${TELA_DIR}/outputs" 2>/dev/null || rm -rf "${TELA_DIR}/outputs"
    ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
  else
    ln -s "${TELA_OUTPUTS_DRIVE}" "${TELA_DIR}/outputs"
  fi

  # Persist studio_config/recipes/prompts/task_history directly in Drive (and recover any broken local symlink)
  "$VENV_PY" - "${TELA_DIR}" "${TELA_DRIVE}/config" << 'PYEOF'
import json
import os
import sys
from pathlib import Path

tela_dir = Path(sys.argv[1])
drive_cfg_dir = Path(sys.argv[2])
drive_cfg_dir.mkdir(parents=True, exist_ok=True)

# 1. Patch studio/core/context.py (v0.5.5+) or legacy studio/app.py to honor TELA_CONFIG_DIR
patched_cfg = False
ctx_py = tela_dir / "studio" / "core" / "context.py"
if ctx_py.is_file():
    src = ctx_py.read_text(encoding="utf-8")
    if "TELA_CONFIG_DIR" in src:
        patched_cfg = True
    else:
        old_ctx = (
            '        out_dir = r_dir / "outputs"\n'
            '        return cls(\n'
            '            STUDIO_DIR=s_dir,\n'
            '            ROOT_DIR=r_dir,\n'
            '            BIN_DIR=b_dir,\n'
            '            TELA_EXE=resolve_tela_executable(root_dir=r_dir, bin_dir=b_dir),\n'
            '            OUTPUT_DIR=out_dir,\n'
            '            UPLOAD_DIR=out_dir / "uploads",\n'
            '            CONFIG_FILE=r_dir / "studio_config.json",\n'
            '            RECIPES_FILE=r_dir / "studio_recipes.json",\n'
            '            PROMPTS_FILE=r_dir / "studio_prompts.json",\n'
            '            TASK_HISTORY_FILE=r_dir / "studio_task_history.json",'
        )
        new_ctx = (
            '        out_dir = r_dir / "outputs"\n'
            '        _cfg_env = os.environ.get("TELA_CONFIG_DIR", "").strip()\n'
            '        cfg_root = Path(_cfg_env) if _cfg_env else r_dir\n'
            '        cfg_root.mkdir(parents=True, exist_ok=True)\n'
            '        return cls(\n'
            '            STUDIO_DIR=s_dir,\n'
            '            ROOT_DIR=r_dir,\n'
            '            BIN_DIR=b_dir,\n'
            '            TELA_EXE=resolve_tela_executable(root_dir=r_dir, bin_dir=b_dir),\n'
            '            OUTPUT_DIR=out_dir,\n'
            '            UPLOAD_DIR=out_dir / "uploads",\n'
            '            CONFIG_FILE=cfg_root / "studio_config.json",\n'
            '            RECIPES_FILE=cfg_root / "studio_recipes.json",\n'
            '            PROMPTS_FILE=cfg_root / "studio_prompts.json",\n'
            '            TASK_HISTORY_FILE=cfg_root / "studio_task_history.json",'
        )
        if old_ctx in src:
            ctx_py.write_text(src.replace(old_ctx, new_ctx, 1), encoding="utf-8")
            patched_cfg = True
            print("[INFO] Patched studio/core/context.py to honor TELA_CONFIG_DIR for Drive persistence.", flush=True)

app_py = tela_dir / "studio" / "app.py"
if not patched_cfg and app_py.is_file():
    src = app_py.read_text(encoding="utf-8")
    if "TELA_CONFIG_DIR" in src:
        patched_cfg = True
    else:
        old = (
            'CONFIG_FILE = ROOT_DIR / "studio_config.json"\n'
            'RECIPES_FILE = ROOT_DIR / "studio_recipes.json"\n'
            'PROMPTS_FILE = ROOT_DIR / "studio_prompts.json"\n'
            'TASK_HISTORY_FILE = ROOT_DIR / "studio_task_history.json"'
        )
        new = (
            '_CFG_ROOT = Path(os.environ.get("TELA_CONFIG_DIR", "").strip()) if os.environ.get("TELA_CONFIG_DIR", "").strip() else ROOT_DIR\n'
            '_CFG_ROOT.mkdir(parents=True, exist_ok=True)\n'
            'CONFIG_FILE = _CFG_ROOT / "studio_config.json"\n'
            'RECIPES_FILE = _CFG_ROOT / "studio_recipes.json"\n'
            'PROMPTS_FILE = _CFG_ROOT / "studio_prompts.json"\n'
            'TASK_HISTORY_FILE = _CFG_ROOT / "studio_task_history.json"'
        )
        if old in src:
            app_py.write_text(src.replace(old, new, 1), encoding="utf-8")
            patched_cfg = True
            print("[INFO] Patched studio/app.py to honor TELA_CONFIG_DIR for Drive persistence.", flush=True)

if not patched_cfg:
    print("[WARN] Could not locate CONFIG_FILE block in studio/core/context.py or studio/app.py; using symlink + stop-sync fallback.", flush=True)

# 2. Recover any non-symlink local config file into Drive, initialize missing Drive configs, and restore symlinks
defaults = {
    "studio_config.json": {"models_dir": "/content/drive/MyDrive/AI-Studio/models"},
    "studio_recipes.json": [],
    "studio_prompts.json": [],
    "studio_task_history.json": [],
}

for cfg_name, default_val in defaults.items():
    drive_cfg = drive_cfg_dir / cfg_name
    local_cfg = tela_dir / cfg_name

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
            print(f"[INFO] Recovered local {cfg_name} into Drive.", flush=True)
        except Exception as e:
            print(f"[WARN] Failed recovering local {cfg_name}: {e}", flush=True)

    if not drive_cfg.is_file():
        part = drive_cfg.with_suffix(".json.part")
        part.write_text(json.dumps(default_val, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(part, drive_cfg)

    if local_cfg.is_symlink():
        if os.readlink(local_cfg) != str(drive_cfg):
            local_cfg.unlink()
            local_cfg.symlink_to(drive_cfg)
    else:
        if local_cfg.exists():
            local_cfg.unlink()
        local_cfg.symlink_to(drive_cfg)
PYEOF
  echo "[INFO] Linked Tela-H3-Studio outputs and configs to ${TELA_DRIVE}"
fi

# Apply Drive-cached Infinite Canvas patch (e.g. v1.0.4) without re-downloading on future runs
if [[ -f /content/tela-scripts/apply-tela-canvas-patch.sh ]]; then
  TELA_DIR="${TELA_DIR}" AI_STUDIO="${AI_STUDIO}" TELA_CFG="${TELA_CFG}" bash /content/tela-scripts/apply-tela-canvas-patch.sh
fi

echo "[INFO] Running tela doctor..."
LD_LIBRARY_PATH="${TELA_DIR}/lib:${TELA_DIR}/bin:${LD_LIBRARY_PATH:-}" "${TELA_DIR}/bin/tela" doctor --json || true
