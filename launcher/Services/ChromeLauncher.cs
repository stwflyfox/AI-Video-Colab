using System.Diagnostics;
using System.IO;
using System.Text.Json;
using Microsoft.Win32;

namespace AiVideoLauncher.Services;

public sealed record ChromeProfileItem(string? DirectoryName, string DisplayName);

public static class ChromeLauncher
{
    public static IReadOnlyList<ChromeProfileItem> GetAvailableProfiles()
    {
        var items = new List<ChromeProfileItem>
        {
            new(null, "默认 (不指定)")
        };

        try
        {
            var localStatePath = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                @"Google\Chrome\User Data\Local State");
            if (!File.Exists(localStatePath))
            {
                return items;
            }

            using var doc = JsonDocument.Parse(File.ReadAllText(localStatePath));
            if (!doc.RootElement.TryGetProperty("profile", out var profileObj) ||
                !profileObj.TryGetProperty("info_cache", out var infoCache) ||
                infoCache.ValueKind != JsonValueKind.Object)
            {
                return items;
            }

            var detected = new List<ChromeProfileItem>();
            foreach (var prop in infoCache.EnumerateObject())
            {
                var dirName = prop.Name;
                if (string.IsNullOrWhiteSpace(dirName)) continue;

                string? display = null;
                if (prop.Value.TryGetProperty("name", out var nameEl) && nameEl.ValueKind == JsonValueKind.String)
                {
                    display = nameEl.GetString();
                }
                if (string.IsNullOrWhiteSpace(display) &&
                    prop.Value.TryGetProperty("shortcut_name", out var shortEl) &&
                    shortEl.ValueKind == JsonValueKind.String)
                {
                    display = shortEl.GetString();
                }
                display = string.IsNullOrWhiteSpace(display) ? dirName : display.Trim();
                detected.Add(new ChromeProfileItem(dirName, $"{display} ({dirName})"));
            }

            items.AddRange(detected
                .OrderBy(p => string.Equals(p.DirectoryName, "Default", StringComparison.OrdinalIgnoreCase) ? 0 : 1)
                .ThenBy(p => p.DisplayName, StringComparer.OrdinalIgnoreCase));
        }
        catch
        {
            // Keep default option when Chrome Local State cannot be read
        }

        return items;
    }
    public static string? FindChromeExecutable()
    {
        var regKeys = new[]
        {
            (Registry.CurrentUser, @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe"),
            (Registry.LocalMachine, @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe")
        };

        foreach (var (root, subKey) in regKeys)
        {
            try
            {
                using var key = root.OpenSubKey(subKey);
                var val = key?.GetValue(null) as string;
                if (!string.IsNullOrWhiteSpace(val) && File.Exists(val))
                {
                    return val;
                }
            }
            catch
            {
                // Ignore registry access failures
            }
        }

        var pathCandidates = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Google\Chrome\Application\chrome.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"Google\Chrome\Application\chrome.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), @"Google\Chrome\Application\chrome.exe")
        };

        return pathCandidates.FirstOrDefault(p => !string.IsNullOrWhiteSpace(p) && File.Exists(p));
    }

    public static bool OpenUrl(string url, string? profileDirectory, out string methodUsed, out string? error)
    {
        error = null;
        try
        {
            var chromeExe = FindChromeExecutable();
            if (!string.IsNullOrWhiteSpace(chromeExe))
            {
                var args = new List<string>();
                if (!string.IsNullOrWhiteSpace(profileDirectory))
                {
                    var sanitized = profileDirectory.Trim().Replace("\"", "");
                    args.Add($"--profile-directory=\"{sanitized}\"");
                }
                args.Add($"\"{url}\"");

                Process.Start(new ProcessStartInfo
                {
                    FileName = chromeExe,
                    Arguments = string.Join(" ", args),
                    UseShellExecute = true
                });
                methodUsed = chromeExe;
                return true;
            }

            Process.Start(new ProcessStartInfo
            {
                FileName = url,
                UseShellExecute = true
            });
            methodUsed = "系统默认浏览器";
            return true;
        }
        catch (Exception ex)
        {
            methodUsed = string.Empty;
            error = ex.Message;
            return false;
        }
    }
}
