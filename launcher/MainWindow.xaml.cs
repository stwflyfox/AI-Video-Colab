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
    private readonly DispatcherTimer _uptimeTimer = new();
    private readonly List<Border> _stagePillBorders = new();
    private readonly List<TextBlock> _stagePillTexts = new();
    private readonly StringBuilder _logPlainBuffer = new();

    private string? _workspaceRoot;
    private string? _activeSessionName;
    private string? _activeGpuName;
    private DateTimeOffset? _gpuAllocatedUtc;
    private string? _uptimeSessionEndpoint;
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
    private bool _isGuardingComfyModelCheck;
    private readonly bool _isUiInitialized;

    private Forms.NotifyIcon? _trayIcon;
    private Drawing.Icon? _customTrayIcon;

    public MainWindow()
    {
        InitializeComponent();
        _isUiInitialized = true;
        InitializeStagePills();
        UpdateUiForServiceSelection();
        InitializeTrayIcon();

        _tunnel.TunnelExited += OnTunnelExited;
        _tunnel.TunnelFatalStopped += OnTunnelFatalStopped;
        _tunnel.TunnelReconnecting += OnTunnelReconnecting;
        _tunnel.TunnelReconnected += OnTunnelReconnected;
        _statusRefreshTimer.Interval = TimeSpan.FromMinutes(10);
        _statusRefreshTimer.Tick += OnStatusRefreshTimerTick;
        _uptimeTimer.Interval = TimeSpan.FromSeconds(1);
        _uptimeTimer.Tick += (_, _) => UpdateUptimeText();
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

        // Initialized in constructor after InitializeComponent via UpdateUiForServiceSelection

    private void InitializeTrayIcon()
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("显示主窗口", null, (_, _) => Dispatcher.Invoke(RestoreFromTray));
        menu.Items.Add("断开远程连接(保留显卡)", null, (_, _) => Dispatcher.Invoke(async () => await DisconnectSshKeepGpuAsync()));
        menu.Items.Add("关闭远程连接并退出(保留显卡)", null, (_, _) => Dispatcher.Invoke(async () => await DisconnectSshAndExitAsync()));
        menu.Items.Add("安全停止并退出", null, (_, _) => Dispatcher.Invoke(async () => await SafeStopAndExitAsync()));

        _customTrayIcon = LoadAppTrayIcon();
        _trayIcon = new Forms.NotifyIcon
        {
            Icon = _customTrayIcon ?? Drawing.SystemIcons.Application,
            Text = "AI Video Colab 启动器",
            ContextMenuStrip = menu,
            Visible = true
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(RestoreFromTray);
    }

    private static Drawing.Icon? LoadAppTrayIcon()
    {
        try
        {
            var streamInfo = System.Windows.Application.GetResourceStream(new Uri("pack://application:,,,/Assets/app.ico"));
            if (streamInfo?.Stream is null)
            {
                return null;
            }
            using var stream = streamInfo.Stream;
            return new Drawing.Icon(stream);
        }
        catch
        {
            return null;
        }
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
        UpdateStartButtonEnabled();
        RefreshSessionLabel();
        InitializeChromeProfiles();
        AppendLog($"已加载工作区: {_workspaceRoot}", LogLevel.Success);

        var chromePath = ChromeLauncher.FindChromeExecutable();
        AppendLog(chromePath != null
            ? $"检测到 Chrome: {chromePath}"
            : "未检测到 Chrome，将使用系统默认浏览器作为回退。", LogLevel.Info);

        await CheckWslHealthAsync();
    }

    private void OnServiceSelectionChanged(object sender, RoutedEventArgs e)
    {
        if (!_isUiInitialized)
        {
            return;
        }
        UpdateUiForServiceSelection();
    }

    private void OnComfyModelSelectionChanged(object sender, RoutedEventArgs e)
    {
        if (!_isUiInitialized || _isGuardingComfyModelCheck)
        {
            return;
        }
        if (EnableComfyCheckBox.IsChecked == true &&
            EnableMiniMaxH3CheckBox.IsChecked != true &&
            EnablePrismCheckBox.IsChecked != true)
        {
            _isGuardingComfyModelCheck = true;
            try
            {
                if (sender is System.Windows.Controls.CheckBox cb)
                {
                    cb.IsChecked = true;
                }
                else
                {
                    EnableMiniMaxH3CheckBox.IsChecked = true;
                }
            }
            finally
            {
                _isGuardingComfyModelCheck = false;
            }
            AppendLog("[提示] 勾选 ComfyUI 时，MiniMaxH3 与 Prism 至少需要保留一个。", LogLevel.Warning);
        }
        UpdateStartButtonEnabled();
    }

    private void OnPortTextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_isUiInitialized)
        {
            return;
        }
        UpdateServiceButtons();
    }

    private void UpdateUiForServiceSelection()
    {
        if (EnableTelaCheckBox == null || EnableComfyCheckBox == null || GpuComboBox == null ||
            EnableMiniMaxH3CheckBox == null || EnablePrismCheckBox == null)
        {
            return;
        }

        var useTela = EnableTelaCheckBox.IsChecked == true;
        var useComfy = EnableComfyCheckBox.IsChecked == true;

        if (useComfy && EnableMiniMaxH3CheckBox.IsChecked != true && EnablePrismCheckBox.IsChecked != true)
        {
            _isGuardingComfyModelCheck = true;
            try
            {
                EnableMiniMaxH3CheckBox.IsChecked = true;
            }
            finally
            {
                _isGuardingComfyModelCheck = false;
            }
        }

        UpdateComfyModelSubOptionsEnabled();

        var prevValue = (GpuComboBox.SelectedItem as GpuOptionItem)?.Value;

        GpuOptionItem[] options;
        string defaultVal;
        string tooltip;

        if (useTela && useComfy)
        {
            options = ModeCatalog.DualGpuOptions;
            defaultVal = "G4";
            tooltip = "同时运行 Tela (需 sm_86+) 与 ComfyUI (需大显存) 仅 G4 (96GB, sm_120) 兼容；A100 (sm_80) 仅支持 ComfyUI";
        }
        else if (useComfy)
        {
            options = ModeCatalog.ComfyUI.GpuOptions;
            defaultVal = "Auto";
            tooltip = "全部显卡: G4↔A100高内存";
        }
        else
        {
            options = ModeCatalog.TelaStudio.GpuOptions;
            defaultVal = "Auto";
            tooltip = "Tela 仅支持 sm_86+ (G4 / L4)，不支持 A100 (sm_80)；全部显卡按 G4↔L4 轮询";
        }

        var optionsChanged = !ReferenceEquals(GpuComboBox.ItemsSource, options);
        GpuComboBox.ItemsSource = options;
        GpuComboBox.SelectedItem = optionsChanged
            ? (options.FirstOrDefault(g => g.Value == defaultVal) ?? options.FirstOrDefault())
            : (options.FirstOrDefault(g => g.Value == prevValue)
                ?? options.FirstOrDefault(g => g.Value == defaultVal)
                ?? options.FirstOrDefault());
        GpuComboBox.ToolTip = tooltip;
        UpdateServiceButtons();
        UpdateStartButtonEnabled();
    }

    private void UpdateComfyModelSubOptionsEnabled()
    {
        if (EnableMiniMaxH3CheckBox == null || EnablePrismCheckBox == null || EnableComfyCheckBox == null)
        {
            return;
        }
        var enabled = !_isWorkflowRunning && EnableComfyCheckBox.IsChecked == true;
        EnableMiniMaxH3CheckBox.IsEnabled = enabled;
        EnablePrismCheckBox.IsEnabled = enabled;
    }

    private void UpdateStartButtonEnabled()
    {
        if (StartButton == null || EnableTelaCheckBox == null || EnableComfyCheckBox == null ||
            EnableMiniMaxH3CheckBox == null || EnablePrismCheckBox == null)
        {
            return;
        }
        var useTela = EnableTelaCheckBox.IsChecked == true;
        var useComfy = EnableComfyCheckBox.IsChecked == true;
        var comfyModelsOk = !useComfy || EnableMiniMaxH3CheckBox.IsChecked == true || EnablePrismCheckBox.IsChecked == true;
        var hasWorkspace = !IsLoaded || !string.IsNullOrWhiteSpace(_workspaceRoot);
        StartButton.IsEnabled = !_isWorkflowRunning && hasWorkspace && (useTela || useComfy) && comfyModelsOk;
    }

    private void UpdateServiceButtons()
    {
        if (OpenTelaButton == null || OpenComfyButton == null)
        {
            return;
        }
        var telaPort = GetTelaPort();
        var comfyPort = GetComfyPort();
        OpenTelaButton.Content = $"Tela :{telaPort}";
        OpenComfyButton.Content = $"ComfyUI :{comfyPort}";
    }

    private static string FormatGpuDisplayName(string? sessionOrHardware, string? shape = null)
    {
        if (string.IsNullOrWhiteSpace(sessionOrHardware))
        {
            return "--";
        }
        var s = sessionOrHardware.Trim();
        if (shape != null)
        {
            var upper = s.ToUpperInvariant();
            return upper switch
            {
                "G4" => "G4",
                "L4" => "L4",
                "A100" => shape.Contains("high", StringComparison.OrdinalIgnoreCase) ? "A100高内存" : "A100标准版",
                _ => s
            };
        }

        var lower = s.ToLowerInvariant();
        if (lower.EndsWith("-g4", StringComparison.Ordinal)) return "G4";
        if (lower.EndsWith("-l4", StringComparison.Ordinal)) return "L4";
        if (lower.Contains("-a100-std", StringComparison.Ordinal)) return "A100标准版";
        if (lower.Contains("-a100", StringComparison.Ordinal)) return "A100高内存";
        return s;
    }

    private void RefreshSessionLabel(string? overrideSession = null, string? gpuDisplayName = null)
    {
        if (!string.IsNullOrWhiteSpace(overrideSession))
        {
            _activeSessionName = overrideSession;
            _activeGpuName = !string.IsNullOrWhiteSpace(gpuDisplayName)
                ? gpuDisplayName
                : FormatGpuDisplayName(overrideSession);
        }
        else if (!string.IsNullOrWhiteSpace(gpuDisplayName))
        {
            _activeGpuName = gpuDisplayName;
        }

        var gpuText = !string.IsNullOrWhiteSpace(_activeGpuName)
            ? _activeGpuName
            : (!string.IsNullOrWhiteSpace(_activeSessionName) ? FormatGpuDisplayName(_activeSessionName) : "--");
        SessionPillText.Text = $"显卡: {gpuText}";
    }

    private void ClearSessionLabel(string display = "--")
    {
        _activeSessionName = null;
        _activeGpuName = null;
        SessionPillText.Text = $"显卡: {display}";
    }

    private int GetTelaPort()
    {
        if (TelaPortTextBox != null && int.TryParse(TelaPortTextBox.Text.Trim(), out var port) && port is >= 1024 and <= 65535)
        {
            return port;
        }
        return ModeCatalog.TelaStudio.DefaultPort;
    }

    private int GetComfyPort()
    {
        if (ComfyPortTextBox != null && int.TryParse(ComfyPortTextBox.Text.Trim(), out var port) && port is >= 1024 and <= 65535)
        {
            return port;
        }
        return ModeCatalog.ComfyUI.DefaultPort;
    }

    private List<string> ReadKnownSessionNames()
    {
        var names = new List<string>();
        if (!string.IsNullOrWhiteSpace(_activeSessionName))
        {
            names.Add(_activeSessionName);
        }
        if (!string.IsNullOrWhiteSpace(_tunnel.ActiveSession))
        {
            names.Add(_tunnel.ActiveSession);
        }
        if (!string.IsNullOrWhiteSpace(_workspaceRoot))
        {
            names.Add(SessionConfigReader.ReadActiveSession(_workspaceRoot, ModeCatalog.TelaStudio));
            names.Add(SessionConfigReader.ReadActiveSession(_workspaceRoot, ModeCatalog.ComfyUI));
        }
        return names.Where(n => !string.IsNullOrWhiteSpace(n) && n != "?").Distinct(StringComparer.Ordinal).ToList();
    }

    private async Task<bool> CheckWslHealthAsync()
    {
        var health = await WslHealthService.CheckLxssManagerAsync();
        if (health.IsStuckStopPending)
        {
            _stuckWslPid = health.Pid;
            WslAlertTitle.Text = "检测到 Windows WSL2 服务 (LxssManager) 卡在 StopPending 状态";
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

    private void ShowWslRepairBannerIfNeeded(string errorMessage)
    {
        if (string.IsNullOrWhiteSpace(errorMessage))
        {
            return;
        }
        if (errorMessage.Contains("系统资源不足", StringComparison.Ordinal) ||
            errorMessage.Contains("退出码 -1", StringComparison.Ordinal) ||
            errorMessage.Contains("LxssManager", StringComparison.OrdinalIgnoreCase))
        {
            WslAlertTitle.Text = "检测到 WSL2 启动异常";
            WslAlertDetail.Text = $"{errorMessage}\n点击右侧按钮以管理员权限重启 vmcompute / LxssManager 服务；若仍失败请重启电脑。";
            WslAlertBanner.Visibility = Visibility.Visible;
        }
    }

    private async void OnFixWslClick(object sender, RoutedEventArgs e)
    {
        if (!WslHealthService.TryLaunchElevatedRestart(_stuckWslPid, out var err))
        {
            AppendLog($"提权修复 WSL 失败或被取消: {err}", LogLevel.Error);
            return;
        }

        AppendLog("已拉起管理员权限窗口重启 vmcompute / LxssManager，3 秒后重新检测...", LogLevel.Warning);
        await Task.Delay(3000);
        if (await CheckWslHealthAsync())
        {
            AppendLog("WSL2 (vmcompute / LxssManager) 服务已恢复，请重新点击【检查实例】或【一键启动】。", LogLevel.Success);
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

        var useTela = EnableTelaCheckBox.IsChecked == true;
        var useComfy = EnableComfyCheckBox.IsChecked == true;
        if (!useTela && !useComfy)
        {
            AppendLog("请至少勾选 Tela-H3-Studio 或 ComfyUI 中的一个服务。", LogLevel.Warning);
            System.Windows.MessageBox.Show("请至少勾选一个要启动的服务（Tela-H3-Studio 或 ComfyUI）。", "提示", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }

        var telaPort = GetTelaPort();
        var comfyPort = GetComfyPort();
        if (useTela && useComfy && telaPort == comfyPort)
        {
            AppendLog($"Tela ({telaPort}) 与 ComfyUI ({comfyPort}) 端口不能相同，请修改后重试。", LogLevel.Warning);
            System.Windows.MessageBox.Show($"Tela 与 ComfyUI 不能使用相同端口 ({telaPort})，请修改其中一个端口。", "端口冲突", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }

        if (!await CheckWslHealthAsync())
        {
            return;
        }

        UpdateServiceButtons();
        var fallbackGpu = (useTela && useComfy) ? "G4" : "Auto";
        var gpu = (GpuComboBox.SelectedItem as GpuOptionItem)?.Value ?? fallbackGpu;
        var skipWarm = SkipWarmCacheCheckBox.IsChecked == true;
        var skipModels = SkipModelsCheckBox.IsChecked == true;
        var enableLan = LanShareCheckBox.IsChecked == true;
        var autoChrome = AutoOpenChromeCheckBox.IsChecked == true;

        _opCts = new CancellationTokenSource();
        var ct = _opCts.Token;
        StopAutoRefreshTimer();
        SetRunningState(true);
        FreeVramButton.IsEnabled = false;
        _lastDriveAuthUrl = null;
        _hasAutoOpenedDriveAuthUrl = false;
        _awaitingDriveAuthUrl = false;
        DriveAuthBanner.Visibility = Visibility.Collapsed;
        SetStage(1, "正在检查 WSL2 环境与云端会话...");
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

            // 如果此前有旧共享隧道运行（例如热追加第二个服务），先暂时撤回隧道释放 SSH 通道防止 429
            if (_tunnel.IsTunnelRunning)
            {
                AppendLog("[启动] 检测到现有本地 SSH 隧道，先暂时断开以便同步/拉起远端服务...", LogLevel.Info);
                foreach (var known in ReadKnownSessionNames())
                {
                    await _tunnel.StopTunnelAndCleanWslAsync(known);
                }
            }

            // 1. Pre-flight check for any active GPU sessions on server
            SetStage(1, "正在检查当前活跃的 Colab 显卡会话...");
            var activeSessions = await SessionGuardService.GetActiveGpuSessionsAsync(ct);
            string? reuseSessionArg = null;

            if (activeSessions.Count > 0)
            {
                var descLines = string.Join("\n", activeSessions.Select(s =>
                    $"• [{s.Name}] 显卡: {s.Hardware} ({s.Shape})"));
                if (useComfy && activeSessions.Any(s => string.Equals(s.Hardware, "L4", StringComparison.OrdinalIgnoreCase)))
                {
                    descLines += "\n\n⚠ 提醒：当前勾选了 ComfyUI，但在线实例为 L4 (24GB 显存)，运行 ComfyUI 容易爆显存，建议取消勾选 ComfyUI 仅跑 Tela 或选择【关闭后重新申请】。";
                }
                if (useTela && activeSessions.Any(s => s.Hardware.Contains("A100", StringComparison.OrdinalIgnoreCase)))
                {
                    descLines += "\n\n⚠ 提醒：当前勾选了 Tela-H3-Studio，但在线实例为 A100 (sm_80)，官方 tela 引擎仅支持 sm_86+ (G4/L4) 无法在 A100 上运行。建议取消勾选 Tela 仅用 ComfyUI，或选择【关闭后重新申请】。";
                }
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
                        var adoptKind = useTela ? LauncherModeKind.TelaStudio : LauncherModeKind.ComfyUI;
                        targetSessionName = await SessionGuardService.AdoptAnonymousSessionAsync(
                            target,
                            adoptKind,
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
                    RefreshSessionLabel(targetSessionName, FormatGpuDisplayName(target.Hardware, target.Shape));
                    await SyncGpuUptimeFromServerAsync(target, ct);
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
                    StopGpuUptimeClock();
                    ClearSessionLabel("申请中...");
                    AppendLog("已有云端实例已释放，准备按当前策略重新申请显卡...", LogLevel.Success);
                }
            }
            else
            {
                ClearSessionLabel("申请中...");
                await SessionGuardService.CleanupOrphanProcessesAsync(
                    _workspaceRoot,
                    Array.Empty<string>(),
                    msg => AppendLog(msg, LogLevel.Warning),
                    ct);
            }

            // 1. Optional LAN sharing once for all selected ports
            var selectedPorts = new List<int>();
            if (useTela) selectedPorts.Add(telaPort);
            if (useComfy) selectedPorts.Add(comfyPort);
            if (enableLan && selectedPorts.Count > 0)
            {
                await TryEnableLanShareAsync(selectedPorts);
            }

            // 2. Serially run start1.ps1 (Tela) and/or start.ps1 (ComfyUI) sharing the same session
            string? resolvedSession = reuseSessionArg;
            var forwards = new List<PortForwardSpec>();
            if (useTela) forwards.Add(new PortForwardSpec(LauncherModeKind.TelaStudio, "Tela-H3-Studio", telaPort, ModeCatalog.TelaStudio.HealthPath));
            if (useComfy) forwards.Add(new PortForwardSpec(LauncherModeKind.ComfyUI, "ComfyUI", comfyPort, ModeCatalog.ComfyUI.HealthPath));

            var openedPorts = new HashSet<int>();
            bool earlyTunnelStarted = false;
            bool telaEarlyReady = false;

            if (useTela)
            {
                var telaGpu = gpu is "G4" or "L4" or "Auto" ? gpu : "G4";
                var telaArgs = new List<string>
                {
                    $"-Port {telaPort}",
                    $"-Gpu {telaGpu}",
                    "-NoTunnel",
                    "-NoLan",
                    "-NoBrowser",
                    "-NoPopup"
                };
                if (!string.IsNullOrWhiteSpace(resolvedSession)) telaArgs.Add($"-ReuseSession {resolvedSession}");
                if (skipWarm) telaArgs.Add("-NoWarmCache");
                if (skipModels) telaArgs.Add("-SkipModels");

                var argStr = string.Join(" ", telaArgs);
                AppendLog($"[Tela-H3-Studio] 开始执行 start1.ps1 {argStr}", LogLevel.Info);
                var rcTela = await _runner.RunPowerShellScriptAsync(
                    _workspaceRoot,
                    ModeCatalog.TelaStudio.StartScript,
                    argStr,
                    HandleScriptLogLine,
                    ct);
                DriveAuthBanner.Visibility = Visibility.Collapsed;

                if (rcTela != 0)
                {
                    SetBadge("启动失败", "#FEE2E2", "#991B1B");
                    AppendLog($"start1.ps1 退出码非零 ({rcTela})，已中止启动。", LogLevel.Error);
                    return;
                }

                resolvedSession = SessionConfigReader.ReadActiveSession(_workspaceRoot, ModeCatalog.TelaStudio);
                RefreshSessionLabel(resolvedSession);

                // 双选 Tela + ComfyUI 时：Tela 部署完毕立即建立共享 ControlMaster 隧道并先打开 Tela 网页，
                // 后续 start.ps1 透明复用同一条 SSH 通道部署 ComfyUI，避免 Colab 单 SSH 429 冲突。
                if (useComfy && !string.IsNullOrWhiteSpace(resolvedSession))
                {
                    var earlyPortDesc = string.Join(" + ", forwards.Select(f => $"{f.DisplayName}:{f.Port}"));
                    SetStage(7, $"Tela 已部署，正在先建立共享隧道并打开 Tela ({earlyPortDesc})...");
                    AppendLog($"[Tela-H3-Studio] 远端部署已完成，正在建立共享单通道 SSH 隧道 -> {earlyPortDesc}，随后后台继续部署 ComfyUI...", LogLevel.Info);

                    _tunnel.StartTunnel(resolvedSession, forwards, (line, isErr) =>
                        Dispatcher.BeginInvoke(() => AppendLog(line, isErr ? LogLevel.Warning : LogLevel.Info)));
                    earlyTunnelStarted = true;

                    telaEarlyReady = await _tunnel.WaitForHttpReadyAsync(
                        $"http://127.0.0.1:{telaPort}{ModeCatalog.TelaStudio.HealthPath}",
                        TimeSpan.FromSeconds(60),
                        ct);

                    if (telaEarlyReady)
                    {
                        var telaUrl = $"http://127.0.0.1:{telaPort}";
                        AppendLog($"[Tela-H3-Studio] 已就绪 ({telaUrl})，先为您打开 Tela 网页，后台继续部署 ComfyUI...", LogLevel.Success);
                        if (autoChrome)
                        {
                            OpenBrowserForUrl(telaUrl);
                            openedPorts.Add(telaPort);
                        }
                    }
                    else
                    {
                        AppendLog($"[Tela-H3-Studio] 共享隧道暂未在 60 秒内返回就绪响应，继续部署 ComfyUI 后统一重试探测。", LogLevel.Warning);
                    }
                }
            }

            if (useComfy)
            {
                var comfyGpu = gpu is "Auto" or "HighTier" or "G4" or "A100-HighMem" ? gpu : "Auto";
                var comfyArgs = new List<string>
                {
                    $"-Port {comfyPort}",
                    $"-Gpu {comfyGpu}",
                    "-NoTunnel",
                    "-NoLan",
                    "-NoBrowser"
                };
                if (!string.IsNullOrWhiteSpace(resolvedSession)) comfyArgs.Add($"-ReuseSession {resolvedSession}");
                if (skipWarm) comfyArgs.Add("-NoWarmCache");
                if (skipModels) comfyArgs.Add("-SkipModels");
                if (EnableMiniMaxH3CheckBox.IsChecked != true) comfyArgs.Add("-SkipMiniMaxH3");
                if (EnablePrismCheckBox.IsChecked == true) comfyArgs.Add("-EnablePrism");

                IReadOnlyDictionary<string, string>? comfyExtraEnv = null;
                if (earlyTunnelStarted && _tunnel.IsTunnelRunning && !string.IsNullOrWhiteSpace(resolvedSession))
                {
                    comfyExtraEnv = new Dictionary<string, string>
                    {
                        ["AI_VIDEO_SSH_MUX_SOCK"] = TunnelService.GetMuxSocketPath(resolvedSession),
                        ["AI_VIDEO_SSH_MUX_SESSION"] = resolvedSession
                    };
                }

                var argStr = string.Join(" ", comfyArgs);
                AppendLog($"[ComfyUI] 开始执行 start.ps1 {argStr}", LogLevel.Info);
                var rcComfy = await _runner.RunPowerShellScriptAsync(
                    _workspaceRoot,
                    ModeCatalog.ComfyUI.StartScript,
                    argStr,
                    HandleScriptLogLine,
                    ct,
                    comfyExtraEnv);
                DriveAuthBanner.Visibility = Visibility.Collapsed;

                if (rcComfy != 0)
                {
                    if (telaEarlyReady && _tunnel.IsTunnelRunning)
                    {
                        SetBadge("部分就绪", "#FEF3C7", "#92400E");
                        AppendLog($"start.ps1 退出码非零 ({rcComfy})，ComfyUI 启动失败，但 Tela-H3-Studio (http://127.0.0.1:{telaPort}) 保持运行可用。", LogLevel.Warning);
                        shouldStartAutoStatusRefresh = true;
                    }
                    else
                    {
                        SetBadge("启动失败", "#FEE2E2", "#991B1B");
                        AppendLog($"start.ps1 退出码非零 ({rcComfy})，已中止启动。", LogLevel.Error);
                    }
                    return;
                }

                if (string.IsNullOrWhiteSpace(resolvedSession))
                {
                    resolvedSession = SessionConfigReader.ReadActiveSession(_workspaceRoot, ModeCatalog.ComfyUI);
                }
                RefreshSessionLabel(resolvedSession);
            }

            if (string.IsNullOrWhiteSpace(resolvedSession))
            {
                SetBadge("启动失败", "#FEE2E2", "#991B1B");
                AppendLog("未能识别有效云端会话名，无法建立 SSH 隧道。", LogLevel.Error);
                return;
            }

            // 3. Build single shared multi-port SSH tunnel (reuse early tunnel if already alive)
            var portDesc = string.Join(" + ", forwards.Select(f => $"{f.DisplayName}:{f.Port}"));
            if (!earlyTunnelStarted || !_tunnel.IsTunnelRunning)
            {
                SetStage(7, $"正在建立共享 SSH 隧道 ({portDesc} | {resolvedSession})...");
                AppendLog($"远端服务已就绪，正在建立共享单通道 SSH 隧道 -> {portDesc} (会话: {resolvedSession})", LogLevel.Info);

                _tunnel.StartTunnel(resolvedSession, forwards, (line, isErr) =>
                    Dispatcher.BeginInvoke(() => AppendLog(line, isErr ? LogLevel.Warning : LogLevel.Info)));
            }
            else
            {
                SetStage(7, $"复用共享 SSH 隧道 ({portDesc} | {resolvedSession})...");
                AppendLog($"共享单通道 SSH 隧道持续在线 ({portDesc})，正在确认全部端口就绪...", LogLevel.Info);
            }

            // 4. Wait for HTTP readiness of all enabled services in parallel
            SetStage(8, $"等待本地端口服务响应 ({portDesc})...");
            var waitTasks = forwards.Select(async f =>
            {
                var ok = await _tunnel.WaitForHttpReadyAsync($"http://127.0.0.1:{f.Port}{f.HealthPath}", TimeSpan.FromSeconds(90), ct);
                return (Spec: f, Ready: ok);
            }).ToList();
            var probeResults = await Task.WhenAll(waitTasks);

            var readySpecs = probeResults.Where(r => r.Ready).Select(r => r.Spec).ToList();
            var failedSpecs = probeResults.Where(r => !r.Ready).Select(r => r.Spec).ToList();

            if (readySpecs.Count == 0)
            {
                SetBadge("隧道未就绪", "#FEF3C7", "#92400E");
                AppendLog($"端口 ({portDesc}) 在 90 秒内未返回就绪响应，可检查远端日志或点击【检查实例】。", LogLevel.Warning);
                return;
            }

            if (failedSpecs.Count > 0)
            {
                var okDesc = string.Join(", ", readySpecs.Select(f => $"{f.DisplayName}:{f.Port}"));
                var failDesc = string.Join(", ", failedSpecs.Select(f => $"{f.DisplayName}:{f.Port}"));
                SetStage(8, $"部分就绪：{okDesc}");
                SetBadge("部分就绪", "#FEF3C7", "#92400E");
                AppendLog($"部分服务已就绪 ({okDesc})，以下服务在 90 秒内暂未就绪: {failDesc}", LogLevel.Warning);
            }
            else
            {
                var readyUrls = string.Join(" | ", readySpecs.Select(f => $"http://127.0.0.1:{f.Port}"));
                SetStage(8, $"已就绪：{readyUrls}");
                SetBadge("运行中", "#D1FAE5", "#065F46");
                AppendLog($"全部服务启动完成！本地访问地址: {readyUrls}", LogLevel.Success);
            }

            FreeVramButton.IsEnabled = readySpecs.Any(f => f.Kind == LauncherModeKind.ComfyUI);

            if (autoChrome)
            {
                foreach (var spec in readySpecs)
                {
                    if (openedPorts.Add(spec.Port))
                    {
                        OpenBrowserForUrl($"http://127.0.0.1:{spec.Port}");
                    }
                }
            }
            shouldStartAutoStatusRefresh = true;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            if (string.IsNullOrWhiteSpace(_activeSessionName))
            {
                ClearSessionLabel();
            }
            SetBadge("已取消", "#E5E7EB", "#374151");
            AppendLog("用户已取消当前操作。", LogLevel.Warning);
        }
        catch (Exception ex)
        {
            if (string.IsNullOrWhiteSpace(_activeSessionName))
            {
                ClearSessionLabel();
            }
            SetBadge("异常", "#FEE2E2", "#991B1B");
            AppendLog($"启动流程发生异常: {ex.Message}", LogLevel.Error);
            ShowWslRepairBannerIfNeeded(ex.Message);
        }
        finally
        {
            if (!shouldStartAutoStatusRefresh && string.IsNullOrWhiteSpace(_activeSessionName))
            {
                ClearSessionLabel();
            }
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

    private async Task TryEnableLanShareAsync(IReadOnlyList<int> ports)
    {
        if (string.IsNullOrWhiteSpace(_workspaceRoot) || ports.Count == 0) return;
        var lanScript = Path.Combine(_workspaceRoot, "lan-share.ps1");
        if (!File.Exists(lanScript))
        {
            AppendLog("未找到 lan-share.ps1，跳过局域网共享。", LogLevel.Warning);
            return;
        }

        var portsArg = string.Join(",", ports.Distinct());
        AppendLog($"正在提权配置局域网端口转发 (lan-share.ps1 -Enable -Ports {portsArg})...", LogLevel.Info);
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -File \"{lanScript}\" -Enable -Ports {portsArg}",
                UseShellExecute = true,
                Verb = "runas"
            };
            using var proc = System.Diagnostics.Process.Start(psi);
            if (proc != null)
            {
                await proc.WaitForExitAsync();
                if (proc.ExitCode == 0)
                {
                    AppendLog($"局域网共享配置完成 ({portsArg})。", LogLevel.Success);
                    var lanIp = TryGetLanIPv4Address();
                    if (!string.IsNullOrWhiteSpace(lanIp))
                    {
                        var urls = string.Join(" | ", ports.Distinct().Select(p => $"http://{lanIp}:{p}"));
                        AppendLog($"局域网访问地址（同网段 Private 专用网络）: {urls}", LogLevel.Success);
                    }
                }
                else
                {
                    AppendLog($"lan-share.ps1 返回码 {proc.ExitCode}。", LogLevel.Warning);
                }
            }
        }
        catch (Exception ex)
        {
            AppendLog($"已跳过局域网共享提权: {ex.Message}", LogLevel.Warning);
        }
    }

    private static string? TryGetLanIPv4Address()
    {
        try
        {
            foreach (var ni in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up) continue;
                if (ni.NetworkInterfaceType is System.Net.NetworkInformation.NetworkInterfaceType.Loopback
                    or System.Net.NetworkInformation.NetworkInterfaceType.Tunnel) continue;
                var props = ni.GetIPProperties();
                if (props.GatewayAddresses.Count == 0) continue;
                foreach (var ua in props.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != System.Net.Sockets.AddressFamily.InterNetwork) continue;
                    var ip = ua.Address.ToString();
                    if (!ip.StartsWith("127.", StringComparison.Ordinal) && !ip.StartsWith("169.254.", StringComparison.Ordinal))
                    {
                        return ip;
                    }
                }
            }
        }
        catch { }
        return null;
    }

    private async void OnSafeStopClick(object sender, RoutedEventArgs e)
    {
        await RunStopWorkflowAsync(force: false);
    }

    private async void OnDisconnectSshClick(object sender, RoutedEventArgs e)
    {
        await DisconnectSshKeepGpuAsync();
    }

    private async Task DisconnectSshKeepGpuAsync()
    {
        if (_isWorkflowRunning)
        {
            AppendLog("[断开远程连接] 当前有启停任务正在执行，请先等待完成或点击【取消操作】。", LogLevel.Warning);
            return;
        }

        DisconnectSshButton.IsEnabled = false;
        try
        {
            StopAutoRefreshTimer();
            _statusCts?.Cancel();
            AppendLog("[断开远程连接] 正在关闭本机 WSL 中的全部 Colab 远程 SSH 隧道（不释放云端显卡）...", LogLevel.Info);
            var cleaned = await _tunnel.StopAllTunnelsAndCleanWslAsync();
            FreeVramButton.IsEnabled = false;
            SetBadge("已断开远程连接", "#FEF3C7", "#92400E");
            SetStage(0, "已断开本机远程连接（云端显卡保留运行，可在另一台电脑接管）");
            AppendLog(cleaned > 0
                ? $"[断开远程连接] 已关闭本机 {cleaned} 条远程连接相关进程，云端显卡继续保留运行。等待 3–5 秒即可在另一台电脑接管。"
                : "[断开远程连接] 本机 WSL 当前无活跃的远程连接进程（已清理残留 socket），云端显卡未受影响。",
                LogLevel.Success);
        }
        catch (Exception ex)
        {
            AppendLog($"[断开远程连接] 操作异常: {ex.Message}", LogLevel.Error);
        }
        finally
        {
            DisconnectSshButton.IsEnabled = !_isWorkflowRunning;
        }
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

        var telaPort = GetTelaPort();
        var comfyPort = GetComfyPort();

        _opCts = new CancellationTokenSource();
        var ct = _opCts.Token;
        StopAutoRefreshTimer();
        SetRunningState(true);
        FreeVramButton.IsEnabled = false;
        SetBadge("正在停止", "#FEF3C7", "#92400E");
        var shouldRefreshStatus = false;

        try
        {
            await WslHealthService.EnsureDistroRunningAsync(
                "Ubuntu-24.04",
                msg => AppendLog(msg, LogLevel.Info),
                ct);

            AppendLog("正在断开本地共享 SSH 隧道并扫描 Colab 全部活跃实例...", LogLevel.Info);
            var knownNames = ReadKnownSessionNames();
            foreach (var kn in knownNames)
            {
                await _tunnel.StopTunnelAndCleanWslAsync(kn);
            }

            var allSessions = await SessionGuardService.GetAllActiveSessionsAsync(ct);
            var namesToClean = allSessions
                .Select(s => s.Name)
                .Concat(knownNames)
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
                ClearSessionLabel();
                StopGpuUptimeClock();
                VramPillText.Text = "显存: --";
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

            if (!force)
            {
                foreach (var s in allSessions.Where(x => !x.IsAnonymous))
                {
                    var preCheck = await SessionGuardService.CheckAndStopRemoteServicesAsync(
                        s.Name,
                        comfyPort,
                        telaPort,
                        msg => AppendLog(msg, LogLevel.Info),
                        ct);
                    if (!preCheck.CanSafeStop)
                    {
                        SetBadge("停止被阻", "#FEE2E2", "#991B1B");
                        AppendLog($"[安全停机已中止] {preCheck.BlockingReason}", LogLevel.Error);
                        return false;
                    }
                }
            }

            var failedCount = 0;
            foreach (var s in allSessions)
            {
                var ok = await SessionGuardService.StopSessionAsync(
                    s,
                    msg => AppendLog(msg, msg.Contains("失败") ? LogLevel.Error : (msg.Contains("已关闭:") ? LogLevel.Success : LogLevel.Info)),
                    ct);
                if (!ok) failedCount++;
            }

            var remaining = await SessionGuardService.GetAllActiveSessionsAsync(ct);
            var closedCount = allSessions.Count(before =>
                !remaining.Any(after => string.Equals(after.Endpoint, before.Endpoint, StringComparison.Ordinal)));

            if (remaining.Count == 0 && failedCount == 0)
            {
                ClearSessionLabel();
                StopGpuUptimeClock();
                VramPillText.Text = "显存: --";
                SetStage(0, "已安全关闭 Colab 上全部实例。");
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
            ShowWslRepairBannerIfNeeded(ex.Message);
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
        var ct = _statusCts.Token;

        try
        {
            var tag = isAuto ? "[自动状态]" : "[手动状态]";
            AppendLog($"{tag} 正在刷新 CU 用量、云端实例及本地/远端服务状态...", LogLevel.Info);

            // 1. 控制面 API（零 SSH 占用）
            var colabOut = await SessionGuardService.QueryColabUsageAndSessionsAsync(ct);
            foreach (var rawLine in colabOut.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
            {
                ApplyStatusLineMetrics(rawLine);
                AppendLog(rawLine, rawLine.Contains("No active sessions", StringComparison.OrdinalIgnoreCase) ? LogLevel.Info : LogLevel.Info);
            }

            var sessions = await SessionGuardService.GetAllActiveSessionsAsync(ct);
            string? primary = null;
            if (sessions.Count == 0)
            {
                ClearSessionLabel();
                StopGpuUptimeClock();
                VramPillText.Text = "显存: --";
            }
            else
            {
                var gpuSess = sessions.FirstOrDefault(s => string.Equals(s.Variant, "GPU", StringComparison.OrdinalIgnoreCase)) ?? sessions[0];
                var gpuLabel = FormatGpuDisplayName(gpuSess.Hardware, gpuSess.Shape);
                primary = sessions.FirstOrDefault(s => !s.IsAnonymous)?.Name
                    ?? _tunnel.ActiveSession
                    ?? _activeSessionName;
                RefreshSessionLabel(primary, gpuLabel);

                await SyncGpuUptimeFromServerAsync(gpuSess, ct);
            }

            var telaPort = GetTelaPort();
            var comfyPort = GetComfyPort();

            // 2. 若本地共享隧道正在运行，直接走本地 HTTP 探测（零 SSH 占用，绝不触发 HTTP 429）
            if (_tunnel.IsTunnelRunning)
            {
                var forwards = _tunnel.ActiveForwards;
                var telaSpec = forwards.FirstOrDefault(f => f.Kind == LauncherModeKind.TelaStudio);
                var comfySpec = forwards.FirstOrDefault(f => f.Kind == LauncherModeKind.ComfyUI);
                var vramUpdated = false;

                if (comfySpec != null)
                {
                    var (comfyOk, statsJson) = await _tunnel.ProbeHttpBodyAsync($"http://127.0.0.1:{comfySpec.Port}/system_stats", ct);
                    FreeVramButton.IsEnabled = comfyOk;
                    if (comfyOk && !string.IsNullOrWhiteSpace(statsJson))
                    {
                        vramUpdated = UpdateVramFromComfyStats(statsJson, comfySpec.Port);
                    }
                    else
                    {
                        AppendLog($"[本地隧道探测] ComfyUI (:{comfySpec.Port}) -> 未响应", LogLevel.Warning);
                    }
                }
                else
                {
                    FreeVramButton.IsEnabled = false;
                }

                if (telaSpec != null)
                {
                    var (statusOk, statusJson) = await _tunnel.ProbeHttpBodyAsync(
                        $"http://127.0.0.1:{telaSpec.Port}/api/status",
                        ct,
                        TimeSpan.FromSeconds(15));
                    if (statusOk && !string.IsNullOrWhiteSpace(statusJson))
                    {
                        if (UpdateVramFromTelaStatus(statusJson, telaSpec.Port, updatePill: !vramUpdated))
                        {
                            vramUpdated = true;
                        }
                    }
                    else
                    {
                        var (telaOk, _) = await _tunnel.ProbeHttpBodyAsync($"http://127.0.0.1:{telaSpec.Port}/", ct);
                        AppendLog($"[本地隧道探测] Tela-H3-Studio (:{telaSpec.Port}) -> {(telaOk ? "运行正常 (HTTP 200)" : "未响应")}",
                            telaOk ? LogLevel.Success : LogLevel.Warning);
                    }
                }
            }
            else if (!string.IsNullOrWhiteSpace(primary) && sessions.Count > 0)
            {
                FreeVramButton.IsEnabled = false;
                var remoteOut = await SessionGuardService.QueryRemoteStatusViaSshAsync(primary, comfyPort, telaPort, ct);
                foreach (var rawLine in remoteOut.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
                {
                    if (!UpdateVramFromNvidiaSmiLine(rawLine))
                    {
                        AppendLog(rawLine, LogLevel.Info);
                    }
                }
            }
            else
            {
                FreeVramButton.IsEnabled = false;
            }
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

    private void ApplyStatusLineMetrics(string line)
    {
        var balMatch = Regex.Match(line, @"Current balance:\s*([0-9.]+)\s*compute units", RegexOptions.IgnoreCase);
        if (balMatch.Success)
        {
            CuPillText.Text = $"额度: {balMatch.Groups[1].Value}";
        }

        var rateMatch = Regex.Match(line, @"Usage rate:\s*([0-9.]+)\s*/hr", RegexOptions.IgnoreCase);
        if (rateMatch.Success)
        {
            var baseVal = CuPillText.Text.StartsWith("额度:", StringComparison.Ordinal)
                ? CuPillText.Text.Split('|')[0].Trim()
                : "额度: --";
            CuPillText.Text = $"{baseVal} | {rateMatch.Groups[1].Value}/小时";
        }
    }

    private bool UpdateVramFromComfyStats(string statsJson, int comfyPort)
    {
        try
        {
            using var doc = JsonDocument.Parse(statsJson);
            if (doc.RootElement.TryGetProperty("devices", out var devicesEl) &&
                devicesEl.ValueKind == JsonValueKind.Array &&
                devicesEl.GetArrayLength() > 0)
            {
                var dev = devicesEl[0];
                var name = dev.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "GPU" : "GPU";
                var total = dev.TryGetProperty("vram_total", out var tEl) ? tEl.GetDouble() : 0;
                var free = dev.TryGetProperty("vram_free", out var fEl) ? fEl.GetDouble() : 0;
                if (total > 0)
                {
                    var usedGiB = Math.Max(0, total - free) / (1024d * 1024d * 1024d);
                    var totalGiB = total / (1024d * 1024d * 1024d);
                    VramPillText.Text = $"显存: {usedGiB:F1}/{totalGiB:F0}G";
                    AppendLog($"[本地隧道探测] ComfyUI (:{comfyPort}) 运行正常 | {name} | VRAM {usedGiB:F1}/{totalGiB:F1} GiB", LogLevel.Success);
                    return true;
                }
            }
            AppendLog($"[本地隧道探测] ComfyUI (:{comfyPort}) 运行正常", LogLevel.Success);
            return false;
        }
        catch
        {
            AppendLog($"[本地隧道探测] ComfyUI (:{comfyPort}) 运行正常", LogLevel.Success);
            return false;
        }
    }

    private bool UpdateVramFromTelaStatus(string statusJson, int telaPort, bool updatePill = true)
    {
        try
        {
            using var doc = JsonDocument.Parse(statusJson);
            if (doc.RootElement.TryGetProperty("env", out var envEl) && envEl.ValueKind == JsonValueKind.Object)
            {
                string gpuName = "GPU";
                double totalGb = 0;
                double freeGb = 0;

                if (envEl.TryGetProperty("gpus", out var gpusEl) &&
                    gpusEl.ValueKind == JsonValueKind.Array &&
                    gpusEl.GetArrayLength() > 0)
                {
                    var g0 = gpusEl[0];
                    if (g0.TryGetProperty("name", out var nEl) && nEl.ValueKind == JsonValueKind.String)
                    {
                        gpuName = nEl.GetString() ?? gpuName;
                    }
                    if (g0.TryGetProperty("vram_total_gb", out var tEl) && tEl.ValueKind == JsonValueKind.Number)
                    {
                        totalGb = tEl.GetDouble();
                    }
                    if (g0.TryGetProperty("vram_free_gb", out var fEl) && fEl.ValueKind == JsonValueKind.Number)
                    {
                        freeGb = fEl.GetDouble();
                    }
                }

                if (totalGb <= 0 && envEl.TryGetProperty("doctor", out var docEl) && docEl.ValueKind == JsonValueKind.Object)
                {
                    if (docEl.TryGetProperty("gpu_name", out var nEl) && nEl.ValueKind == JsonValueKind.String)
                    {
                        gpuName = nEl.GetString() ?? gpuName;
                    }
                    if (docEl.TryGetProperty("vram_total_gb", out var tEl) && tEl.ValueKind == JsonValueKind.Number)
                    {
                        totalGb = tEl.GetDouble();
                    }
                    if (docEl.TryGetProperty("vram_free_gb", out var fEl) && fEl.ValueKind == JsonValueKind.Number)
                    {
                        freeGb = fEl.GetDouble();
                    }
                }

                if (totalGb > 0)
                {
                    var usedGb = Math.Max(0, totalGb - freeGb);
                    if (updatePill)
                    {
                        VramPillText.Text = $"显存: {usedGb:F1}/{totalGb:F0}G";
                    }
                    AppendLog($"[本地隧道探测] Tela-H3-Studio (:{telaPort}) 运行正常 | {gpuName} | VRAM {usedGb:F1}/{totalGb:F1} GiB", LogLevel.Success);
                    return true;
                }
            }
            AppendLog($"[本地隧道探测] Tela-H3-Studio (:{telaPort}) 运行正常", LogLevel.Success);
            return false;
        }
        catch
        {
            AppendLog($"[本地隧道探测] Tela-H3-Studio (:{telaPort}) 运行正常", LogLevel.Success);
            return false;
        }
    }

    private bool UpdateVramFromNvidiaSmiLine(string line)
    {
        var m = Regex.Match(line, @"^([^,]+),\s*([0-9.]+)\s*MiB,\s*([0-9.]+)\s*MiB,\s*([0-9.]+)\s*%");
        if (!m.Success) return false;
        if (double.TryParse(m.Groups[2].Value, out var usedMiB) && double.TryParse(m.Groups[3].Value, out var totalMiB) && totalMiB > 0)
        {
            var usedGiB = usedMiB / 1024d;
            var totalGiB = totalMiB / 1024d;
            VramPillText.Text = $"显存: {usedGiB:F1}/{totalGiB:F0}G";
        }
        AppendLog($"[远端 GPU] {line}", LogLevel.Success);
        return true;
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
            ShowWslRepairBannerIfNeeded(ex.Message);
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

    private void OnOpenTelaClick(object sender, RoutedEventArgs e)
    {
        var port = GetTelaPort();
        OpenBrowserForUrl($"http://127.0.0.1:{port}");
    }

    private void OnOpenComfyClick(object sender, RoutedEventArgs e)
    {
        var port = GetComfyPort();
        OpenBrowserForUrl($"http://127.0.0.1:{port}");
    }

    private async void OnFreeVramClick(object sender, RoutedEventArgs e)
    {
        var comfySpec = _tunnel.ActiveForwards.FirstOrDefault(f => f.Kind == LauncherModeKind.ComfyUI);
        var comfyPort = comfySpec?.Port ?? GetComfyPort();
        if (!_tunnel.IsTunnelRunning || comfySpec == null)
        {
            AppendLog("[释放显存] ComfyUI 本地 SSH 隧道尚未运行，请先启动服务。", LogLevel.Warning);
            return;
        }

        FreeVramButton.IsEnabled = false;
        AppendLog($"[释放显存] 正在调用 http://127.0.0.1:{comfyPort}/free 卸载 ComfyUI 常驻模型显存...", LogLevel.Info);
        try
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            var (ok, err) = await _tunnel.PostJsonAsync(
                $"http://127.0.0.1:{comfyPort}/free",
                "{\"unload_models\":true,\"free_memory\":true}",
                cts.Token);

            if (!ok)
            {
                AppendLog($"[释放显存] 请求失败: {err}", LogLevel.Error);
                return;
            }

            await Task.Delay(800, cts.Token);
            var (statsOk, statsJson) = await _tunnel.ProbeHttpBodyAsync($"http://127.0.0.1:{comfyPort}/system_stats", cts.Token);
            if (statsOk && !string.IsNullOrWhiteSpace(statsJson))
            {
                UpdateVramFromComfyStats(statsJson, comfyPort);
            }
            AppendLog("[释放显存] 已完成 ComfyUI 模型显存卸载，现在可以安全切换至 Tela-H3-Studio 进行视频渲染。", LogLevel.Success);
        }
        catch (Exception ex)
        {
            AppendLog($"[释放显存] 异常: {ex.Message}", LogLevel.Error);
        }
        finally
        {
            FreeVramButton.IsEnabled = _tunnel.IsTunnelRunning &&
                _tunnel.ActiveForwards.Any(f => f.Kind == LauncherModeKind.ComfyUI);
        }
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

            ApplyStatusLineMetrics(line);

            var sessMatch = Regex.Match(line, @"(?:复用已有.*会话|成功申请.*实例\s*\(|检测到会话)\s*(h3-g4|h3-a100-hm|h3-a100-std|h3-a100|h3-l4|tela-g4|tela-a100-hm|tela-a100-std|tela-a100|tela-l4)");
            if (sessMatch.Success)
            {
                RefreshSessionLabel(sessMatch.Groups[1].Value);
            }

            // Stage progression heuristics
            if (line.Contains("第 ", StringComparison.Ordinal) && line.Contains("次尝试申请", StringComparison.Ordinal))
            {
                if (string.IsNullOrWhiteSpace(_activeGpuName))
                {
                    SessionPillText.Text = "显卡: 申请中...";
                }
                SetStage(2, "正在轮询申请 Colab GPU 实例...");
                SetBadge("抢卡中", "#DBEAFE", "#1E40AF");
            }
            else if (line.Contains("[冷却中]", StringComparison.Ordinal))
            {
                SetStage(2, line.Trim());
                SetBadge("冷却中", "#FEF3C7", "#92400E");
            }
            else if (line.Contains("复用已有", StringComparison.Ordinal) || line.Contains("成功申请", StringComparison.Ordinal))
            {
                SetStage(2, "GPU 实例已就绪。");
                if (line.Contains("成功申请", StringComparison.Ordinal))
                {
                    StartGpuUptimeClock(DateTimeOffset.UtcNow);
                }
            }
            else if (line.Contains("同步部署脚本", StringComparison.Ordinal) || line.Contains("同步 Tela 部署脚本", StringComparison.Ordinal) ||
                     line.Contains("安装 ComfyUI", StringComparison.Ordinal) || line.Contains("安装/更新 tela", StringComparison.Ordinal) ||
                     line.Contains("安装/更新 Tela-H3-Studio", StringComparison.Ordinal))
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
                _ = RefreshStatusAsync(isAuto: true);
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
                FreeVramButton.IsEnabled = false;
                AppendLog($"SSH 隧道已断开 (exit={exitCode}, session={sessionName ?? "--"})。", LogLevel.Warning);
                SetBadge("隧道已断开", "#FEF3C7", "#92400E");
            }
        });
    }

    private void OnTunnelFatalStopped(string? sessionName, string reason)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (!_isWorkflowRunning)
            {
                _statusRefreshTimer.Stop();
                StopGpuUptimeClock();
                FreeVramButton.IsEnabled = false;
                SessionPillText.Text = "显卡: --";
                VramPillText.Text = "显存: --";
                AppendLog($"{reason} ({sessionName ?? "--"})，已停止重连；如需继续使用，请直接点击【一键启动】重新申请显卡。", LogLevel.Error);
                SetBadge("实例已释放", "#FEE2E2", "#991B1B");
                _ = RefreshStatusAsync(isAuto: true);
            }
        });
    }

    private void SetRunningState(bool running)
    {
        _isWorkflowRunning = running;
        EnableTelaCheckBox.IsEnabled = !running;
        EnableComfyCheckBox.IsEnabled = !running;
        UpdateComfyModelSubOptionsEnabled();
        TelaPortTextBox.IsEnabled = !running;
        ComfyPortTextBox.IsEnabled = !running;
        GpuComboBox.IsEnabled = !running;
        UpdateStartButtonEnabled();
        StopButton.IsEnabled = !running;
        DisconnectSshButton.IsEnabled = !running;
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
        StatusBadge.ToolTip = text;
        StatusBadge.Background = (SolidColorBrush)new BrushConverter().ConvertFromString(bgHex)!;
        StatusText.Foreground = (SolidColorBrush)new BrushConverter().ConvertFromString(fgHex)!;
        StatusText.InvalidateMeasure();
        StatusBadge.InvalidateMeasure();
        HeaderTitlePanel.InvalidateMeasure();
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

    private async Task DisconnectSshAndExitAsync()
    {
        RestoreFromTray();
        if (_isWorkflowRunning)
        {
            _opCts?.Cancel();
            _runner.KillActiveProcess();
            await Task.Delay(300);
        }
        _isExitingConfirmed = true;
        StopAutoRefreshTimer();
        _statusCts?.Cancel();
        AppendLog("[退出] 正在关闭本机远程连接（保留云端显卡）并退出...", LogLevel.Info);
        await _tunnel.StopAllTunnelsAndCleanWslAsync();
        Close();
    }

    private enum ExitActionChoice { Cancel, MinimizeToTray, DisconnectSshAndExit, SafeStopAndExit }

    private ExitActionChoice ShowExitActionDialog()
    {
        var result = ExitActionChoice.Cancel;
        var dlg = new Window
        {
            Title = "退出启动器",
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
            MaxWidth = 540
        };

        root.Children.Add(new TextBlock
        {
            Text =
                "当前仍有本地远程连接或云端任务在运行，请选择退出方式：\n\n" +
                "• 【安全停止并退出】：释放云端计费 GPU 并关闭远程连接后退出\n" +
                "• 【关闭远程连接并退出(保留显卡)】：仅关闭本机 WSL 远程连接，保留云端显卡（方便换另一台电脑接管）\n" +
                "• 【最小化到托盘】：保持后台与当前连接继续运行",
            TextWrapping = TextWrapping.Wrap,
            FontSize = 13,
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(17, 24, 39)),
            Margin = new Thickness(0, 0, 0, 16)
        });

        var btnPanel = new WrapPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };

        var safeStopBtn = new System.Windows.Controls.Button
        {
            Content = "安全停止并退出",
            MinWidth = 112,
            Height = 34,
            Margin = new Thickness(0, 0, 8, 4),
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(220, 38, 38)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(185, 28, 28)),
            Foreground = System.Windows.Media.Brushes.White
        };
        safeStopBtn.Click += (_, _) => { result = ExitActionChoice.SafeStopAndExit; dlg.Close(); };

        var disconnectExitBtn = new System.Windows.Controls.Button
        {
            Content = "关闭远程连接并退出(保留显卡)",
            MinWidth = 186,
            Height = 34,
            Margin = new Thickness(0, 0, 8, 4),
            FontWeight = FontWeights.Bold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 251, 235)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(245, 158, 11)),
            Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(146, 64, 14))
        };
        disconnectExitBtn.Click += (_, _) => { result = ExitActionChoice.DisconnectSshAndExit; dlg.Close(); };

        var trayBtn = new System.Windows.Controls.Button
        {
            Content = "最小化到托盘",
            MinWidth = 104,
            Height = 34,
            Margin = new Thickness(0, 0, 8, 4),
            FontWeight = FontWeights.SemiBold,
            Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(37, 99, 235)),
            BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromRgb(29, 78, 216)),
            Foreground = System.Windows.Media.Brushes.White
        };
        trayBtn.Click += (_, _) => { result = ExitActionChoice.MinimizeToTray; dlg.Close(); };

        var cancelBtn = new System.Windows.Controls.Button
        {
            Content = "取消",
            MinWidth = 72,
            Height = 34,
            Margin = new Thickness(0, 0, 0, 4)
        };
        cancelBtn.Click += (_, _) => { result = ExitActionChoice.Cancel; dlg.Close(); };

        btnPanel.Children.Add(safeStopBtn);
        btnPanel.Children.Add(disconnectExitBtn);
        btnPanel.Children.Add(trayBtn);
        btnPanel.Children.Add(cancelBtn);
        root.Children.Add(btnPanel);

        dlg.Content = root;
        dlg.ShowDialog();
        return result;
    }

    private async void OnMainWindowClosing(object? sender, CancelEventArgs e)
    {
        if (!_isExitingConfirmed && (_tunnel.IsTunnelRunning || _isWorkflowRunning))
        {
            e.Cancel = true;
            var choice = ShowExitActionDialog();

            if (choice == ExitActionChoice.SafeStopAndExit)
            {
                await SafeStopAndExitAsync();
            }
            else if (choice == ExitActionChoice.DisconnectSshAndExit)
            {
                await DisconnectSshAndExitAsync();
            }
            else if (choice == ExitActionChoice.MinimizeToTray)
            {
                Hide();
                _trayIcon?.ShowBalloonTip(2500, "AI Video Colab 启动器", "程序已最小化到托盘继续运行，双击图标可还原。", Forms.ToolTipIcon.Info);
            }
            return;
        }

        StopAutoRefreshTimer();
        _uptimeTimer.Stop();
        _tunnel.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }
        _customTrayIcon?.Dispose();
        _customTrayIcon = null;
    }

    private void StartGpuUptimeClock(DateTimeOffset startUtc, string? endpoint = null)
    {
        _gpuAllocatedUtc = startUtc;
        if (!string.IsNullOrWhiteSpace(endpoint))
        {
            _uptimeSessionEndpoint = endpoint;
        }
        UpdateUptimeText();
        _uptimeTimer.Start();
    }

    private void StopGpuUptimeClock()
    {
        _uptimeTimer.Stop();
        _gpuAllocatedUtc = null;
        _uptimeSessionEndpoint = null;
        UptimeBadge.Visibility = Visibility.Collapsed;
    }

    private void UpdateUptimeText()
    {
        if (!_gpuAllocatedUtc.HasValue)
        {
            UptimeBadge.Visibility = Visibility.Collapsed;
            return;
        }
        var elapsed = DateTimeOffset.UtcNow - _gpuAllocatedUtc.Value;
        if (elapsed < TimeSpan.Zero)
        {
            elapsed = TimeSpan.Zero;
        }
        UptimeText.Text = $"已运行 {(int)elapsed.TotalHours:D2}:{elapsed.Minutes:D2}:{elapsed.Seconds:D2}";
        UptimeBadge.Visibility = Visibility.Visible;
    }

    private async Task SyncGpuUptimeFromServerAsync(ActiveColabSession? session, CancellationToken ct)
    {
        if (session == null)
        {
            StopGpuUptimeClock();
            return;
        }
        if (_gpuAllocatedUtc.HasValue && string.Equals(_uptimeSessionEndpoint, session.Endpoint, StringComparison.Ordinal))
        {
            return;
        }

        var createdUtc = await SessionGuardService.QuerySessionCreatedUtcAsync(session.Endpoint, ct);
        if (createdUtc.HasValue)
        {
            StartGpuUptimeClock(createdUtc.Value, session.Endpoint);
        }
        else if (_gpuAllocatedUtc.HasValue)
        {
            _uptimeSessionEndpoint = session.Endpoint;
        }
    }
}
