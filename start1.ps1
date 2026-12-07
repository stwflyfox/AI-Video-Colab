param(
    [int]$Port = 17860,
    [ValidateSet("Auto", "HighTier", "LowTier", "G4", "A100-HighMem", "A100-Std", "L4")][string]$Gpu = "Auto",
    [int]$RetryIntervalSeconds = 10,
    [bool]$ConfirmBilling = $true,
    [bool]$AcceptH3License = $true,
    [switch]$IncludeOptionalModels,
    [switch]$SkipModels,
    [switch]$ForceDeploy,
    [switch]$NoWarmCache,
    [switch]$CacheRef2VA,
    [switch]$NoTunnel,
    [switch]$NoLan,
    [switch]$NoBrowser,
    [switch]$NoPopup,
    [string]$ReuseSession = ""
)

. "$PSScriptRoot\scripts\tela-common.ps1"

Write-Host "=== Tela-H3-Studio + L4 + H3 一键启动与重建 (GPU策略: $Gpu, Port: $Port) ===" -ForegroundColor Cyan
Ensure-WslDistroRunning
Ensure-WslSshKey

Write-Host "[0/5] 正在查询 Colab CU 余额..." -ForegroundColor Yellow
$cuInit = Invoke-WslBash "$script:ColabBin usage" -AllowFailure
if ($cuInit.ExitCode -eq 0 -and $cuInit.Output) {
    Write-Host $cuInit.Output
}

# 1. Check active Tela sessions or allocate GPU in 10s retry loop
$sessRes = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
if ($sessRes.ExitCode -ne 0) {
    throw "Colab CLI 未授权或会话查询失败，请先在 WSL 中完成登录：`n$($sessRes.Output)"
}

$hasG4      = $sessRes.Output -match '\btela-g4\b'
$hasA100Hm  = $sessRes.Output -match '\b(tela-a100-hm|tela-a100)\b'
$a100HmName = if ($hasA100Hm) { $Matches[1] } else { $null }
$hasA100Std = $sessRes.Output -match '\btela-a100-std\b'
$hasL4      = $sessRes.Output -match '\btela-l4\b'

$targetSession = if ($ReuseSession) {
    $ReuseSession
} else {
    switch ($Gpu) {
        "HighTier"     { if ($hasG4) { "tela-g4" } elseif ($a100HmName) { $a100HmName } }
        "LowTier"      { if ($hasA100Std) { "tela-a100-std" } elseif ($hasL4) { "tela-l4" } }
        "G4"           { if ($hasG4) { "tela-g4" } }
        "A100-HighMem" { $a100HmName }
        "A100-Std"     { if ($hasA100Std) { "tela-a100-std" } }
        "L4"           { if ($hasL4) { "tela-l4" } }
        default {
            if ($hasG4) { "tela-g4" } elseif ($a100HmName) { $a100HmName } elseif ($hasA100Std) { "tela-a100-std" } elseif ($hasL4) { "tela-l4" }
        }
    }
}

if (-not $targetSession) {
    if (-not $ConfirmBilling) {
        throw "未检测到运行中的 Tela 会话。申请 $Gpu 实例属于计费操作，请确认余额后使用 -ConfirmBilling 参数重试。"
    }

    $candidates = switch ($Gpu) {
        "HighTier" {
            @(
                @{ Session = "tela-g4";      Args = "--gpu G4";              Label = "G4" },
                @{ Session = "tela-a100-hm"; Args = "--gpu A100 --high-mem"; Label = "A100高内存" }
            )
        }
        "LowTier" {
            @(
                @{ Session = "tela-a100-std"; Args = "--gpu A100"; Label = "A100标准版" },
                @{ Session = "tela-l4";       Args = "--gpu L4";   Label = "L4" }
            )
        }
        "G4"           { @(@{ Session = "tela-g4";       Args = "--gpu G4";              Label = "G4" }) }
        "A100-HighMem" { @(@{ Session = "tela-a100-hm";  Args = "--gpu A100 --high-mem"; Label = "A100高内存" }) }
        "A100-Std"     { @(@{ Session = "tela-a100-std"; Args = "--gpu A100";            Label = "A100标准版" }) }
        "L4"           { @(@{ Session = "tela-l4";       Args = "--gpu L4";              Label = "L4" }) }
        default {
            @(
                @{ Session = "tela-g4";       Args = "--gpu G4";              Label = "G4" },
                @{ Session = "tela-a100-hm";  Args = "--gpu A100 --high-mem"; Label = "A100高内存" },
                @{ Session = "tela-a100-std"; Args = "--gpu A100";            Label = "A100标准版" },
                @{ Session = "tela-l4";       Args = "--gpu L4";              Label = "L4" }
            )
        }
    }

    $allowedNames = @($candidates | ForEach-Object { $_.Session })
    if ($allowedNames -contains "tela-a100-hm") { $allowedNames += "tela-a100" }
    $allowedPattern = '\b(' + (($allowedNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\b'

    $attempt = 0
    $allocated = $false
    while (-not $allocated) {
        foreach ($cand in $candidates) {
            $chkSess = Invoke-WslBash "$script:ColabBin sessions" -AllowFailure
            if ($chkSess.ExitCode -eq 0 -and $chkSess.Output -match $allowedPattern) {
                $targetSession = $Matches[1]
                Set-TelaActiveSession $targetSession
                Write-Host "[1/5] 检测到会话 $targetSession 已在服务端就绪，直接复用。" -ForegroundColor Green
                $allocated = $true
                break
            }

            $attempt++
            $ts = Get-Date -Format "HH:mm:ss"
            Write-Host "[1/5] [$ts] 第 $attempt 次尝试申请 $($cand.Label) ($($cand.Session))..." -ForegroundColor Yellow
            $tryRes = Invoke-WslBash "$script:ColabBin new -s $($cand.Session) $($cand.Args)" -AllowFailure
            if ($tryRes.ExitCode -eq 0) {
                $targetSession = $cand.Session
                Set-TelaActiveSession $targetSession
                Write-Host "[1/5] [$ts] 成功申请 $($cand.Label) 实例 ($targetSession)" -ForegroundColor Green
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
} else {
    Set-TelaActiveSession $targetSession
    Write-Host "[1/5] 复用已有 Tela 会话 $targetSession" -ForegroundColor Green
}

# 2. Check Drive mount (popup + Chrome auto-open + retry safeguard)
Write-Host "[2/5] 检查 Google Drive 挂载..." -ForegroundColor Yellow
$driveCheck = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -d /content/drive/MyDrive && echo DRIVE_IS_MOUNTED || echo DRIVE_NOT_MOUNTED'" -AllowFailure
if ($driveCheck.ExitCode -ne 0 -and $driveCheck.Output -match 'HTTP 401|HTTP 403|HTTP 404|Forbidden') {
    throw "当前会话 $targetSession 的 Colab SSH 通道返回权限/失效错误（请先点击【强制停止】释放该旧实例后，再点击【一键启动】重建）：`n$($driveCheck.Output)"
}
if ($driveCheck.ExitCode -ne 0 -and $driveCheck.Output -match '429|Already-active SSH session') {
    throw "检测到另一条 SSH 会话占用了 $targetSession 的连接，请先关闭原窗口或运行 .\stop1.ps1。"
}
if ($driveCheck.Output -notmatch 'DRIVE_IS_MOUNTED') {
    if (-not $NoPopup) {
        $wshell = New-Object -ComObject WScript.Shell
        $popupMsg = "Tela 实例 $targetSession 已就绪，即将挂载 Google Drive。`n`n点击 [确定] 后将自动打开 Chrome 授权页面，请在约 2 分钟内点击允许，然后回到终端按回车继续。`n`n点击 [取消] 可中止。"
        $btn = $wshell.Popup($popupMsg, 0, "Tela-H3-Studio - Google Drive 挂载提示", 0x40041)
        if ($btn -eq 2) {
            throw "用户取消了 Google Drive 挂载。"
        }
    }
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

# 3. Sync Tela scripts & install/verify Tela-H3-Studio + tela engine + models
Write-Host "[3/5] 同步 Tela 部署脚本并检查远端环境..." -ForegroundColor Yellow
Upload-TelaConfigsAndScripts -Session $targetSession

$needInstall = [bool]$ForceDeploy
if (-not $needInstall) {
    $envCheck = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'test -f /content/Tela-H3-Studio/run_tela.py -a -x /content/Tela-H3-Studio/bin/tela -a -d /content/Tela-H3-Studio/.venv && echo TELA_READY || echo TELA_NOT_READY'"
    if ($envCheck.Output -notmatch 'TELA_READY') {
        $needInstall = $true
    }
}

if ($needInstall) {
    Write-Host "[3/5] 安装/更新 tela v0.4.27 引擎与 Tela-H3-Studio 中文版..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'bash /content/tela-scripts/install-tela-studio.sh'" -Stream | Out-Null
} else {
    Write-Host "[3/5] Tela-H3-Studio 已就绪，跳过重复安装。" -ForegroundColor Green
}

if (-not $SkipModels) {
    if ($AcceptH3License) {
        Write-Host "[4/5] 校验并按需补齐 Tela + L4 H3 权重（复用 Drive 存量，跳过已有文件）..." -ForegroundColor Yellow
        $optFlag = if ($IncludeOptionalModels) { "true" } else { "false" }
        Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'H3_LICENSE_ACCEPTED=true INCLUDE_OPTIONAL=$optFlag bash /content/tela-scripts/download-tela-models.sh'" -Stream | Out-Null
    } else {
        Write-Warning "未启用 -AcceptH3License，跳过新模型下载，仅复用 Drive 已有模型。"
    }
}

# 4. Warm local SSD cache by GPU VRAM tier & start Tela-H3-Studio
if (-not $NoWarmCache) {
    $ref2vaFlag = if ($CacheRef2VA) { "true" } else { "false" }
    Write-Host "[5/5] 按当前 GPU 显存分档预热 Tela 核心权重到本地高速盘 (/content/tela-model-cache)..." -ForegroundColor Yellow
    Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'CACHE_REF2VA=$ref2vaFlag bash /content/tela-scripts/warm-tela-cache.sh'" -Stream | Out-Null
} else {
    $noWarmCmd = @'
/content/Tela-H3-Studio/.venv/bin/python - << 'PYEOF'
import json
p = "/content/Tela-H3-Studio/studio_config.json"
d = json.load(open(p, "r", encoding="utf-8"))
d["models_dir"] = "/content/drive/MyDrive/AI-Studio/models"
json.dump(d, open(p, "w", encoding="utf-8"), indent=2)
PYEOF
'@ -replace "`r`n", "`n"
    $b64NoWarm = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($noWarmCmd))
    Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'echo $b64NoWarm | base64 -d | bash'" -AllowFailure | Out-Null
}

Write-Host "`n=== 启动 Tela-H3-Studio 中文创作中台 ($targetSession) ===" -ForegroundColor Cyan
$startRes = Invoke-WslBash "$script:ColabBin ssh -s $targetSession -- 'PORT=$Port bash /content/tela-scripts/start-tela-studio.sh'"
Write-Host $startRes.Output

if (-not $NoTunnel) {
    if (-not $NoLan -and (Test-Path "$PSScriptRoot\lan-share.ps1")) {
        try {
            & "$PSScriptRoot\lan-share.ps1" -Enable -Port $Port
        } catch {
            Write-Warning "局域网转发配置跳过（不影响本机访问）：$($_.Exception.Message)"
        }
    }

    Write-Host "`n正在建立 Tela-H3-Studio 本地端口转发 http://127.0.0.1:$Port (按 Ctrl+C 断开隧道，不会停止 Colab VM)..." -ForegroundColor Green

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
                    $r = Invoke-WebRequest -Uri "$Url/" -UseBasicParsing -TimeoutSec 2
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
export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring BROWSER=`$HOME/.local/bin/open-chrome-wsl
exec ssh -N -L 127.0.0.1:${Port}:127.0.0.1:${Port} -o "ProxyCommand=$script:ColabBin ssh --proxy-mode -s $targetSession" -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@colab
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
