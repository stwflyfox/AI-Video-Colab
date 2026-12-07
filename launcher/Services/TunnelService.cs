using System.Diagnostics;
using System.Net.Http;
using System.Text;

namespace AiVideoLauncher.Services;

public sealed class TunnelService : IDisposable
{
    private readonly object _sync = new();
    private readonly HttpClient _http = new(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(2) };
    private Process? _tunnelProc;
    private string? _activeSession;
    private int _activePort;
    private string _healthPath = "/";
    private Action<string, bool>? _onLog;
    private CancellationTokenSource? _reconnectCts;
    private bool _userStopped;
    private int _generation;
    private int _reconnectAttempt;
    private DateTime _lastConnectedUtc;

    public bool EnableAutoReconnect { get; set; } = true;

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
    public event Action<int, string>? TunnelReconnecting;
    public event Action<string>? TunnelReconnected;

    public void StartTunnel(string sessionName, int port, Action<string, bool> onLog, string healthPath = "/")
    {
        StopLocalProcessOnly();

        int gen;
        CancellationTokenSource reconCts;
        lock (_sync)
        {
            _userStopped = false;
            _generation++;
            gen = _generation;
            _activeSession = sessionName;
            _activePort = port;
            _healthPath = string.IsNullOrWhiteSpace(healthPath) ? "/" : healthPath;
            _onLog = onLog;
            _reconnectAttempt = 0;
            _lastConnectedUtc = DateTime.UtcNow;
            _reconnectCts?.Cancel();
            _reconnectCts?.Dispose();
            _reconnectCts = new CancellationTokenSource();
            reconCts = _reconnectCts;
        }

        SpawnTunnelProcess(sessionName, port, gen, onLog, reconCts.Token);
    }

    private void SpawnTunnelProcess(string sessionName, int port, int gen, Action<string, bool> onLog, CancellationToken reconCt)
    {
        var script =
            "export PATH=\"$HOME/.local/bin:$PATH\" " +
            "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt " +
            "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring " +
            "BROWSER=\"$HOME/.local/bin/open-chrome-wsl\"\n" +
            $"exec ssh -N -L 127.0.0.1:{port}:127.0.0.1:{port} " +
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
        proc.OutputDataReceived += (_, e) =>
        {
            if (!string.IsNullOrEmpty(e.Data)) onLog($"[隧道] {e.Data}", false);
        };
        proc.ErrorDataReceived += (_, e) =>
        {
            if (!string.IsNullOrEmpty(e.Data)) onLog($"[隧道] {e.Data}", true);
        };
        proc.Exited += (_, _) =>
        {
            int code = -1;
            try { code = proc.ExitCode; } catch { }
            bool shouldReconnect = false;
            lock (_sync)
            {
                if (ReferenceEquals(_tunnelProc, proc))
                {
                    _tunnelProc = null;
                }
                if (!_userStopped && EnableAutoReconnect && gen == _generation && !reconCt.IsCancellationRequested)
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

            if (shouldReconnect)
            {
                _ = Task.Run(() => AutoReconnectAsync(sessionName, port, gen, _reconnectAttempt, reconCt));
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

    private async Task AutoReconnectAsync(string sessionName, int port, int expectedGen, int attempt, CancellationToken ct)
    {
        try
        {
            TunnelReconnecting?.Invoke(attempt, sessionName);
            var delaySec = Math.Min(8, attempt <= 1 ? 2 : attempt == 2 ? 4 : 8);
            await Task.Delay(TimeSpan.FromSeconds(delaySec), ct);

            await CleanupWslTunnelProcessesAsync(sessionName);

            Action<string, bool>? onLog;
            string healthPath;
            lock (_sync)
            {
                if (_userStopped || expectedGen != _generation || ct.IsCancellationRequested)
                {
                    return;
                }
                onLog = _onLog;
                healthPath = _healthPath;
            }

            if (onLog == null) return;
            SpawnTunnelProcess(sessionName, port, expectedGen, onLog, ct);

            var ready = await WaitForHttpReadyAsync($"http://127.0.0.1:{port}{healthPath}", TimeSpan.FromSeconds(45), ct);
            if (ready && !ct.IsCancellationRequested)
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
                using var resp = await _http.GetAsync(healthUrl, ct);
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

    private static async Task CleanupWslTunnelProcessesAsync(string sessionName)
    {
        if (string.IsNullOrWhiteSpace(sessionName))
        {
            return;
        }

        var cleanupScript =
            $"pkill -f \"[c]olab ssh --proxy-mode -s {sessionName}\" 2>/dev/null || true\n" +
            $"pkill -f \"[s]sh -N -L .* -s {sessionName}\" 2>/dev/null || true\n";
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
