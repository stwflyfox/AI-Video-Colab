param(
    [string]$Project = "",
    [int]$Port = 8188,
    [switch]$NoTunnel
)

. "$PSScriptRoot\scripts\common.ps1"

$activeProj = if ($Project) {
    Assert-ValidProjectName $Project
    $Project
} else {
    Get-ActiveProject
}

Write-Host "=== 启动 ComfyUI ($script:SessionName) ===" -ForegroundColor Cyan
Ensure-WslSshKey

$statusRes = Invoke-WslBash "$script:ColabBin status -s $script:SessionName" -AllowFailure
if ($statusRes.ExitCode -ne 0) {
    throw "会话 $script:SessionName 不存在或未就绪。请先运行 .\deploy.ps1 -ConfirmBilling。"
}

# Ensure Drive is mounted and configs restored
$driveOk = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'test -d /content/drive/MyDrive/AI-Studio && echo OK'" -AllowFailure
if ($driveOk.Output -notmatch 'OK') {
    throw "Google Drive AI-Studio 未挂载，请先执行 colab drivemount -s $script:SessionName /content/drive"
}

Upload-WorkspaceConfigsAndScripts -Session $script:SessionName
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/restore-config.sh'" | Out-Null

$projArg = if ($activeProj) { $activeProj } else { "" }
$startRes = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'PORT=$Port bash /content/ai-video-scripts/start-comfyui.sh $projArg'"
Write-Host $startRes.Output

if (-not $NoTunnel) {
    Write-Host "`n正在建立合规本地端口转发 http://127.0.0.1:$Port (按 Ctrl+C 断开隧道，不会停止 Colab VM)..." -ForegroundColor Green
    & wsl bash -lc "ssh -N -L 127.0.0.1:${Port}:127.0.0.1:${Port} -o 'ProxyCommand=$script:ColabBin ssh --proxy-mode -s $script:SessionName' -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@colab"
}
