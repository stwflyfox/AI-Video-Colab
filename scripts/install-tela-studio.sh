#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install sfumato-ai/tela binary and panxxpan/Tela-H3-Studio
# on local SSD (/content/Tela-H3-Studio) with Drive-backed outputs & configs.

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
TELA_CFG="${TELA_CFG:-/content/tela-configs/tela-versions.json}"
if [[ -z "${TELA_ENGINE_TAG:-}" ]] && [[ -f "$TELA_CFG" ]]; then
  TELA_ENGINE_TAG="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); print(d.get("tela",{}).get("engine_tag",""))' "$TELA_CFG" 2>/dev/null || true)"
fi
if [[ -z "${TELA_CUDA:-}" ]] && [[ -f "$TELA_CFG" ]]; then
  TELA_CUDA="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); print(d.get("tela",{}).get("cuda_variant",""))' "$TELA_CFG" 2>/dev/null || true)"
fi
TELA_ENGINE_TAG="${TELA_ENGINE_TAG:-v0.5.24}"
EXPECTED_VER="${TELA_ENGINE_TAG#v}"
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

# Install/upgrade tela native C++/CUDA binary release into ${TELA_DIR}/bin & ${TELA_DIR}/lib
NEED_ENGINE=0
if [[ ! -x "${TELA_DIR}/bin/tela" ]] || ! "${TELA_DIR}/bin/tela" --version 2>/dev/null | grep -q "${EXPECTED_VER}"; then
  NEED_ENGINE=1
elif [[ ! -f "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" ]] && [[ ! -f "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so" ]]; then
  NEED_ENGINE=1
fi

if [[ "$NEED_ENGINE" == "1" ]]; then
  CUDA_VARIANT=""
  case "${TELA_CUDA:-auto}" in
    cu134|cu128)
      CUDA_VARIANT="$TELA_CUDA"
      ;;
    auto|"")
      if command -v nvidia-smi >/dev/null 2>&1; then
        DRIVER_CUDA="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA Version:[[:space:]]*\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1 || true)"
        DRIVER_MAJOR="${DRIVER_CUDA%%.*}"
        if [[ -n "$DRIVER_MAJOR" ]] && [[ "$DRIVER_MAJOR" -ge 13 ]]; then
          CUDA_VARIANT="cu134"
        else
          CUDA_VARIANT="cu128"
        fi
      else
        CUDA_VARIANT="cu128"
      fi
      ;;
    *)
      echo "[WARN] Unknown TELA_CUDA='${TELA_CUDA}', falling back to cu128" >&2
      CUDA_VARIANT="cu128"
      ;;
  esac

  TMP_TELA="/tmp/tela-release-${TELA_ENGINE_TAG}"
  rm -rf "$TMP_TELA"
  mkdir -p "$TMP_TELA"
  SHA_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/SHA256SUMS.txt"
  curl -fsSL "$SHA_URL" -o "${TMP_TELA}/SHA256SUMS.txt"

  ASSET="tela-linux-x86_64-${CUDA_VARIANT}.tar.gz"
  SO_ASSET="libtela_w4a4-linux-x86_64-${CUDA_VARIANT}.so"
  if ! awk -v f="$ASSET" '$2 == f {found=1} END {exit !found}' "${TMP_TELA}/SHA256SUMS.txt"; then
    ASSET="tela-linux-x86_64.tar.gz"
    SO_ASSET="libtela_w4a4-linux-x86_64.so"
  fi
  if ! awk -v f="$SO_ASSET" '$2 == f {found=1} END {exit !found}' "${TMP_TELA}/SHA256SUMS.txt"; then
    SO_ASSET="libtela_w4a4-linux-x86_64.so"
  fi

  echo "[INFO] Downloading tela ${TELA_ENGINE_TAG} (${ASSET})..."
  TAR_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/${ASSET}"
  curl -fsSL "$TAR_URL" -o "${TMP_TELA}/${ASSET}"
  (cd "$TMP_TELA" && awk -v f="$ASSET" '$2 == f {print $1 "  " $2}' SHA256SUMS.txt | sha256sum -c -)

  # Remove any stale old-ABI libtela_w4a4 before extracting new engine
  rm -f "${TELA_DIR}/bin"/libtela_w4a4-linux-x86_64*.so "${TELA_DIR}/lib"/libtela_w4a4-linux-x86_64*.so
  tar -xzf "${TMP_TELA}/${ASSET}" -C "${TELA_DIR}"

  SO_INSTALLED=0
  EXPECTED_SO_SHA=$(awk -v f="$SO_ASSET" '$2 == f {print $1; exit}' "${TMP_TELA}/SHA256SUMS.txt" 2>/dev/null || true)
  for candidate in "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"; do
    if [[ -f "$candidate" ]]; then
      if [[ -z "$EXPECTED_SO_SHA" ]] || [[ "$(sha256sum "$candidate" | awk '{print $1}')" == "$EXPECTED_SO_SHA" ]]; then
        SO_INSTALLED=1
        break
      fi
    fi
  done
  if [[ "$SO_INSTALLED" != "1" ]]; then
    echo "[INFO] Downloading & verifying ${SO_ASSET} (${TELA_ENGINE_TAG})..."
    SO_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/${SO_ASSET}"
    curl -fsSL "$SO_URL" -o "${TMP_TELA}/${SO_ASSET}"
    if [[ -n "$EXPECTED_SO_SHA" ]]; then
      (cd "$TMP_TELA" && awk -v f="$SO_ASSET" '$2 == f {print $1 "  " $2}' SHA256SUMS.txt | sha256sum -c -)
    fi
    mkdir -p "${TELA_DIR}/lib"
    mv -f "${TMP_TELA}/${SO_ASSET}" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"
  fi
  rm -rf "$TMP_TELA"
fi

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
