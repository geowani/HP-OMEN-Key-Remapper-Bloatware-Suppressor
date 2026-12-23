# OmenKeyManager.ps1
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Management, System.Drawing

# Prevenir multiples instancias concurrentes con un Mutex
$mutexName = "Global\OmenKeyManager_SingleInstance_Mutex"
$createdNew = $false
$global:AppMutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Exit
}

# Real-time WMI watcher and Ctrl key state helper
$nativeHelperCode = @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Management;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;

public sealed class OmenKeyPulse {
    public DateTime Timestamp;
    public bool CtrlHeld;
}

public static class OmenNativeHelper {
    private const int VK_CONTROL = 0x11;

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int vKey);

    private static readonly ConcurrentQueue<OmenKeyPulse> _queue = new ConcurrentQueue<OmenKeyPulse>();
    private static readonly AutoResetEvent _signal = new AutoResetEvent(false);
    private static readonly object _menuLock = new object();

    private static ManagementEventWatcher _watcher;
    private static Window _menuWindow;
    private static DateTime _menuOpenedUtc = DateTime.MinValue;

    public static bool IsCtrlDown() {
        return (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
    }

    public static void SetMenuWindow(Window win) {
        lock (_menuLock) {
            _menuWindow = win;
            _menuOpenedUtc = (win != null) ? DateTime.UtcNow : DateTime.MinValue;
        }
    }

    public static void ClearPulses() {
        OmenKeyPulse dummy;
        while (_queue.TryDequeue(out dummy)) { }
    }

    public static void StartWatcher() {
        StopWatcher();
        _watcher = new ManagementEventWatcher(@"root\wmi", "SELECT * FROM hpqBEvnt WHERE EventData = 8613 AND EventID = 29");
        _watcher.EventArrived += OnWmiEvent;
        _watcher.Start();
    }

    public static void StopWatcher() {
        if (_watcher != null) {
            try {
                _watcher.EventArrived -= OnWmiEvent;
                _watcher.Stop();
                _watcher.Dispose();
            } catch { }
            _watcher = null;
        }
    }

    private static void OnWmiEvent(object sender, EventArrivedEventArgs e) {
        DateTime nowUtc = DateTime.UtcNow;

        lock (_menuLock) {
            if (_menuWindow != null) {
                // Periodo de gracia para no cerrar la ventana recien abierta por un rebote
                if ((nowUtc - _menuOpenedUtc).TotalMilliseconds >= 250) {
                    Window win = _menuWindow;
                    try {
                        win.Dispatcher.BeginInvoke(new Action(() => {
                            try {
                                if (win.IsVisible) { win.Close(); }
                            } catch { }
                        }));
                    } catch { }
                }
                return;
            }
        }

        _queue.Enqueue(new OmenKeyPulse {
            Timestamp = nowUtc,
            CtrlHeld = IsCtrlDown()
        });
        _signal.Set();
    }

    public static OmenKeyPulse WaitNextPulse(int timeoutMs) {
        OmenKeyPulse pulse;
        if (_queue.TryDequeue(out pulse)) {
            return pulse;
        }
        if (timeoutMs <= 0) {
            return null;
        }

        Stopwatch sw = Stopwatch.StartNew();
        while (true) {
            int remaining = timeoutMs - (int)sw.ElapsedMilliseconds;
            if (remaining <= 0) {
                return null;
            }
            if (!_signal.WaitOne(remaining)) {
                return null;
            }
            if (_queue.TryDequeue(out pulse)) {
                return pulse;
            }
        }
    }
}
'@

if (-not ("OmenNativeHelper" -as [type])) {
    Add-Type -TypeDefinition $nativeHelperCode -ReferencedAssemblies PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Management
}

$ScriptPath = if ($PSCommandPath) { $PSCommandPath } elseif ($MyInvocation.MyCommand.Path) { $MyInvocation.MyCommand.Path } else { "$PSScriptRoot\OmenKeyManager.ps1" }
$ScriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $ScriptPath }
$ConfigFile = Join-Path $ScriptDir "config.json"
$StartupFolder = [System.Environment]::GetFolderPath('Startup')
$StartupShortcut = Join-Path $StartupFolder "OmenKeyManager.lnk"
$VbsLauncher = Join-Path $ScriptDir "OmenKeyManager.vbs"

$defaultConfig = [PSCustomObject]@{
    settings = [PSCustomObject]@{
        double_click_threshold_ms = 600
        kill_omen_background      = $true
        language                  = "es"
        theme                     = "dark"
    }
    actions = [PSCustomObject]@{
        single_tap = [PSCustomObject]@{
            name = "Explorador de Archivos"
            action_type = "app"
            target = "explorer.exe"
            arguments = ""
        }
        double_tap = [PSCustomObject]@{
            name = "Terminal de Windows"
            action_type = "app"
            target = "wt.exe"
            arguments = ""
        }
        triple_tap = [PSCustomObject]@{
            name = "Accion 3"
            action_type = "open_menu"
            target = "open_menu"
            arguments = ""
        }
        ctrl_press = [PSCustomObject]@{
            name = "Menu OMEN (Ctrl + OMEN)"
            action_type = "open_menu"
            target = "open_menu"
            arguments = ""
        }
    }
}

function Get-OmenConfig {
    if (Test-Path $ConfigFile) {
        try {
            $content = Get-Content -Path $ConfigFile -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($content)) {
                return ($content | ConvertFrom-Json)
            }
        } catch { }
    }
    Save-OmenConfig $defaultConfig | Out-Null
    return $defaultConfig
}

function Save-OmenConfig($cfg) {
    try {
        $json = $cfg | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($ConfigFile, $json, [System.Text.Encoding]::UTF8)
        return $true
    } catch {
        return $false
    }
}

function Stop-OmenBackground {
    try {
        Stop-Process -Name "OmenCommandCenterBackground" -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Ensure-VbsLauncher {
    $vbsContent = @"
Set shell = CreateObject("WScript.Shell")
scriptDir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
shell.Run "powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File """ & scriptDir & "\OmenKeyManager.ps1""", 0, False
"@
    try {
        [System.IO.File]::WriteAllText($VbsLauncher, $vbsContent, [System.Text.Encoding]::ASCII)
    } catch { }
}

function Test-OmenActionConfigured($action) {
    if ($null -eq $action) { return $false }
    $target = if ($action.target) { $action.target.ToString().Trim() } else { "" }
    if ($action.action_type -eq "open_menu" -or $target -eq "open_menu" -or $target -eq "[MENU]" -or $target -eq "menu") {
        return $true
    }
    return (-not [string]::IsNullOrWhiteSpace($target))
}

function Get-ActionTargetText($action, $fallback) {
    if ($null -eq $action) { return $fallback }
    if ($action.target) { return $action.target.ToString() }
    if ($action.action_type -eq "open_menu") { return "open_menu" }
    return $fallback
}

function Set-OmenActionValue($actionsObj, $key, $displayName, $rawTarget) {
    $target = if ($null -ne $rawTarget) { $rawTarget.ToString().Trim() } else { "" }
    $actionType = if ($target -eq "open_menu") { "open_menu" } else { "app" }

    $existing = $actionsObj.PSObject.Properties[$key]
    if ($null -eq $existing -or $null -eq $existing.Value) {
        $val = [PSCustomObject]@{
            name        = $displayName
            action_type = $actionType
            target      = $target
            arguments   = ""
        }
        if ($null -eq $existing) {
            $actionsObj | Add-Member -MemberType NoteProperty -Name $key -Value $val
        } else {
            $existing.Value = $val
        }
        return
    }

    $obj = $existing.Value
    $obj.target = $target
    if ($null -ne $obj.PSObject.Properties["action_type"]) {
        $obj.action_type = $actionType
    } else {
        $obj | Add-Member -MemberType NoteProperty -Name "action_type" -Value $actionType
    }
}

function Get-CtrlPressAction($cfg) {
    if ($null -eq $cfg -or $null -eq $cfg.actions) { return $defaultConfig.actions.ctrl_press }
    if ($cfg.actions.PSObject.Properties["ctrl_press"] -and $null -ne $cfg.actions.ctrl_press) {
        return $cfg.actions.ctrl_press
    }
    if ($cfg.actions.PSObject.Properties["long_press"] -and $null -ne $cfg.actions.long_press) {
        return $cfg.actions.long_press
    }
    return $defaultConfig.actions.ctrl_press
}

function Invoke-OmenAction($action) {
    if ($null -eq $action) { return $false }

    $target = if ($action.target) { $action.target.ToString().Trim() } else { "" }

    if ($action.action_type -eq "open_menu" -or $target -eq "open_menu" -or $target -eq "[MENU]" -or $target -eq "menu") {
        Show-OmenMenu
        return $true
    }

    if (-not [string]::IsNullOrWhiteSpace($target)) {
        try {
            if ([string]::IsNullOrWhiteSpace($action.arguments)) {
                Start-Process -FilePath $target
            } else {
                Start-Process -FilePath $target -ArgumentList $action.arguments
            }
        } catch {
            try {
                Start-Process "explorer.exe" -ArgumentList "`"$target`""
            } catch { }
        }
    }
    return $false
}

# WPF Configuration Window (OMEN Key Center)
$global:CurrentMenuWindow = $null

function Show-OmenMenu {
    if ($global:CurrentMenuWindow -ne $null -and $global:CurrentMenuWindow.IsVisible) {
        $global:CurrentMenuWindow.Activate()
        return
    }

    $config = Get-OmenConfig

    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="OMEN Key Center" Height="610" Width="620" MinHeight="480" MinWidth="460"
        ResizeMode="CanResizeWithGrip" WindowStartupLocation="CenterScreen" AllowsTransparency="True" WindowStyle="None" Background="Transparent" Topmost="True" ShowInTaskbar="True">
    <Window.Resources>
        <Style x:Key="ModernInput" TargetType="TextBox">
            <Setter Property="Height" Value="34"/>
            <Setter Property="Padding" Value="10,0"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8">
                            <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="Center"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="ToggleSwitch" TargetType="CheckBox">
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="CheckBox">
                        <Grid Background="Transparent">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <ContentPresenter Grid.Column="0" VerticalAlignment="Center" Margin="0,0,12,0"/>
                            <Border Grid.Column="1" x:Name="Track" Width="42" Height="22" CornerRadius="11" Background="#3B4261" VerticalAlignment="Center">
                                <Ellipse x:Name="Thumb" Width="16" Height="16" Fill="#FFFFFF" HorizontalAlignment="Left" Margin="3,0,0,0"/>
                            </Border>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Track" Property="Background" Value="#7AA2F7"/>
                                <Setter TargetName="Thumb" Property="HorizontalAlignment" Value="Right"/>
                                <Setter TargetName="Thumb" Property="Margin" Value="0,0,3,0"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="ModernSlider" TargetType="Slider">
            <Setter Property="Height" Value="22"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Slider">
                        <Grid VerticalAlignment="Center">
                            <Border Height="4" CornerRadius="2" Background="#2E344E"/>
                            <Track x:Name="PART_Track">
                                <Track.DecreaseRepeatButton>
                                    <RepeatButton Command="Slider.DecreaseLarge" IsTabStop="False">
                                        <RepeatButton.Template>
                                            <ControlTemplate TargetType="RepeatButton">
                                                <Border Height="4" CornerRadius="2" Background="#7AA2F7"/>
                                            </ControlTemplate>
                                        </RepeatButton.Template>
                                    </RepeatButton>
                                </Track.DecreaseRepeatButton>
                                <Track.IncreaseRepeatButton>
                                    <RepeatButton Command="Slider.IncreaseLarge" IsTabStop="False">
                                        <RepeatButton.Template>
                                            <ControlTemplate TargetType="RepeatButton">
                                                <Border Height="4" Background="Transparent"/>
                                            </ControlTemplate>
                                        </RepeatButton.Template>
                                    </RepeatButton>
                                </Track.IncreaseRepeatButton>
                                <Track.Thumb>
                                    <Thumb Width="16" Height="16" Cursor="Hand">
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Ellipse Fill="#FFFFFF" Stroke="#7AA2F7" StrokeThickness="2.5"/>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <Border Name="RootBorder" Background="#13141B" CornerRadius="18" BorderBrush="#2A2F45" BorderThickness="1.5" Margin="8">
        <Border.Effect>
            <DropShadowEffect BlurRadius="18" ShadowDepth="4" Opacity="0.45" Color="#000000"/>
        </Border.Effect>
        <Grid Margin="22,18,22,16">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
            </Grid.RowDefinitions>

            <!-- HEADER -->
            <Grid Grid.Row="0" Name="HeaderBar" Background="Transparent" Cursor="Hand" Margin="0,0,0,14">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Border Background="#E06C75" CornerRadius="10" Width="34" Height="34" Margin="0,0,12,0">
                            <TextBlock Text="O" FontSize="16" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center" Foreground="#FFFFFF"/>
                        </Border>
                        <StackPanel VerticalAlignment="Center">
                            <TextBlock Name="LblHeaderTitle" Text="OMEN Key Center" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF"/>
                            <TextBlock Name="LblHeaderSub" Text="Atajos r&#225;pidos para tu tecla OMEN" FontSize="11" Foreground="#7A82A6"/>
                        </StackPanel>
                    </StackPanel>

                <!-- THEME SWITCH PILL -->
                <Button Grid.Column="2" Name="BtnThemeToggle" Height="28" Padding="10,0" Margin="0,0,8,0" Background="#1E2233" Foreground="#C0CAF5" BorderBrush="#2E344E" BorderThickness="1" Cursor="Hand" FontSize="11.5" FontWeight="SemiBold" Content="Oscuro">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style></Button.Resources>
                </Button>

                <!-- LANGUAGE PILL -->
                <Button Grid.Column="3" Name="BtnLangToggle" Height="28" Padding="10,0" Margin="0,0,8,0" Background="#1E2233" Foreground="#C0CAF5" BorderBrush="#2E344E" BorderThickness="1" Cursor="Hand" FontSize="11.5" FontWeight="SemiBold" Content="ES">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style></Button.Resources>
                </Button>

                <Button Grid.Column="4" Name="BtnClose" Width="28" Height="28" Background="#1E2233" Foreground="#ABB2BF" BorderThickness="0" Cursor="Hand" Content="X" FontSize="12" FontWeight="Bold">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style></Button.Resources>
                </Button>
            </Grid>

            <!-- CONTENIDO DE CONFIGURACION -->
            <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
                <Grid Margin="0,0,2,0" VerticalAlignment="Stretch">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <!-- CARD TRIGGERS -->
                    <Border Grid.Row="0" Name="CardTriggers" Background="#1A1C26" BorderBrush="#262B3E" BorderThickness="1" CornerRadius="12" Padding="14,12" Margin="0,0,0,12" VerticalAlignment="Stretch">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="*"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <!-- 1 TOQUE -->
                            <StackPanel Grid.Row="0" VerticalAlignment="Center" Margin="0,0,0,8">
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,5">
                                    <Border Background="#242B42" CornerRadius="5" Padding="6,1" Margin="0,0,7,0">
                                        <TextBlock Text="1x" Foreground="#7AA2F7" FontWeight="Bold" FontSize="11"/>
                                    </Border>
                                    <TextBlock Name="LblSingleTap" Text="Un toque" Foreground="#7AA2F7" FontWeight="SemiBold" FontSize="12.5" VerticalAlignment="Center"/>
                                </StackPanel>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox Grid.Column="0" Name="TxtSingleTap" Style="{StaticResource ModernInput}" Background="#13141B" Foreground="#C0CAF5" BorderBrush="#2E344E"/>
                                    <Button Grid.Column="1" Name="BtnBrowseSingle" Content="Cambiar" Margin="8,0,0,0" Padding="12,6" Background="#2E344E" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontSize="12">
                                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style></Button.Resources>
                                    </Button>
                                </Grid>
                            </StackPanel>

                            <!-- 2 TOQUES -->
                            <StackPanel Grid.Row="1" VerticalAlignment="Center" Margin="0,0,0,8">
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,5">
                                    <Border Background="#2B2440" CornerRadius="5" Padding="6,1" Margin="0,0,7,0">
                                        <TextBlock Text="2x" Foreground="#BB9AF7" FontWeight="Bold" FontSize="11"/>
                                    </Border>
                                    <TextBlock Name="LblDoubleTap" Text="Doble toque" Foreground="#BB9AF7" FontWeight="SemiBold" FontSize="12.5" VerticalAlignment="Center"/>
                                </StackPanel>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox Grid.Column="0" Name="TxtDoubleTap" Style="{StaticResource ModernInput}" Background="#13141B" Foreground="#C0CAF5" BorderBrush="#2E344E"/>
                                    <Button Grid.Column="1" Name="BtnBrowseDouble" Content="Cambiar" Margin="8,0,0,0" Padding="12,6" Background="#2E344E" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontSize="12">
                                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style></Button.Resources>
                                    </Button>
                                </Grid>
                            </StackPanel>

                            <!-- 3 TOQUES -->
                            <StackPanel Grid.Row="2" VerticalAlignment="Center" Margin="0,0,0,8">
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,5">
                                    <Border Background="#332B1E" CornerRadius="5" Padding="6,1" Margin="0,0,7,0">
                                        <TextBlock Text="3x" Foreground="#E0AF68" FontWeight="Bold" FontSize="11"/>
                                    </Border>
                                    <TextBlock Name="LblTripleTap" Text="Triple toque" Foreground="#E0AF68" FontWeight="SemiBold" FontSize="12.5" VerticalAlignment="Center"/>
                                </StackPanel>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox Grid.Column="0" Name="TxtTripleTap" Style="{StaticResource ModernInput}" Background="#13141B" Foreground="#C0CAF5" BorderBrush="#2E344E"/>
                                    <Button Grid.Column="1" Name="BtnBrowseTriple" Content="Cambiar" Margin="8,0,0,0" Padding="12,6" Background="#2E344E" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontSize="12">
                                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style></Button.Resources>
                                    </Button>
                                </Grid>
                            </StackPanel>

                            <!-- CTRL + OMEN -->
                            <StackPanel Grid.Row="3" VerticalAlignment="Center">
                                <StackPanel Orientation="Horizontal" Margin="0,0,0,5">
                                    <Border Background="#38222B" CornerRadius="5" Padding="6,1" Margin="0,0,7,0">
                                        <TextBlock Text="Ctrl+" Foreground="#F7768E" FontWeight="Bold" FontSize="11"/>
                                    </Border>
                                    <TextBlock Name="LblCtrlPress" Text="Mantener Ctrl + OMEN" Foreground="#F7768E" FontWeight="SemiBold" FontSize="12.5" VerticalAlignment="Center"/>
                                </StackPanel>
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
                                    </Grid.ColumnDefinitions>
                                    <TextBox Grid.Column="0" Name="TxtCtrlPress" Style="{StaticResource ModernInput}" Background="#13141B" Foreground="#C0CAF5" BorderBrush="#2E344E"/>
                                    <Button Grid.Column="1" Name="BtnMenuCtrl" Content="Men&#250; OMEN" Margin="6,0,0,0" Padding="10,6" Background="#24283B" Foreground="#F7768E" BorderThickness="1" BorderBrush="#2E344E" Cursor="Hand" FontSize="12">
                                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style></Button.Resources>
                                    </Button>
                                    <Button Grid.Column="2" Name="BtnBrowseCtrl" Content="Cambiar" Margin="6,0,0,0" Padding="10,6" Background="#2E344E" Foreground="#FFFFFF" BorderThickness="0" Cursor="Hand" FontSize="12">
                                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style></Button.Resources>
                                    </Button>
                                </Grid>
                            </StackPanel>
                        </Grid>
                    </Border>

                    <!-- CARD AJUSTES -->
                    <Border Grid.Row="1" Name="CardSettings" Background="#1A1C26" BorderBrush="#262B3E" BorderThickness="1" CornerRadius="12" Padding="14,12" Margin="0,0,0,12">
                        <StackPanel>
                            <Grid Margin="0,0,0,6">
                                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Name="LblSliderTitle" Text="Ventana entre toques" Foreground="#A9B1D6" VerticalAlignment="Center" FontSize="12.5"/>
                                <TextBlock Grid.Column="1" Name="LblThreshold" Text="600 ms" Foreground="#7AA2F7" FontWeight="Bold" VerticalAlignment="Center" FontSize="12.5"/>
                            </Grid>
                            <Slider Name="SliderThreshold" Style="{StaticResource ModernSlider}" Minimum="250" Maximum="900" Value="600" TickFrequency="50" IsSnapToTickEnabled="True" Margin="0,0,0,12"/>

                            <CheckBox Name="ChkStartup" Style="{StaticResource ToggleSwitch}" Content="Iniciar autom&#225;ticamente con Windows" Foreground="#C0CAF5" Margin="0,0,0,10"/>
                            <CheckBox Name="ChkKillOmen" Style="{StaticResource ToggleSwitch}" Content="Cerrar Omen Gaming Hub en segundo plano" Foreground="#C0CAF5"/>
                        </StackPanel>
                    </Border>

                    <!-- BOTON GUARDAR -->
                    <Button Grid.Row="2" Name="BtnSaveSettings" Content="Guardar Configuraci&#243;n" Height="38" Background="#7AA2F7" Foreground="#13141B" FontWeight="Bold" FontSize="13.5" BorderThickness="0" Cursor="Hand" Margin="0,0,0,6">
                        <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="10"/></Style></Button.Resources>
                    </Button>
                    <TextBlock Grid.Row="3" Name="LblSaveStatus" Text="" Foreground="#9ECE6A" HorizontalAlignment="Center" FontWeight="SemiBold" FontSize="12"/>
                </Grid>
            </ScrollViewer>
        </Grid>
    </Border>
</Window>
"@

    $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($xaml))
    $window = [System.Windows.Markup.XamlReader]::Load($reader)
    $global:CurrentMenuWindow = $window

    $rootBorder      = $window.FindName("RootBorder")
    $headerBar       = $window.FindName("HeaderBar")
    $lblHeaderTitle  = $window.FindName("LblHeaderTitle")
    $lblHeaderSub    = $window.FindName("LblHeaderSub")
    $btnThemeToggle  = $window.FindName("BtnThemeToggle")
    $btnLangToggle   = $window.FindName("BtnLangToggle")
    $btnClose        = $window.FindName("BtnClose")
    $cardTriggers    = $window.FindName("CardTriggers")
    $cardSettings    = $window.FindName("CardSettings")
    $lblSingleTap    = $window.FindName("LblSingleTap")
    $lblDoubleTap    = $window.FindName("LblDoubleTap")
    $lblTripleTap    = $window.FindName("LblTripleTap")
    $lblCtrlPress    = $window.FindName("LblCtrlPress")
    $lblSliderTitle  = $window.FindName("LblSliderTitle")
    $txtSingleTap    = $window.FindName("TxtSingleTap")
    $txtDoubleTap    = $window.FindName("TxtDoubleTap")
    $txtTripleTap    = $window.FindName("TxtTripleTap")
    $txtCtrlPress    = $window.FindName("TxtCtrlPress")
    $btnBrowseSingle = $window.FindName("BtnBrowseSingle")
    $btnBrowseDouble = $window.FindName("BtnBrowseDouble")
    $btnBrowseTriple = $window.FindName("BtnBrowseTriple")
    $btnBrowseCtrl   = $window.FindName("BtnBrowseCtrl")
    $btnMenuCtrl     = $window.FindName("BtnMenuCtrl")
    $lblThreshold    = $window.FindName("LblThreshold")
    $sliderThreshold = $window.FindName("SliderThreshold")
    $chkStartup      = $window.FindName("ChkStartup")
    $chkKillOmen     = $window.FindName("ChkKillOmen")
    $btnSaveSettings = $window.FindName("BtnSaveSettings")
    $lblSaveStatus   = $window.FindName("LblSaveStatus")

    $headerBar.Add_MouseLeftButtonDown({ $window.DragMove() })
    $btnClose.Add_Click({ $window.Close() })

    $txtSingleTap.Text = Get-ActionTargetText $config.actions.single_tap "explorer.exe"
    $txtDoubleTap.Text = Get-ActionTargetText $config.actions.double_tap "wt.exe"
    $txtTripleTap.Text = Get-ActionTargetText $config.actions.triple_tap ""
    $txtCtrlPress.Text = Get-ActionTargetText (Get-CtrlPressAction $config) "open_menu"

    if ($config.settings.double_click_threshold_ms) {
        $sliderThreshold.Value = [double]$config.settings.double_click_threshold_ms
        $lblThreshold.Text = "$([int]$sliderThreshold.Value) ms"
    }
    $sliderThreshold.Add_ValueChanged({ $lblThreshold.Text = "$([int]$sliderThreshold.Value) ms" })
    $chkKillOmen.IsChecked = [bool]$config.settings.kill_omen_background
    $chkStartup.IsChecked = (Test-Path $StartupShortcut)

    $script:currentLang  = if ($config.settings.PSObject.Properties["language"] -and $config.settings.language -eq "en") { "en" } else { "es" }
    $script:currentTheme = if ($config.settings.PSObject.Properties["theme"] -and $config.settings.theme -eq "light") { "light" } else { "dark" }

    if ($config.settings.PSObject.Properties["window_width"] -and [double]$config.settings.window_width -ge $window.MinWidth) {
        $window.Width = [double]$config.settings.window_width
    }
    if ($config.settings.PSObject.Properties["window_height"] -and [double]$config.settings.window_height -ge $window.MinHeight) {
        $window.Height = [double]$config.settings.window_height
    }

    function Apply-UITheme($theme) {
        $script:currentTheme = $theme
        $isLight = ($theme -eq "light")
        $bgRoot   = if ($isLight) { "#F5F7FA" } else { "#13141B" }
        $bdRoot   = if ($isLight) { "#DCE1EB" } else { "#2A2F45" }
        $bgCard   = if ($isLight) { "#FFFFFF" } else { "#1A1C26" }
        $bdCard   = if ($isLight) { "#E3E8F0" } else { "#262B3E" }
        $bgInput  = if ($isLight) { "#F8FAFC" } else { "#13141B" }
        $bdInput  = if ($isLight) { "#CBD5E1" } else { "#2E344E" }
        $fgText   = if ($isLight) { "#1E293B" } else { "#C0CAF5" }
        $fgTitle  = if ($isLight) { "#0F172A" } else { "#FFFFFF" }
        $fgMuted  = if ($isLight) { "#64748B" } else { "#A9B1D6" }
        $bgPill   = if ($isLight) { "#E2E8F0" } else { "#1E2233" }
        $bgBrowse = if ($isLight) { "#E2E8F0" } else { "#2E344E" }
        $fgBrowse = if ($isLight) { "#0F172A" } else { "#FFFFFF" }
        $bgMenu   = if ($isLight) { "#F1F5F9" } else { "#24283B" }

        $rootBorder.Background   = $bgRoot
        $rootBorder.BorderBrush  = $bdRoot
        $lblHeaderTitle.Foreground = $fgTitle
        $cardTriggers.Background = $bgCard
        $cardTriggers.BorderBrush = $bdCard
        $cardSettings.Background = $bgCard
        $cardSettings.BorderBrush = $bdCard
        $lblSliderTitle.Foreground = $fgMuted
        $chkStartup.Foreground   = $fgText
        $chkKillOmen.Foreground  = $fgText

        foreach ($tb in @($txtSingleTap, $txtDoubleTap, $txtTripleTap, $txtCtrlPress)) {
            $tb.Background  = $bgInput
            $tb.Foreground  = $fgText
            $tb.BorderBrush = $bdInput
        }
        foreach ($b in @($btnThemeToggle, $btnLangToggle, $btnClose)) {
            $b.Background  = $bgPill
            $b.Foreground  = $fgText
            $b.BorderBrush = $bdInput
        }
        foreach ($b in @($btnBrowseSingle, $btnBrowseDouble, $btnBrowseTriple, $btnBrowseCtrl)) {
            $b.Background = $bgBrowse
            $b.Foreground = $fgBrowse
        }
        $btnMenuCtrl.Background  = $bgMenu
        $btnMenuCtrl.BorderBrush = $bdInput
    }

    function Apply-UILanguage($lang) {
        $script:currentLang = $lang
        $btnLangToggle.Content = if ($lang -eq "en") { "EN" } else { "ES" }
        if ($lang -eq "en") {
            $btnThemeToggle.Content = if ($script:currentTheme -eq "light") { "Light" } else { "Dark" }
            $lblHeaderSub.Text    = "Quick shortcuts for your OMEN key"
            $lblSingleTap.Text    = "Single Tap"
            $lblDoubleTap.Text    = "Double Tap"
            $lblTripleTap.Text    = "Triple Tap"
            $lblCtrlPress.Text    = "Hold Ctrl + OMEN"
            $lblSliderTitle.Text  = "Tap delay"
            $chkStartup.Content   = "Start automatically with Windows"
            $chkKillOmen.Content  = "Close Omen Gaming Hub in background"
            $btnSaveSettings.Content = "Save Settings"
            $btnMenuCtrl.Content  = "OMEN Menu"
            foreach ($b in @($btnBrowseSingle, $btnBrowseDouble, $btnBrowseTriple, $btnBrowseCtrl)) { $b.Content = "Change" }
        } else {
            $btnThemeToggle.Content = if ($script:currentTheme -eq "light") { "Claro" } else { "Oscuro" }
            $lblHeaderSub.Text    = "Atajos r$([char]0x00E1)pidos para tu tecla OMEN"
            $lblSingleTap.Text    = "Un toque"
            $lblDoubleTap.Text    = "Doble toque"
            $lblTripleTap.Text    = "Triple toque"
            $lblCtrlPress.Text    = "Mantener Ctrl + OMEN"
            $lblSliderTitle.Text  = "Ventana entre toques"
            $chkStartup.Content   = "Iniciar autom$([char]0x00E1)ticamente con Windows"
            $chkKillOmen.Content  = "Cerrar Omen Gaming Hub en segundo plano"
            $btnSaveSettings.Content = "Guardar Configuraci$([char]0x00F3)n"
            $btnMenuCtrl.Content  = "Men$([char]0x00FA) OMEN"
            foreach ($b in @($btnBrowseSingle, $btnBrowseDouble, $btnBrowseTriple, $btnBrowseCtrl)) { $b.Content = "Cambiar" }
        }
    }

    Apply-UITheme $script:currentTheme
    Apply-UILanguage $script:currentLang

    $btnThemeToggle.Add_Click({
        $nextTheme = if ($script:currentTheme -eq "dark") { "light" } else { "dark" }
        Apply-UITheme $nextTheme
        Apply-UILanguage $script:currentLang
    })
    $btnLangToggle.Add_Click({
        $nextLang = if ($script:currentLang -eq "es") { "en" } else { "es" }
        $lblSaveStatus.Text = ""
        Apply-UILanguage $nextLang
    })

    function Browse-Executable($ownerWin) {
        $dlg = New-Object Microsoft.Win32.OpenFileDialog
        $dlg.Filter = if ($script:currentLang -eq "en") {
            "Programs & Files (*.exe;*.bat;*.cmd;*.lnk;*.*)|*.exe;*.bat;*.cmd;*.lnk;*.*"
        } else {
            "Programas y Archivos (*.exe;*.bat;*.cmd;*.lnk;*.*)|*.exe;*.bat;*.cmd;*.lnk;*.*"
        }
        $dlg.Title = if ($script:currentLang -eq "en") {
            "Select application or file"
        } else {
            "Seleccionar aplicaci$([char]0x00F3)n o archivo"
        }
        if ($dlg.ShowDialog($ownerWin) -eq $true) {
            return $dlg.FileName
        }
        return $null
    }

    function Get-AppIconSource($filePath) {
        if ([string]::IsNullOrWhiteSpace($filePath)) { return $null }
        try {
            $resolved = $filePath
            if (-not (Test-Path $resolved)) {
                $cmd = Get-Command $filePath -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($cmd -and $cmd.Source) { $resolved = $cmd.Source }
            }
            if ($resolved -and (Test-Path $resolved)) {
                $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($resolved)
                if ($ico) {
                    $bmp = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
                        $ico.Handle,
                        [System.Windows.Int32Rect]::Empty,
                        [System.Windows.Media.Imaging.BitmapSizeOptions]::FromWidthAndHeight(24, 24)
                    )
                    $ico.Dispose()
                    return $bmp
                }
            }
        } catch { }
        return $null
    }

    function Get-InstalledAppsList {
        $apps = New-Object System.Collections.Generic.List[object]
        $seen = @{}

        $builtins = if ($script:currentLang -eq "en") {
            @(
                @{ Name = "File Explorer"; Target = "explorer.exe" },
                @{ Name = "Windows Terminal"; Target = "wt.exe" },
                @{ Name = "Notepad"; Target = "notepad.exe" },
                @{ Name = "Calculator"; Target = "calc.exe" },
                @{ Name = "Paint"; Target = "mspaint.exe" },
                @{ Name = "Command Prompt (CMD)"; Target = "cmd.exe" },
                @{ Name = "PowerShell"; Target = "powershell.exe" }
            )
        } else {
            @(
                @{ Name = "Explorador de Archivos"; Target = "explorer.exe" },
                @{ Name = "Terminal de Windows"; Target = "wt.exe" },
                @{ Name = "Bloc de notas"; Target = "notepad.exe" },
                @{ Name = "Calculadora"; Target = "calc.exe" },
                @{ Name = "Paint"; Target = "mspaint.exe" },
                @{ Name = "Simbolo del sistema (CMD)"; Target = "cmd.exe" },
                @{ Name = "PowerShell"; Target = "powershell.exe" }
            )
        }
        foreach ($b in $builtins) {
            $seen[$b.Name.ToLower()] = $true
            $apps.Add([PSCustomObject]@{
                Name   = $b.Name
                Target = $b.Target
                Icon   = Get-AppIconSource $b.Target
            })
        }

        $wsh = $null
        try { $wsh = New-Object -ComObject WScript.Shell } catch { }
        $startDirs = @(
            (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs"),
            (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs")
        )
        $skipPattern = "(?i)(uninstall|desinstalar|ayuda|help|manual|readme|leame|website|licencia|license)"

        foreach ($dir in $startDirs) {
            if (-not (Test-Path $dir)) { continue }
            $lnks = Get-ChildItem -Path $dir -Filter "*.lnk" -Recurse -ErrorAction SilentlyContinue
            foreach ($lnk in $lnks) {
                $name = $lnk.BaseName
                if ($name -match $skipPattern) { continue }
                $key = $name.ToLower()
                if ($seen.ContainsKey($key)) { continue }

                $target = $lnk.FullName
                $iconPath = $lnk.FullName
                if ($wsh) {
                    try {
                        $sc = $wsh.CreateShortcut($lnk.FullName)
                        if ($sc.TargetPath -and ($sc.TargetPath -match "\.(exe|bat|cmd)$") -and (Test-Path $sc.TargetPath)) {
                            $target = $sc.TargetPath
                            $iconPath = $sc.TargetPath
                        }
                    } catch { }
                }
                $seen[$key] = $true
                $apps.Add([PSCustomObject]@{
                    Name   = $name
                    Target = $target
                    Icon   = Get-AppIconSource $iconPath
                })
            }
        }

        return ($apps | Sort-Object Name)
    }

    function Show-AppPickerDialog($ownerWin) {
        $pickerXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Seleccionar aplicaci&#243;n" Height="520" Width="440"
        WindowStartupLocation="CenterOwner" AllowsTransparency="True" WindowStyle="None" Background="Transparent" Topmost="True" ShowInTaskbar="False">
    <Border Background="#16161E" CornerRadius="14" BorderBrush="#3B4261" BorderThickness="1.5">
        <Grid Margin="18">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <Grid Grid.Row="0" Name="PickerHeader" Background="Transparent" Cursor="Hand" Margin="0,0,0,10">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Name="LblPickerTitle" Text="Seleccionar una aplicaci&#243;n" FontSize="16" FontWeight="SemiBold" Foreground="#FFFFFF" VerticalAlignment="Center"/>
                <Button Grid.Column="1" Name="BtnPickerClose" Width="28" Height="28" Background="#282C34" Foreground="#ABB2BF" BorderThickness="0" Cursor="Hand" Content="X" FontSize="11" FontWeight="Bold">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style></Button.Resources>
                </Button>
            </Grid>

            <TextBox Grid.Row="1" Name="TxtSearchApp" Height="32" Background="#1F2335" Foreground="#C0CAF5" BorderBrush="#3B4261" Padding="8,5" VerticalContentAlignment="Center" Margin="0,0,0,10"/>

            <ListBox Grid.Row="2" Name="LstApps" Background="#1A1B26" BorderBrush="#3B4261" BorderThickness="1" Foreground="#C0CAF5" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                <ListBox.ItemTemplate>
                    <DataTemplate>
                        <StackPanel Orientation="Horizontal" Margin="4,6">
                            <Image Source="{Binding Icon}" Width="22" Height="22" Margin="0,0,10,0" VerticalAlignment="Center"/>
                            <StackPanel VerticalAlignment="Center">
                                <TextBlock Text="{Binding Name}" FontSize="13" FontWeight="SemiBold" Foreground="#FFFFFF"/>
                                <TextBlock Text="{Binding Target}" FontSize="10" Foreground="#565F89" TextTrimming="CharacterEllipsis" MaxWidth="330"/>
                            </StackPanel>
                        </StackPanel>
                    </DataTemplate>
                </ListBox.ItemTemplate>
            </ListBox>

            <Grid Grid.Row="3" Margin="0,12,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <Button Grid.Column="0" Name="BtnPickerBrowse" Content="Buscar archivo..." Padding="12,7" Background="#24283B" Foreground="#A9B1D6" BorderThickness="1" BorderBrush="#3B4261" Cursor="Hand">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style></Button.Resources>
                </Button>
                <Button Grid.Column="2" Name="BtnPickerSelect" Content="Seleccionar" Padding="16,7" Background="#7AA2F7" Foreground="#1A1B26" FontWeight="Bold" BorderThickness="0" Cursor="Hand">
                    <Button.Resources><Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style></Button.Resources>
                </Button>
            </Grid>
        </Grid>
    </Border>
</Window>
"@
        $pReader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($pickerXaml))
        $pWin = [System.Windows.Markup.XamlReader]::Load($pReader)
        $pWin.Owner = $ownerWin

        $pHeader = $pWin.FindName("PickerHeader")
        $pTitle  = $pWin.FindName("LblPickerTitle")
        $pClose  = $pWin.FindName("BtnPickerClose")
        $pSearch = $pWin.FindName("TxtSearchApp")
        $pList   = $pWin.FindName("LstApps")
        $pBrowse = $pWin.FindName("BtnPickerBrowse")
        $pSelect = $pWin.FindName("BtnPickerSelect")

        if ($script:currentLang -eq "en") {
            $pWin.Title      = "Select an application"
            $pTitle.Text     = "Select an application"
            $pBrowse.Content = "Browse file..."
            $pSelect.Content = "Select"
        }

        $allApps = Get-InstalledAppsList
        $pList.ItemsSource = $allApps
        $script:pickerResult = $null

        $pHeader.Add_MouseLeftButtonDown({ $pWin.DragMove() })
        $pClose.Add_Click({ $pWin.Close() })
        $pWin.Add_KeyDown({ param($s,$e) if ($e.Key -eq [System.Windows.Input.Key]::Escape) { $pWin.Close() } })

        $pSearch.Add_TextChanged({
            $q = $pSearch.Text.Trim().ToLower()
            if ([string]::IsNullOrEmpty($q)) {
                $pList.ItemsSource = $allApps
            } else {
                $pList.ItemsSource = @($allApps | Where-Object { $_.Name.ToLower().Contains($q) -or $_.Target.ToLower().Contains($q) })
            }
        })

        $pSelect.Add_Click({
            if ($pList.SelectedItem) {
                $script:pickerResult = $pList.SelectedItem.Target
                $pWin.Close()
            }
        })
        $pList.Add_MouseDoubleClick({
            if ($pList.SelectedItem) {
                $script:pickerResult = $pList.SelectedItem.Target
                $pWin.Close()
            }
        })
        $pBrowse.Add_Click({
            $sel = Browse-Executable $pWin
            if ($sel) {
                $script:pickerResult = $sel
                $pWin.Close()
            }
        })

        $pSearch.Focus() | Out-Null
        $pWin.ShowDialog() | Out-Null
        return $script:pickerResult
    }

    $btnBrowseSingle.Add_Click({ $sel = Show-AppPickerDialog $window; if ($sel) { $txtSingleTap.Text = $sel } })
    $btnBrowseDouble.Add_Click({ $sel = Show-AppPickerDialog $window; if ($sel) { $txtDoubleTap.Text = $sel } })
    $btnBrowseTriple.Add_Click({ $sel = Show-AppPickerDialog $window; if ($sel) { $txtTripleTap.Text = $sel } })
    $btnBrowseCtrl.Add_Click({ $sel = Show-AppPickerDialog $window; if ($sel) { $txtCtrlPress.Text = $sel } })

    $btnMenuCtrl.Add_Click({ $txtCtrlPress.Text = "open_menu" })

    $btnSaveSettings.Add_Click({
        Set-OmenActionValue $config.actions "single_tap" "1 Toque" $txtSingleTap.Text
        Set-OmenActionValue $config.actions "double_tap" "2 Toques" $txtDoubleTap.Text
        Set-OmenActionValue $config.actions "triple_tap" "3 Toques" $txtTripleTap.Text
        Set-OmenActionValue $config.actions "ctrl_press" "Ctrl + OMEN" $txtCtrlPress.Text

        $config.settings.double_click_threshold_ms = [int]$sliderThreshold.Value
        $config.settings.kill_omen_background = [bool]$chkKillOmen.IsChecked
        if ($null -ne $config.settings.PSObject.Properties["language"]) {
            $config.settings.language = $script:currentLang
        } else {
            $config.settings | Add-Member -MemberType NoteProperty -Name "language" -Value $script:currentLang
        }
        if ($null -ne $config.settings.PSObject.Properties["theme"]) {
            $config.settings.theme = $script:currentTheme
        } else {
            $config.settings | Add-Member -MemberType NoteProperty -Name "theme" -Value $script:currentTheme
        }

        Ensure-VbsLauncher

        if ($chkStartup.IsChecked) {
            try {
                $wshShell = New-Object -ComObject WScript.Shell
                $shortcut = $wshShell.CreateShortcut($StartupShortcut)
                $shortcut.TargetPath = "wscript.exe"
                $shortcut.Arguments = "`"$VbsLauncher`""
                $shortcut.WorkingDirectory = $ScriptDir
                $shortcut.Save()
            } catch {
                try {
                    $shortcut.TargetPath = "powershell.exe"
                    $shortcut.Arguments = "-WindowStyle Hidden -ExecutionPolicy Bypass -STA -File `"$ScriptPath`""
                    $shortcut.WorkingDirectory = $ScriptDir
                    $shortcut.Save()
                } catch { }
            }
        } else {
            if (Test-Path $StartupShortcut) {
                Remove-Item $StartupShortcut -Force -ErrorAction SilentlyContinue
            }
        }

        if (Save-OmenConfig $config) {
            $lblSaveStatus.Text = if ($script:currentLang -eq "en") {
                "Settings saved successfully!"
            } else {
                "$([char]0x00A1)Configuraci$([char]0x00F3)n guardada con $([char]0x00E9)xito!"
            }
        } else {
            $lblSaveStatus.Text = if ($script:currentLang -eq "en") { "Error saving." } else { "Error al guardar." }
        }
    })

    $window.Add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
            $window.Close()
            return
        }
    })

    $window.Add_Closing({
        $latest = Get-OmenConfig
        if ($latest -and $latest.settings) {
            foreach ($prop in @(
                @{ Name = "language"; Val = $script:currentLang },
                @{ Name = "theme"; Val = $script:currentTheme },
                @{ Name = "window_width"; Val = [int][Math]::Round($window.ActualWidth) },
                @{ Name = "window_height"; Val = [int][Math]::Round($window.ActualHeight) }
            )) {
                if ($null -ne $latest.settings.PSObject.Properties[$prop.Name]) {
                    $latest.settings.$($prop.Name) = $prop.Val
                } else {
                    $latest.settings | Add-Member -MemberType NoteProperty -Name $prop.Name -Value $prop.Val
                }
            }
            Save-OmenConfig $latest | Out-Null
        }
    })

    $window.Add_Closed({
        $global:CurrentMenuWindow = $null
    })

    [OmenNativeHelper]::SetMenuWindow($window)
    try {
        $window.ShowDialog() | Out-Null
    } finally {
        [OmenNativeHelper]::SetMenuWindow($null)
        [OmenNativeHelper]::ClearPulses()
    }
}

# Background WMI listener loop
Ensure-VbsLauncher

# Limpiar suscripciones WMI antiguas si quedaran en sesion
Unregister-Event -SourceIdentifier "OmenKeyEventListener" -ErrorAction SilentlyContinue

# Detener componente Omen si esta configurado
$initialConfig = Get-OmenConfig
if ($initialConfig -and $initialConfig.settings.kill_omen_background) {
    Stop-OmenBackground
}

[OmenNativeHelper]::StartWatcher()
Write-Host "Servicio OmenKeyManager activo (1/2/3 toques + Ctrl+OMEN)..." -ForegroundColor Green

$lastTapUtc = [DateTime]::MinValue

try {
    while ($true) {
        $pulse = [OmenNativeHelper]::WaitNextPulse(250)
        if ($null -eq $pulse) { continue }

        # Filtrar rebotes fisicos inmediatos (< 60ms desde el ultimo pulso aceptado)
        if (($pulse.Timestamp - $lastTapUtc).TotalMilliseconds -lt 60) {
            continue
        }

        $config = Get-OmenConfig
        $tapThresholdMs = 600
        if ($config -and $config.settings.double_click_threshold_ms) {
            $tapThresholdMs = [Math]::Max(150, [int]$config.settings.double_click_threshold_ms)
        }

        $lastTapUtc = $pulse.Timestamp
        $triggerCtrlPress = $pulse.CtrlHeld
        $taps = 1

        if (-not $triggerCtrlPress) {
            $maxTaps = if ($config -and (Test-OmenActionConfigured $config.actions.triple_tap)) { 3 } else { 2 }
            $tapSw = [System.Diagnostics.Stopwatch]::StartNew()

            while ($true) {
                $remaining = $tapThresholdMs - [int]$tapSw.ElapsedMilliseconds
                if ($remaining -le 0) { break }

                $next = [OmenNativeHelper]::WaitNextPulse($remaining)
                if ($null -eq $next) { break }

                if (($next.Timestamp - $lastTapUtc).TotalMilliseconds -lt 60) {
                    continue
                }

                $lastTapUtc = $next.Timestamp

                if ($next.CtrlHeld) {
                    $triggerCtrlPress = $true
                    break
                }

                $taps++
                $tapSw.Restart()
                if ($taps -ge $maxTaps) { break }
            }
            $tapSw.Stop()
        }

        $menuOpened = $false
        if ($triggerCtrlPress) {
            $menuOpened = Invoke-OmenAction (Get-CtrlPressAction $config)
        } elseif ($config) {
            switch ($taps) {
                1       { $menuOpened = Invoke-OmenAction $config.actions.single_tap }
                2       { $menuOpened = Invoke-OmenAction $config.actions.double_tap }
                default { $menuOpened = Invoke-OmenAction $config.actions.triple_tap }
            }
        }

        if ($menuOpened) {
            $lastTapUtc = [DateTime]::UtcNow
        }
    }
} finally {
    [OmenNativeHelper]::StopWatcher()
    if ($global:AppMutex) {
        try { $global:AppMutex.ReleaseMutex() } catch { }
        try { $global:AppMutex.Dispose() } catch { }
    }
}