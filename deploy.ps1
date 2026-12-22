param(
    [bool]$ConfirmBilling = $true,
    [ValidateSet("Auto", "HighTier", "G4", "A100-HighMem", "A100-Std")][string]$Gpu = "Auto",
    [int]$RetryIntervalSeconds = 10,
    [int]$WaveAttempts = 15,
    [int]$CooldownMinutes = 12,
    [bool]$AcceptH3License = $true,
    [switch]$IncludeOptionalModels,
    [switch]$SkipModels,
    [switch]$SkipPlugins,
    [switch]$SkipMiniMaxH3,
    [switch]$EnablePrism,
    [string]$ReuseSession = ""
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
$hasG4      = $sessRes.Output -match '\bh3-g4\b'
$hasA100Hm  = $sessRes.Output -match '\b(h3-a100-hm|h3-a100)\b'
$a100HmName = if ($hasA100Hm) { $Matches[1] } else { $null }
$hasA100Std = $sessRes.Output -match '\bh3-a100-std\b'

$reusable = if ($ReuseSession) {
    $ReuseSession
} else {
    switch ($Gpu) {
        "HighTier"     { if ($hasG4) { "h3-g4" } elseif ($a100HmName) { $a100HmName } }
        "G4"           { if ($hasG4) { "h3-g4" } }
        "A100-HighMem" { $a100HmName }
        "A100-Std"     { if ($hasA100Std) { "h3-a100-std" } }
        default {
            if ($hasG4) { "h3-g4" } elseif ($a100HmName) { $a100HmName }
        }
    }
}

if ($reusable) {
    $targetSession = $reusable
    Set-ActiveSession $targetSession
    Write-Host "[1/7] 复用已有会话 $targetSession" -ForegroundColor Green
} else {
    if (-not $ConfirmBilling) {
        throw "未检测到运行中的本任务会话。申请 $Gpu 实例属于计费操作，请确认余额后使用 -ConfirmBilling 参数重试。"
    }

    $candidates = switch ($Gpu) {
        "HighTier" {
            @(
                @{ Session = "h3-g4";      Args = "--gpu G4";              Label = "G4" },
                @{ Session = "h3-a100-hm"; Args = "--gpu A100 --high-mem"; Label = "A100高内存" }
            )
        }
        "G4"           { @(@{ Session = "h3-g4";       Args = "--gpu G4";              Label = "G4" }) }
        "A100-HighMem" { @(@{ Session = "h3-a100-hm";  Args = "--gpu A100 --high-mem"; Label = "A100高内存" }) }
        "A100-Std"     { @(@{ Session = "h3-a100-std"; Args = "--gpu A100";            Label = "A100标准版" }) }
        default {
            @(
                @{ Session = "h3-g4";       Args = "--gpu G4";              Label = "G4" },
                @{ Session = "h3-a100-hm";  Args = "--gpu A100 --high-mem"; Label = "A100高内存" }
            )
        }
    }

    $allowedNames = @($candidates | ForEach-Object { $_.Session })
    if ($allowedNames -contains "h3-a100-hm") { $allowedNames += "h3-a100" }
    $allowedPattern = '\b(' + (($allowedNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\b'

    $attempt = 0
    $waveIndex = 1
    $waveAttempt = 0
    $allocated = $false
    while (-not $allocated) {
        foreach ($cand in $candidates) {
            # Re-check server sessions before each attempt to avoid duplicate allocation after timeout
            $chkSess = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
            if ($chkSess.ExitCode -eq 0) {
                if ($chkSess.Output -match $allowedPattern) {
                    $targetSession = $Matches[1]
                    Set-ActiveSession $targetSession
                    Write-Host "[1/7] 检测到会话 $targetSession 已在服务端就绪，直接复用。" -ForegroundColor Green
                    $allocated = $true
                    break
                }
            }

            $attempt++
            $waveAttempt++
            $ts = Get-Date -Format "HH:mm:ss"
            $waveTag = if ($WaveAttempts -gt 0) { " | 第 $waveIndex 波 $waveAttempt/$WaveAttempts" } else { "" }
            Write-Host "[1/7] [$ts] 第 $attempt 次尝试申请 $($cand.Label) ($($cand.Session))$waveTag..." -ForegroundColor Yellow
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
            $waitInfo = Wait-ColabRetryBackoff `
                -WaveAttempt $waveAttempt `
                -WaveIndex $waveIndex `
                -BaseIntervalSeconds $RetryIntervalSeconds `
                -WaveAttempts $WaveAttempts `
                -CooldownMinutes $CooldownMinutes `
                -ErrorOutput $errOut
            if ($waitInfo.EnteredCooldown) {
                $waveIndex++
                $waveAttempt = 0
                break
            }
        }
    }
}

$cuAfter = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
if ($cuAfter.ExitCode -eq 0 -and $cuAfter.Output) {
    Write-Host $cuAfter.Output
}

# 2. Check Drive mount (must be mounted interactively if not already mounted)
Write-Host "[2/7] 检查 Google Drive 挂载..." -ForegroundColor Yellow
$driveCheck = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
if ($driveCheck.ExitCode -ne 0 -and $driveCheck.Output -match 'HTTP 401|HTTP 403|HTTP 404|Forbidden') {
    throw "当前会话 $targetSession 的 Colab SSH 通道返回权限/失效错误（请先点击【强制停止】释放该旧实例后，再点击【一键启动】重建）：`n$($driveCheck.Output)"
}
if ($driveCheck.ExitCode -ne 0 -and $driveCheck.Output -match '429|Already-active SSH session') {
    throw "检测到另一条 SSH 会话占用了 $targetSession 的连接，请先关闭原窗口或运行 .\stop.ps1。"
}
if ($driveCheck.Output -notmatch 'DRIVE_IS_MOUNTED') {
    Write-Host "[DRIVE_AUTH_PROMPT]"
    Write-Host "Drive 尚未挂载，请按终端提示完成 Google Drive 交互授权：" -ForegroundColor Yellow
    if ($env:AI_VIDEO_GUI -eq "1") {
        $dmCmd = @"
export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring BROWSER=true PYTHONUNBUFFERED=1
FIFO="/tmp/ai_video_dm_in_`$`$.fifo"
CONFIRM="/tmp/ai_video_dm_confirm.ok"
rm -f "`$FIFO" "`$CONFIRM"
mkfifo "`$FIFO"
exec 3<>"`$FIFO"
(
  while [ ! -f "`$CONFIRM" ]; do
    sleep 0.2
  done
  printf '\n' >&3
  rm -f "`$CONFIRM"
) &
FEEDER_PID=`$!
cleanup() {
  kill "`$FEEDER_PID" 2>/dev/null || true
  exec 3>&- 3<&- 2>/dev/null || true
  rm -f "`$FIFO" "`$CONFIRM" /tmp/ai_video_dm.sh
}
trap cleanup EXIT
pkill -f "[c]olab drivemount -s $targetSession" 2>/dev/null || true
setsid -w "`$HOME/.local/bin/colab" drivemount -s $targetSession /content/drive <&3
"@ -replace "`r`n", "`n"
    } else {
        $dmCmd = @"
trap 'rm -f /tmp/ai_video_dm.sh' EXIT
export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring BROWSER=`$HOME/.local/bin/open-chrome-wsl PYTHONUNBUFFERED=1
$script:ColabBin drivemount -s $targetSession /content/drive
"@ -replace "`r`n", "`n"
    }
    $b64Dm = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dmCmd))
    $dmRunner = "echo $b64Dm | base64 -d > /tmp/ai_video_dm.sh && bash /tmp/ai_video_dm.sh"
    & wsl -d Ubuntu-24.04 -- bash -lc $dmRunner
    $dmExit = $LASTEXITCODE
    $driveVerify = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
    if ($driveVerify.ExitCode -ne 0 -and $driveVerify.Output -match 'HTTP 401|HTTP 403|HTTP 404|Forbidden') {
        throw "Drive 已触发挂载，但会话 $targetSession 的 Colab SSH 通道返回权限/失效错误（请先点击【强制停止】释放该旧实例后，再点击【一键启动】重建）：`n$($driveVerify.Output)"
    }
    if ($driveVerify.Output -notmatch 'DRIVE_IS_MOUNTED') {
        Write-Warning "首次挂载未就绪（可能因网页授权等待超时），自动重置内核并重试挂载一次..."
        Invoke-WslBash "$script:ColabBin restart-kernel -s $targetSession" -AllowFailure | Out-Null
        Write-Host "[DRIVE_AUTH_PROMPT]"
        & wsl -d Ubuntu-24.04 -- bash -lc $dmRunner
        $dmExit = $LASTEXITCODE
        $driveVerify = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
        if ($driveVerify.ExitCode -ne 0 -and $driveVerify.Output -match 'HTTP 401|HTTP 403|HTTP 404|Forbidden') {
            throw "会话 $targetSession 的 Colab SSH 通道返回权限/失效错误（请先点击【强制停止】释放该旧实例后，再点击【一键启动】重建）：`n$($driveVerify.Output)"
        }
        if ($driveVerify.Output -notmatch 'DRIVE_IS_MOUNTED') {
            throw "Drive 挂载失败 (drivemount exit=$dmExit)"
        }
    }
    Write-Host "[DRIVE_AUTH_VERIFIED]" -ForegroundColor Green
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
Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'echo $b64Comfy | base64 -d | bash'" -Stream | Out-Null

# 6. Install plugins
if (-not $SkipPlugins) {
    Write-Host "[6/7] 分批安装核心与扩展插件..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'bash /content/ai-video-scripts/install-custom-nodes.sh all'" -Stream | Out-Null
    if ($EnablePrism) {
        Write-Host "[6/7] 安装腾讯 Prism ComfyUI 节点 (Comfyui-Prism-T8)..." -ForegroundColor Yellow
        Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'bash /content/ai-video-scripts/install-custom-nodes.sh prism'" -Stream | Out-Null
    }
} else {
    Write-Host "[6/7] 跳过插件安装 (-SkipPlugins)" -ForegroundColor DarkGray
}

# 7. Download / verify H3 & Prism models
if ($SkipMiniMaxH3) {
    Write-Host "[7/7] 未勾选 MiniMaxH3，跳过 MiniMax H3 权重下载/校验 (-SkipMiniMaxH3)" -ForegroundColor DarkGray
} elseif (-not $SkipModels) {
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
        Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'H3_LICENSE_ACCEPTED=true INCLUDE_OPTIONAL=$optFlag bash /content/ai-video-scripts/download-h3-models.sh'" -Stream | Out-Null
    }
} else {
    Write-Host "[7/7] 跳过模型下载 (-SkipModels)" -ForegroundColor DarkGray
}

if ($EnablePrism) {
    if ($SkipModels) {
        Write-Host "[7/7] 已跳过腾讯 Prism 新模型下载 (-SkipModels)，仅复用 Drive 已有模型。" -ForegroundColor DarkGray
    } else {
        Write-Host "[7/7] 检查并下载/校验腾讯 Prism 7 组件权重与官方工作流（跳过已完整存在的 Drive 权重）..." -ForegroundColor Yellow
        Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'bash /content/ai-video-scripts/download-prism-models.sh'" -Stream | Out-Null
    }
}

Write-Host "部署/重建完成（当前会话: $targetSession）。请运行 .\start.ps1 启动 ComfyUI 并建立本地浏览器转发。" -ForegroundColor Green
