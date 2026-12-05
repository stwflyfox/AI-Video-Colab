param(
    [Parameter(Mandatory)][string]$Name
)

. "$PSScriptRoot\scripts\common.ps1"
Assert-ValidProjectName $Name

Write-Host "=== 创建独立项目: $Name (Google Drive AI-Studio/projects/$Name) ===" -ForegroundColor Cyan

$remoteCmd = @"
set -euo pipefail
PROJ="/content/drive/MyDrive/AI-Studio/projects/$Name"
test -d /content/drive/MyDrive/AI-Studio || { echo "Drive AI-Studio 未挂载" >&2; exit 2; }
mkdir -p "\$PROJ"/{script,storyboard,characters,costumes,reference,input/images,input/videos,input/audio,output/images,output/videos,output/audio,workflows,editing,final}
echo "Created/verified project directories at \$PROJ"
"@

$res = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- '$($remoteCmd.Replace("`r`n", "`n"))'"
Write-Host $res.Output -ForegroundColor Green
