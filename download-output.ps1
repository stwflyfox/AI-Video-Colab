param(
    [Parameter(Mandatory)][string]$RemoteRelativePath,
    [string]$LocalDir = "$PSScriptRoot\exports"
)

. "$PSScriptRoot\scripts\common.ps1"

if ($RemoteRelativePath -match '\.\.' -or $RemoteRelativePath.StartsWith('/')) {
    throw "非法路径 '$RemoteRelativePath'：仅允许相对于 AI-Studio/ 的安全相对路径，禁止目录穿越。"
}

New-Item -ItemType Directory -Force -Path $LocalDir | Out-Null
$fileName = Split-Path -Leaf $RemoteRelativePath
$destWin = Join-Path $LocalDir $fileName
$destWsl = (ConvertTo-WslPath $LocalDir) + "/" + $fileName
$remoteFull = "/content/drive/MyDrive/AI-Studio/$RemoteRelativePath"

Write-Host "正在按需下载单个文件: $remoteFull -> $destWin" -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin download -s $script:SessionName '$remoteFull' '$destWsl'"
Write-Host "下载完成: $destWin" -ForegroundColor Green
