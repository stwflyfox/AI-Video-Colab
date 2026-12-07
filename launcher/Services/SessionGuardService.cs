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
