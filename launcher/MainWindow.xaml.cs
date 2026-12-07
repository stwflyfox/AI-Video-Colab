using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using AiVideoLauncher.Models;
using AiVideoLauncher.Services;
using Forms = System.Windows.Forms;
using Drawing = System.Drawing;

namespace AiVideoLauncher;

public partial class MainWindow : Window
{
    private static readonly string[] StageNames =
    [
        "1. WSL自检",
        "2. 申请/复用GPU",
        "3. 挂载Drive",
        "4. 同步与安装",
        "5. 模型校验/预热",
        "6. 启动远端服务",
        "7. SSH本地隧道",
        "8. 就绪打开Chrome"
    ];

    private readonly ProcessRunner _runner = new();
    private readonly ProcessRunner _statusRunner = new();
    private readonly TunnelService _tunnel = new();
    private readonly DispatcherTimer _statusRefreshTimer = new();
    private readonly List<Border> _stagePillBorders = new();
    private readonly List<TextBlock> _stagePillTexts = new();
    private readonly StringBuilder _logPlainBuffer = new();

    private string? _workspaceRoot;
    private ModeProfile _currentProfile = ModeCatalog.TelaStudio;
    private CancellationTokenSource? _opCts;
    private CancellationTokenSource? _statusCts;
    private bool _isWorkflowRunning;
    private bool _isStatusRefreshing;
    private bool _isExitingConfirmed;
    private string? _lastDriveAuthUrl;
    private bool _hasAutoOpenedDriveAuthUrl;
    private bool _awaitingDriveAuthUrl;
    private int? _stuckWslPid;
    private int _currentStage;
    private bool _isLoadingChromeProfiles;

    private Forms.NotifyIcon? _trayIcon;

    public MainWindow()
    {
        InitializeComponent();
        InitializeStagePills();
        InitializeModes();
        InitializeTrayIcon();

        _tunnel.TunnelExited += OnTunnelExited;
        _tunnel.TunnelReconnecting += OnTunnelReconnecting;
        _tunnel.TunnelReconnected += OnTunnelReconnected;
        _statusRefreshTimer.Interval = TimeSpan.FromMinutes(10);
        _statusRefreshTimer.Tick += OnStatusRefreshTimerTick;
        Loaded += OnMainWindowLoaded;
        Closing += OnMainWindowClosing;
    }

    private void InitializeStagePills()
    {
        StagePillsGrid.Children.Clear();
        _stagePillBorders.Clear();
        _stagePillTexts.Clear();

        foreach (var label in StageNames)
        {
            var tb = new TextBlock
            {
                Text = label,
                FontSize = 11,
                TextAlignment = TextAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(107, 114, 128))
            };
            var border = new Border
            {
                Margin = new Thickness(2, 0, 2, 0),
                Padding = new Thickness(4, 3, 4, 3),
                CornerRadius = new CornerRadius(4),
                Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(243, 244, 246)),
                Child = tb
            };
            _stagePillBorders.Add(border);
            _stagePillTexts.Add(tb);
            StagePillsGrid.Children.Add(border);
        }
    }

    private void InitializeModes()
    {
        ModeComboBox.ItemsSource = ModeCatalog.All;
        ModeComboBox.DisplayMemberPath = nameof(ModeProfile.DisplayName);
        ModeComboBox.SelectedIndex = 0;
    }

    private void InitializeTrayIcon()
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("显示主窗口", null, (_, _) => Dispatcher.Invoke(RestoreFromTray));
        menu.Items.Add("安全停止并退出", null, (_, _) => Dispatcher.Invoke(async () => await SafeStopAndExitAsync()));
        menu.Items.Add("仅退出界面(保留云端运行)", null, (_, _) => Dispatcher.Invoke(() =>
        {
            _isExitingConfirmed = true;
            _tunnel.StopLocalProcessOnly();
            Close();
        }));

        _trayIcon = new Forms.NotifyIcon
        {
            Icon = Drawing.SystemIcons.Application,
            Text = "AI Video Colab 启动器",
            ContextMenuStrip = menu,
            Visible = true
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(RestoreFromTray);
    }

    private const int SwRestore = 9;

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    private void BringToForeground()
    {
        if (!IsVisible)
        {
            Show();
        }
        if (WindowState == WindowState.Minimized)
        {
            WindowState = WindowState.Normal;
        }

        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero)
        {
            ShowWindow(hwnd, SwRestore);
            SetForegroundWindow(hwnd);
        }

        Topmost = true;
        Activate();
        Focus();
        Topmost = false;
    }

    private void RestoreFromTray()
    {
        BringToForeground();
    }

    private async void OnMainWindowLoaded(object sender, RoutedEventArgs e)
    {
        _workspaceRoot = WorkspaceLocator.FindWorkspaceRoot();
        if (string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            WorkspacePathText.Text = "工作区: 未找到 start.ps1 / stop.ps1（请将程序放在 AI-Video-Colab 目录下运行）";
            AppendLog("未定位到 AI-Video-Colab 工作区，请确认可执行文件与 start.ps1 在同一目录。", LogLevel.Error);
            StartButton.IsEnabled = false;
            StopButton.IsEnabled = false;
            return;
        }

        WorkspacePathText.Text = $"工作区: {_workspaceRoot}";
        RefreshSessionLabel();
        InitializeChromeProfiles();
        AppendLog($"已加载工作区: {_workspaceRoot}", LogLevel.Success);

        var chromePath = ChromeLauncher.FindChromeExecutable();
        AppendLog(chromePath != null
            ? $"检测到 Chrome: {chromePath}"
            : "未检测到 Chrome，将使用系统默认浏览器作为回退。", LogLevel.Info);

        await CheckWslHealthAsync();
    }

    private void OnModeSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (ModeComboBox.SelectedItem is not ModeProfile profile)
        {
            return;
        }

        _currentProfile = profile;
        GpuComboBox.ItemsSource = profile.GpuOptions;
        GpuComboBox.SelectedItem = profile.GpuOptions.FirstOrDefault(g => g.Value == profile.DefaultGpuValue) ?? profile.GpuOptions.FirstOrDefault();
        GpuComboBox.ToolTip = profile.Kind == LauncherModeKind.ComfyUI
            ? "Auto 顺序: G4 → A100高内存 → A100标准版"
            : "高阶显卡: G4↔A100高内存 | 低阶显卡: A100标准版↔L4 | 全部显卡: G4→A100高内存→A100标准版→L4";
        PortTextBox.Text = profile.DefaultPort.ToString();
        UpdateUrlDisplay(profile.DefaultPort);
        RefreshSessionLabel();
    }

    private void RefreshSessionLabel()
    {
        if (string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            return;
        }
        var sess = SessionConfigReader.ReadActiveSession(_workspaceRoot, _currentProfile);
        SessionPillText.Text = $"会话: {sess}";
    }

    private int GetConfiguredPort()
    {
        if (int.TryParse(PortTextBox.Text.Trim(), out var port) && port is >= 1024 and <= 65535)
        {
            return port;
        }
        return _currentProfile.DefaultPort;
    }

    private void UpdateUrlDisplay(int port)
    {
        UrlLinkButton.Content = $"http://127.0.0.1:{port}";
    }

    private async Task<bool> CheckWslHealthAsync()
    {
        var health = await WslHealthService.CheckLxssManagerAsync();
        if (health.IsStuckStopPending)
        {
            _stuckWslPid = health.Pid;
            WslAlertBanner.Visibility = Visibility.Visible;
            WslAlertDetail.Text = $"LxssManager 状态: {health.StateText} (PID: {health.Pid?.ToString() ?? "未知"})。请点击右侧按钮提权修复后再操作。";
            AppendLog($"[告警] Windows LxssManager 卡在 StopPending (PID={health.Pid})，已阻止继续调用 wsl.exe。", LogLevel.Error);
            SetBadge("WSL 异常", "#FEE2E2", "#991B1B");
            return false;
        }

        _stuckWslPid = null;
        WslAlertBanner.Visibility = Visibility.Collapsed;
        return true;
    }

    private async void OnFixWslClick(object sender, RoutedEventArgs e)
    {
        if (!WslHealthService.TryLaunchElevatedRestart(_stuckWslPid, out var err))
        {
            AppendLog($"提权修复 WSL 失败或被取消: {err}", LogLevel.Error);
            return;
        }

        AppendLog("已拉起管理员权限窗口修复 LxssManager，2 秒后重新检测...", LogLevel.Warning);
        await Task.Delay(2500);
        if (await CheckWslHealthAsync())
        {
            AppendLog("LxssManager 服务已恢复正常。", LogLevel.Success);
            SetBadge("待命", "#E5E7EB", "#374151");
        }
    }

    private async void OnStartClick(object sender, RoutedEventArgs e)
    {
        await RunStartWorkflowAsync();
    }

    private async Task RunStartWorkflowAsync()
    {
        if (_isWorkflowRunning || string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            return;
        }

        if (!await CheckWslHealthAsync())
        {
            return;
        }

        var port = GetConfiguredPort();
        UpdateUrlDisplay(port);
        var gpu = (GpuComboBox.SelectedItem as GpuOptionItem)?.Value ?? _currentProfile.DefaultGpuValue;
        var skipWarm = SkipWarmCacheCheckBox.IsChecked == true;
        var skipModels = SkipModelsCheckBox.IsChecked == true;
        var enableLan = LanShareCheckBox.IsChecked == true;
        var autoChrome = AutoOpenChromeCheckBox.IsChecked == true;

        _opCts = new CancellationTokenSource();
        var ct = _opCts.Token;
        StopAutoRefreshTimer();
        SetRunningState(true);
        _lastDriveAuthUrl = null;
        _hasAutoOpenedDriveAuthUrl = false;
        _awaitingDriveAuthUrl = false;
        DriveAuthBanner.Visibility = Visibility.Collapsed;
        SetStage(1, "正在检查 WSL2 环境与会话...");
        SetBadge("启动中", "#DBEAFE", "#1E40AF");
        var shouldStartAutoStatusRefresh = false;

        try
        {
            // 0. Ensure WSL Ubuntu-24.04 distro is running before querying Colab sessions
            SetStage(1, "正在检查并启动 WSL2 Ubuntu-24.04...");
            await WslHealthService.EnsureDistroRunningAsync(
                "Ubuntu-24.04",
                msg => AppendLog(msg, LogLevel.Info),
                ct);

            // 1. Pre-flight check for any active GPU sessions on server
            SetStage(1, "正在检查当前活跃的 Colab 显卡会话...");
            var activeSessions = await SessionGuardService.GetActiveGpuSessionsAsync(ct);
            string? reuseSessionArg = null;

            if (activeSessions.Count > 0)
            {
                var descLines = string.Join("\n", activeSessions.Select(s =>
                    $"• [{s.Name}] 显卡: {s.Hardware} ({s.Shape})"));
                BringToForeground();
                var choice = ShowExistingSessionDialog(descLines);

                if (choice == ExistingSessionChoice.None)
                {
                    SetBadge("待命", "#E5E7EB", "#374151");
                    SetStage(0, "用户取消启动。");
                    AppendLog("检测到已有显卡会话，用户关闭了选择窗口。", LogLevel.Warning);
                    return;
                }

                var sessionNames = activeSessions.Select(s => s.Name).ToList();
                if (choice == ExistingSessionChoice.Reuse)
                {
                    var target = activeSessions.FirstOrDefault(s => !s.IsAnonymous) ?? activeSessions[0];
                    string targetSessionName;
                    if (target.IsAnonymous)
                    {
                        targetSessionName = await SessionGuardService.AdoptAnonymousSessionAsync(
                            target,
                            _currentProfile.Kind,
                            msg => AppendLog(msg, LogLevel.Info),
                            ct);
                        sessionNames.Add(targetSessionName);
                    }
                    else
                    {
                        targetSessionName = target.Name;
                    }

                    AppendLog($"用户选择沿用已有云端实例 [{targetSessionName}] ({target.Hardware})，正在清理残留孤儿进程...", LogLevel.Info);
                    await SessionGuardService.CleanupOrphanProcessesAsync(
                        _workspaceRoot,
                        sessionNames,
                        msg => AppendLog(msg, LogLevel.Warning),
                        ct);
                    reuseSessionArg = targetSessionName;
                    SessionPillText.Text = $"会话: {targetSessionName}";
                }
                else
                {
                    AppendLog("用户选择关闭已有云端实例并重新申请，正在清理残留进程与释放实例...", LogLevel.Info);
                    await SessionGuardService.CleanupOrphanProcessesAsync(
                        _workspaceRoot,
                        sessionNames,
                        msg => AppendLog(msg, LogLevel.Warning),
                        ct);

                    foreach (var s in activeSessions)
                    {
                        await SessionGuardService.StopSessionAsync(
                            s,
                            msg => AppendLog(msg, LogLevel.Info),
                            ct);
                    }
                    AppendLog("已有云端实例已释放，准备按当前策略重新申请显卡...", LogLevel.Success);
                }
            }
            else
            {
                await SessionGuardService.CleanupOrphanProcessesAsync(
                    _workspaceRoot,
                    Array.Empty<string>(),
                    msg => AppendLog(msg, LogLevel.Warning),
                    ct);
            }

            // 1. Optional LAN sharing via elevated lan-share.ps1 before tunnel
            if (enableLan)
            {
                await TryEnableLanShareAsync(port);
            }

            // 2. Run start.ps1 or start1.ps1 with -NoTunnel -NoBrowser -NoLan
            var argList = new List<string>
            {
                $"-Port {port}",
                $"-Gpu {gpu}",
                "-NoTunnel",
                "-NoLan",
                "-NoBrowser"
            };
            if (!string.IsNullOrWhiteSpace(reuseSessionArg)) argList.Add($"-ReuseSession {reuseSessionArg}");
            if (skipWarm) argList.Add("-NoWarmCache");
            if (skipModels) argList.Add("-SkipModels");
            if (_currentProfile.SupportsNoPopup) argList.Add("-NoPopup");

            var args = string.Join(" ", argList);
            AppendLog($"开始执行 {_currentProfile.StartScript} {args}", LogLevel.Info);

            var exitCode = await _runner.RunPowerShellScriptAsync(
                _workspaceRoot,
                _currentProfile.StartScript,
                args,
                HandleScriptLogLine,
                ct);

            DriveAuthBanner.Visibility = Visibility.Collapsed;

            if (exitCode != 0)
            {
                SetBadge("启动失败", "#FEE2E2", "#991B1B");
                AppendLog($"{_currentProfile.StartScript} 退出码非零 ({exitCode})，已中止启动。", LogLevel.Error);
                return;
            }

            // 3. Read resolved active session and start managed SSH tunnel
            var sessionName = SessionConfigReader.ReadActiveSession(_workspaceRoot, _currentProfile);
            SessionPillText.Text = $"会话: {sessionName}";
            SetStage(7, $"正在建立本地 SSH 端口转发 127.0.0.1:{port} ({sessionName})...");
            AppendLog($"远端服务已就绪，正在建立独立本地 SSH 隧道 -> http://127.0.0.1:{port} (会话: {sessionName})", LogLevel.Info);

            _tunnel.StartTunnel(sessionName, port, (line, isErr) =>
                Dispatcher.BeginInvoke(() => AppendLog(line, isErr ? LogLevel.Warning : LogLevel.Info)),
                _currentProfile.HealthPath);

            // 4. Wait for HTTP 200 readiness, then open Chrome automatically
            var baseUrl = $"http://127.0.0.1:{port}";
            var healthUrl = baseUrl + _currentProfile.HealthPath;
            SetStage(8, $"等待本地端口 {port} 服务响应...");
            var ready = await _tunnel.WaitForHttpReadyAsync(healthUrl, TimeSpan.FromSeconds(90), ct);

            if (!ready)
            {
                SetBadge("隧道未就绪", "#FEF3C7", "#92400E");
                AppendLog($"端口 {port} 在 90 秒内未返回就绪响应，可检查远端日志或点击【检查实例】。", LogLevel.Warning);
                return;
            }

            SetStage(8, $"已就绪：{baseUrl}");
            SetBadge("运行中", "#D1FAE5", "#065F46");
            AppendLog($"启动完成！本地访问地址: {baseUrl}", LogLevel.Success);

            if (autoChrome)
            {
                OpenBrowserForUrl(baseUrl);
            }
            shouldStartAutoStatusRefresh = true;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            SetBadge("已取消", "#E5E7EB", "#374151");
            AppendLog("用户已取消当前操作。", LogLevel.Warning);
        }
        catch (Exception ex)
        {
            SetBadge("异常", "#FEE2E2", "#991B1B");
            AppendLog($"启动流程发生异常: {ex.Message}", LogLevel.Error);
        }
        finally
        {
            DriveAuthBanner.Visibility = Visibility.Collapsed;
            SetRunningState(false);
            _opCts?.Dispose();
            _opCts = null;

            if (shouldStartAutoStatusRefresh)
            {
                _statusRefreshTimer.Start();
                AppendLog("[自动状态] 部署已就绪，立即自动刷新一次完整状态，之后每 10 分钟自动刷新一次。", LogLevel.Info);
                _ = RefreshStatusAsync(isAuto: true);
            }
        }
    }

    private async Task TryEnableLanShareAsync(int port)
    {
        if (string.IsNullOrWhiteSpace(_workspaceRoot)) return;
        var lanScript = Path.Combine(_workspaceRoot, "lan-share.ps1");
        if (!File.Exists(lanScript))
        {
            AppendLog("未找到 lan-share.ps1，跳过局域网共享。", LogLevel.Warning);
            return;
        }

        AppendLog("正在提权配置局域网端口转发 (lan-share.ps1 -Enable)...", LogLevel.Info);
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -File \"{lanScript}\" -Enable -Port {port}",
                UseShellExecute = true,
                Verb = "runas"
            };
            using var proc = System.Diagnostics.Process.Start(psi);
            if (proc != null)
            {
                await proc.WaitForExitAsync();
                AppendLog(proc.ExitCode == 0 ? "局域网共享配置完成。" : $"lan-share.ps1 返回码 {proc.ExitCode}。",
                    proc.ExitCode == 0 ? LogLevel.Success : LogLevel.Warning);
            }
        }
        catch (Exception ex)
        {
            AppendLog($"已跳过局域网共享提权: {ex.Message}", LogLevel.Warning);
        }
    }

    private async void OnSafeStopClick(object sender, RoutedEventArgs e)
    {
        await RunStopWorkflowAsync(force: false);
    }

    private async void OnForceStopClick(object sender, RoutedEventArgs e)
    {
        var confirm = System.Windows.MessageBox.Show(
            "强制停止会跳过远端队列与 .part 同步检查，直接关闭 Colab 账号下全部活跃实例，确认继续？",
            "确认强制停止",
            MessageBoxButton.YesNo,
            MessageBoxImage.Warning);
        if (confirm != MessageBoxResult.Yes)
        {
            return;
        }
        await RunStopWorkflowAsync(force: true);
    }

    private async Task<bool> RunStopWorkflowAsync(bool force)
    {
        if (string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            return false;
        }
        if (_isWorkflowRunning)
        {
            AppendLog("检测到当前有任务正在运行，请先点【取消操作】再执行安全停止。", LogLevel.Warning);
            return false;
        }

        AppendLog("[停机] 正在检查 WSL 服务状态并准备释放全部云端实例...", LogLevel.Info);
        if (!await CheckWslHealthAsync())
        {
            return false;
        }

        var port = GetConfiguredPort();
        var sessionName = SessionConfigReader.ReadActiveSession(_workspaceRoot, _currentProfile);

        _opCts = new CancellationTokenSource();
        var ct = _opCts.Token;
        StopAutoRefreshTimer();
        SetRunningState(true);
        SetBadge("正在停止", "#FEF3C7", "#92400E");
        var shouldRefreshStatus = false;

        try
        {
            await WslHealthService.EnsureDistroRunningAsync(
                "Ubuntu-24.04",
                msg => AppendLog(msg, LogLevel.Info),
                ct);

            AppendLog($"正在断开本地 SSH 隧道并扫描 Colab 全部活跃实例...", LogLevel.Info);
            await _tunnel.StopTunnelAndCleanWslAsync(sessionName);

            var allSessions = await SessionGuardService.GetAllActiveSessionsAsync(ct);
            var namesToClean = allSessions
                .Select(s => s.Name)
                .Append(sessionName)
                .Where(n => !string.IsNullOrWhiteSpace(n) && n != "?")
                .Distinct(StringComparer.Ordinal)
                .ToList();

            await SessionGuardService.CleanupOrphanProcessesAsync(
                _workspaceRoot,
                namesToClean,
                msg => AppendLog(msg, LogLevel.Warning),
                ct);

            shouldRefreshStatus = true;

            if (allSessions.Count == 0)
            {
                SetStage(0, "当前无活跃云端实例。");
                SetBadge("已停止", "#E5E7EB", "#374151");
                AppendLog("[停机汇总] 当前 Colab 服务端无任何活跃实例。本次关闭 0 个云端实例，当前服务端剩余活跃实例: 0 个。", LogLevel.Success);
                return true;
            }

            AppendLog($"[停机扫描] 共发现 {allSessions.Count} 个活跃 Colab 云端实例：", LogLevel.Info);
            foreach (var s in allSessions)
            {
                AppendLog($"[停机扫描]   • [{s.Name}] | Endpoint={s.Endpoint} | 硬件={s.Hardware} ({s.Shape}, {s.Variant})", LogLevel.Info);
            }

            var failedCount = 0;
            var hasTargetOnServer = allSessions.Any(s =>
                !s.IsAnonymous && string.Equals(s.Name, sessionName, StringComparison.Ordinal));

            if (!force && hasTargetOnServer)
            {
                var targetSess = allSessions.First(s =>
                    !s.IsAnonymous && string.Equals(s.Name, sessionName, StringComparison.Ordinal));
                var stopArgs = new List<string>();
                if (_currentProfile.Kind == LauncherModeKind.TelaStudio) stopArgs.Add($"-Port {port}");
                var argStr = string.Join(" ", stopArgs);
                AppendLog($"[停机明细] 正在对当前模式会话 [{sessionName}] 执行安全停机脚本 {_currentProfile.StopScript} {argStr}...", LogLevel.Info);

                var exitCode = await _runner.RunPowerShellScriptAsync(
                    _workspaceRoot,
                    _currentProfile.StopScript,
                    argStr,
                    HandleScriptLogLine,
                    ct);

                if (exitCode != 0)
                {
                    SetBadge("停止异常", "#FEE2E2", "#991B1B");
                    AppendLog($"{_currentProfile.StopScript} 返回非零退出码 ({exitCode})，已中止本次安全停机，其余云端实例未强行关闭。", LogLevel.Error);
                    return false;
                }

                AppendLog($"[停机明细] 已安全关闭当前模式会话: [{targetSess.Name}] | Endpoint={targetSess.Endpoint} | 硬件={targetSess.Hardware} ({targetSess.Shape})", LogLevel.Success);

                var leftSessions = await SessionGuardService.GetAllActiveSessionsAsync(ct);
                foreach (var s in leftSessions)
                {
                    var ok = await SessionGuardService.StopSessionAsync(
                        s,
                        msg => AppendLog(msg, msg.Contains("失败") ? LogLevel.Error : (msg.Contains("已关闭:") ? LogLevel.Success : LogLevel.Info)),
                        ct);
                    if (!ok) failedCount++;
                }
            }
            else
            {
                foreach (var s in allSessions)
                {
                    var ok = await SessionGuardService.StopSessionAsync(
                        s,
                        msg => AppendLog(msg, msg.Contains("失败") ? LogLevel.Error : (msg.Contains("已关闭:") ? LogLevel.Success : LogLevel.Info)),
                        ct);
                    if (!ok) failedCount++;
                }
            }

            var remaining = await SessionGuardService.GetAllActiveSessionsAsync(ct);
            var closedCount = allSessions.Count(before =>
                !remaining.Any(after => string.Equals(after.Endpoint, before.Endpoint, StringComparison.Ordinal)));

            if (remaining.Count == 0 && failedCount == 0)
            {
                SetStage(0, "已关闭 Colab 上全部实例。");
                SetBadge("已停止", "#E5E7EB", "#374151");
                AppendLog($"[停机汇总] 本次关闭 {closedCount} 个云端实例，当前服务端剩余活跃实例: 0 个。", LogLevel.Success);
                return true;
            }

            foreach (var rem in remaining)
            {
                AppendLog($"[停机汇总]   ⚠ 仍残留未关闭实例: [{rem.Name}] | Endpoint={rem.Endpoint} | 硬件={rem.Hardware} ({rem.Shape}, {rem.Variant})", LogLevel.Warning);
            }
            SetBadge("停止异常", "#FEE2E2", "#991B1B");
            AppendLog($"[停机汇总] 本次关闭 {closedCount} 个云端实例，关闭失败 {failedCount} 个，当前服务端剩余活跃实例: {remaining.Count} 个。", LogLevel.Warning);
            return false;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            AppendLog("停止操作已取消。", LogLevel.Warning);
            return false;
        }
        catch (Exception ex)
        {
            SetBadge("停止异常", "#FEE2E2", "#991B1B");
            AppendLog($"停止过程发生异常: {ex.Message}", LogLevel.Error);
            return false;
        }
        finally
        {
            SetRunningState(false);
            _opCts?.Dispose();
            _opCts = null;

            if (shouldRefreshStatus && !_isExitingConfirmed)
            {
                _ = RefreshStatusAsync(isAuto: true);
            }
        }
    }

    private void OnCancelOperationClick(object sender, RoutedEventArgs e)
    {
        AppendLog("正在中断当前操作并终止相关子进程...", LogLevel.Warning);
        _opCts?.Cancel();
        _runner.KillActiveProcess();
        DriveAuthBanner.Visibility = Visibility.Collapsed;
        _ = Task.Run(() =>
        {
            try
            {
                using var proc = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
                {
                    FileName = "wsl.exe",
                    Arguments = "-d Ubuntu-24.04 -- bash -lc \"pkill -f 'colab drivemount' 2>/dev/null || true; rm -f /tmp/ai_video_dm_confirm.ok /tmp/ai_video_dm.sh\"",
                    UseShellExecute = false,
                    CreateNoWindow = true
                });
                proc?.WaitForExit(3000);
            }
            catch { }
        });
    }

    private void StopAutoRefreshTimer()
    {
        _statusRefreshTimer.Stop();
        _statusCts?.Cancel();
        _statusRunner.KillActiveProcess();
    }

    private async void OnStatusRefreshTimerTick(object? sender, EventArgs e)
    {
        if (_isWorkflowRunning || _isStatusRefreshing || !_tunnel.IsTunnelRunning)
        {
            return;
        }
        AppendLog("[定时状态] 10 分钟周期到达，自动刷新一次状态与 CU 余额...", LogLevel.Info);
        await RefreshStatusAsync(isAuto: true);
    }

    private async void OnRefreshStatusClick(object sender, RoutedEventArgs e)
    {
        await RefreshStatusAsync(isAuto: false);
    }

    private async Task RefreshStatusAsync(bool isAuto)
    {
        if (_isWorkflowRunning || _isStatusRefreshing || string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            return;
        }
        if (!await CheckWslHealthAsync())
        {
            return;
        }

        _isStatusRefreshing = true;
        RefreshStatusButton.IsEnabled = false;
        _statusCts = new CancellationTokenSource();
        try
        {
            var args = _currentProfile.Kind == LauncherModeKind.TelaStudio ? $"-Port {GetConfiguredPort()}" : "";
            var tag = isAuto ? "[自动状态]" : "[手动状态]";
            AppendLog($"{tag} 正在查询状态 ({_currentProfile.StatusScript})...", LogLevel.Info);
            await _statusRunner.RunPowerShellScriptAsync(_workspaceRoot, _currentProfile.StatusScript, args, HandleScriptLogLine, _statusCts.Token);
            RefreshSessionLabel();
        }
        catch (OperationCanceledException)
        {
            // Cancelled during stop or exit
        }
        catch (Exception ex)
        {
            AppendLog($"刷新状态失败: {ex.Message}", LogLevel.Error);
        }
        finally
        {
            _isStatusRefreshing = false;
            RefreshStatusButton.IsEnabled = !_isWorkflowRunning;
            _statusCts?.Dispose();
            _statusCts = null;
        }
    }

    private async void OnCheckInstancesClick(object sender, RoutedEventArgs e)
    {
        if (_isWorkflowRunning || string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            return;
        }
        if (!await CheckWslHealthAsync())
        {
            return;
        }

        List<ActiveColabSession> sessions;
        CheckInstancesButton.IsEnabled = false;
        try
        {
            AppendLog("[检查实例] 正在确认 WSL 与查询 Colab 服务端活跃实例...", LogLevel.Info);
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(75));
            await WslHealthService.EnsureDistroRunningAsync(
                "Ubuntu-24.04",
                msg => AppendLog(msg, LogLevel.Info),
                cts.Token);
            sessions = await SessionGuardService.GetAllActiveSessionsAsync(cts.Token);
        }
        catch (Exception ex)
        {
            AppendLog($"[检查实例] 查询失败: {ex.Message}", LogLevel.Error);
            System.Windows.MessageBox.Show(
                $"查询 Colab 活跃实例失败：\n{ex.Message}",
                "检查实例失败",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            return;
        }
        finally
        {
            CheckInstancesButton.IsEnabled = !_isWorkflowRunning;
        }

        if (sessions.Count == 0)
        {
            AppendLog("[检查实例] 当前 Colab 服务端没有任何活跃实例。", LogLevel.Info);
            BringToForeground();
            System.Windows.MessageBox.Show(
                "当前 Colab 服务端没有任何活跃实例。",
                "检查实例",
                MessageBoxButton.OK,
                MessageBoxImage.Information);
            return;
        }

        AppendLog($"[检查实例] 检测到 {sessions.Count} 个活跃 Colab 云端实例：", LogLevel.Info);
        foreach (var s in sessions)
        {
            AppendLog($"[检查实例]   • [{s.Name}] | Endpoint={s.Endpoint} | 硬件={s.Hardware} ({s.Shape}, {s.Variant})", LogLevel.Info);
        }

        var descLines = string.Join("\n", sessions.Select(s =>
            $"• [{s.Name}] ({s.Endpoint}) 硬件: {s.Hardware} ({s.Shape}, {s.Variant})"));
        BringToForeground();
        var action = ShowCheckInstancesActionDialog(sessions.Count, descLines);

        if (action == CheckInstancesAction.Restart)
        {
            AppendLog("[检查实例] 用户选择重新启动，正在调用【一键启动】...", LogLevel.Info);
            await RunStartWorkflowAsync();
        }
        else if (action == CheckInstancesAction.SafeStop)
        {
            AppendLog("[检查实例] 用户选择关闭实例，正在调用【安全停止】...", LogLevel.Info);
            await RunStopWorkflowAsync(force: false);
        }
        else
        {
            AppendLog("[检查实例] 已取消操作。", LogLevel.Info);
        }
    }

    private void OnOpenWebClick(object sender, RoutedEventArgs e)
    {
        var port = GetConfiguredPort();
        OpenBrowserForUrl($"http://127.0.0.1:{port}");
    }

    private void InitializeChromeProfiles()
    {
        _isLoadingChromeProfiles = true;
        try
        {
            var profiles = ChromeLauncher.GetAvailableProfiles();
            ChromeProfileComboBox.ItemsSource = profiles;

            var savedDir = ReadSavedChromeProfile();
            var match = profiles.FirstOrDefault(p =>
                string.Equals(p.DirectoryName, savedDir, StringComparison.OrdinalIgnoreCase));
            ChromeProfileComboBox.SelectedItem = match ?? profiles.FirstOrDefault();
            AppendLog($"已识别本机 Chrome Profile: {Math.Max(0, profiles.Count - 1)} 个", LogLevel.Info);
        }
        finally
        {
            _isLoadingChromeProfiles = false;
        }
    }

    private string? ReadSavedChromeProfile()
    {
        if (string.IsNullOrWhiteSpace(_workspaceRoot)) return null;
        try
        {
            var cfgPath = Path.Combine(_workspaceRoot, "configs", "launcher-settings.json");
            if (!File.Exists(cfgPath)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllText(cfgPath));
            if (doc.RootElement.TryGetProperty("chrome_profile_directory", out var el) &&
                el.ValueKind == JsonValueKind.String)
            {
                return el.GetString();
            }
        }
        catch
        {
            // Ignore malformed settings file
        }
        return null;
    }

    private void OnChromeProfileSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isLoadingChromeProfiles || string.IsNullOrWhiteSpace(_workspaceRoot)) return;
        try
        {
            var dir = (ChromeProfileComboBox.SelectedItem as ChromeProfileItem)?.DirectoryName;
            var cfgPath = Path.Combine(_workspaceRoot, "configs", "launcher-settings.json");
            var payload = new Dictionary<string, string?>
            {
                ["chrome_profile_directory"] = dir,
                ["updated_on"] = DateTime.Now.ToString("yyyy-MM-dd")
            };
            File.WriteAllText(cfgPath, JsonSerializer.Serialize(payload, new JsonSerializerOptions { WriteIndented = true }), Encoding.UTF8);
        }
        catch
        {
            // Non-fatal if settings persistence fails
        }
    }

    private void OpenBrowserForUrl(string url)
    {
        var profileDir = (ChromeProfileComboBox.SelectedItem as ChromeProfileItem)?.DirectoryName;
        if (ChromeLauncher.OpenUrl(url, profileDir, out var method, out var err))
        {
            AppendLog($"已打开浏览器 ({method}): {url}", LogLevel.Success);
        }
        else
        {
            AppendLog($"打开浏览器失败: {err}", LogLevel.Error);
        }
    }

    private void OnReopenDriveAuthUrlClick(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrWhiteSpace(_lastDriveAuthUrl))
        {
            OpenBrowserForUrl(_lastDriveAuthUrl);
        }
        else
        {
            AppendLog("日志中暂未捕获到具体授权 URL，请查看已经自动打开的 Chrome 标签页。", LogLevel.Warning);
        }
    }

    private async void OnConfirmDriveAuthClick(object sender, RoutedEventArgs e)
    {
        ConfirmDriveAuthButton.IsEnabled = false;
        try
        {
            var touched = await Task.Run(() =>
            {
                try
                {
                    using var proc = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
                    {
                        FileName = "wsl.exe",
                        Arguments = "-d Ubuntu-24.04 -- touch /tmp/ai_video_dm_confirm.ok",
                        UseShellExecute = false,
                        CreateNoWindow = true
                    });
                    return proc != null && proc.WaitForExit(5000) && proc.ExitCode == 0;
                }
                catch
                {
                    return false;
                }
            });

            var sentStdin = _runner.SendEnterToActiveProcess();
            if (touched || sentStdin)
            {
                AppendLog("[交互确认] 已发送 Drive 授权继续信号，正在向 Colab 传播凭证并校验挂载...", LogLevel.Success);
                DriveAuthHintText.Text = "已发送确认信号，正在向 Colab 传播凭证并校验 /content/drive/MyDrive...";
            }
            else
            {
                AppendLog("未检测到等待输入的挂载进程，请查看日志状态。", LogLevel.Warning);
                ConfirmDriveAuthButton.IsEnabled = true;
            }
        }
        catch (Exception ex)
        {
            AppendLog($"发送确认信号失败: {ex.Message}", LogLevel.Error);
            ConfirmDriveAuthButton.IsEnabled = true;
        }
    }

    private void HandleScriptLogLine(string line, bool isError)
    {
        Dispatcher.BeginInvoke(() =>
        {
            // Parse special markers & metrics
            if (line.Contains("[DRIVE_AUTH_PROMPT]", StringComparison.Ordinal))
            {
                _lastDriveAuthUrl = null;
                _hasAutoOpenedDriveAuthUrl = false;
                _awaitingDriveAuthUrl = false;
                ConfirmDriveAuthButton.IsEnabled = true;
                SetStage(3, "等待 Google Drive 网页授权...");
                SetBadge("等待 Drive 授权", "#FEF3C7", "#92400E");
                DriveAuthHintText.Text = "正在获取 Google Drive 授权链接并自动打开 Chrome，授权完成后点击右侧绿色【我已完成授权，继续】按钮。";
                DriveAuthBanner.Visibility = Visibility.Visible;
                BringToForeground();
                AppendLog(line, LogLevel.Warning);
                return;
            }

            if (line.Contains("[DRIVE_AUTH_VERIFIED]", StringComparison.Ordinal))
            {
                _awaitingDriveAuthUrl = false;
                ConfirmDriveAuthButton.IsEnabled = true;
                DriveAuthBanner.Visibility = Visibility.Collapsed;
                SetStage(4, "Google Drive 挂载验证成功，继续同步配置...");
                SetBadge("部署中", "#DBEAFE", "#1E40AF");
                AppendLog(line, LogLevel.Success);
                return;
            }

            if (line.Contains("REQUIRED: Google Drive Authorization", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("Please visit:", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("Go to the following URL", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("Enter verification code", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("Press Enter", StringComparison.OrdinalIgnoreCase) ||
                line.Contains("authorization code", StringComparison.OrdinalIgnoreCase))
            {
                _awaitingDriveAuthUrl = true;
                SetStage(3, "等待 Google Drive 授权确认...");
                SetBadge("等待 Drive 授权", "#FEF3C7", "#92400E");
                DriveAuthBanner.Visibility = Visibility.Visible;
            }

            if (!line.Contains("Connecting to ", StringComparison.OrdinalIgnoreCase))
            {
                var urlMatch = Regex.Match(line, @"https://[^\s""'<>]+");
                if (urlMatch.Success && (DriveAuthBanner.Visibility == Visibility.Visible || _currentStage <= 3))
                {
                    var candidateUrl = urlMatch.Value.TrimEnd(')', ']', '"', '\'', '.', ',');
                    var isOAuthUrl = candidateUrl.StartsWith("https://accounts.google.com/o/oauth2/", StringComparison.OrdinalIgnoreCase);
                    if (isOAuthUrl || (_awaitingDriveAuthUrl && candidateUrl.Length > 36))
                    {
                        _lastDriveAuthUrl = candidateUrl;
                        _awaitingDriveAuthUrl = false;
                        if (!_hasAutoOpenedDriveAuthUrl)
                        {
                            _hasAutoOpenedDriveAuthUrl = true;
                            DriveAuthHintText.Text = "已自动打开 Chrome 授权页面，请点击允许后回来点击右侧绿色【我已完成授权，继续】按钮。";
                            BringToForeground();
                            OpenBrowserForUrl(_lastDriveAuthUrl);
                        }
                    }
                }
            }

            var balMatch = Regex.Match(line, @"Current balance:\s*([0-9.]+)\s*compute units", RegexOptions.IgnoreCase);
            if (balMatch.Success)
            {
                CuPillText.Text = $"CU: {balMatch.Groups[1].Value}";
            }

            var rateMatch = Regex.Match(line, @"Usage rate:\s*([0-9.]+/hr)", RegexOptions.IgnoreCase);
            if (rateMatch.Success && CuPillText.Text.StartsWith("CU:", StringComparison.Ordinal))
            {
                var baseCu = CuPillText.Text.Split('|')[0].Trim();
                CuPillText.Text = $"{baseCu} | {rateMatch.Groups[1].Value}";
            }

            var sessMatch = Regex.Match(line, @"(?:复用已有.*会话|成功申请.*实例\s*\(|检测到会话)\s*(h3-g4|h3-a100-hm|h3-a100-std|h3-a100|h3-l4|tela-g4|tela-a100-hm|tela-a100-std|tela-a100|tela-l4)");
            if (sessMatch.Success)
            {
                SessionPillText.Text = $"会话: {sessMatch.Groups[1].Value}";
            }

            // Stage progression heuristics
            if (line.Contains("第 ", StringComparison.Ordinal) && line.Contains("次尝试申请", StringComparison.Ordinal))
            {
                SetStage(2, "正在轮询申请 Colab GPU 实例...");
                SetBadge("抢卡中", "#DBEAFE", "#1E40AF");
            }
            else if (line.Contains("复用已有", StringComparison.Ordinal) || line.Contains("成功申请", StringComparison.Ordinal))
            {
                SetStage(2, "GPU 实例已就绪。");
            }
            else if (line.Contains("同步部署脚本", StringComparison.Ordinal) || line.Contains("同步 Tela 部署脚本", StringComparison.Ordinal) ||
                     line.Contains("安装 ComfyUI", StringComparison.Ordinal) || line.Contains("安装/更新 tela", StringComparison.Ordinal))
            {
                DriveAuthBanner.Visibility = Visibility.Collapsed;
                SetStage(4, "正在同步脚本并检查/安装运行环境...");
                SetBadge("部署中", "#DBEAFE", "#1E40AF");
            }
            else if (line.Contains("预热", StringComparison.Ordinal) || line.Contains("下载", StringComparison.Ordinal) || line.Contains("校验并按需补齐", StringComparison.Ordinal))
            {
                SetStage(5, "正在校验或预热模型权重...");
            }
            else if (line.Contains("启动 ComfyUI", StringComparison.Ordinal) || line.Contains("启动 Tela-H3-Studio", StringComparison.Ordinal))
            {
                SetStage(6, "正在启动远端 Web 服务...");
            }

            var level = isError ? LogLevel.Error :
                line.Contains("WARN", StringComparison.OrdinalIgnoreCase) || line.Contains("警告", StringComparison.Ordinal) ? LogLevel.Warning :
                line.Contains("就绪", StringComparison.Ordinal) || line.Contains("成功", StringComparison.Ordinal) || line.Contains("完成", StringComparison.Ordinal) ? LogLevel.Success :
                LogLevel.Info;
            AppendLog(line, level);
        });
    }

    private void OnTunnelReconnecting(int attempt, string sessionName)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (!_isWorkflowRunning)
            {
                AppendLog($"SSH 隧道连接中断，正在自动第 {attempt} 次重连 ({sessionName})...", LogLevel.Warning);
                SetBadge("隧道重连中", "#FEF3C7", "#92400E");
            }
        });
    }

    private void OnTunnelReconnected(string sessionName)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (!_isWorkflowRunning)
            {
                AppendLog($"SSH 隧道已自动重连恢复 ({sessionName})，可直接刷新浏览器使用。", LogLevel.Success);
                SetBadge("运行中", "#D1FAE5", "#065F46");
            }
        });
    }

    private void OnTunnelExited(int exitCode, string? sessionName)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (!_isWorkflowRunning)
            {
                _statusRefreshTimer.Stop();
                AppendLog($"SSH 隧道已断开 (exit={exitCode}, session={sessionName ?? "--"})。", LogLevel.Warning);
                SetBadge("隧道已断开", "#FEF3C7", "#92400E");
            }
        });
    }

    private void SetRunningState(bool running)
    {
        _isWorkflowRunning = running;
        ModeComboBox.IsEnabled = !running;
        GpuComboBox.IsEnabled = !running;
        PortTextBox.IsEnabled = !running;
        StartButton.IsEnabled = !running;
        StopButton.IsEnabled = !running;
        ForceStopButton.IsEnabled = !running;
        RefreshStatusButton.IsEnabled = !running;
        CheckInstancesButton.IsEnabled = !running;
        CancelButton.IsEnabled = running;
    }

    private void SetStage(int stage, string message)
    {
        _currentStage = Math.Clamp(stage, 0, 8);
        StageProgressBar.Value = _currentStage;
        PhaseTitleText.Text = $"当前阶段: {message}";
        PhasePercentText.Text = $"{_currentStage} / 8";

        for (int i = 0; i < _stagePillBorders.Count; i++)
        {
            var stepNo = i + 1;
            if (stepNo < _currentStage)
            {
                _stagePillBorders[i].Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(209, 250, 229));
                _stagePillTexts[i].Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(6, 95, 70));
            }
            else if (stepNo == _currentStage)
            {
                _stagePillBorders[i].Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(219, 234, 254));
                _stagePillTexts[i].Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(30, 64, 175));
            }
            else
            {
                _stagePillBorders[i].Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(243, 244, 246));
                _stagePillTexts[i].Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(107, 114, 128));
            }
        }
    }

    private void SetBadge(string text, string bgHex, string fgHex)
    {
        StatusText.Text = text;
        StatusBadge.Background = (SolidColorBrush)new BrushConverter().ConvertFromString(bgHex)!;
        StatusText.Foreground = (SolidColorBrush)new BrushConverter().ConvertFromString(fgHex)!;
    }

    private enum ExistingSessionChoice { None, Reuse, Recreate }

    private ExistingSessionChoice ShowExistingSessionDialog(string descLines)
    {
        var result = ExistingSessionChoice.None;
        var dlg = new Window
        {
            Title = "检测到已有显卡会话",
            Owner = this,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.WidthAndHeight,
            ShowInTaskbar = false,
            Topmost = true,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 255, 255)),
            FontFamily = FontFamily
        };

        var root = new StackPanel
        {
            Margin = new Thickness(20, 18, 20, 18),
            MaxWidth = 460
        };

        root.Children.Add(new TextBlock
        {
            Text = $"检测到 Colab 服务端当前已有运行中的显卡会话：\n{descLines}\n\n请选择处理方式：",
            TextWrapping = TextWrapping.Wrap,
            FontSize = 13.5,
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(17, 24, 39)),
            Margin = new Thickness(0, 0, 0, 16)
        });

        var btnPanel = new StackPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };

        var reuseBtn = new System.Windows.Controls.Button
        {
            Content = "沿用已有显卡",
            MinWidth = 118,
            Height = 34,
            Margin = new Thickness(0, 0, 10, 0),
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(37, 99, 235)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(29, 78, 216)),
            Foreground = System.Windows.Media.Brushes.White
        };
        reuseBtn.Click += (_, _) => { result = ExistingSessionChoice.Reuse; dlg.Close(); };

        var recreateBtn = new System.Windows.Controls.Button
        {
            Content = "关闭后重新申请",
            MinWidth = 128,
            Height = 34,
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(220, 38, 38)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(185, 28, 28)),
            Foreground = System.Windows.Media.Brushes.White
        };
        recreateBtn.Click += (_, _) => { result = ExistingSessionChoice.Recreate; dlg.Close(); };

        btnPanel.Children.Add(reuseBtn);
        btnPanel.Children.Add(recreateBtn);
        root.Children.Add(btnPanel);

        dlg.Content = root;
        dlg.ShowDialog();
        return result;
    }

    private enum CheckInstancesAction { None, Restart, SafeStop }

    private CheckInstancesAction ShowCheckInstancesActionDialog(int count, string descLines)
    {
        var result = CheckInstancesAction.None;
        var dlg = new Window
        {
            Title = "检测到活跃云端实例",
            Owner = this,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.WidthAndHeight,
            ShowInTaskbar = false,
            Topmost = true,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 255, 255)),
            FontFamily = FontFamily
        };

        var root = new StackPanel
        {
            Margin = new Thickness(20, 18, 20, 18),
            MaxWidth = 500
        };

        root.Children.Add(new TextBlock
        {
            Text = $"检测到 Colab 服务端当前有 {count} 个活跃实例：\n{descLines}\n\n请选择要执行的操作：",
            TextWrapping = TextWrapping.Wrap,
            FontSize = 13.5,
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(17, 24, 39)),
            Margin = new Thickness(0, 0, 0, 16)
        });

        var btnPanel = new StackPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };

        var restartBtn = new System.Windows.Controls.Button
        {
            Content = "重新启动",
            MinWidth = 112,
            Height = 34,
            Margin = new Thickness(0, 0, 10, 0),
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(37, 99, 235)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(29, 78, 216)),
            Foreground = System.Windows.Media.Brushes.White
        };
        restartBtn.Click += (_, _) => { result = CheckInstancesAction.Restart; dlg.Close(); };

        var stopBtn = new System.Windows.Controls.Button
        {
            Content = "关闭实例",
            MinWidth = 112,
            Height = 34,
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(220, 38, 38)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(185, 28, 28)),
            Foreground = System.Windows.Media.Brushes.White
        };
        stopBtn.Click += (_, _) => { result = CheckInstancesAction.SafeStop; dlg.Close(); };

        btnPanel.Children.Add(restartBtn);
        btnPanel.Children.Add(stopBtn);
        root.Children.Add(btnPanel);

        dlg.Content = root;
        dlg.ShowDialog();
        return result;
    }

    private enum LogLevel { Info, Success, Warning, Error }

    private void AppendLog(string message, LogLevel level)
    {
        var stamped = $"[{DateTime.Now:HH:mm:ss}] {message}";
        _logPlainBuffer.AppendLine(stamped);

        var color = level switch
        {
            LogLevel.Success => System.Windows.Media.Color.FromRgb(110, 231, 183),
            LogLevel.Warning => System.Windows.Media.Color.FromRgb(252, 211, 77),
            LogLevel.Error => System.Windows.Media.Color.FromRgb(252, 165, 165),
            _ => System.Windows.Media.Color.FromRgb(229, 231, 235)
        };

        var doc = LogRichTextBox.Document;
        while (doc.Blocks.Count > 1500)
        {
            doc.Blocks.Remove(doc.Blocks.FirstBlock);
        }

        var p = new Paragraph(new Run(stamped) { Foreground = new SolidColorBrush(color) })
        {
            Margin = new Thickness(0, 1, 0, 1)
        };
        doc.Blocks.Add(p);
        LogRichTextBox.ScrollToEnd();
    }

    private void OnCopyLogsClick(object sender, RoutedEventArgs e)
    {
        try
        {
            System.Windows.Clipboard.SetText(_logPlainBuffer.ToString());
            AppendLog("已复制全部日志到剪贴板。", LogLevel.Success);
        }
        catch (Exception ex)
        {
            AppendLog($"复制日志失败: {ex.Message}", LogLevel.Warning);
        }
    }

    private void OnClearLogsClick(object sender, RoutedEventArgs e)
    {
        LogRichTextBox.Document.Blocks.Clear();
        _logPlainBuffer.Clear();
    }

    private async Task SafeStopAndExitAsync()
    {
        RestoreFromTray();
        if (_isWorkflowRunning)
        {
            _opCts?.Cancel();
            _runner.KillActiveProcess();
            await Task.Delay(500);
        }
        _isExitingConfirmed = true;
        StopAutoRefreshTimer();
        await RunStopWorkflowAsync(force: false);
        Close();
    }

    private async void OnMainWindowClosing(object? sender, CancelEventArgs e)
    {
        if (!_isExitingConfirmed && (_tunnel.IsTunnelRunning || _isWorkflowRunning))
        {
            e.Cancel = true;
            var res = System.Windows.MessageBox.Show(
                "当前仍有本地隧道或云端启动任务在运行，直接退出不会释放云端计费 GPU！\n\n" +
                "• 点【是】：先安全停止云端 Colab 实例并关闭隧道后退出\n" +
                "• 点【否】：最小化到系统托盘保持后台运行\n" +
                "• 点【取消】：返回控制界面",
                "防止云端持续计费提醒",
                MessageBoxButton.YesNoCancel,
                MessageBoxImage.Question);

            if (res == MessageBoxResult.Yes)
            {
                await SafeStopAndExitAsync();
            }
            else if (res == MessageBoxResult.No)
            {
                Hide();
                _trayIcon?.ShowBalloonTip(2500, "AI Video Colab 启动器", "程序已最小化到托盘继续运行，双击图标可还原。", Forms.ToolTipIcon.Info);
            }
            return;
        }

        StopAutoRefreshTimer();
        _tunnel.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }
    }
}
