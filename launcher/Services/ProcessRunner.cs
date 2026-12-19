using System.Diagnostics;
using System.IO;
using System.Text;

namespace AiVideoLauncher.Services;

public sealed class ProcessRunner
{
    private readonly object _sync = new();
    private Process? _activeProcess;

    public bool IsRunning
    {
        get
        {
            lock (_sync)
            {
                return _activeProcess is { HasExited: false };
            }
        }
    }

    public bool SendEnterToActiveProcess()
    {
        lock (_sync)
        {
            if (_activeProcess is not { HasExited: false })
            {
                return false;
            }

            try
            {
                _activeProcess.StandardInput.WriteLine();
                _activeProcess.StandardInput.Flush();
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    public void KillActiveProcess()
    {
        lock (_sync)
        {
            if (_activeProcess is { HasExited: false } proc)
            {
                try
                {
                    proc.Kill(entireProcessTree: true);
                }
                catch
                {
                    // Ignore process race during teardown
                }
            }
        }
    }

    public async Task<int> RunPowerShellScriptAsync(
        string workspaceRoot,
        string scriptFileName,
        string arguments,
        Action<string, bool> onLine,
        CancellationToken ct,
        IReadOnlyDictionary<string, string>? extraEnv = null)
    {
        var fullScriptPath = Path.Combine(workspaceRoot, scriptFileName);
        if (!File.Exists(fullScriptPath))
        {
            throw new FileNotFoundException($"未找到脚本文件: {fullScriptPath}");
        }

        var escapedScript = fullScriptPath.Replace("'", "''");
        var psCommand =
            $"[Console]::InputEncoding=[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; " +
            $"Set-Location -LiteralPath '{workspaceRoot.Replace("'", "''")}'; " +
            $"& '{escapedScript}' {arguments}";

        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = $"-NoProfile -ExecutionPolicy Bypass -Command \"{psCommand.Replace("\"", "\\\"")}\"",
            WorkingDirectory = workspaceRoot,
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            CreateNoWindow = true
        };
        psi.Environment["PYTHONUNBUFFERED"] = "1";
        psi.Environment["AI_VIDEO_GUI"] = "1";
        if (extraEnv != null)
        {
            foreach (var kv in extraEnv)
            {
                psi.Environment[kv.Key] = kv.Value;
            }
        }

        return await ExecuteProcessAsync(psi, onLine, ct);
    }

    private async Task<int> ExecuteProcessAsync(
        ProcessStartInfo psi,
        Action<string, bool> onLine,
        CancellationToken ct)
    {
        using var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
        if (!proc.Start())
        {
            throw new InvalidOperationException($"无法启动进程: {psi.FileName}");
        }

        lock (_sync)
        {
            _activeProcess = proc;
        }

        using var reg = ct.Register(() =>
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
        });

        try
        {
            var outTask = ReadStreamLinesAsync(proc.StandardOutput, isError: false, onLine, ct);
            var errTask = ReadStreamLinesAsync(proc.StandardError, isError: true, onLine, ct);

            await proc.WaitForExitAsync(ct);
            // Detached background children may briefly keep stdio pipes open;
            // drain remaining buffered lines for up to 500ms after the script process itself has exited.
            var allStreams = Task.WhenAll(outTask, errTask);
            var completed = await Task.WhenAny(allStreams, Task.Delay(500, ct));
            if (completed != allStreams)
            {
                try { proc.StandardOutput.Close(); } catch { }
                try { proc.StandardError.Close(); } catch { }
            }
            return proc.ExitCode;
        }
        finally
        {
            lock (_sync)
            {
                if (ReferenceEquals(_activeProcess, proc))
                {
                    _activeProcess = null;
                }
            }
        }
    }

    private static async Task ReadStreamLinesAsync(
        StreamReader reader,
        bool isError,
        Action<string, bool> onLine,
        CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            string? line;
            try
            {
                line = await reader.ReadLineAsync(ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }

            if (line == null)
            {
                break;
            }

            onLine(line, isError);
        }
    }
}
