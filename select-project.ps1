param(
    [Parameter(Mandatory)][string]$Name
)

. "$PSScriptRoot\scripts\common.ps1"

$cfgPath = Join-Path $script:ProjectRoot "configs\project.json"
$cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json

if ($Name -eq "default") {
    $cfg.active_project = $null
    Write-Host "已切换为默认全局目录 (input=AI-Studio/assets, output=AI-Studio/output)" -ForegroundColor Green
} else {
    Assert-ValidProjectName $Name
    $check = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'test -d /content/drive/MyDrive/AI-Studio/projects/$Name && echo EXISTS'" -AllowFailure
    if ($check.Output -notmatch 'EXISTS') {
        throw "项目 '$Name' 在 Drive 上不存在，请先运行 .\new-project.ps1 -Name $Name"
    }
    $cfg.active_project = $Name
    Write-Host "已切换当前项目为 '$Name' (input=projects/$Name/input, output=projects/$Name/output)" -ForegroundColor Green
}

$cfg.updated_on = (Get-Date -Format "yyyy-MM-dd")
$cfg | ConvertTo-Json -Depth 5 | Set-Content -Path $cfgPath -Encoding UTF8
Write-Host "提示：若 ComfyUI 正在运行，请重新运行 .\start.ps1 应用新的输入输出目录。" -ForegroundColor Yellow
