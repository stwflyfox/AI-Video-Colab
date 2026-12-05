. "$PSScriptRoot\scripts\common.ps1"

Write-Host "=== AI-Video-Colab 状态总览 ===" -ForegroundColor Cyan

Write-Host "`n[1] Colab CU 用量与余额:" -ForegroundColor Yellow
$usage = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
Write-Host $usage.Output

Write-Host "`n[2] 活跃会话:" -ForegroundColor Yellow
$sessions = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
Write-Host $sessions.Output

Write-Host "`n[3] 目标会话 ($script:SessionName) 状态:" -ForegroundColor Yellow
$st = Invoke-WslBash "$script:ColabBin status -s $script:SessionName" -AllowFailure
Write-Host $st.Output

if ($st.ExitCode -eq 0) {
    Write-Host "`n[4] 远端 GPU / 磁盘 / Drive / ComfyUI 校验:" -ForegroundColor Yellow
    $wslRoot = ConvertTo-WslPath $script:ProjectRoot
    $envCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader; df -h /content /content/drive 2>/dev/null || df -h /content; curl -fsS http://127.0.0.1:8188/system_stats 2>/dev/null | head -c 400 || echo COMFYUI_NOT_RUNNING'" -AllowFailure
    Write-Host $envCheck.Output
}
