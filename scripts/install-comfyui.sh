#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: install ComfyUI stable release on local SSD (/content/ComfyUI)
# with virtualenv, PyTorch CUDA, FFmpeg, Manager requirements, and locked dependency snapshot.

COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
COMFY_TAG="${COMFY_TAG:-v0.47.0}"
COMFY_REPO="${COMFY_REPO:-https://github.com/Comfy-Org/ComfyUI.git}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"

mkdir -p /content/logs

echo "[INFO] Checking system ffmpeg and python..."
if ! command -v ffmpeg >/dev/null 2>&1; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg git aria2
fi
ffmpeg -version | head -n 2

if [[ ! -d "${COMFY_DIR}/.git" ]]; then
  echo "[INFO] Cloning ComfyUI (${COMFY_TAG}) into ${COMFY_DIR}..."
  git clone --branch "${COMFY_TAG}" --depth 1 "${COMFY_REPO}" "${COMFY_DIR}"
else
  echo "[INFO] ComfyUI repo already exists at ${COMFY_DIR}; ensuring tag ${COMFY_TAG}..."
  git -C "${COMFY_DIR}" fetch --tags --depth 1 origin "${COMFY_TAG}" || true
  git -C "${COMFY_DIR}" checkout "${COMFY_TAG}"
fi

# Create dedicated venv on fast local SSD, inheriting nothing broken
if [[ ! -d "${COMFY_DIR}/.venv" ]]; then
  python3 -m venv "${COMFY_DIR}/.venv"
fi

VENV_PY="${COMFY_DIR}/.venv/bin/python"
VENV_PIP="${COMFY_DIR}/.venv/bin/pip"

"$VENV_PY" -m pip install --upgrade pip wheel setuptools

# Check system torch/CUDA first or install compatible PyTorch (prefer cu130 for Blackwell + int8_convrot)
if ! "$VENV_PY" -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
  echo "[INFO] Checking whether base Python has preinstalled CUDA torch..."
  BASE_TORCH_VER="$(python3 -c 'import torch; print(torch.__version__)' 2>/dev/null || true)"
  echo "[INFO] Base python torch: ${BASE_TORCH_VER:-none}"
  echo "[INFO] Installing PyTorch with CUDA 13.0 wheel (fallback to cu128/default if unavailable)..."
  if ! "$VENV_PIP" install --upgrade torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu130; then
    echo "[WARN] cu130 wheel install failed, falling back to cu128..."
    if ! "$VENV_PIP" install --upgrade torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu128; then
      echo "[WARN] cu128 wheel install failed, installing default PyTorch..."
      "$VENV_PIP" install --upgrade torch torchvision torchaudio
    fi
  fi
fi

echo "[INFO] Installing ComfyUI requirements and manager_requirements..."
"$VENV_PIP" install -r "${COMFY_DIR}/requirements.txt"
if [[ -f "${COMFY_DIR}/manager_requirements.txt" ]]; then
  "$VENV_PIP" install -r "${COMFY_DIR}/manager_requirements.txt"
fi
"$VENV_PIP" install --upgrade huggingface_hub hf_transfer safetensors

# Lock installed dependency snapshot to Drive if mounted
if [[ -d "${AI_STUDIO}/deployment/requirements" ]]; then
  "$VENV_PIP" freeze > "${AI_STUDIO}/deployment/requirements/requirements-lock.txt"
  echo "[INFO] Saved requirements-lock.txt to ${AI_STUDIO}/deployment/requirements/"
fi

"$VENV_PY" - << 'PYEOF'
import torch
print("PyTorch:", torch.__version__)
print("CUDA available:", torch.cuda.is_available())
print("CUDA version:", torch.version.cuda)
if torch.cuda.is_available():
    print("Device:", torch.cuda.get_device_name(0))
    print("Capability:", torch.cuda.get_device_capability(0))
PYEOF
