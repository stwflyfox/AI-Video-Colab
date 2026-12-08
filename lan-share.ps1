param(
    [switch]$Enable,
    [switch]$Disable,
    [switch]$Status,
    [int]$Port = 8188,
    [int[]]$Ports = @(),
    [string]$ListenIP = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$targetPorts = if ($Ports -and $Ports.Count -gt 0) {
    @($Ports | Select-Object -Unique)
} else {
    @($Port)
}

function Test-IsAdmin {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PrivateLanIP {
    $profiles = Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object {
        $_.NetworkCategory -eq "Private"
    }
    foreach ($p in $profiles) {
        $ip = Get-NetIPAddress -InterfaceIndex $p.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch '^169\.254\.' -and $_.IPAddress -ne '127.0.0.1' } |
            Select-Object -First 1
        if ($ip) { return $ip.IPAddress }
    }
    return $null
}

if ($Enable -and $Disable) {
    throw "不能同时指定 -Enable 和 -Disable。"
}

if ($Enable) {
    if (-not (Test-IsAdmin)) {
        throw "启用局域网端口转发需要管理员权限，请以 [管理员身份运行] PowerShell 后重试。"
    }
    if (-not $ListenIP) {
        $ListenIP = Get-PrivateLanIP
    }
    if (-not $ListenIP) {
        throw "未检测到 Private（专用网络）的局域网 IPv4 地址，请通过 -ListenIP 手动指定。"
    }

    foreach ($p in $targetPorts) {
        $ruleName = "AI-Video-Colab ComfyUI LAN ($p)"
        # Remove any old proxy rule on this port/IP before adding cleanly
        & netsh interface portproxy delete v4tov4 listenaddress=$ListenIP listenport=$p 2>$null | Out-Null
        & netsh interface portproxy add v4tov4 listenaddress=$ListenIP listenport=$p connectaddress=127.0.0.1 connectport=$p | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "netsh portproxy 添加失败 (port=$p, exit=$LASTEXITCODE)" }

        Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule | Out-Null
        New-NetFirewallRule `
            -DisplayName $ruleName `
            -Direction Inbound `
            -Protocol TCP `
            -LocalPort $p `
            -LocalAddress $ListenIP `
            -RemoteAddress LocalSubnet `
            -Profile Private `
            -Action Allow | Out-Null

        Write-Host "已开启局域网访问（仅限 Private 同网段）：http://${ListenIP}:${p}" -ForegroundColor Green
    }
    Write-Host "提示：请保持启动器运行（维持 SSH 隧道），局域网设备方可正常打开。" -ForegroundColor Yellow
} elseif ($Disable) {
    if (-not (Test-IsAdmin)) {
        throw "关闭局域网端口转发需要管理员权限，请以 [管理员身份运行] PowerShell 后重试。"
    }
    $proxies = & netsh interface portproxy show v4tov4
    foreach ($p in $targetPorts) {
        $ruleName = "AI-Video-Colab ComfyUI LAN ($p)"
        foreach ($line in $proxies) {
            if ($line -match "^\s*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\s+$p\s+") {
                $ip = $Matches[1]
                & netsh interface portproxy delete v4tov4 listenaddress=$ip listenport=$p | Out-Null
            }
        }
        Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule | Out-Null
        Write-Host "已关闭端口 $p 的局域网转发并移除防火墙放行规则。" -ForegroundColor Green
    }
}

Write-Host "`n=== 局域网共享状态 (Ports: $($targetPorts -join ', ')) ===" -ForegroundColor Cyan
Write-Host "[1] netsh portproxy 规则:" -ForegroundColor Yellow
& netsh interface portproxy show v4tov4
foreach ($p in $targetPorts) {
    $ruleName = "AI-Video-Colab ComfyUI LAN ($p)"
    Write-Host "[2] 防火墙规则 (Port $p):" -ForegroundColor Yellow
    $fw = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
    if ($fw) {
        $fw | Select-Object DisplayName,Enabled,Profile,Direction,Action | Format-Table -AutoSize
    } else {
        Write-Host "未配置防火墙放行规则 ($ruleName)" -ForegroundColor DarkGray
    }
    Write-Host "[3] 本机端口 $p 监听状态:" -ForegroundColor Yellow
    $listeners = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
    if ($listeners) {
        $listeners | Select-Object LocalAddress,LocalPort,State | Format-Table -AutoSize
    } else {
        Write-Host "当前 127.0.0.1:$p 未监听（请启动 SSH 隧道）。" -ForegroundColor DarkGray
    }
}
