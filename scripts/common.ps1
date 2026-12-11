Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:WslDistro = "Ubuntu-24.04"
$script:WslDistroChecked = $false
$script:ColabBin = '$HOME/.local/bin/colab'

function Ensure-WslDistroRunning {
    param([switch]$ForceCheck)
    if ($script:WslDistroChecked -and -not $ForceCheck) { return }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = (& wsl.exe -l -v 2>&1 | ForEach-Object { $_.ToString() }) -join "`n"
        $clean = $raw -replace "`0", ""
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $line = ($clean -split "`r?`n") | Where-Object { $_ -match [regex]::Escape($script:WslDistro) } | Select-Object -First 1
    if (-not $line) {
        throw "未检测到 WSL 发行版 '$script:WslDistro'，请确认已安装 Ubuntu-24.04。"
    }
    if ($line -notmatch '\bRunning\b') {
        Write-Host "检测到 WSL $script:WslDistro 未启动，正在启动..." -ForegroundColor Yellow
        $prevEap2 = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & wsl.exe -d $script:WslDistro -- echo "WSL_READY" 2>&1 | Out-Null
            $bootRc = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap2
        }
        if ($bootRc -ne 0) {
            throw "启动 WSL $script:WslDistro 失败 (exit $bootRc)。"
        }
        Write-Host "WSL $script:WslDistro 已启动就绪。" -ForegroundColor Green
    }
    $script:WslDistroChecked = $true
}

function Get-ActiveSession {
    $cfgPath = Join-Path $script:ProjectRoot "configs\project.json"
    if (Test-Path $cfgPath) {
        $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.PSObject.Properties['active_session'] -and $cfg.active_session) {
            return [string]$cfg.active_session
        }
    }
    return "h3-a100"
}

function Set-ActiveSession {
    param([Parameter(Mandatory)][string]$SessionName)
    $cfgPath = Join-Path $script:ProjectRoot "configs\project.json"
    $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfg.PSObject.Properties['active_session']) {
        $cfg.active_session = $SessionName
    } else {
        $cfg | Add-Member -NotePropertyName "active_session" -NotePropertyValue $SessionName
    }
    $cfg.updated_on = (Get-Date -Format "yyyy-MM-dd")
    $cfg | ConvertTo-Json -Depth 5 | Set-Content -Path $cfgPath -Encoding UTF8
    $script:SessionName = $SessionName
}

$script:SessionName = Get-ActiveSession

function ConvertTo-WslPath {
    param([Parameter(Mandatory)][string]$WindowsPath)
    $resolved = (Resolve-Path -LiteralPath $WindowsPath).Path
    $drive = $resolved.Substring(0, 1).ToLowerInvariant()
    $rest = $resolved.Substring(2).Replace('\', '/')
    return "/mnt/$drive$rest"
}

function Invoke-WslBash {
    param(
        [Parameter(Mandatory)][string]$Command,
        [switch]$AllowFailure,
        [switch]$Stream
    )
    Ensure-WslDistroRunning
    $effectiveCommand = $Command
    $muxHeader = ""
    if ($env:AI_VIDEO_SSH_MUX_SOCK -and $env:AI_VIDEO_SSH_MUX_SESSION) {
        $muxSockEsc = $env:AI_VIDEO_SSH_MUX_SOCK.Replace("'", "'""'""'")
        $muxSessEsc = $env:AI_VIDEO_SSH_MUX_SESSION.Replace("'", "'""'""'")
        $muxHeader = @"
export AI_VIDEO_SSH_MUX_SOCK='$muxSockEsc' AI_VIDEO_SSH_MUX_SESSION='$muxSessEsc'
_ai_video_colab() {
  if [ "`${1:-}" = "ssh" ] && [ "`${2:-}" = "-s" ] && [ "`${3:-}" = "`$AI_VIDEO_SSH_MUX_SESSION" ] && [ "`${4:-}" = "--" ] && [ -S "`$AI_VIDEO_SSH_MUX_SOCK" ]; then
    shift 4
    if ssh -S "`$AI_VIDEO_SSH_MUX_SOCK" -O check root@colab >/dev/null 2>&1; then
      ssh -S "`$AI_VIDEO_SSH_MUX_SOCK" -T -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@colab "cd /content 2>/dev/null; `$*"
      return `$?
    fi
  fi
  "`$HOME/.local/bin/colab" "`$@"
}

"@
        $effectiveCommand = $effectiveCommand.Replace('$HOME/.local/bin/colab', '_ai_video_colab')
    }
    $fullCmd = "export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring BROWSER=`$HOME/.local/bin/open-chrome-wsl PYTHONUNBUFFERED=1`n$muxHeader$effectiveCommand`n"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($fullCmd.Replace("`r`n", "`n")))
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if ($Stream) {
            $lines = New-Object System.Collections.Generic.List[string]
            & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64 | base64 -d | bash" 2>&1 | ForEach-Object {
                $s = $_.ToString()
                $lines.Add($s)
                Write-Host $s
            }
            $rc = $LASTEXITCODE
            $out = ($lines -join "`n")
        } else {
            $rawOut = & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64 | base64 -d | bash" 2>&1
            $rc = $LASTEXITCODE
            $out = ($rawOut | ForEach-Object { $_.ToString() }) -join "`n"
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if (-not $AllowFailure -and $rc -ne 0) {
        $text = $out.Trim()
        throw "WSL command failed (exit $rc): $Command`n$text"
    }
    return [PSCustomObject]@{
        ExitCode = $rc
        Output   = $out.Trim()
    }
}

function Assert-ValidProjectName {
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -notmatch '^[a-zA-Z0-9_-]{1,64}$') {
        throw "非法项目名 '$Name'：仅允许字母、数字、下划线和连字符（1-64字符），禁止路径穿越。"
    }
}

function Ensure-WslSshKey {
    Invoke-WslBash "mkdir -p ~/.ssh && chmod 700 ~/.ssh && if [ ! -f ~/.ssh/id_ed25519 ] && [ ! -f ~/.ssh/id_ecdsa ]; then ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519; fi" | Out-Null
}

function Get-ActiveProject {
    $cfgPath = Join-Path $script:ProjectRoot "configs\project.json"
    if (Test-Path $cfgPath) {
        $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        return $cfg.active_project
    }
    return $null
}

function Upload-WorkspaceConfigsAndScripts {
    param([string]$Session = $script:SessionName)
    $wslRoot = ConvertTo-WslPath $script:ProjectRoot
    $wfArg = if (Test-Path (Join-Path $script:ProjectRoot "workflows\Prism")) { " workflows/Prism" } else { "" }
    $cmd = @"
B64_ARCHIVE=`$(tar -C '$wslRoot' -czf - scripts/colab-common.sh scripts/init-drive-studio.sh scripts/install-comfyui.sh scripts/install-custom-nodes.sh scripts/download-h3-models.sh scripts/download-prism-models.sh scripts/restore-config.sh scripts/warm-model-cache.sh scripts/start-comfyui.sh scripts/verify-environment.py configs/versions.json configs/extra_model_paths.yaml configs/comfy.settings.json$wfArg | base64 -w0)
$script:ColabBin ssh -s $Session -- "mkdir -p /content/ai-video-scripts /content/ai-video-configs /content/ai-video-workflows/Prism && echo '`$B64_ARCHIVE' | base64 -d | tar --warning=no-timestamp -C /tmp -xzf - && cp -f /tmp/scripts/* /content/ai-video-scripts/ && cp -f /tmp/configs/* /content/ai-video-configs/ && if [ -d /tmp/workflows/Prism ]; then cp -f /tmp/workflows/Prism/*.json /content/ai-video-workflows/Prism/ 2>/dev/null || true; fi && rm -rf /tmp/scripts /tmp/configs /tmp/workflows && sed -i 's/\r$//' /content/ai-video-scripts/*.sh /content/ai-video-scripts/*.py && chmod +x /content/ai-video-scripts/*.sh /content/ai-video-scripts/*.py"
"@
    Invoke-WslBash $cmd | Out-Null
}
