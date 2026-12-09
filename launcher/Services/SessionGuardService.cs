using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;
using AiVideoLauncher.Models;

namespace AiVideoLauncher.Services;

public sealed record ActiveColabSession(
    string Name,
    string Endpoint,
    string Hardware,
    string Shape,
    bool IsAnonymous,
    string Variant = "GPU"
);

public sealed record RemotePreStopCheckResult(
    bool CanSafeStop,
    string? BlockingReason,
    string Summary
);

public static class SessionGuardService
{
    private const string WslEnvPrefix =
        "export PATH=\"$HOME/.local/bin:$PATH\" " +
        "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt " +
        "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring " +
        "PYTHONUNBUFFERED=1";

    public static async Task<List<ActiveColabSession>> GetAllActiveSessionsAsync(CancellationToken ct)
    {
        var result = new List<ActiveColabSession>();
        var output = await RunWslScriptAsync($"{WslEnvPrefix}\ncolab sessions\n", TimeSpan.FromSeconds(60), ct);

        foreach (var rawLine in output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var m = Regex.Match(
                rawLine,
                @"^\s*\[([^\]]+)\]\s+(\S+)\s*\|\s*Hardware:\s*([^|]+)\|\s*Shape:\s*([^|]+)\|\s*Variant:\s*(\S+)",
                RegexOptions.IgnoreCase);
            if (!m.Success)
            {
                continue;
            }

            var name = m.Groups[1].Value.Trim();
            var endpoint = m.Groups[2].Value.Trim();
            var hw = m.Groups[3].Value.Trim();
            var shape = m.Groups[4].Value.Trim();
            var variant = m.Groups[5].Value.Trim();
            var isAnon = name == "?";
            result.Add(new ActiveColabSession(name, endpoint, hw, shape, isAnon, variant));
        }

        return result;
    }

    public static async Task<List<ActiveColabSession>> GetActiveGpuSessionsAsync(CancellationToken ct)
    {
        var all = await GetAllActiveSessionsAsync(ct);
        return all
            .Where(s => string.Equals(s.Variant, "GPU", StringComparison.OrdinalIgnoreCase))
            .ToList();
    }

    public static async Task CleanupOrphanProcessesAsync(
        string workspaceRoot,
        IEnumerable<string> sessionNames,
        Action<string> onLog,
        CancellationToken ct)
    {
        // 1. Precisely kill only orphan powershell.exe running start.ps1/start1.ps1/deploy.ps1 in this workspace
        try
        {
            var escapedRoot = Regex.Escape(workspaceRoot.TrimEnd('\\', '/'));
            var psKillCmd =
                $"$rootPat = '{escapedRoot.Replace("'", "''")}'; " +
                "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" -ErrorAction SilentlyContinue | ForEach-Object { " +
                "  $cl = [string]$_.CommandLine; " +
                "  if ($_.ProcessId -ne $PID -and $cl -match $rootPat -and $cl -match '(start\\.ps1|start1\\.ps1|deploy\\.ps1)') { " +
                "    Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; " +
                "    Write-Output ('KILLED_ORPHAN_PS=' + $_.ProcessId) " +
                "  } " +
                "}";

            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -Command \"{psKillCmd.Replace("\"", "\\\"")}\"",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8,
                CreateNoWindow = true
            };

            using var proc = Process.Start(psi);
            if (proc != null)
            {
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(8));
                var stdout = await proc.StandardOutput.ReadToEndAsync(tCts.Token);
                await proc.WaitForExitAsync(tCts.Token);

                foreach (var line in stdout.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
                {
                    if (line.StartsWith("KILLED_ORPHAN_PS=", StringComparison.Ordinal))
                    {
                        var pid = line["KILLED_ORPHAN_PS=".Length..].Trim();
                        onLog($"[清理] 已精准结束遗留孤儿 PowerShell 进程 (PID={pid})。");
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            onLog($"[清理提示] 扫描孤儿 PowerShell 进程时跳过异常: {ex.Message}");
        }

        // 2. Clean stale WSL drivemount / temp scripts / SSH tunnel processes
        var sb = new StringBuilder();
        sb.AppendLine("pkill -f 'ai_video_dm\\.sh' 2>/dev/null || true");
        sb.AppendLine("pkill -f '[c]olab drivemount' 2>/dev/null || true");
        sb.AppendLine("rm -f /tmp/ai_video_dm*");

        foreach (var rawName in sessionNames.Where(n => !string.IsNullOrWhiteSpace(n) && n != "?").Distinct(StringComparer.Ordinal))
        {
            if (!Regex.IsMatch(rawName, @"^[a-zA-Z0-9_-]+$")) continue;
            sb.AppendLine($"pkill -f \"[c]olab ssh --proxy-mode -s {rawName}\" 2>/dev/null || true");
            sb.AppendLine($"pkill -f \"[s]sh -N -L .* -s {rawName}\" 2>/dev/null || true");
        }

        try
        {
            await RunWslScriptAsync(sb.ToString(), TimeSpan.FromSeconds(8), ct);
            onLog("[清理] 已清理 WSL 残留挂载与 SSH 通道进程。");
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            onLog($"[清理提示] WSL 进程清理跳过异常: {ex.Message}");
        }
    }

    public static async Task<string> AdoptAnonymousSessionAsync(
        ActiveColabSession session,
        LauncherModeKind mode,
        Action<string> onLog,
        CancellationToken ct)
    {
        if (!Regex.IsMatch(session.Endpoint, @"^[a-zA-Z0-9_-]+$"))
        {
            throw new InvalidOperationException($"非法云端 endpoint: {session.Endpoint}");
        }

        var prefix = mode == LauncherModeKind.TelaStudio ? "tela" : "h3";
        var hwUpper = session.Hardware.Trim().ToUpperInvariant();
        var isHighRam = session.Shape.Contains("high", StringComparison.OrdinalIgnoreCase);
        var suffix = hwUpper switch
        {
            "A100" => isHighRam ? "a100-hm" : "a100-std",
            "G4" => "g4",
            "L4" => "l4",
            _ => hwUpper.ToLowerInvariant()
        };
        var adoptedName = $"{prefix}-{suffix}";
        var shapeEnumName = isHighRam ? "HIGH_RAM" : "STANDARD";

        onLog($"[纳管] 正在将无名云端实例 {session.Endpoint} ({session.Hardware}) 纳管为会话 {adoptedName} ...");

        var pyScript =
            "import sys\n" +
            "from colab_cli.common import state\n" +
            "from colab_cli.state import SessionState\n" +
            "ep, name, hw, shape_name = sys.argv[1:5]\n" +
            "match = next((a for a in state.client.list_assignments() if a.endpoint == ep), None)\n" +
            "if match is None:\n" +
            "    raise SystemExit(f'Assignment not found on server: {ep}')\n" +
            "s = SessionState(\n" +
            "    name=name,\n" +
            "    token=match.runtime_proxy_info.token,\n" +
            "    url=match.runtime_proxy_info.url,\n" +
            "    endpoint=match.endpoint,\n" +
            "    token_expires_at=match.runtime_proxy_info.expires_at(),\n" +
            "    variant='GPU',\n" +
            "    accelerator=hw,\n" +
            "    machine_shape=shape_name,\n" +
            ")\n" +
            "state.store.add(s)\n" +
            "print('ADOPTED=' + name)\n";

        var pyB64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(pyScript));
        var bashScript =
            $"{WslEnvPrefix}\n" +
            $"echo {pyB64} | base64 -d > /tmp/ai_video_adopt.py\n" +
            $"\"$HOME/.local/share/uv/tools/google-colab-cli/bin/python\" /tmp/ai_video_adopt.py '{session.Endpoint}' '{adoptedName}' '{hwUpper}' '{shapeEnumName}'\n" +
            "rc=$?\n" +
            "rm -f /tmp/ai_video_adopt.py\n" +
            "exit $rc\n";

        await RunWslScriptAsync(bashScript, TimeSpan.FromSeconds(25), ct);
        onLog($"[纳管] 已成功纳管云端实例为 [{adoptedName}]。");
        return adoptedName;
    }

    public static async Task<bool> StopSessionAsync(ActiveColabSession session, Action<string> onLog, CancellationToken ct)
    {
        var target = session.IsAnonymous ? session.Endpoint : session.Name;
        if (string.IsNullOrWhiteSpace(target) || !Regex.IsMatch(target, @"^[a-zA-Z0-9_-]+$"))
        {
            onLog($"[停机明细] 跳过关闭: [{session.Name}] | Endpoint={session.Endpoint} (实例标识无效)");
            return false;
        }

        onLog($"[停机明细] 正在关闭: [{session.Name}] | Endpoint={session.Endpoint} | 硬件={session.Hardware} ({session.Shape}, {session.Variant})");
        try
        {
            var outText = await RunWslScriptAsync($"{WslEnvPrefix}\ncolab stop -s {target}\n", TimeSpan.FromSeconds(45), ct);
            if (!string.IsNullOrWhiteSpace(outText))
            {
                foreach (var line in outText.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
                {
                    onLog($"[停机明细]   {line.Trim()}");
                }
            }
            onLog($"[停机明细] 已关闭: [{session.Name}] | Endpoint={session.Endpoint} | 硬件={session.Hardware} ({session.Shape})");
            return true;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            onLog($"[停机明细] 关闭失败: [{session.Name}] | Endpoint={session.Endpoint} -> {ex.Message}");
            return false;
        }
    }

    public static async Task<string> QueryColabUsageAndSessionsAsync(CancellationToken ct)
    {
        var script =
            $"{WslEnvPrefix}\n" +
            "echo '=== Colab CU 用量 ==='\n" +
            "colab usage 2>&1 || true\n" +
            "echo '=== 活跃会话 ==='\n" +
            "colab sessions 2>&1 || true\n";
        return await RunWslScriptAsync(script, TimeSpan.FromSeconds(25), ct);
    }

    public static async Task<string> QueryRemoteStatusViaSshAsync(
        string sessionName,
        int comfyPort,
        int telaPort,
        CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(sessionName) || !Regex.IsMatch(sessionName, @"^[a-zA-Z0-9_-]+$"))
        {
            return string.Empty;
        }

        var remoteCmd =
            "nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null || echo 'GPU_N/A'\n" +
            "df -h /content /content/drive 2>/dev/null || df -h /content\n" +
            $"curl -fsS -o /dev/null -w \"TELA_HTTP=%{{http_code}}\\n\" http://127.0.0.1:{telaPort}/ 2>/dev/null || echo \"TELA_NOT_RUNNING\"\n" +
            $"curl -fsS http://127.0.0.1:{comfyPort}/system_stats 2>/dev/null | head -c 500 || echo \"COMFYUI_NOT_RUNNING\"\n";
        var b64Remote = Convert.ToBase64String(Encoding.UTF8.GetBytes(remoteCmd));
        var bashScript = $"{WslEnvPrefix}\ncolab ssh -s {sessionName} -- 'echo {b64Remote} | base64 -d | bash'\n";
        return await RunWslScriptAsync(bashScript, TimeSpan.FromSeconds(30), ct);
    }

    public static async Task<RemotePreStopCheckResult> CheckAndStopRemoteServicesAsync(
        string sessionName,
        int comfyPort,
        int telaPort,
        Action<string> onLog,
        CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(sessionName) || !Regex.IsMatch(sessionName, @"^[a-zA-Z0-9_-]+$"))
        {
            return new RemotePreStopCheckResult(false, $"非法会话名: {sessionName}", string.Empty);
        }

        onLog($"[安全停机] 正在对会话 [{sessionName}] 执行双服务联合检查 (ComfyUI :{comfyPort} 队列 + Tela 渲染进程 + Drive .part)...");
        var checkCmd =
            "set -uo pipefail\n" +
            $"Q=$(curl -fsS http://127.0.0.1:{comfyPort}/queue 2>/dev/null || echo NO_COMFY)\n" +
            "echo \"QUEUE=$Q\"\n" +
            $"T_HTTP=$(curl -fsS -o /dev/null -w '%{{http_code}}' http://127.0.0.1:{telaPort}/ 2>/dev/null || echo 000)\n" +
            "echo \"TELA_HTTP=$T_HTTP\"\n" +
            "RUNNING_TELA=$(ps aux | grep -E '[t]ela (render|quantize)' || true)\n" +
            "echo \"RUNNING_TELA=$RUNNING_TELA\"\n" +
            "PARTS=$(timeout 8 find /content/drive/MyDrive/AI-Studio/models /content/drive/MyDrive/AI-Studio/output /content/drive/MyDrive/AI-Studio/Tela-Studio/outputs -maxdepth 3 -name \"*.part\" 2>/dev/null || true)\n" +
            "echo \"PARTS=$PARTS\"\n";
        var b64Check = Convert.ToBase64String(Encoding.UTF8.GetBytes(checkCmd));
        string checkOut;
        try
        {
            checkOut = await RunWslScriptAsync($"{WslEnvPrefix}\ncolab ssh -s {sessionName} -- 'echo {b64Check} | base64 -d | bash'\n", TimeSpan.FromSeconds(35), ct);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            return new RemotePreStopCheckResult(false, $"停机前联合检查失败（可检查远端状态或使用【强制停止】）：{ex.Message}", string.Empty);
        }

        var lines = checkOut.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        var qLine = lines.FirstOrDefault(l => l.StartsWith("QUEUE=", StringComparison.Ordinal))?["QUEUE=".Length..] ?? "";
        var telaLine = lines.FirstOrDefault(l => l.StartsWith("RUNNING_TELA=", StringComparison.Ordinal))?["RUNNING_TELA=".Length..] ?? "";
        var partsLine = lines.FirstOrDefault(l => l.StartsWith("PARTS=", StringComparison.Ordinal))?["PARTS=".Length..] ?? "";

        if (!string.IsNullOrWhiteSpace(qLine) && qLine != "NO_COMFY" && Regex.IsMatch(qLine, @"""queue_running""\s*:\s*\[[^\]]"))
        {
            return new RemotePreStopCheckResult(false, "检测到 ComfyUI 仍有正在运行的队列任务，请等待任务完成并确认写入 Drive 后重试，或使用【强制停止】。", checkOut);
        }

        if (!string.IsNullOrWhiteSpace(telaLine))
        {
            return new RemotePreStopCheckResult(false, $"检测到 Tela 仍有正在进行的渲染/量化任务 ({telaLine.Trim()})，请等待完成后重试，或使用【强制停止】。", checkOut);
        }

        if (!string.IsNullOrWhiteSpace(partsLine))
        {
            return new RemotePreStopCheckResult(false, $"检测到 Drive 上仍有未完成的 .part 临时文件 ({partsLine.Trim()})，请确认同步完成后再停止，或使用【强制停止】。", checkOut);
        }

        onLog($"[安全停机] 会话 [{sessionName}] 队列与 Drive 同步均空闲，正在优雅结束远端服务并回写新下载模型及配置到 Drive...");
        var stopCmd =
            "pkill -f \"python.*main\\.py\" 2>/dev/null || true\n" +
            "pkill -f \"run_tela\\.py|studio\\.app\" 2>/dev/null || true\n" +
            "sleep 1\n" +
            "if [ -f /content/tela-scripts/sync-tela-cache-to-drive.sh ]; then\n" +
            "  bash /content/tela-scripts/sync-tela-cache-to-drive.sh || true\n" +
            "fi\n" +
            "sync\n";
        var b64Stop = Convert.ToBase64String(Encoding.UTF8.GetBytes(stopCmd));
        try
        {
            var stopOut = await RunWslScriptAsync($"{WslEnvPrefix}\ncolab ssh -s {sessionName} -- 'echo {b64Stop} | base64 -d | bash'\n", TimeSpan.FromSeconds(180), ct);
            foreach (var line in stopOut.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
            {
                onLog($"[停机回写] {line.Trim()}");
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            onLog($"[安全停机] 优雅关闭远端进程/sync 时出现非致命提示: {ex.Message}");
        }

        return new RemotePreStopCheckResult(true, null, "OK");
    }

    public static async Task<DateTimeOffset?> QuerySessionCreatedUtcAsync(string? endpoint, CancellationToken ct)
    {
        var epArg = string.IsNullOrWhiteSpace(endpoint) ? "" : endpoint.Trim();
        if (!string.IsNullOrEmpty(epArg) && !Regex.IsMatch(epArg, @"^[a-zA-Z0-9_-]+$"))
        {
            return null;
        }

        var pyScript =
            "import sys, requests\n" +
            "from datetime import datetime\n" +
            "from colab_cli.common import state\n" +
            "from colab_cli.client import COLAB_CLIENT_AGENT_HEADER\n" +
            "ep = sys.argv[1].strip() if len(sys.argv) > 1 else ''\n" +
            "assignments = state.client.list_assignments()\n" +
            "match = next((a for a in assignments if ep and a.endpoint == ep), None)\n" +
            "if match is None:\n" +
            "    match = next((a for a in assignments if str(a.variant).endswith('GPU')), assignments[0] if assignments else None)\n" +
            "if match is None:\n" +
            "    raise SystemExit(0)\n" +
            "base = match.runtime_proxy_info.url.rstrip('/')\n" +
            "headers = {\n" +
            "    'X-Colab-Runtime-Proxy-Token': match.runtime_proxy_info.token,\n" +
            "    COLAB_CLIENT_AGENT_HEADER['key']: COLAB_CLIENT_AGENT_HEADER['value'],\n" +
            "}\n" +
            "r = requests.get(base + '/api/contents', headers=headers, timeout=8)\n" +
            "if r.status_code != 200:\n" +
            "    raise SystemExit(0)\n" +
            "d = r.json()\n" +
            "items = {it.get('name'): it for it in (d.get('content') or []) if isinstance(it, dict)}\n" +
            "def parse_ts(val):\n" +
            "    if not val:\n" +
            "        return None\n" +
            "    return datetime.fromisoformat(val.replace('Z', '+00:00'))\n" +
            "dev_dt = parse_ts((items.get('dev') or {}).get('created'))\n" +
            "opt_dt = parse_ts((items.get('opt') or {}).get('created'))\n" +
            "if dev_dt and opt_dt:\n" +
            "    diff = (dev_dt - opt_dt).total_seconds()\n" +
            "    chosen = opt_dt if 0 <= diff <= 600 else dev_dt\n" +
            "else:\n" +
            "    chosen = dev_dt or opt_dt or parse_ts(d.get('last_modified')) or parse_ts(d.get('created'))\n" +
            "if chosen:\n" +
            "    print('CREATED_UTC=' + chosen.isoformat())\n";

        var pyB64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(pyScript));
        var bashScript =
            $"{WslEnvPrefix}\n" +
            $"echo {pyB64} | base64 -d > /tmp/ai_video_uptime.py\n" +
            $"/root/.local/share/uv/tools/google-colab-cli/bin/python /tmp/ai_video_uptime.py '{epArg}'\n" +
            "rc=$?\n" +
            "rm -f /tmp/ai_video_uptime.py\n" +
            "exit $rc\n";

        try
        {
            var output = await RunWslScriptAsync(bashScript, TimeSpan.FromSeconds(20), ct);
            foreach (var rawLine in output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
            {
                if (rawLine.StartsWith("CREATED_UTC=", StringComparison.Ordinal))
                {
                    var ts = rawLine["CREATED_UTC=".Length..].Trim();
                    if (DateTimeOffset.TryParse(
                            ts,
                            System.Globalization.CultureInfo.InvariantCulture,
                            System.Globalization.DateTimeStyles.RoundtripKind,
                            out var dto))
                    {
                        return dto;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch
        {
            // Best-effort uptime calibration; non-fatal if runtime proxy temporarily times out
        }

        return null;
    }

    private static async Task<string> RunWslScriptAsync(string bashScript, TimeSpan timeout, CancellationToken ct)
    {
        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(bashScript.Replace("\r\n", "\n")));
        var psi = new ProcessStartInfo
        {
            FileName = "wsl.exe",
            Arguments = $"-d Ubuntu-24.04 -- bash -lc \"echo {b64} | base64 -d | bash\"",
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            CreateNoWindow = true
        };

        using var proc = Process.Start(psi);
        if (proc == null)
        {
            throw new InvalidOperationException("无法启动 wsl.exe");
        }

        using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        tCts.CancelAfter(timeout);

        using var reg = tCts.Token.Register(() =>
        {
            try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
        });

        try
        {
            var outTask = proc.StandardOutput.ReadToEndAsync(tCts.Token);
            var errTask = proc.StandardError.ReadToEndAsync(tCts.Token);
            await proc.WaitForExitAsync(tCts.Token);
            var stdout = await outTask;
            var stderr = await errTask;

            if (proc.ExitCode != 0)
            {
                var errMsg = string.IsNullOrWhiteSpace(stderr) ? stdout : stderr;
                throw new InvalidOperationException($"WSL 命令退出码 {proc.ExitCode}: {errMsg.Trim()}");
            }

            return stdout;
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested && tCts.IsCancellationRequested)
        {
            throw new TimeoutException($"WSL 脚本执行超时（>{timeout.TotalSeconds:0} 秒）。");
        }
    }
}
