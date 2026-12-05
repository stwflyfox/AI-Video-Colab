param(
    [string]$Project = ""
)

. "$PSScriptRoot\scripts\common.ps1"

$activeProj = if ($Project) {
    Assert-ValidProjectName $Project
    $Project
} else {
    Get-ActiveProject
}

$relOut = if ($activeProj) { "projects/$activeProj/output" } else { "output" }
Write-Host "=== Google Drive 输出目录 ($relOut) ===" -ForegroundColor Cyan

$res = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'ls -lhR /content/drive/MyDrive/AI-Studio/$relOut 2>/dev/null | head -n 60'" -AllowFailure
Write-Host $res.Output
Write-Host "`n所有成片永久保存于 Google Drive (MyDrive/AI-Studio/$relOut)，默认不自动下载到 Windows。" -ForegroundColor DarkGray
Write-Host "如需打开网页版 Google Drive 查看，可访问：https://drive.google.com/drive/my-drive" -ForegroundColor Yellow
