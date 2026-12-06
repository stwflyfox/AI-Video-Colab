param(
    [int]$Port = 17860
)

. "$PSScriptRoot\scripts\tela-common.ps1"

Write-Host "=== Tela-H3-Studio + L4 状态总览 ===" -ForegroundColor Cyan

Write-Host "`n[1] Colab CU 用量与余额:" -ForegroundColor Yellow
$usage = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
Write-Host $usage.Output

Write-Host "`n[2] 活跃会话:" -ForegroundColor Yellow
$sessions = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
Write-Host $sessions.Output

Write-Host "`n[3] 目标会话 ($script:TelaSessionName) 状态:" -ForegroundColor Yellow
$st = Invoke-WslBash "$script:ColabBin status -s $script:TelaSessionName" -AllowFailure
Write-Host $st.Output

if ($st.ExitCode -eq 0) {
    Write-Host "`n[4] 远端 GPU / 磁盘 / Drive / Tela-H3-Studio 校验:" -ForegroundColor Yellow
    $checkCmd = @"
nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader
df -h /content /content/drive 2>/dev/null || df -h /content
curl -fsS -o /dev/null -w "TELA_STUDIO_HTTP=%{http_code}\n" http://127.0.0.1:$Port/ 2>/dev/null || echo "TELA_STUDIO_NOT_RUNNING"
"@ -replace "`r`n", "`n"
    $b64Chk = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($checkCmd))
    $envCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:TelaSessionName -- 'echo $b64Chk | base64 -d | bash'" -AllowFailure
    Write-Host $envCheck.Output
}
