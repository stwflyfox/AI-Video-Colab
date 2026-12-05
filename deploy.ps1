param(
    [bool]$ConfirmBilling = $true,
    [ValidateSet("Auto", "G4", "A100")][string]$Gpu = "Auto",
    [int]$RetryIntervalSeconds = 10,
    [bool]$AcceptH3License = $true,
    [switch]$IncludeOptionalModels,
    [switch]$SkipModels,
    [switch]$SkipPlugins
)

. "$PSScriptRoot\scripts\common.ps1"

Write-Host "=== AI-Video-Colab 一键部署 / 重建 (GPU策略: $Gpu) ===" -ForegroundColor Cyan
Ensure-WslSshKey

# 1. Check active sessions
$sessRes = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
if ($sessRes.ExitCode -ne 0) {
    throw "Colab CLI 未授权或会话查询失败，请先在 WSL 中完成登录：`n$($sessRes.Output)"
}

$targetSession = $script:SessionName
$hasG4 = $sessRes.Output -match '\bh3-g4\b'
$hasA100 = $sessRes.Output -match '\bh3-a100\b'

if ($Gpu -eq "G4" -and $hasG4) {
    $targetSession = "h3-g4"
    Set-ActiveSession $targetSession
    Write-Host "[1/7] 复用已有 G4 会话 $targetSession" -ForegroundColor Green
} elseif ($Gpu -eq "A100" -and $hasA100) {
    $targetSession = "h3-a100"
    Set-ActiveSession $targetSession
    Write-Host "[1/7] 复用已有 A100 High-RAM 会话 $targetSession" -ForegroundColor Green
} elseif ($Gpu -eq "Auto" -and ($hasG4 -or $hasA100)) {
    $targetSession = if ($hasG4) { "h3-g4" } else { "h3-a100" }
    Set-ActiveSession $targetSession
    Write-Host "[1/7] 复用已有会话 $targetSession" -ForegroundColor Green
} else {
    if (-not $ConfirmBilling) {
        throw "未检测到运行中的本任务会话。申请 G4 (~10.05 CU/hr) 或 A100 High-RAM (~13.10 CU/hr) 属于计费操作，请确认余额后使用 -ConfirmBilling 参数重试。"
    }

    $candidates = switch ($Gpu) {
        "G4"   { @(@{ Session = "h3-g4";   Args = "--gpu G4";              Label = "G4" }) }
        "A100" { @(@{ Session = "h3-a100"; Args = "--gpu A100 --high-mem"; Label = "A100 High-RAM" }) }
        default {
            @(
                @{ Session = "h3-g4";   Args = "--gpu G4";              Label = "G4" },
                @{ Session = "h3-a100"; Args = "--gpu A100 --high-mem"; Label = "A100 High-RAM" }
            )
        }
    }

    $attempt = 0
    $allocated = $false
    while (-not $allocated) {
        foreach ($cand in $candidates) {
            # Re-check server sessions before each attempt to avoid duplicate allocation after timeout
            $chkSess = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
            if ($chkSess.ExitCode -eq 0) {
                if ($chkSess.Output -match '\b(h3-g4|h3-a100)\b') {
                    $targetSession = $Matches[1]
                    Set-ActiveSession $targetSession
                    Write-Host "[1/7] 检测到会话 $targetSession 已在服务端就绪，直接复用。" -ForegroundColor Green
                    $allocated = $true
                    break
                }
            }

            $attempt++
            $ts = Get-Date -Format "HH:mm:ss"
            Write-Host "[1/7] [$ts] 第 $attempt 次尝试申请 $($cand.Label) ($($cand.Session))..." -ForegroundColor Yellow
            $tryRes = Invoke-WslBash "$script:ColabBin new -s $($cand.Session) $($cand.Args)" -AllowFailure
            if ($tryRes.ExitCode -eq 0) {
                $targetSession = $cand.Session
                Set-ActiveSession $targetSession
                Write-Host "[1/7] [$ts] 成功申请 $($cand.Label) 实例 ($targetSession)" -ForegroundColor Green
                $allocated = $true
                break
            }

            $errOut = $tryRes.Output
            if ($errOut -match 'InvalidGrantError|authorization code|Backend rejected accelerator') {
                throw "申请 $($cand.Label) 遇到认证或参数拒绝错误，停止循环：`n$errOut"
            }

            Write-Warning "[$ts] $($cand.Label) 申请未成功：$errOut"
            Write-Host "等待 $RetryIntervalSeconds 秒后继续下一轮尝试（按 Ctrl+C 可随时中断）..." -ForegroundColor DarkGray
            Start-Sleep -Seconds $RetryIntervalSeconds
        }
    }
}

# 2. Check Drive mount (must be mounted interactively if not already mounted)
Write-Host "[2/7] 检查 Google Drive 挂载..." -ForegroundColor Yellow
$driveCheck = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'"
if ($driveCheck.Output -notmatch 'DRIVE_IS_MOUNTED') {
    Write-Host "Drive 尚未挂载，请按终端提示完成 Google Drive 交互授权：" -ForegroundColor Yellow
    $dmCmd = @"
export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring BROWSER=`$HOME/.local/bin/open-chrome-wsl
$script:ColabBin drivemount -s $targetSession /content/drive
"@ -replace "`r`n", "`n"
    $b64Dm = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dmCmd))
    & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64Dm | base64 -d | bash"
    $dmExit = $LASTEXITCODE
    $driveVerify = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
    if ($driveVerify.Output -notmatch 'DRIVE_IS_MOUNTED') {
        Write-Warning "首次挂载未就绪（可能因网页授权等待超时），自动重置内核并重试挂载一次..."
        Invoke-WslBash "$script:ColabBin restart-kernel -s $targetSession" -AllowFailure | Out-Null
        & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64Dm | base64 -d | bash"
        $dmExit = $LASTEXITCODE
        $driveVerify = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
        if ($driveVerify.Output -notmatch 'DRIVE_IS_MOUNTED') {
            throw "Drive 挂载失败 (drivemount exit=$dmExit)"
        }
    }
}

# 3. Upload scripts & configs
Write-Host "[3/7] 同步部署脚本与配置到 Colab 实例..." -ForegroundColor Yellow
Upload-WorkspaceConfigsAndScripts -Session $targetSession

# 4. Init AI-Studio on Drive
Write-Host "[4/7] 初始化/核对 Drive AI-Studio 目录与配置..." -ForegroundColor Yellow
$initCmd = @'
set -euo pipefail
bash /content/ai-video-scripts/init-drive-studio.sh
cp -f /content/ai-video-configs/extra_model_paths.yaml /content/drive/MyDrive/AI-Studio/ComfyUI/configs/extra_model_paths.yaml
cp -f /content/ai-video-configs/comfy.settings.json /content/drive/MyDrive/AI-Studio/ComfyUI/configs/comfy.settings.default.json
'@ -replace "`r`n", "`n"
$b64Init = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($initCmd))
Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'echo $b64Init | base64 -d | bash'" | Out-Null

# 5. Install ComfyUI & Manager
Write-Host "[5/7] 安装 ComfyUI v0.47.0、CUDA PyTorch、FFmpeg 与内置 Manager..." -ForegroundColor Yellow
$comfyCmd = @'
set -euo pipefail
bash /content/ai-video-scripts/install-comfyui.sh
bash /content/ai-video-scripts/restore-config.sh
'@ -replace "`r`n", "`n"
$b64Comfy = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($comfyCmd))
Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'echo $b64Comfy | base64 -d | bash'"

# 6. Install plugins
if (-not $SkipPlugins) {
    Write-Host "[6/7] 分批安装核心与扩展插件..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'bash /content/ai-video-scripts/install-custom-nodes.sh all'"
} else {
    Write-Host "[6/7] 跳过插件安装 (-SkipPlugins)" -ForegroundColor DarkGray
}

# 7. Download / verify H3 models if licensed or already present on Drive
if (-not $SkipModels) {
    $hasDriveModels = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -f /content/drive/MyDrive/AI-Studio/ComfyUI/manifests/h3-models-manifest.json && echo PRESENT || echo MISSING'"
    if (-not $AcceptH3License) {
        if ($hasDriveModels.Output -match 'PRESENT') {
            Write-Host "[7/7] 检测到 Drive 上已存在 MiniMax H3 模型清单，将直接复用（如需校验/补全权重请传 -AcceptH3License）。" -ForegroundColor Green
        } else {
            Write-Warning "未指定 -AcceptH3License，跳过 MiniMax H3 权重下载。请先确认部署区域与 MiniMax H3 Community License 合规要求。"
        }
    } else {
        Write-Host "[7/7] 检查并下载/校验 MiniMax H3 权重（跳过已完整存在的 Drive 权重）..." -ForegroundColor Yellow
        $optFlag = if ($IncludeOptionalModels) { "true" } else { "false" }
        Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'H3_LICENSE_ACCEPTED=true INCLUDE_OPTIONAL=$optFlag bash /content/ai-video-scripts/download-h3-models.sh'"
    }
} else {
    Write-Host "[7/7] 跳过模型下载 (-SkipModels)" -ForegroundColor DarkGray
}

Write-Host "部署/重建完成（当前会话: $targetSession）。请运行 .\start.ps1 启动 ComfyUI 并建立本地浏览器转发。" -ForegroundColor Green
