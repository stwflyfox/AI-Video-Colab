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

# Check ComfyUI queue & running jobs before stopping
$queueCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'curl -fsS http://127.0.0.1:8188/queue 2>/dev/null || echo NO_API'" -AllowFailure
if ($queueCheck.Output -ne "NO_API" -and $queueCheck.Output -match '"queue_running"\s*:\s*\[[^\]]' -and -not $Force) {
    throw "检测到 ComfyUI 仍有正在运行的队列任务！请等待任务完成并确认写入 Drive 后重试，或使用 -Force 强制停止。"
}

# Check any staging .part files
$partCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'find /content/drive/MyDrive/AI-Studio -maxdepth 4 -name \"*.part\" 2>/dev/null || true'" -AllowFailure
if ($partCheck.Output -and -not $Force) {
    throw "检测到 Drive 上仍有未完成的 .part 临时文件：`n$($partCheck.Output)`n请确认同步完成后再停止，或使用 -Force。"
}

# Flush Drive buffers & stop ComfyUI cleanly
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'pkill -f \"python.*main.py\" || true; sync'" -AllowFailure | Out-Null

Write-Host "正在释放会话 $script:SessionName（仅操作本任务会话）..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin stop -s $script:SessionName"
Write-Host "会话 $script:SessionName 已安全释放，Google Drive 永久资源保留完好。" -ForegroundColor Green
