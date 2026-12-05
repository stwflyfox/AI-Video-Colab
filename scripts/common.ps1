Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:ColabBin = '$HOME/.local/bin/colab'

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
        [switch]$AllowFailure
    )
    $fullCmd = "export PATH=`$HOME/.local/bin:`$PATH SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring`n$Command`n"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($fullCmd.Replace("`r`n", "`n")))
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $rawOut = & wsl -d Ubuntu-24.04 -- bash -lc "echo $b64 | base64 -d | bash" 2>&1
        $rc = $LASTEXITCODE
        $out = ($rawOut | ForEach-Object { $_.ToString() }) -join "`n"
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
    $cmd = @"
B64_ARCHIVE=`$(tar -C '$wslRoot' -czf - scripts/colab-common.sh scripts/init-drive-studio.sh scripts/install-comfyui.sh scripts/install-custom-nodes.sh scripts/download-h3-models.sh scripts/restore-config.sh scripts/warm-model-cache.sh scripts/start-comfyui.sh scripts/verify-environment.py configs/versions.json configs/extra_model_paths.yaml configs/comfy.settings.json | base64 -w0)
$script:ColabBin ssh -s $Session -- "mkdir -p /content/ai-video-scripts /content/ai-video-configs && echo '`$B64_ARCHIVE' | base64 -d | tar --warning=no-timestamp -C /tmp -xzf - && cp -f /tmp/scripts/* /content/ai-video-scripts/ && cp -f /tmp/configs/* /content/ai-video-configs/ && rm -rf /tmp/scripts /tmp/configs && chmod +x /content/ai-video-scripts/*.sh /content/ai-video-scripts/*.py"
"@
    Invoke-WslBash $cmd | Out-Null
}
