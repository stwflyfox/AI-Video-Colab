param(
    [switch]$Force
)

. "$PSScriptRoot\scripts\common.ps1"

Write-Host "=== 安全停止 Colab 会话 ($script:SessionName) ===" -ForegroundColor Cyan

$statusRes = Invoke-WslBash "$script:ColabBin status -s $script:SessionName" -AllowFailure
if ($statusRes.ExitCode -ne 0) {
    Write-Host "会话 $script:SessionName 当前未运行。" -ForegroundColor DarkGray
    exit 0
}

# 1. If local tunnel (127.0.0.1:8188) is open, check queue locally first before closing the tunnel
$localListen = Get-NetTCPConnection -LocalPort 8188 -State Listen -ErrorAction SilentlyContinue
if ($localListen) {
    try {
        $qLocal = Invoke-RestMethod -Uri "http://127.0.0.1:8188/queue" -TimeoutSec 3
        if ($qLocal.queue_running -and $qLocal.queue_running.Count -gt 0 -and -not $Force) {
            throw "检测到 ComfyUI 仍有正在运行的队列任务！请等待任务完成并确认写入 Drive 后重试，或使用 -Force 强制停止。"
        }
    } catch {
        if ($_.Exception.Message -match '正在运行的队列任务') { throw }
    }
}

# 2. Cleanly close any local WSL SSH tunnel belonging solely to this session so remote SSH check can run
$closeTunnelCmd = @"
pkill -f "[c]olab ssh --proxy-mode -s $script:SessionName" 2>/dev/null || true
pkill -f "[s]sh -N -L .* -s $script:SessionName" 2>/dev/null || true
sleep 1
"@ -replace "`r`n", "`n"
Invoke-WslBash $closeTunnelCmd -AllowFailure | Out-Null

# 3. Check ComfyUI queue & staging .part files in one safe SSH call
Write-Host "正在检查远端 ComfyUI 队列与 Drive 同步状态..." -ForegroundColor Yellow
$preCheckCmd = @'
set -euo pipefail
Q=$(curl -fsS http://127.0.0.1:8188/queue 2>/dev/null || echo "NO_API")
echo "QUEUE=$Q"
PARTS=$(timeout 8 find /content/drive/MyDrive/AI-Studio/models /content/drive/MyDrive/AI-Studio/output /content/drive/MyDrive/AI-Studio/Tela-Studio/outputs -maxdepth 3 -name "*.part" 2>/dev/null || true)
echo "PARTS=$PARTS"
'@ -replace "`r`n", "`n"
$b64Pre = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($preCheckCmd))
$preRes = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'echo $b64Pre | base64 -d | bash'" -AllowFailure

if ($preRes.ExitCode -ne 0) {
    if ($preRes.Output -match '429|Already-active SSH session') {
        if (-not $Force) {
            throw "检测到另一条 SSH 会话（通常是正在运行的 .\start.ps1 隧道）仍在占用连接。请先在 .\start.ps1 窗口按 Ctrl+C 断开隧道后再运行 .\stop.ps1，或使用 -Force 强制释放。"
        }
        Write-Warning "SSH 通道被占用，已指定 -Force，跳过远端队列检查直接释放会话。"
    } elseif (-not $Force) {
        throw "停机前安全检查失败，请确认状态或使用 -Force 强制停止：`n$($preRes.Output)"
    }
} else {
    $qLine = ($preRes.Output -split "`r?`n" | Where-Object { $_ -like 'QUEUE=*' } | Select-Object -First 1)
    if ($qLine -and $qLine -ne 'QUEUE=NO_API' -and $qLine -match '"queue_running"\s*:\s*\[[^\]]' -and -not $Force) {
        throw "检测到 ComfyUI 仍有正在运行的队列任务！请等待任务完成并确认写入 Drive 后重试，或使用 -Force 强制停止。"
    }
    $partsText = ($preRes.Output -split "`r?`n" | Where-Object { $_ -like 'PARTS=*' } | Select-Object -First 1) -replace '^PARTS=', ''
    if ($partsText.Trim() -and -not $Force) {
        throw "检测到 Drive 上仍有未完成的 .part 临时文件：$partsText`n请确认同步完成后再停止，或使用 -Force。"
    }

    # Flush Drive buffers & stop ComfyUI cleanly
    $stopComfyCmd = @'
pkill -f "python.*main\.py" || true
sleep 1
sync
'@ -replace "`r`n", "`n"
    $b64Stop = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($stopComfyCmd))
    Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'echo $b64Stop | base64 -d | bash'" -AllowFailure | Out-Null
}

Write-Host "正在释放会话 $script:SessionName（仅操作本任务会话）..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin stop -s $script:SessionName" -Stream | Out-Null
Write-Host "会话 $script:SessionName 已安全释放，Google Drive 永久资源保留完好。" -ForegroundColor Green
