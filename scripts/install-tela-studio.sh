#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install sfumato-ai/tela binary and panxxpan/Tela-H3-Studio
# on local SSD (/content/Tela-H3-Studio) with Drive-backed outputs & configs.

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
TELA_CFG="${TELA_CFG:-/content/tela-configs/tela-versions.json}"
if [[ -z "${TELA_ENGINE_TAG:-}" ]] && [[ -f "$TELA_CFG" ]]; then
  TELA_ENGINE_TAG="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1],"r",encoding="utf-8")); print(d.get("tela",{}).get("engine_tag",""))' "$TELA_CFG" 2>/dev/null || true)"
fi
TELA_ENGINE_TAG="${TELA_ENGINE_TAG:-v0.5.1}"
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
  echo "[INFO] Downloading tela ${TELA_ENGINE_TAG} Linux x86_64 release..."
  TMP_TELA="/tmp/tela-release-${TELA_ENGINE_TAG}"
  rm -rf "$TMP_TELA"
  mkdir -p "$TMP_TELA"
  TAR_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/tela-linux-x86_64.tar.gz"
  SHA_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/SHA256SUMS.txt"
  curl -fsSL "$TAR_URL" -o "${TMP_TELA}/tela-linux-x86_64.tar.gz"
  curl -fsSL "$SHA_URL" -o "${TMP_TELA}/SHA256SUMS.txt"
  (cd "$TMP_TELA" && grep "tela-linux-x86_64.tar.gz" SHA256SUMS.txt | sha256sum -c -)

  # Remove any stale old-ABI libtela_w4a4 before extracting new engine
  rm -f "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"
  tar -xzf "${TMP_TELA}/tela-linux-x86_64.tar.gz" -C "${TELA_DIR}"

  SO_INSTALLED=0
  EXPECTED_SO_SHA=$(grep "libtela_w4a4-linux-x86_64.so" "${TMP_TELA}/SHA256SUMS.txt" 2>/dev/null | awk '{print $1}' | head -n 1 || true)
  for candidate in "${TELA_DIR}/bin/libtela_w4a4-linux-x86_64.so" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"; do
    if [[ -f "$candidate" ]]; then
      if [[ -z "$EXPECTED_SO_SHA" ]] || [[ "$(sha256sum "$candidate" | awk '{print $1}')" == "$EXPECTED_SO_SHA" ]]; then
        SO_INSTALLED=1
        break
      fi
    fi
  done
  if [[ "$SO_INSTALLED" != "1" ]]; then
    echo "[INFO] Downloading & verifying libtela_w4a4-linux-x86_64.so (${TELA_ENGINE_TAG})..."
    SO_URL="https://github.com/sfumato-ai/tela/releases/download/${TELA_ENGINE_TAG}/libtela_w4a4-linux-x86_64.so"
    curl -fsSL "$SO_URL" -o "${TMP_TELA}/libtela_w4a4-linux-x86_64.so"
    if grep -q "libtela_w4a4-linux-x86_64.so" "${TMP_TELA}/SHA256SUMS.txt"; then
      (cd "$TMP_TELA" && grep "libtela_w4a4-linux-x86_64.so" SHA256SUMS.txt | sha256sum -c -)
    fi
    mkdir -p "${TELA_DIR}/lib"
    mv -f "${TMP_TELA}/libtela_w4a4-linux-x86_64.so" "${TELA_DIR}/lib/libtela_w4a4-linux-x86_64.so"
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

# Persist outputs and configs to Google Drive AI-Studio/
if [[ -d "${AI_STUDIO}" ]]; then
  mkdir -p \
    "${AI_STUDIO}/models/diffusion_models" \
    "${AI_STUDIO}/models/text_encoders" \
    "${AI_STUDIO}/models/vae" \
    "${AI_STUDIO}/models/loras" \
    "${AI_STUDIO}/output/video" \
    "${AI_STUDIO}/output/images" \
    "${TELA_DRIVE}/outputs/swaps" \
    "${TELA_DRIVE}/outputs/uploads" \
    "${TELA_DRIVE}/outputs/cache" \
    "${TELA_DRIVE}/config" \
    "${TELA_DRIVE}/manifests"

  # Replace old whole-dir symlink safely without touching Drive files
  if [[ -L "${TELA_DIR}/outputs" ]]; then
    rm -f "${TELA_DIR}/outputs"
  fi
  mkdir -p "${TELA_DIR}/outputs"

  link_output_subdir() {
    local sub="$1"
    local target="$2"
    local link_path="${TELA_DIR}/outputs/${sub}"
    mkdir -p "$target"
    if [[ -L "$link_path" ]]; then
      if [[ "$(readlink "$link_path")" == "$target" ]]; then
        return 0
      fi
      rm -f "$link_path"
    elif [[ -d "$link_path" ]]; then
      cp -an "${link_path}/." "${target}/" 2>/dev/null || true
      rm -rf "$link_path"
    fi
    ln -s "$target" "$link_path"
  }

  link_output_subdir "videos" "${AI_STUDIO}/output/video"
  link_output_subdir "images" "${AI_STUDIO}/output/images"
  link_output_subdir "swaps" "${TELA_DRIVE}/outputs/swaps"
  link_output_subdir "uploads" "${TELA_DRIVE}/outputs/uploads"
  link_output_subdir "cache" "${TELA_DRIVE}/outputs/cache"

  for cfg_name in studio_config.json studio_recipes.json studio_prompts.json; do
    drive_cfg="${TELA_DRIVE}/config/${cfg_name}"
    local_cfg="${TELA_DIR}/${cfg_name}"
    if [[ "$cfg_name" == "studio_config.json" ]] && [[ ! -f "$drive_cfg" ]]; then
      echo '{"models_dir": "/content/drive/MyDrive/AI-Studio/models"}' > "$drive_cfg"
    elif [[ ! -f "$drive_cfg" ]]; then
      if [[ "$cfg_name" == "studio_recipes.json" ]]; then
        echo '[]' > "$drive_cfg"
      else
        echo '{}' > "$drive_cfg"
      fi
    fi
    if [[ ! -L "$local_cfg" ]]; then
      rm -f "$local_cfg"
      ln -s "$drive_cfg" "$local_cfg"
    fi
  done
  echo "[INFO] Linked Tela-H3-Studio outputs and configs to ${TELA_DRIVE}"
fi

echo "[INFO] Running tela doctor..."
LD_LIBRARY_PATH="${TELA_DIR}/lib:${TELA_DIR}/bin:${LD_LIBRARY_PATH:-}" "${TELA_DIR}/bin/tela" doctor --json || true
