#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: verify Drive mount and initialize AI-Studio tree.
# Strictly creates directories under /content/drive/MyDrive/AI-Studio only.

DRIVE_MOUNT="${DRIVE_MOUNT:-/content/drive}"
MYDRIVE="${DRIVE_MOUNT}/MyDrive"
AI_STUDIO="${MYDRIVE}/AI-Studio"

if ! mountpoint -q "$DRIVE_MOUNT" && [[ ! -d "$MYDRIVE" ]]; then
  echo "[ERROR] Google Drive is not mounted at $DRIVE_MOUNT" >&2
  exit 2
fi

if [[ ! -d "$MYDRIVE" ]]; then
  echo "[ERROR] $MYDRIVE does not exist; mount may be incomplete" >&2
  exit 2
fi

echo "[INFO] Drive mount verified at $DRIVE_MOUNT"
df -h "$DRIVE_MOUNT"

# Check write permission inside AI-Studio only (do not enumerate unrelated MyDrive folders)
mkdir -p "$AI_STUDIO"
TEST_FILE="${AI_STUDIO}/.write_test_$$"
touch "$TEST_FILE"
rm -f "$TEST_FILE"

DIRS=(
  "models/diffusion_models"
  "models/checkpoints"
  "models/text_encoders"
  "models/vae"
  "models/loras"
  "models/controlnet"
  "models/model_patches"
  "models/clip_vision"
  "models/upscale_models"
  "models/latent_upscale_models"
  "models/embeddings"
  "models/audio_models"
  "assets/images"
  "assets/videos"
  "assets/audio"
  "assets/music"
  "assets/characters"
  "assets/costumes"
  "assets/backgrounds"
  "assets/reference"
  "projects"
  "output/images"
  "output/video"
  "output/videos"
  "output/audio"
  "output/preview"
  "workflows/MiniMax-H3"
  "workflows/Wan"
  "workflows/LTX"
  "workflows/FLUX"
  "workflows/图像处理"
  "workflows/视频后期"
  "ComfyUI/user/default"
  "ComfyUI/custom_nodes_backup"
  "ComfyUI/configs"
  "ComfyUI/manifests"
  "deployment/scripts"
  "deployment/requirements"
  "deployment/reports"
  "deployment/backups"
)

for d in "${DIRS[@]}"; do
  mkdir -p "${AI_STUDIO}/${d}"
done

# Create local ephemeral model-cache directory (optional cache, not authoritative)
mkdir -p /content/model-cache /content/logs

echo "[INFO] AI-Studio directory structure initialized at $AI_STUDIO"
