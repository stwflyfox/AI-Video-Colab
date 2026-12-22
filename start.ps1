param(
    [string]$Project = "",
    [int]$Port = 8188,
    [ValidateSet("Auto", "HighTier", "G4", "A100-HighMem", "A100-Std")][string]$Gpu = "Auto",
    [int]$RetryIntervalSeconds = 10,
    [int]$WaveAttempts = 15,
    [int]$CooldownMinutes = 12,
    [bool]$ConfirmBilling = $true,
    [bool]$AcceptH3License = $true,
    [switch]$IncludeOptionalModels,
    [switch]$SkipModels,
    [switch]$SkipPlugins,
    [switch]$ForceDeploy,
    [switch]$NoWarmCache,
    [switch]$CacheRef2VA,
    [switch]$NoTunnel,
    [switch]$NoLan,
    [switch]$NoBrowser,
    [switch]$SkipMiniMaxH3,
    [switch]$EnablePrism,
    [string]$ReuseSession = ""
)

. "$PSScriptRoot\scripts\common.ps1"

$activeProj = if ($Project) {
    Assert-ValidProjectName $Project
    $Project
} else {
    Get-ActiveProject
}

Write-Host "=== AI-Video-Colab 一键启动与重建 ===" -ForegroundColor Cyan
Ensure-WslDistroRunning
Ensure-WslSshKey

Write-Host "[0/7] 正在查询 Colab CU 余额..." -ForegroundColor Yellow
$cuInit = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
if ($cuInit.ExitCode -eq 0 -and $cuInit.Output) {
    Write-Host $cuInit.Output
}

# 1. Check whether a managed session exists and already has Drive + ComfyUI ready
$needDeploy = [bool]$ForceDeploy
if (-not $needDeploy) {
    if ($ReuseSession) {
        $detected = $ReuseSession
        Write-Host "[1/7] 按确认沿用已有显卡会话 $detected" -ForegroundColor Green
    } else {
        $sessRes = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
        if ($sessRes.ExitCode -ne 0) {
            throw "Colab CLI 未授权或会话查询失败，请先在 WSL 中完成登录：`n$($sessRes.Output)"
        }
        $hasG4      = $sessRes.Output -match '\bh3-g4\b'
        $hasA100Hm  = $sessRes.Output -match '\b(h3-a100-hm|h3-a100)\b'
        $a100HmName = if ($hasA100Hm) { $Matches[1] } else { $null }
        $hasA100Std = $sessRes.Output -match '\bh3-a100-std\b'

        $detected = switch ($Gpu) {
            "HighTier"     { if ($hasG4) { "h3-g4" } elseif ($a100HmName) { $a100HmName } }
            "G4"           { if ($hasG4) { "h3-g4" } }
            "A100-HighMem" { $a100HmName }
            "A100-Std"     { if ($hasA100Std) { "h3-a100-std" } }
            default {
                if ($hasG4) { "h3-g4" } elseif ($a100HmName) { $a100HmName }
            }
        }
    }

    if (-not $detected) {
        Write-Host "未检测到运行中的实例，自动进入部署/重建流程 (deploy.ps1)..." -ForegroundColor Yellow
        $needDeploy = $true
    } else {
        Set-ActiveSession $detected
        $readyCheck = Invoke-WslBash "$script:ColabBin ssh -s $detected -- 'test -d /content/drive/MyDrive/AI-Studio -a -x /content/ComfyUI/.venv/bin/python -a -f /content/ComfyUI/main.py && echo ENV_READY || echo ENV_NOT_READY'" -AllowFailure
        if ($readyCheck.ExitCode -ne 0) {
            if ($readyCheck.Output -match '429|Already-active SSH session') {
                throw "检测到另一条 SSH 会话（可能已有 .\start.ps1 正在运行）占用了 $detected 的连接。请先关闭原窗口或运行 .\stop.ps1。"
            }
            $needDeploy = $true
        } elseif ($readyCheck.Output -notmatch 'ENV_READY') {
            Write-Host "实例 $detected 在线但 Drive/ComfyUI 尚未就绪，自动进入部署/重建流程 (deploy.ps1)..." -ForegroundColor Yellow
            $needDeploy = $true
        } else {
            Write-Host "复用已有就绪实例 $detected，跳过重装步骤。" -ForegroundColor Green
            $cuAfter = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
            if ($cuAfter.ExitCode -eq 0 -and $cuAfter.Output) {
                Write-Host $cuAfter.Output
            }
        }
    }
}

if ($needDeploy) {
    & "$PSScriptRoot\deploy.ps1" `
        -ConfirmBilling:$ConfirmBilling `
        -Gpu $Gpu `
        -ReuseSession $ReuseSession `
        -RetryIntervalSeconds $RetryIntervalSeconds `
        -WaveAttempts $WaveAttempts `
        -CooldownMinutes $CooldownMinutes `
        -AcceptH3License:$AcceptH3License `
        -IncludeOptionalModels:$IncludeOptionalModels `
        -SkipModels:$SkipModels `
        -SkipPlugins:$SkipPlugins `
        -SkipMiniMaxH3:$SkipMiniMaxH3 `
        -EnablePrism:$EnablePrism
    $script:SessionName = Get-ActiveSession
}

Write-Host "`n=== 启动 ComfyUI ($script:SessionName) ===" -ForegroundColor Cyan
Upload-WorkspaceConfigsAndScripts -Session $script:SessionName
Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/restore-config.sh'" | Out-Null

if (-not $needDeploy -and -not $SkipMiniMaxH3 -and -not $SkipModels -and $AcceptH3License) {
    Write-Host "[MiniMaxH3] 校验/按需补齐 MiniMax H3 核心与 ControlNet/Turbo LoRA 权重（跳过 Drive 已有文件）..." -ForegroundColor Yellow
    $optFlag = if ($IncludeOptionalModels) { "true" } else { "false" }
    Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'H3_LICENSE_ACCEPTED=true INCLUDE_OPTIONAL=$optFlag bash /content/ai-video-scripts/download-h3-models.sh'" -Stream | Out-Null
}

if (-not $needDeploy -and $EnablePrism) {
    $prismNodeCheck = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'test -f /content/ComfyUI/custom_nodes/Comfyui-Prism-T8/__init__.py && echo PRISM_NODE_OK || echo PRISM_NODE_MISSING'"
    if ($prismNodeCheck.Output -notmatch 'PRISM_NODE_OK') {
        Write-Host "[Prism] 检测到已有实例尚未安装 Comfyui-Prism-T8，正在在线补装节点..." -ForegroundColor Yellow
        Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/install-custom-nodes.sh prism'" -Stream | Out-Null
    }
    if (-not $SkipModels) {
        Write-Host "[Prism] 校验/按需补齐腾讯 Prism 权重与官方工作流（跳过 Drive 已有文件）..." -ForegroundColor Yellow
        Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'bash /content/ai-video-scripts/download-prism-models.sh'" -Stream | Out-Null
    }
}

$warmH3Flag = if ($SkipMiniMaxH3) { "false" } else { "true" }
$warmPrismFlag = if ($EnablePrism) { "true" } else { "false" }
if (-not $NoWarmCache) {
    if ($warmH3Flag -ne "true" -and $warmPrismFlag -ne "true") {
        Write-Host "未启用需要预热的模型组，跳过本地高速盘预热。" -ForegroundColor DarkGray
    } else {
        $ref2vaFlag = if ($CacheRef2VA) { "true" } else { "false" }
        Write-Host "检查并按需预热已选模型权重 (MiniMaxH3=$warmH3Flag, Prism=$warmPrismFlag) 到 Colab 本地高速盘 (/content/model-cache/)..." -ForegroundColor Yellow
        Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'WARM_H3=$warmH3Flag WARM_PRISM=$warmPrismFlag CACHE_REF2VA=$ref2vaFlag bash /content/ai-video-scripts/warm-model-cache.sh'" -Stream | Out-Null
    }
}

$projArg = if ($activeProj) { $activeProj } else { "" }
$startRes = Invoke-WslBash "$script:ColabBin ssh -s $script:SessionName -- 'PORT=$Port bash /content/ai-video-scripts/start-comfyui.sh $projArg'"
Write-Host $startRes.Output

if (-not $NoTunnel) {
    if (-not $NoLan -and (Test-Path "$PSScriptRoot\lan-share.ps1")) {
        try {
            & "$PSScriptRoot\lan-share.ps1" -Enable -Port $Port
        } catch {
            Write-Warning "局域网转发配置跳过（不影响本机访问）：$($_.Exception.Message)"
        }
    }

    Write-Host "`n正在建立合规本地端口转发 http://127.0.0.1:$Port (按 Ctrl+C 断开隧道，不会停止 Colab VM)..." -ForegroundColor Green

    $browserJob = $null
    if (-not $NoBrowser) {
        $regPaths = @(
            "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe"
        )
        $regHits = foreach ($rp in $regPaths) {
            $item = Get-ItemProperty $rp -ErrorAction SilentlyContinue
            if ($item -and $item.PSObject.Properties['(Default)']) { $item.'(Default)' }
        }
        $chromePath = @(
            $regHits,
            "$env:LocalAppData\Google\Chrome\Application\chrome.exe",
            "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
            "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
        ) | ForEach-Object { $_ } | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

        $targetUrl = "http://127.0.0.1:$Port"
        $browserJob = Start-Job -ScriptBlock {
            param($Url, $ChromeExe)
            for ($i = 0; $i -lt 80; $i++) {
                try {
                    $r = Invoke-WebRequest -Uri "$Url/system_stats" -UseBasicParsing -TimeoutSec 2
                    if ($r.StatusCode -eq 200) {
                        if ($ChromeExe -and (Test-Path $ChromeExe)) {
                            Start-Process -FilePath $ChromeExe -ArgumentList $Url | Out-Null
                        } else {
                            Start-Process $Url | Out-Null
                        }
                        return
                    }
                } catch {}
                Start-Sleep -Milliseconds 500
            }
        } -ArgumentList $targetUrl, $chromePath
    }

    $tunnelScript = @"
export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring
exec ssh -N -L 127.0.0.1:${Port}:127.0.0.1:${Port} -o "ProxyCommand=$script:ColabBin ssh --proxy-mode -s $script:SessionName" -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@colab
"@
    $b64Tunnel = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($tunnelScript.Replace("`r`n", "`n")))
    try {
        & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64Tunnel | base64 -d | bash"
    } finally {
        if ($browserJob) {
            Stop-Job -Job $browserJob -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $browserJob -Force -ErrorAction SilentlyContinue | Out-Null
        }
    }
}
