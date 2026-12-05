param(
    [switch]$UpdatePlugins,
    [switch]$Rollback
)

. "$PSScriptRoot\scripts\common.ps1"

Write-Host "=== ComfyUI 与插件安全更新 ($script:SessionName) ===" -ForegroundColor Cyan

if ($Rollback) {
    Write-Host "执行回退：从 Drive deployment/backups 恢复最近一次锁定的 requirements 与插件清单..." -ForegroundColor Yellow
    $rbCmd = @'
LATEST=$(ls -1dt /content/drive/MyDrive/AI-Studio/deployment/backups/* 2>/dev/null | head -n 1)
test -n "$LATEST" && test -f "$LATEST/requirements-lock.txt" && /content/ComfyUI/.venv/bin/pip install -r "$LATEST/requirements-lock.txt"
'@ -replace "`r`n", "`n"
    $b64Rb = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($rbCmd))
    Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'echo $b64Rb | base64 -d | bash'"
    Write-Host "回退完成，请重启 ComfyUI 验证。" -ForegroundColor Green
    exit 0
}

# Pre-update backup on Drive
& "$PSScriptRoot\backup.ps1"

Upload-WorkspaceConfigsAndScripts -Session $script:SessionName
Write-Host "按 configs/versions.json 锁定版本检查并更新 ComfyUI..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/install-comfyui.sh'"

if ($UpdatePlugins) {
    Write-Host "分批检查并更新自定义插件..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/install-custom-nodes.sh all'"
}

Write-Host "更新完成，建议运行 .\status.ps1 与 verify-environment.py 验证。" -ForegroundColor Green
