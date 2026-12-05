param(
    [switch]$ConfirmBilling,
    [switch]$AcceptH3License,
    [switch]$IncludeOptionalModels,
    [switch]$SkipModels,
    [switch]$SkipPlugins
)

. "$PSScriptRoot\scripts\common.ps1"

Write-Host "=== AI-Video-Colab 一键部署 (Session: $script:SessionName) ===" -ForegroundColor Cyan
Ensure-WslSshKey

# 1. Check active sessions
$sessRes = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
if ($sessRes.ExitCode -ne 0) {
    throw "Colab CLI 未授权或会话查询失败，请先在 WSL 中完成登录：`n$($sessRes.Output)"
}

$hasSession = $sessRes.Output -match [regex]::Escape($script:SessionName)
if (-not $hasSession) {
    if (-not $ConfirmBilling) {
        throw "未检测到运行中的 '$script:SessionName' 会话。申请 G4 High RAM (~10.05 CU/hr) 属于计费操作，请确认余额后使用 -ConfirmBilling 参数重试。"
    }
    Write-Host "[1/7] 正在申请 G4 实例 ($script:SessionName)..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin new -s $script:SessionName --gpu G4"
} else {
    Write-Host "[1/7] 复用已有会话 $script:SessionName" -ForegroundColor Green
}

# 2. Check Drive mount (must be mounted interactively if not already mounted)
Write-Host "[2/7] 检查 Google Drive 挂载..." -ForegroundColor Yellow
$driveCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'test -d /content/drive/MyDrive && echo MOUNTED || echo NOT_MOUNTED'"
if ($driveCheck.Output -notmatch 'MOUNTED') {
    Write-Host "Drive 尚未挂载，请按终端提示完成 Google Drive 交互授权：" -ForegroundColor Yellow
    & wsl bash -lc "$script:ColabBin drivemount -s $script:SessionName /content/drive"
    if ($LASTEXITCODE -ne 0) { throw "Drive 挂载失败" }
}

# 3. Upload scripts & configs
Write-Host "[3/7] 同步部署脚本与配置到 Colab 实例..." -ForegroundColor Yellow
Upload-WorkspaceConfigsAndScripts -Session $script:SessionName

# 4. Init AI-Studio on Drive
Write-Host "[4/7] 初始化 Drive AI-Studio 目录与配置..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/init-drive-studio.sh && cp -f /content/ai-video-configs/extra_model_paths.yaml /content/drive/MyDrive/AI-Studio/ComfyUI/configs/extra_model_paths.yaml && cp -f /content/ai-video-configs/comfy.settings.json /content/drive/MyDrive/AI-Studio/ComfyUI/configs/comfy.settings.default.json'"

# 5. Install ComfyUI & Manager
Write-Host "[5/7] 安装 ComfyUI v0.47.0、CUDA PyTorch、FFmpeg 与内置 Manager..." -ForegroundColor Yellow
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/install-comfyui.sh && bash /content/ai-video-scripts/restore-config.sh'"

# 6. Install plugins
if (-not $SkipPlugins) {
    Write-Host "[6/7] 分批安装核心与扩展插件..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/install-custom-nodes.sh all'"
} else {
    Write-Host "[6/7] 跳过插件安装 (-SkipPlugins)" -ForegroundColor DarkGray
}

# 7. Download H3 models if licensed
if (-not $SkipModels) {
    if (-not $AcceptH3License) {
        Write-Warning "未指定 -AcceptH3License，跳过 MiniMax H3 权重下载。请先确认部署区域与 MiniMax H3 Community License 合规要求。"
    } else {
        Write-Host "[7/7] 检查并下载 MiniMax H3 权重到 Google Drive..." -ForegroundColor Yellow
        $optFlag = if ($IncludeOptionalModels) { "true" } else { "false" }
        Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'H3_LICENSE_ACCEPTED=true INCLUDE_OPTIONAL=$optFlag bash /content/ai-video-scripts/download-h3-models.sh'"
    }
} else {
    Write-Host "[7/7] 跳过模型下载 (-SkipModels)" -ForegroundColor DarkGray
}

Write-Host "部署流程执行完成。请运行 .\start.ps1 启动 ComfyUI 并建立本地浏览器转发。" -ForegroundColor Green
