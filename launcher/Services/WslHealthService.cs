using System.Diagnostics;
using System.Text;
using System.Text.RegularExpressions;

namespace AiVideoLauncher.Services;

public sealed record WslHealthStatus(bool IsHealthy, bool IsStuckStopPending, int? Pid, string StateText);

public static class WslHealthService
{
    public static async Task<WslHealthStatus> CheckLxssManagerAsync(CancellationToken ct = default)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "sc.exe",
                Arguments = "queryex LxssManager",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };

            using var proc = Process.Start(psi);
            if (proc == null)
            {
                return new WslHealthStatus(false, false, null, "无法启动 sc.exe");
            }

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(4));

            var outputTask = proc.StandardOutput.ReadToEndAsync(timeoutCts.Token);
            await proc.WaitForExitAsync(timeoutCts.Token);
            var output = await outputTask;

            int? pid = null;
            var pidMatch = Regex.Match(output, @"PID\s*:\s*(\d+)", RegexOptions.IgnoreCase);
            if (pidMatch.Success && int.TryParse(pidMatch.Groups[1].Value, out var parsedPid) && parsedPid > 0)
            {
                pid = parsedPid;
            }

            if (output.Contains("STOP_PENDING", StringComparison.OrdinalIgnoreCase))
            {
                return new WslHealthStatus(false, true, pid, "STOP_PENDING");
            }

            if (output.Contains("RUNNING", StringComparison.OrdinalIgnoreCase))
            {
                return new WslHealthStatus(true, false, pid, "RUNNING");
            }

            if (output.Contains("STOPPED", StringComparison.OrdinalIgnoreCase))
            {
                // STOPPED is normal when WSL hasn't booted yet; wsl.exe will start it on demand
                return new WslHealthStatus(true, false, pid, "STOPPED");
            }

            var stateMatch = Regex.Match(output, @"STATE\s*:\s*\d+\s+(\S+)", RegexOptions.IgnoreCase);
            var stateText = stateMatch.Success ? stateMatch.Groups[1].Value : "UNKNOWN";
            return new WslHealthStatus(true, false, pid, stateText);
        }
        catch (Exception ex)
        {
            return new WslHealthStatus(false, false, null, $"检查失败: {ex.Message}");
        }
    }

    public static bool TryLaunchElevatedRestart(int? pid, out string? error)
    {
        error = null;
        try
        {
            var killPart = pid is > 0 ? $"taskkill /F /PID {pid.Value} 2>$null; Start-Sleep -Seconds 1; " : "";
            var psCmd = $"{killPart}Start-Service LxssManager; Write-Host 'LxssManager 已重启。'";
            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -Command \"{psCmd}\"",
                UseShellExecute = true,
                Verb = "runas"
            };
            Process.Start(psi);
            return true;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }
}
