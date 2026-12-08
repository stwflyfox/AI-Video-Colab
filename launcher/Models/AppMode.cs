using System.IO;
using System.Text.Json;

namespace AiVideoLauncher.Models;

public enum LauncherModeKind
{
    ComfyUI,
    TelaStudio
}

public sealed record GpuOptionItem(string Value, string DisplayName);

public sealed record PortForwardSpec(LauncherModeKind Kind, string DisplayName, int Port, string HealthPath);

public sealed record ModeProfile(
    LauncherModeKind Kind,
    string DisplayName,
    string StartScript,
    string StopScript,
    string StatusScript,
    int DefaultPort,
    GpuOptionItem[] GpuOptions,
    string DefaultGpuValue,
    string SessionConfigRelativePath,
    string DefaultSessionName,
    string HealthPath,
    bool SupportsNoPopup
);

public static class ModeCatalog
{
    private static readonly GpuOptionItem[] ComfyGpuOptions =
    [
        new("HighTier", "高阶显卡"),
        new("Auto", "全部显卡"),
        new("G4", "G4"),
        new("A100-HighMem", "A100高内存"),
        new("A100-Std", "A100标准版")
    ];

    private static readonly GpuOptionItem[] TelaGpuOptions =
    [
        new("G4", "G4"),
        new("Auto", "全部显卡"),
        new("L4", "L4")
    ];

    public static readonly GpuOptionItem[] DualGpuOptions =
    [
        new("G4", "G4")
    ];

    public static readonly ModeProfile ComfyUI = new(
        Kind: LauncherModeKind.ComfyUI,
        DisplayName: "ComfyUI",
        StartScript: "start.ps1",
        StopScript: "stop.ps1",
        StatusScript: "status.ps1",
        DefaultPort: 8188,
        GpuOptions: ComfyGpuOptions,
        DefaultGpuValue: "HighTier",
        SessionConfigRelativePath: Path.Combine("configs", "project.json"),
        DefaultSessionName: "h3-a100",
        HealthPath: "/system_stats",
        SupportsNoPopup: false
    );

    public static readonly ModeProfile TelaStudio = new(
        Kind: LauncherModeKind.TelaStudio,
        DisplayName: "Tela-H3-Studio",
        StartScript: "start1.ps1",
        StopScript: "stop1.ps1",
        StatusScript: "status1.ps1",
        DefaultPort: 17860,
        GpuOptions: TelaGpuOptions,
        DefaultGpuValue: "G4",
        SessionConfigRelativePath: Path.Combine("configs", "tela-session.json"),
        DefaultSessionName: "tela-l4",
        HealthPath: "/",
        SupportsNoPopup: true
    );

    public static IReadOnlyList<ModeProfile> All { get; } = [TelaStudio, ComfyUI];
}

public static class WorkspaceLocator
{
    public static string? FindWorkspaceRoot()
    {
        var candidates = new List<string>
        {
            AppContext.BaseDirectory,
            Environment.CurrentDirectory,
            @"D:\Workspace\AI-Video-Colab"
        };

        foreach (var start in candidates)
        {
            if (string.IsNullOrWhiteSpace(start) || !Directory.Exists(start))
            {
                continue;
            }

            var dir = new DirectoryInfo(start);
            for (int i = 0; i < 6 && dir != null; i++)
            {
                if (File.Exists(Path.Combine(dir.FullName, "start.ps1")) &&
                    File.Exists(Path.Combine(dir.FullName, "stop.ps1")))
                {
                    return dir.FullName;
                }
                dir = dir.Parent;
            }
        }

        return null;
    }
}

public static class SessionConfigReader
{
    public static string ReadActiveSession(string workspaceRoot, ModeProfile profile)
    {
        try
        {
            var path = Path.Combine(workspaceRoot, profile.SessionConfigRelativePath);
            if (!File.Exists(path))
            {
                return profile.DefaultSessionName;
            }

            using var doc = JsonDocument.Parse(File.ReadAllText(path));
            if (doc.RootElement.TryGetProperty("active_session", out var prop) &&
                prop.ValueKind == JsonValueKind.String)
            {
                var val = prop.GetString();
                if (!string.IsNullOrWhiteSpace(val))
                {
                    return val.Trim();
                }
            }
        }
        catch
        {
            // Fallback to profile default when JSON is momentarily being written
        }

        return profile.DefaultSessionName;
    }
}
