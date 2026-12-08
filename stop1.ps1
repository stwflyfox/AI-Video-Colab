param(
    [switch]$Force,
    [int]$Port = 17860
)

. "$PSScriptRoot\scripts\tela-common.ps1"

Write-Host "=== 安全停止 Tela-H3-Studio Colab 会话 ($script:TelaSessionName) ===" -ForegroundColor Cyan

$statusRes = Invoke-WslBash "$script:ColabBin status -s $script:TelaSessionName" -AllowFailure
if ($statusRes.ExitCode -ne 0) {
    Write-Host "会话 $script:TelaSessionName 当前未运行。" -ForegroundColor DarkGray
    exit 0
}

# 1. Close local WSL SSH tunnel belonging solely to this Tela session
$closeTunnelCmd = @"
pkill -f "[c]olab ssh --proxy-mode -s $script:TelaSessionName" 2>/dev/null || true
pkill -f "[s]sh -N -L .* -s $script:TelaSessionName" 2>/dev/null || true
sleep 1
"@ -replace "`r`n", "`n"
Invoke-WslBash $closeTunnelCmd -AllowFailure | Out-Null

# 2. Check remote running tela tasks & Drive .part files
Write-Host "正在检查远端 Tela 渲染任务与 Drive 同步状态..." -ForegroundColor Yellow
$preCheckCmd = @'
set -euo pipefail
RUNNING_TELA=$(ps aux | grep -E '[t]ela (render|quantize)' || true)
echo "RUNNING_TELA=$RUNNING_TELA"
PARTS=$(timeout 8 find /content/drive/MyDrive/AI-Studio/models /content/drive/MyDrive/AI-Studio/output /content/drive/MyDrive/AI-Studio/Tela-Studio/outputs -maxdepth 3 -name "*.part" 2>/dev/null || true)
echo "PARTS=$PARTS"
'@ -replace "`r`n", "`n"
$b64Pre = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($preCheckCmd))
$preRes = Invoke-WslBash "$script:ColabBin ssh -s $script:TelaSessionName -- 'echo $b64Pre | base64 -d | bash'" -AllowFailure

if ($preRes.ExitCode -ne 0) {
    if (-not $Force) {
        throw "停机前安全检查失败，请确认状态或使用 -Force 强制停止：`n$($preRes.Output)"
    }
} else {
    $runText = ($preRes.Output -split "`r?`n" | Where-Object { $_ -like 'RUNNING_TELA=*' } | Select-Object -First 1) -replace '^RUNNING_TELA=', ''
    if ($runText.Trim() -and -not $Force) {
        throw "检测到 Tela 仍有正在进行的渲染/量化任务：`n$runText`n请等待完成并写入 Drive 后重试，或使用 -Force 强制停止。"
    }
    $partsText = ($preRes.Output -split "`r?`n" | Where-Object { $_ -like 'PARTS=*' } | Select-Object -First 1) -replace '^PARTS=', ''
    if ($partsText.Trim() -and -not $Force) {
        throw "检测到 Drive 上仍有未完成的 .part 临时文件：$partsText`n请确认同步完成后再停止，或使用 -Force。"
    }

    $stopCmd = @'
pkill -f "run_tela\.py|studio\.app" || true
sleep 1
if [ -x /content/tela-scripts/sync-tela-cache-to-drive.sh ]; then
  bash /content/tela-scripts/sync-tela-cache-to-drive.sh || true
fi
sync
'@ -replace "`r`n", "`n"
    $b64Stop = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($stopCmd))
    Invoke-WslBash "$script:ColabBin ssh -s $script:TelaSessionName -- 'echo $b64Stop | base64 -d | bash'" -Stream -AllowFailure | Out-Null
}

Write-Host "正在释放会话 $script:TelaSessionName（仅操作 Tela 会话）..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin stop -s $script:TelaSessionName" -Stream | Out-Null
Write-Host "会话 $script:TelaSessionName 已安全释放，Google Drive 永久资源（模型/输出/配置）保留完好。" -ForegroundColor Green
