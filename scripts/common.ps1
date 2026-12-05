Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:SessionName = "h3-g4"
$script:ColabBin = "/root/.local/bin/colab"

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
    $out = & wsl bash -lc $Command 2>&1
    $rc = $LASTEXITCODE
    if (-not $AllowFailure -and $rc -ne 0) {
        $text = ($out | Out-String).Trim()
        throw "WSL command failed (exit $rc): $Command`n$text"
    }
    return [PSCustomObject]@{
        ExitCode = $rc
        Output   = ($out | Out-String).Trim()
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
    Invoke-WslBash "$script:ColabBin ssh -s $Session -- 'mkdir -p /content/ai-video-scripts /content/ai-video-configs'"
    $files = @(
        @{ Local = "$wslRoot/configs/versions.json"; Remote = "/content/ai-video-configs/versions.json" },
        @{ Local = "$wslRoot/configs/extra_model_paths.yaml"; Remote = "/content/ai-video-configs/extra_model_paths.yaml" },
        @{ Local = "$wslRoot/configs/comfy.settings.json"; Remote = "/content/ai-video-configs/comfy.settings.json" },
        @{ Local = "$wslRoot/scripts/init-drive-studio.sh"; Remote = "/content/ai-video-scripts/init-drive-studio.sh" },
        @{ Local = "$wslRoot/scripts/install-comfyui.sh"; Remote = "/content/ai-video-scripts/install-comfyui.sh" },
        @{ Local = "$wslRoot/scripts/install-custom-nodes.sh"; Remote = "/content/ai-video-scripts/install-custom-nodes.sh" },
        @{ Local = "$wslRoot/scripts/download-h3-models.sh"; Remote = "/content/ai-video-scripts/download-h3-models.sh" },
        @{ Local = "$wslRoot/scripts/restore-config.sh"; Remote = "/content/ai-video-scripts/restore-config.sh" },
        @{ Local = "$wslRoot/scripts/start-comfyui.sh"; Remote = "/content/ai-video-scripts/start-comfyui.sh" },
        @{ Local = "$wslRoot/scripts/verify-environment.py"; Remote = "/content/ai-video-scripts/verify-environment.py" }
    )
    foreach ($f in $files) {
        Invoke-WslBash "$script:ColabBin upload -s $Session '$($f.Local)' '$($f.Remote)'" | Out-Null
    }
    Invoke-WslBash "$script:ColabBin ssh -s $Session -- 'chmod +x /content/ai-video-scripts/*.sh /content/ai-video-scripts/*.py'" | Out-Null
}
