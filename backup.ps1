. "$PSScriptRoot\scripts\common.ps1"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
Write-Host "=== 备份配置、工作流与版本清单到 Google Drive ($stamp) ===" -ForegroundColor Cyan

Upload-WorkspaceConfigsAndScripts -Session $script:SessionName

$remoteCmd = @"
set -euo pipefail
AI_STUDIO="/content/drive/MyDrive/AI-Studio"
BKP="`$AI_STUDIO/deployment/backups/$stamp"
mkdir -p "`$BKP" "`$AI_STUDIO/deployment/scripts" "`$AI_STUDIO/deployment/reports"
cp -rf /content/ai-video-scripts/* "`$AI_STUDIO/deployment/scripts/" 2>/dev/null || true
cp -rf /content/ai-video-configs/* "`$AI_STUDIO/ComfyUI/configs/" 2>/dev/null || true
if [ -x /content/ComfyUI/.venv/bin/pip ]; then
  /content/ComfyUI/.venv/bin/pip freeze > "`$BKP/requirements-lock.txt"
  cp -f "`$BKP/requirements-lock.txt" "`$AI_STUDIO/deployment/requirements/requirements-lock.txt"
fi
cp -rf "`$AI_STUDIO/ComfyUI/user" "`$BKP/user" 2>/dev/null || true
cp -rf "`$AI_STUDIO/ComfyUI/manifests" "`$BKP/manifests" 2>/dev/null || true
cp -rf "`$AI_STUDIO/workflows" "`$BKP/workflows" 2>/dev/null || true
echo "Backup saved at `$BKP"
"@

$res = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- '$($remoteCmd.Replace("`r`n", "`n"))'"
Write-Host $res.Output -ForegroundColor Green
