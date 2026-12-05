#!/usr/bin/env bash
set -euo pipefail

# Shared helper functions for WSL-side Colab orchestration
COLAB_BIN="${COLAB_BIN:-$HOME/.local/bin/colab}"
SESSION_NAME="${SESSION_NAME:-h3-a100}"
DRIVE_MOUNT_PATH="/content/drive"
AI_STUDIO_ROOT="/content/drive/MyDrive/AI-Studio"
COMFYUI_DIR="/content/ComfyUI"

log_info() {
  printf '[%s] [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

log_warn() {
  printf '[%s] [WARN] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

log_err() {
  printf '[%s] [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

require_colab_cli() {
  if [[ ! -x "$COLAB_BIN" ]]; then
    log_err "colab CLI not found at $COLAB_BIN"
    exit 1
  fi
}

colab_ssh_run() {
  local session="${1:-$SESSION_NAME}"
  shift
  require_colab_cli
  "$COLAB_BIN" ssh -s "$session" -- "$@"
}

colab_exec_stdin() {
  local session="${1:-$SESSION_NAME}"
  require_colab_cli
  "$COLAB_BIN" exec -s "$session" --timeout 0
}
