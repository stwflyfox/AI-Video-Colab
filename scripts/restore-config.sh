#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM: restore user settings, extra_model_paths.yaml,
# and custom nodes state from Google Drive AI-Studio.

COMFY_DIR="${COMFY_DIR:-/content/ComfyUI}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"

if [[ ! -d "$AI_STUDIO" ]]; then
  echo "[ERROR] Drive AI-Studio not found at $AI_STUDIO" >&2
  exit 2
fi

mkdir -p "${AI_STUDIO}/ComfyUI/user/default" "${AI_STUDIO}/ComfyUI/configs"

# Ensure extra_model_paths.yaml is synced into ComfyUI directory if Drive copy exists
if [[ -f "${AI_STUDIO}/ComfyUI/configs/extra_model_paths.yaml" ]]; then
  cp -f "${AI_STUDIO}/ComfyUI/configs/extra_model_paths.yaml" "${COMFY_DIR}/extra_model_paths.yaml"
  echo "[INFO] Restored extra_model_paths.yaml from Drive"
fi

# Ensure Simplified Chinese user settings exist on Drive (non-destructive if already customized)
SETTINGS_PATH="${AI_STUDIO}/ComfyUI/user/default/comfy.settings.json"
if [[ ! -f "$SETTINGS_PATH" ]] && [[ -f "${AI_STUDIO}/ComfyUI/configs/comfy.settings.default.json" ]]; then
  cp -f "${AI_STUDIO}/ComfyUI/configs/comfy.settings.default.json" "$SETTINGS_PATH"
  echo "[INFO] Initialized default Simplified Chinese comfy.settings.json on Drive"
fi

echo "[INFO] Config restore complete."
