using System.Diagnostics;
using System.Net.Http;
using System.Text;
using AiVideoLauncher.Models;

namespace AiVideoLauncher.Services;

public sealed class TunnelService : IDisposable
{
    private readonly object _sync = new();
    private readonly HttpClient _http = new(new HttpClientHandler { UseProxy = false }) { Timeout = Timeout.InfiniteTimeSpan };
    private Process? _tunnelProc;
    private string? _activeSession;
    private IReadOnlyList<PortForwardSpec> _activeForwards = Array.Empty<PortForwardSpec>();
    private Action<string, bool>? _onLog;
    private CancellationTokenSource? _reconnectCts;
    private bool _userStopped;
    private int _generation;
    private int _reconnectAttempt;
    private DateTime _lastConnectedUtc;

    public bool EnableAutoReconnect { get; set; } = true;

    public string? ActiveSession
    {
        get
        {
            lock (_sync)
            {
                return _activeSession;
            }
        }
    }

    public IReadOnlyList<PortForwardSpec> ActiveForwards
    {
        get
        {
            lock (_sync)
            {
                return _activeForwards;
            }
        }
    }

    public bool IsTunnelRunning
    {
        get
        {
            lock (_sync)
            {
                return _tunnelProc is { HasExited: false };
            }
        }
    }

    public event Action<int, string?>? TunnelExited;
    public event Action<string?, string>? TunnelFatalStopped;
    public event Action<int, string>? TunnelReconnecting;
    public event Action<string>? TunnelReconnected;

    public static string GetMuxSocketPath(string sessionName)
    {
        var sb = new StringBuilder(sessionName.Length);
        foreach (var ch in sessionName)
        {
            sb.Append(char.IsLetterOrDigit(ch) || ch is '-' or '_' ? ch : '_');
        }
        return $"/tmp/ai_video_mux_{sb}.sock";
    }

    private static string? DetectFatalTunnelError(string line)
    {
        if (string.IsNullOrWhiteSpace(line)) return null;
        if (line.Contains("Endpoint not found", StringComparison.OrdinalIgnoreCase)
            || line.Contains("HTTP 404", StringComparison.OrdinalIgnoreCase)
            || line.Contains("not found on server", StringComparison.OrdinalIgnoreCase)
            || line.Contains("No such session", StringComparison.OrdinalIgnoreCase))
        {
            return "云端实例已释放或失效（HTTP 404 / Endpoint not found）";
        }
        if (line.Contains("HTTP 401", StringComparison.OrdinalIgnoreCase)
            || line.Contains("HTTP 403", StringComparison.OrdinalIgnoreCase)
            || line.Contains("Forbidden", StringComparison.OrdinalIgnoreCase))
        {
            return "云端会话权限或凭证已失效（HTTP 401/403）";
        }
        if (line.Contains("HTTP 429", StringComparison.OrdinalIgnoreCase)
            || line.Contains("Already-active SSH session", StringComparison.OrdinalIgnoreCase))
        {
            return "云端 SSH 通道正被另一条会话占用（HTTP 429），请在原电脑点击【断开远程连接】后重试";
        }
        return null;
    }

    public void StartTunnel(string sessionName, IReadOnlyList<PortForwardSpec> forwards, Action<string, bool> onLog)
    {
        if (forwards == null || forwards.Count == 0)
        {
            throw new ArgumentException("至少需要指定一个端口转发规则。", nameof(forwards));
        }

        StopLocalProcessOnly();

        var forwardSnapshot = forwards.ToArray();
        int gen;
        CancellationTokenSource reconCts;
        lock (_sync)
        {
            _userStopped = false;
            _generation++;
            gen = _generation;
            _activeSession = sessionName;
            _activeForwards = forwardSnapshot;
            _onLog = onLog;
            _reconnectAttempt = 0;
            _lastConnectedUtc = DateTime.UtcNow;
            _reconnectCts?.Cancel();
            _reconnectCts?.Dispose();
            _reconnectCts = new CancellationTokenSource();
            reconCts = _reconnectCts;
        }

        SpawnTunnelProcess(sessionName, forwardSnapshot, gen, onLog, reconCts.Token);
    }

    private void SpawnTunnelProcess(string sessionName, IReadOnlyList<PortForwardSpec> forwards, int gen, Action<string, bool> onLog, CancellationToken reconCt)
    {
        var forwardArgs = string.Join(" ", forwards
            .Select(f => f.Port)
            .Distinct()
            .Select(p => $"-L 127.0.0.1:{p}:127.0.0.1:{p}"));

        var muxSock = GetMuxSocketPath(sessionName);
        var script =
            "export PATH=\"$HOME/.local/bin:$PATH\" " +
            "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt " +
            "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring " +
            "BROWSER=\"$HOME/.local/bin/open-chrome-wsl\"\n" +
            $"rm -f \"{muxSock}\" 2>/dev/null || true\n" +
            $"exec ssh -N {forwardArgs} " +
            $"-o ControlMaster=yes -o \"ControlPath={muxSock}\" -o ControlPersist=no " +
            $"-o \"ProxyCommand=$HOME/.local/bin/colab ssh --proxy-mode -s {sessionName}\" " +
            "-o ExitOnForwardFailure=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes " +
            "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@colab\n";

        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(script));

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

        var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
        string? fatalReason = null;
        proc.OutputDataReceived += (_, e) =>
        {
            if (!string.IsNullOrEmpty(e.Data))
            {
                var detected = DetectFatalTunnelError(e.Data);
                if (detected != null) Interlocked.CompareExchange(ref fatalReason, detected, null);
                onLog($"[隧道] {e.Data}", false);
            }
        };
        proc.ErrorDataReceived += (_, e) =>
        {
            if (!string.IsNullOrEmpty(e.Data))
            {
                var detected = DetectFatalTunnelError(e.Data);
                if (detected != null) Interlocked.CompareExchange(ref fatalReason, detected, null);
                onLog($"[隧道] {e.Data}", true);
            }
        };
        proc.Exited += (_, _) =>
        {
            // Flush async stdout/stderr callbacks so fatal error lines are observed before reconnect decision
            try { proc.WaitForExit(); } catch { }
            int code = -1;
            try { code = proc.ExitCode; } catch { }
            var fatal = Volatile.Read(ref fatalReason);
            bool shouldReconnect = false;
            lock (_sync)
            {
                if (ReferenceEquals(_tunnelProc, proc))
                {
                    _tunnelProc = null;
                }
                if (fatal != null && gen == _generation)
                {
                    _reconnectCts?.Cancel();
                }
                else if (!_userStopped && EnableAutoReconnect && gen == _generation && !reconCt.IsCancellationRequested)
                {
                    if ((DateTime.UtcNow - _lastConnectedUtc).TotalSeconds > 30)
                    {
                        _reconnectAttempt = 0;
                    }
                    if (_reconnectAttempt < 10)
                    {
                        _reconnectAttempt++;
                        shouldReconnect = true;
                    }
                }
            }

            if (fatal != null)
            {
                onLog($"[隧道] 检测到{fatal}，已自动停止重连。", true);
                TunnelFatalStopped?.Invoke(sessionName, fatal);
            }
            else if (shouldReconnect)
            {
                _ = Task.Run(() => AutoReconnectAsync(sessionName, forwards, gen, _reconnectAttempt, reconCt));
            }
            else
            {
                TunnelExited?.Invoke(code, sessionName);
            }
        };

        if (!proc.Start())
        {
            throw new InvalidOperationException("无法启动 WSL SSH 端口转发进程。");
        }

        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();

        lock (_sync)
        {
            if (_userStopped || gen != _generation)
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                proc.Dispose();
                return;
            }
            _tunnelProc = proc;
            _lastConnectedUtc = DateTime.UtcNow;
        }
    }

    private async Task AutoReconnectAsync(string sessionName, IReadOnlyList<PortForwardSpec> forwards, int expectedGen, int attempt, CancellationToken ct)
    {
        try
        {
            TunnelReconnecting?.Invoke(attempt, sessionName);
            var delaySec = Math.Min(8, attempt <= 1 ? 2 : attempt == 2 ? 4 : 8);
            await Task.Delay(TimeSpan.FromSeconds(delaySec), ct);

            await CleanupWslTunnelProcessesAsync(sessionName);

            Action<string, bool>? onLog;
            lock (_sync)
            {
                if (_userStopped || expectedGen != _generation || ct.IsCancellationRequested)
                {
                    return;
                }
                onLog = _onLog;
            }

            if (onLog == null) return;
            SpawnTunnelProcess(sessionName, forwards, expectedGen, onLog, ct);

            var probes = forwards.Select(f =>
                WaitForHttpReadyAsync($"http://127.0.0.1:{f.Port}{f.HealthPath}", TimeSpan.FromSeconds(45), ct));
            var results = await Task.WhenAll(probes);
            if (results.Any(ok => ok) && !ct.IsCancellationRequested)
            {
                lock (_sync)
                {
                    if (!_userStopped && expectedGen == _generation)
                    {
                        _lastConnectedUtc = DateTime.UtcNow;
                    }
                }
                TunnelReconnected?.Invoke(sessionName);
            }
        }
        catch (OperationCanceledException)
        {
            // Stopped by user
        }
        catch (Exception ex)
        {
            _onLog?.Invoke($"[隧道] 自动重连异常: {ex.Message}", true);
        }
    }

    public async Task<(bool Ok, string? Body)> ProbeHttpBodyAsync(string url, CancellationToken ct, TimeSpan? timeout = null)
    {
        try
        {
            using var reqCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            reqCts.CancelAfter(timeout ?? TimeSpan.FromSeconds(3));
            using var resp = await _http.GetAsync(url, reqCts.Token);
            if ((int)resp.StatusCode is >= 200 and < 400)
            {
                var body = await resp.Content.ReadAsStringAsync(reqCts.Token);
                return (true, body);
            }
            return (false, null);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            return (false, null);
        }
    }

    public async Task<(bool Ok, string Error)> PostJsonAsync(string url, string jsonPayload, CancellationToken ct)
    {
        try
        {
            using var reqCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            reqCts.CancelAfter(TimeSpan.FromSeconds(10));
            using var content = new StringContent(jsonPayload, Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync(url, content, reqCts.Token);
            if ((int)resp.StatusCode is >= 200 and < 400)
            {
                return (true, string.Empty);
            }
            var body = await resp.Content.ReadAsStringAsync(reqCts.Token);
            return (false, $"HTTP {(int)resp.StatusCode}: {body}");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
    }

    public async Task<bool> WaitForHttpReadyAsync(string healthUrl, TimeSpan timeout, CancellationToken ct)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline && !ct.IsCancellationRequested)
        {
            if (!IsTunnelRunning)
            {
                return false;
            }

            try
            {
                using var reqCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                reqCts.CancelAfter(TimeSpan.FromSeconds(3));
                using var resp = await _http.GetAsync(healthUrl, reqCts.Token);
                if ((int)resp.StatusCode >= 200 && (int)resp.StatusCode < 400)
                {
                    return true;
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch
            {
                // Single probe timeout (TaskCanceledException when ct not cancelled) or connection refused
            }

            await Task.Delay(500, ct);
        }

        return false;
    }

    public void StopLocalProcessOnly()
    {
        Process? proc;
        lock (_sync)
        {
            _userStopped = true;
            _generation++;
            _reconnectCts?.Cancel();
            _reconnectCts?.Dispose();
            _reconnectCts = null;
            _activeSession = null;
            _activeForwards = Array.Empty<PortForwardSpec>();
            proc = _tunnelProc;
            _tunnelProc = null;
        }

        if (proc != null)
        {
            try
            {
                if (!proc.HasExited)
                {
                    proc.Kill(entireProcessTree: true);
                }
            }
            catch
            {
                // Ignore race
            }
            finally
            {
                proc.Dispose();
            }
        }
    }

    public async Task StopTunnelAndCleanWslAsync(string sessionName)
    {
        await Task.Run(StopLocalProcessOnly);
        await CleanupWslTunnelProcessesAsync(sessionName);
    }

    /// <summary>
    /// Disconnects all local WSL SSH tunnel processes for Colab without stopping/releasing any cloud GPU instance.
    /// Safe to run before switching to another computer that will reuse the same Colab session.
    /// </summary>
    public async Task<int> StopAllTunnelsAndCleanWslAsync()
    {
        await Task.Run(StopLocalProcessOnly);

        const string cleanupScript =
            "BEFORE=$(ps -ef | grep -E '[c]olab ssh|[s]sh -N -L|root@colab' | wc -l || echo 0)\n" +
            "pkill -f '[c]olab ssh --proxy-mode' 2>/dev/null || true\n" +
            "pkill -f '[s]sh -N -L' 2>/dev/null || true\n" +
            "pkill -f '[c]olab ssh -s' 2>/dev/null || true\n" +
            "rm -f /tmp/ai_video_mux_*.sock 2>/dev/null || true\n" +
            "sleep 0.5\n" +
            "echo \"CLEANED=$BEFORE\"\n";

        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(cleanupScript));
        try
        {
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
            if (proc == null) return 0;

            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(8));
            var stdout = await proc.StandardOutput.ReadToEndAsync(cts.Token);
            await proc.WaitForExitAsync(cts.Token);

            foreach (var line in stdout.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                var trimmed = line.Trim();
                if (trimmed.StartsWith("CLEANED=", StringComparison.Ordinal)
                    && int.TryParse(trimmed["CLEANED=".Length..], out var count))
                {
                    return count;
                }
            }
        }
        catch
        {
            // Best-effort cleanup when WSL is stopped or unavailable
        }
        return 0;
    }

    private static async Task CleanupWslTunnelProcessesAsync(string sessionName)
    {
        if (string.IsNullOrWhiteSpace(sessionName))
        {
            return;
        }

        var muxSock = GetMuxSocketPath(sessionName);
        var cleanupScript =
            $"pkill -f \"[c]olab ssh --proxy-mode -s {sessionName}\" 2>/dev/null || true\n" +
            $"pkill -f \"[s]sh -N -L .* -s {sessionName}\" 2>/dev/null || true\n" +
            $"rm -f \"{muxSock}\" 2>/dev/null || true\n";
        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(cleanupScript));

        try
        {
            using var proc = Process.Start(new ProcessStartInfo
            {
                FileName = "wsl.exe",
                Arguments = $"-d Ubuntu-24.04 -- bash -lc \"echo {b64} | base64 -d | bash\"",
                UseShellExecute = false,
                CreateNoWindow = true
            });
            if (proc != null)
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await proc.WaitForExitAsync(cts.Token);
            }
        }
        catch
        {
            // Best-effort cleanup; stop.ps1/stop1.ps1 also runs cleanup
        }
    }

    public void Dispose()
    {
        StopLocalProcessOnly();
        _http.Dispose();
    }
}
