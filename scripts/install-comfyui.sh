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

# Create dedicated venv on fast local SSD, reusing system CUDA torch if already present
if [[ ! -d "${COMFY_DIR}/.venv" ]]; then
  if python3 -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
    echo "[INFO] Base Python has CUDA PyTorch; creating venv with --system-site-packages..."
    if command -v uv >/dev/null 2>&1; then
      uv venv --system-site-packages "${COMFY_DIR}/.venv" --python python3
    else
      python3 -m venv --system-site-packages "${COMFY_DIR}/.venv"
    fi
  else
    python3 -m venv "${COMFY_DIR}/.venv"
  fi
fi

VENV_PY="${COMFY_DIR}/.venv/bin/python"
VENV_PIP="${COMFY_DIR}/.venv/bin/pip"

if [[ ! -x "$VENV_PIP" ]]; then
  "$VENV_PY" -m ensurepip --upgrade || true
fi

if command -v uv >/dev/null 2>&1; then
  echo "[INFO] Installing ComfyUI requirements and manager_requirements via uv..."
  uv pip install --python "$VENV_PY" pip wheel setuptools
  uv pip install --python "$VENV_PY" -r "${COMFY_DIR}/requirements.txt" torchaudio
  if [[ -f "${COMFY_DIR}/manager_requirements.txt" ]]; then
    uv pip install --python "$VENV_PY" -r "${COMFY_DIR}/manager_requirements.txt"
  fi
  uv pip install --python "$VENV_PY" --upgrade huggingface_hub hf_transfer safetensors
else
  "$VENV_PY" -m pip install --upgrade pip wheel setuptools
  if ! "$VENV_PY" -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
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
  "$VENV_PIP" install -r "${COMFY_DIR}/requirements.txt" torchaudio
  if ! "$VENV_PY" -c "import torchaudio" >/dev/null 2>&1; then
    "$VENV_PIP" install --no-deps --ignore-installed torchaudio
  fi
  if [[ -f "${COMFY_DIR}/manager_requirements.txt" ]]; then
    "$VENV_PIP" install -r "${COMFY_DIR}/manager_requirements.txt"
  fi
  "$VENV_PIP" install --upgrade huggingface_hub hf_transfer safetensors
fi

# Lock installed dependency snapshot to Drive if mounted
if [[ -d "${AI_STUDIO}/deployment/requirements" ]]; then
  if command -v uv >/dev/null 2>&1; then
    uv pip freeze --python "$VENV_PY" > "${AI_STUDIO}/deployment/requirements/requirements-lock.txt"
  else
    "$VENV_PIP" freeze > "${AI_STUDIO}/deployment/requirements/requirements-lock.txt"
  fi
  echo "[INFO] Saved requirements-lock.txt to ${AI_STUDIO}/deployment/requirements/"
fi

"$VENV_PY" - << 'PYEOF'
import torch
import torchaudio
print("PyTorch:", torch.__version__)
print("TorchAudio:", torchaudio.__version__)
print("CUDA available:", torch.cuda.is_available())
print("CUDA version:", torch.version.cuda)
if torch.cuda.is_available():
    print("Device:", torch.cuda.get_device_name(0))
    print("Capability:", torch.cuda.get_device_capability(0))
PYEOF
