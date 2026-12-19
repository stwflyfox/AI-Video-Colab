Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot\common.ps1"

$script:TelaSessionConfigPath = Join-Path $script:ProjectRoot "configs\tela-session.json"

function Get-TelaActiveSession {
    if (Test-Path $script:TelaSessionConfigPath) {
        $cfg = Get-Content $script:TelaSessionConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.PSObject.Properties['active_session'] -and $cfg.active_session) {
            return [string]$cfg.active_session
        }
    }
    return "tela-l4"
}

function Set-TelaActiveSession {
    param([Parameter(Mandatory)][string]$SessionName)
    $obj = [PSCustomObject]@{
        active_session = $SessionName
        updated_on     = (Get-Date -Format "yyyy-MM-dd")
    }
    $obj | ConvertTo-Json -Depth 3 | Set-Content -Path $script:TelaSessionConfigPath -Encoding UTF8
    $script:TelaSessionName = $SessionName
}

$script:TelaSessionName = Get-TelaActiveSession

function Upload-TelaConfigsAndScripts {
    param([string]$Session = $script:TelaSessionName)
    $wslRoot = ConvertTo-WslPath $script:ProjectRoot
    $cmd = @"
B64_ARCHIVE=`$(tar -C '$wslRoot' -czf - scripts/install-tela-studio.sh scripts/apply-tela-canvas-patch.sh scripts/download-tela-models.sh scripts/warm-tela-cache.sh scripts/sync-tela-cache-to-drive.sh scripts/start-tela-studio.sh configs/tela-versions.json | base64 -w0)
$script:ColabBin ssh -s $Session -- "mkdir -p /content/tela-scripts /content/tela-configs && echo '`$B64_ARCHIVE' | base64 -d | tar --warning=no-timestamp -C /tmp -xzf - && cp -f /tmp/scripts/* /content/tela-scripts/ && cp -f /tmp/configs/* /content/tela-configs/ && rm -rf /tmp/scripts /tmp/configs && sed -i 's/\r$//' /content/tela-scripts/*.sh && chmod +x /content/tela-scripts/*.sh"
"@
    Invoke-WslBash $cmd | Out-Null
}
