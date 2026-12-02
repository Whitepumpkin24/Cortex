#Requires -Version 5.1
<#
.SYNOPSIS
    Cortex - endpoint diagnostic tool (PowerShell + WPF).

.DESCRIPTION
    One-window view of host, uptime, storage, drive health status, proxy and network adapter information,
    with a built-in network diagnostics console, an audited custom command box and TXT report export.

.NOTES
    Launch with Cortex.bat, or:
        powershell.exe -STA -ExecutionPolicy Bypass -File .\Cortex.ps1


    Layout of this file
         1. Configuration       constants, theme, runtime state
         2. Native helpers      taskbar identity and killable child-process runner (C#)
         3. Core services       logging, validation, formatting
         4. Data providers      read-only system queries (no UI)
         5. UI definition       XAML template and window loader
         6. UI builders         primitives and card/row/bar helpers
         7. Reports and popups text reports, TXT export and network adapter windows
         8. Dashboard           left-hand cards: host, live uptime, quick tools, storage,
                                drive health status, proxy
         9. Diagnostics engine  run / stop tests and custom commands
        10. Event wiring        connect controls to actions
        11. Application updates
        12. Entry point
#>

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase


#region 1. Configuration --------------------------------------------------------------

$Script:Config = @{
    LogPath         = Join-Path $env:LOCALAPPDATA 'Cortex\cortex.log'
    LogMaxBytes     = 5MB
    LogArchiveCount = 3
    PingCount       = 4
    MaxHops         = 30
    PollIntervalMs  = 300
    UptimeTickMs    = 1000
    LabelWidth      = 110
    DiskWarnPct     = 80
    DiskCritPct     = 90
    HostnamePattern = '^(?=.{1,253}$)([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)*[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'
}

$Script:AppVersion = [version]'1.2.2'
$Script:AppUserModelId = 'Whitepumpkin24.Cortex'
$Script:AppRoot = $PSScriptRoot
$Script:PendingInstaller = $null

# Colors are injected into the XAML template as %Name% tokens.
$Script:Theme = @{
    Bg       = '#0F172A'   # window background
    Surface  = '#0B1220'   # title bar, inputs, tracks
    Card     = '#1E293B'   # card background
    Border   = '#334155'
    Text     = '#E2E8F0'
    TextSoft = '#CBD5E1'
    Muted    = '#94A3B8'
    Subtle   = '#64748B'
    Accent   = '#06B6D4'
    Neutral  = '#475569'
    Success  = '#16A34A'
    Info     = '#0284C7'
    Good     = '#22C55E'
    Warn     = '#F59E0B'
    Danger   = '#EF4444'
    TermBg   = '#020617'
    TermFg   = '#4ADE80'
}

# Quick-launch buttons, shown in this order: Label is the button text, File and Arguments are what gets started.
# To add a tool, add one line, e.g.  @{ Label = 'Device Manager'; File = 'mmc.exe'; Arguments = 'devmgmt.msc' }
$Script:QuickTools = @(
    # Monitoring and troubleshooting
    @{ Label = 'Task Manager';        File = 'taskmgr.exe'; Arguments = '' }
    @{ Label = 'Resource Monitor';    File = 'resmon.exe';  Arguments = '' }
    @{ Label = 'Reliability Monitor'; File = 'perfmon.exe'; Arguments = '/rel' }
    # Software
    @{ Label = 'Programs & Features'; File = 'control.exe'; Arguments = 'appwiz.cpl' }
)

# Runtime state (populated by the sections below)
$Script:Window       = $null                                   # main WPF window
$Script:Ui           = @{}                                     # named controls from the XAML
$Script:BrushConv    = New-Object System.Windows.Media.BrushConverter

# Diagnostics
$Script:Runner       = $null                                   # active ProcRunner (or $null)
$Script:Active       = $false                                  # true while a diagnostic is running
$Script:Timer        = $null                                   # DispatcherTimer polling runner output

# Uptime (live counter = base uptime at last refresh + stopwatch since then)
$Script:UptimeTimer  = $null
$Script:UptimeBase   = [TimeSpan]::Zero
$Script:UptimeClock  = $null

# Adapter popup (script-scoped so its click handlers can reach the controls)
$Script:AdapterView  = @{ Box = $null; BtnConnected = $null; BtnAll = $null }

#endregion


#region 2. Native helpers: taskbar identity and child-process runner -------------------

function Initialize-TaskbarIdentity {
    try {
        if (-not ('CortexTaskbarIdentity' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class CortexTaskbarIdentity {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
}
'@ -ErrorAction Stop
        }
        $result = [CortexTaskbarIdentity]::SetCurrentProcessExplicitAppUserModelID($Script:AppUserModelId)
        if ($result -ne 0) { [Runtime.InteropServices.Marshal]::ThrowExceptionForHR($result) }
    } catch { Write-Warning "Cortex taskbar identity could not be set: $($_.Exception.Message)" }
}

$Script:ProcRunnerSource = @'
using System;
using System.Diagnostics;
using System.Collections.Concurrent;
using System.Text;

public class ProcRunner {
    public ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();
    public Process P;

    public bool Running { get { return P != null && !P.HasExited; } }

    public void Start(string file, string args) {
        ProcessStartInfo psi = new ProcessStartInfo(file, args);
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.CreateNoWindow = true;
        P = new Process();
        P.StartInfo = psi;
        P.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) Lines.Enqueue(e.Data); };
        P.ErrorDataReceived  += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) Lines.Enqueue(e.Data); };
        P.Start();
        P.BeginOutputReadLine();
        P.BeginErrorReadLine();
    }

    // Kills the process AND its children (e.g. tracert spawned under powershell).
    public void Stop() {
        if (P == null) return;
        try {
            if (!P.HasExited) {
                ProcessStartInfo k = new ProcessStartInfo("taskkill.exe", "/PID " + P.Id + " /T /F");
                k.CreateNoWindow = true;
                k.UseShellExecute = false;
                Process kp = Process.Start(k);
                kp.WaitForExit(3000);
            }
        } catch { }
    }

    public string Drain() {
        StringBuilder sb = new StringBuilder();
        string line;
        while (Lines.TryDequeue(out line)) sb.AppendLine(line);
        return sb.ToString();
    }

    public void Discard() { string line; while (Lines.TryDequeue(out line)) { } }
}
'@

if (-not ('ProcRunner' -as [type])) {
    Add-Type -TypeDefinition $Script:ProcRunnerSource
}

#endregion


#region 3. Core services: logging, validation, formatting -----------------------------

# --- Logging ---
function Rotate-AuditLog {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    if ((Get-Item -LiteralPath $Path -ErrorAction Stop).Length -lt $Script:Config.LogMaxBytes) { return }

    $dir = Split-Path -Parent $Path
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $extension = [System.IO.Path]::GetExtension($Path)
    $count = $Script:Config.LogArchiveCount

    # Remove only the oldest archive, then shift the remaining archives back.
    $oldest = Join-Path $dir "$base.$count$extension"
    if (Test-Path -LiteralPath $oldest -PathType Leaf) {
        Remove-Item -LiteralPath $oldest -ErrorAction Stop
    }
    for ($i = $count - 1; $i -ge 1; $i--) {
        $source = Join-Path $dir "$base.$i$extension"
        $destination = Join-Path $dir "$base.$($i + 1)$extension"
        if (Test-Path -LiteralPath $source -PathType Leaf) {
            Move-Item -LiteralPath $source -Destination $destination -ErrorAction Stop
        }
    }
    Move-Item -LiteralPath $Path -Destination (Join-Path $dir "$base.1$extension") -ErrorAction Stop
}

function Write-AuditLog {
    param([Parameter(Mandatory)][string]$Message)

    # Serialize log writes and rotation across Cortex instances in this Windows session.
    $mutex = New-Object System.Threading.Mutex($false, 'Local\Cortex.AuditLog')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(5000) }
        catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Timed out waiting for the Cortex audit log.' }

        $path = $Script:Config.LogPath
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        }
        Rotate-AuditLog -Path $path
        '{0:u} | {1} | {2}' -f (Get-Date), $env:USERNAME, $Message |
            Add-Content -LiteralPath $path -ErrorAction Stop
    }
    catch { Write-Warning "Cortex audit log: $($_.Exception.Message)" }
    finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# --- Input validation ---
function Test-ValidIp {
    param([string]$Value)
    [bool]($Value -as [ipaddress])
}

function Test-ValidTarget {
    param([string]$Value)
    (Test-ValidIp $Value) -or ($Value -match $Script:Config.HostnamePattern)
}

function Test-ValidPort {
    param([string]$Value)
    ($Value -match '^\d{1,5}$') -and ([int]$Value -ge 1) -and ([int]$Value -le 65535)
}

# --- Formatting ---
function Format-Count {
    param([int]$Number, [Parameter(Mandatory)][string]$Unit)
    "$Number $Unit$(if ($Number -ne 1) { 's' })"
}

function Format-Uptime {
    param([TimeSpan]$Span)
    '{0}, {1}, {2}, {3}' -f (Format-Count $Span.Days    'day'),
                            (Format-Count $Span.Hours   'hour'),
                            (Format-Count $Span.Minutes 'minute'),
                            (Format-Count $Span.Seconds 'second')
}

#endregion


#region 4. Data providers -------------------------------------------------------------

# --- Host and system ---
function Get-HostInfo {
    $cs = Get-CimInstance Win32_ComputerSystem

    # DNS of the adapter that owns the default route (lowest metric among adapters with a gateway).
    # Pure CIM: avoids the CDXML networking cmdlets, which can fail inside UI event handlers.
    $primary = Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = TRUE' |
        Where-Object { $_.DefaultIPGateway } |
        Sort-Object IPConnectionMetric | Select-Object -First 1
    $servers = @($primary.DNSServerSearchOrder | Where-Object { $_ })   # drops $null when no adapter matched
    $ipv4    = @($servers | Where-Object { $_ -and $_ -notmatch ':' })
    $dns = if     ($ipv4.Count)    { $ipv4 -join ', ' }
           elseif ($servers.Count) { $servers -join ', ' }
           else                    { 'N/A' }

    [pscustomobject]@{
        Hostname = $env:COMPUTERNAME
        Domain   = if ($cs.PartOfDomain) { $cs.Domain } else { "WORKGROUP ($($cs.Domain))" }
        Username = $env:USERNAME
        LogOn    = $env:LOGONSERVER
        Dns      = $dns
        Model    = $cs.Model
        Serial   = (Get-CimInstance Win32_BIOS).SerialNumber
    }
}

function Get-UptimeSpan {
    # Preferred: the system uptime performance counter (what Task Manager reports).
    # Fallback:  now minus the OS boot timestamp.
    try {
        $counter = New-Object System.Diagnostics.PerformanceCounter -ArgumentList 'System', 'System Up Time'
        [void]$counter.NextValue()                 # first read primes the counter
        $seconds = $counter.NextValue()
        $counter.Dispose()
        if ($seconds -gt 0) { return [TimeSpan]::FromSeconds($seconds) }
    }
    catch { }

    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    (Get-Date) - $boot
}

function Get-SystemReport {
    $cs   = Get-CimInstance Win32_ComputerSystem
    $cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
    $os   = Get-CimInstance Win32_OperatingSystem
    $gpu  = (Get-CimInstance Win32_VideoController).Name
    $uptime = Get-UptimeSpan
    $ram  = Get-CimInstance Win32_PhysicalMemory | ForEach-Object {
        '{0:N0} GB | {1} MHz | {2}' -f ($_.Capacity / 1GB), $_.Speed, $_.DeviceLocator
    }
    $indent = "`r`n                 "

    @(
        "Device Model  : $($cs.Model)"
        "Processor     : $($cpu.Name.Trim())"
        "System Type   : $($cs.SystemType)"
        "RAM           : $($ram -join $indent)"
        "Graphics      : $($gpu -join $indent)"
        "Windows       : $($os.Caption)"
        "Version/Build : $($os.Version) / $($os.BuildNumber)"
        "Uptime        : $(Format-Uptime $uptime)"
        "Last Boot     : $((Get-Date).Subtract($uptime).ToString('ddd, MMM d, yyyy h:mm tt'))"
    ) -join "`r`n"
}

# --- Battery health (Windows powercfg) ---
function Get-BatteryValue {
    param($Value, [switch]$AllowZero)

    # The XML report can omit unsupported fields. Do not treat blanks as zero.
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return }
    $number = [double]0
    if (-not [double]::TryParse([string]$Value,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$number)) { return }
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -lt 0 -or $number -ge 2147483647 -or (-not $AllowZero -and $number -eq 0)) { return }
    $number
}

function Read-PowerCfgBatteryXml {
    param([Parameter(Mandatory)][System.Xml.XmlDocument]$Document)

    # Installed batteries are read independently; historical samples are ignored.
    $index = 0
    foreach ($node in $Document.SelectNodes('/*[local-name()="BatteryReport"]/*[local-name()="Batteries"]/*[local-name()="Battery"]')) {
        $index++
        $nameNode = $node.SelectSingleNode('*[local-name()="Id" or local-name()="Name"]')
        $designNode = $node.SelectSingleNode('*[local-name()="DesignCapacity"]')
        $fullNode = $node.SelectSingleNode('*[local-name()="FullChargeCapacity"]')
        $cycleNode = $node.SelectSingleNode('*[local-name()="CycleCount"]')
        $name = if ($nameNode.InnerText) { $nameNode.InnerText } elseif ($node.GetAttribute('Id')) { $node.GetAttribute('Id') } else { "Battery $index" }
        $design = Get-BatteryValue $designNode.InnerText
        $full = Get-BatteryValue $fullNode.InnerText
        $cycles = Get-BatteryValue $cycleNode.InnerText -AllowZero
        $health = $null
        $wear = $null
        if ($null -ne $design -and $null -ne $full) {
            $health = [math]::Round([math]::Min([double]100,100 * $full / $design),1)
            $wear = [math]::Round(100 - $health,1)
        }

        [pscustomobject]@{
            Name = $name
            DesignCapacity = $design
            FullChargeCapacity = $full
            HealthPercent = $health
            WearPercent = $wear
            CycleCount = $cycles
        }
    }
}

function Get-PowerCfgBatteryInfo {
    # The report contains local battery history. Create a unique temporary file,
    # read only installed-battery data, and remove the report afterwards.
    $path = Join-Path ([IO.Path]::GetTempPath()) ('Cortex-Battery-' + [guid]::NewGuid().ToString('N') + '.xml')
    $process = $null
    $reader = $null
    try {
        $exe = Join-Path ([Environment]::SystemDirectory) 'powercfg.exe'
        $process = Start-Process -FilePath $exe -ArgumentList ('/batteryreport /xml /output "{0}"' -f $path) -WindowStyle Hidden -PassThru -ErrorAction Stop
        if (-not $process.WaitForExit(15000)) { $process.Kill(); [void]$process.WaitForExit(2000); return }
        if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
        if ((Get-Item -LiteralPath $path).Length -gt 32MB) { return }
        $settings = New-Object System.Xml.XmlReaderSettings
        $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $settings.MaxCharactersInDocument = 33554432
        $reader = [System.Xml.XmlReader]::Create($path,$settings)
        $document = New-Object System.Xml.XmlDocument
        $document.XmlResolver = $null
        $document.Load($reader)
        Read-PowerCfgBatteryXml -Document $document
    }
    catch { return }
    finally {
        if ($reader) { $reader.Dispose() }
        if ($process) { $process.Dispose() }
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue }
    }
}

# --- Live system power status (Windows API, not WMI) ---
function Get-SystemBatteryStatus {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $status = [System.Windows.Forms.SystemInformation]::PowerStatus
        if ([int]$status.BatteryChargeStatus -eq 128) { return }
        $charge = $null
        $runtime = $null
        if ([int]$status.BatteryChargeStatus -ne 255 -and $status.BatteryLifePercent -ge 0 -and $status.BatteryLifePercent -le 1) {
            $charge = [math]::Round(100 * [double]$status.BatteryLifePercent,1)
        }
        $state = switch ([string]$status.PowerLineStatus) {
            'Online' { if ([int]$status.BatteryChargeStatus -ne 255 -and ([int]$status.BatteryChargeStatus -band 8)) { 'Charging' } else { 'Plugged in' } }
            'Offline' { 'On battery' }
            default { 'Not reported' }
        }
        if ($state -eq 'On battery' -and $status.BatteryLifeRemaining -ge 0) {
            $runtime = [math]::Floor($status.BatteryLifeRemaining / 60)
        }
        [pscustomobject]@{ ChargePercent = $charge; PowerState = $state; RuntimeMinutes = $runtime }
    } catch { return }
}

function Get-BatteryReport {
    $batteries = @(Get-PowerCfgBatteryInfo)
    if (-not $batteries.Count) { return 'No installed batteries were reported by Windows, or the battery report could not be generated.' }

    $lines = @(
        'Capacity source: Windows powercfg battery report'
        ''
        foreach ($battery in $batteries) {
            $design = if ($null -ne $battery.DesignCapacity) { '{0:N0} mWh' -f $battery.DesignCapacity } else { 'Not reported' }
            $full = if ($null -ne $battery.FullChargeCapacity) { '{0:N0} mWh' -f $battery.FullChargeCapacity } else { 'Not reported' }
            $health = if ($null -ne $battery.HealthPercent) { '{0:N1}%' -f $battery.HealthPercent } else { 'Not reported' }
            $wear = if ($null -ne $battery.WearPercent) { '{0:N1}%' -f $battery.WearPercent } else { 'Not reported' }
            $cycles = if ($null -ne $battery.CycleCount) { '{0:N0}' -f $battery.CycleCount } else { 'Not reported' }
            "Battery              : $($battery.Name)"
            "Design capacity      : $design"
            "Full charge capacity : $full"
            "Battery health       : $health"
            "Battery wear         : $wear"
            "Charge cycle count   : $cycles"
            ''
        }

        $live = Get-SystemBatteryStatus
        if ($live) {
            $charge = if ($null -ne $live.ChargePercent) { '{0:N1}%' -f $live.ChargePercent } else { 'Not reported' }
            $runtime = if ($null -ne $live.RuntimeMinutes) { '{0}h {1}m (estimated)' -f [math]::Floor($live.RuntimeMinutes / 60),[math]::Floor($live.RuntimeMinutes % 60) } else { 'Not reported / unavailable' }
            'LIVE SYSTEM POWER STATUS (all batteries combined)'
            "Current charge       : $charge"
            "Power status         : $($live.PowerState)"
            "Remaining runtime    : $runtime"
            ''
        }
        'Health and wear use the capacities reported by powercfg.'
        'Runtime is an estimate and varies with workload.'
    )
    $lines -join "`r`n"
}

# --- Storage ---
function Get-DiskInfo {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
        $used = $_.Size - $_.FreeSpace
        $pct  = [math]::Round(($used / $_.Size) * 100)
        [pscustomobject]@{
            Drive   = $_.DeviceID
            Percent = $pct
            Summary = '{0}%  -  Used {1:N2} GB / Total {2:N2} GB / Free {3:N2} GB' -f
                      $pct, ($used / 1GB), ($_.Size / 1GB), ($_.FreeSpace / 1GB)
        }
    }
}

function Get-DiskHealthInfo {
    # Basic Windows health status only (good or not). Reads the Storage Management provider
    # through CIM, so there is no module auto-load and no administrator requirement.
    $namespace = 'root/Microsoft/Windows/Storage'
    $mediaNames = @{ 3 = 'HDD'; 4 = 'SSD'; 5 = 'SCM' }
    $busNames   = @{ 3 = 'ATA'; 7 = 'USB'; 8 = 'RAID'; 10 = 'SAS'; 11 = 'SATA'; 17 = 'NVMe' }
    $levels     = @{ 0 = 'Good'; 1 = 'Caution'; 2 = 'Bad' }                      # Windows HealthStatus
    $verdicts   = @{ Good    = 'Good'
                     Caution = 'Warning - check this drive'
                     Bad     = 'Unhealthy - back up your data'
                     Unknown = 'Status not reported' }

    try   { $disks = @(Get-CimInstance -Namespace $namespace -ClassName MSFT_PhysicalDisk -ErrorAction Stop) }
    catch { return @() }

    foreach ($disk in $disks) {
        $level = $levels[[int]$disk.HealthStatus]
        if (-not $level) { $level = 'Unknown' }

        $type = (@($busNames[[int]$disk.BusType], $mediaNames[[int]$disk.MediaType]) | Where-Object { $_ }) -join ' '
        if (-not $type) { $type = 'Disk' }

        [pscustomobject]@{
            Name    = $disk.FriendlyName
            Type    = $type
            SizeGB  = [math]::Round($disk.Size / 1GB)
            Level   = $level
            Summary = $verdicts[$level]
        }
    }
}

# --- Network ---
function Get-ProxyInfo {
    $key    = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $server = if ($key.ProxyServer) { $key.ProxyServer } else { 'N/A' }

    [pscustomobject]@{
        Status = if ($key.ProxyEnable -eq 1) { 'Enabled' } else { 'Disabled' }
        Server = ($server -split ':')[0]
        Port   = if ($server -match ':(\d+)$') { $Matches[1] } else { 'N/A' }
        Bypass = if ($key.ProxyOverride) { $key.ProxyOverride } else { 'N/A' }
    }
}

function Get-AdapterReport {
    param([bool]$IncludeDisconnected)

    # Pure .NET: no dependency on the NetAdapter/NetTCPIP modules being auto-loaded.
    $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Sort-Object @{ Expression = { $_.OperationalStatus -ne 'Up' } }, Name

    $report = New-Object System.Text.StringBuilder

    foreach ($nic in $nics) {
        if (-not $IncludeDisconnected) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            if ($nic.NetworkInterfaceType -in 'Loopback', 'Tunnel') { continue }
        }

        $props = $nic.GetIPProperties()
        $mac   = ($nic.GetPhysicalAddress().ToString() -replace '(.{2})(?!$)', '$1-')
        $speed = if ($nic.Speed -gt 0) { '{0:N0} Mbps' -f ($nic.Speed / 1MB) } else { 'N/A' }

        $ipv4 = @($props.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' }   | ForEach-Object { $_.Address.IPAddressToString })
        $ipv6 = @($props.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetworkV6' } | ForEach-Object { $_.Address.IPAddressToString })
        $gw   = @($props.GatewayAddresses | ForEach-Object { $_.Address.IPAddressToString })
        $dns  = @($props.DnsAddresses     | ForEach-Object { $_.IPAddressToString })
        $dhcpServers = @($props.DhcpServerAddresses | ForEach-Object { $_.IPAddressToString })

        $dhcp = try { if ($props.GetIPv4Properties().IsDhcpEnabled) { 'Enabled' } else { 'Disabled' } } catch { 'N/A' }

        [void]$report.AppendLine("Adapter : $($nic.Name)  [$($nic.OperationalStatus)]  $speed")
        [void]$report.AppendLine("Desc    : $($nic.Description)")
        [void]$report.AppendLine("MAC     : $mac")
        [void]$report.AppendLine("IPv4    : $($ipv4 -join ', ')")
        [void]$report.AppendLine("IPv6    : $($ipv6 -join ', ')")
        [void]$report.AppendLine("Gateway : $($gw -join ', ')")
        [void]$report.AppendLine("DNS     : $($dns -join ', ')")
        [void]$report.AppendLine("DHCP    : $dhcp  $($dhcpServers -join ', ')")
        [void]$report.AppendLine('-' * 64)
    }

    if ($report.Length -eq 0) { return 'No adapters to show.' }
    $report.ToString()
}

#endregion


#region 5. UI definition (XAML template) ----------------------------------------------

# %Token% placeholders are replaced from $Script:Theme in Initialize-Window.
$Script:XamlTemplate = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Cortex" Width="1180" Height="800" MinWidth="980" MinHeight="640"
        WindowStartupLocation="CenterScreen" WindowStyle="None"
        AllowsTransparency="True" Background="Transparent"
        ResizeMode="CanResizeWithGrip" FontFamily="Segoe UI" FontSize="12">

  <Window.Resources>

    <!-- Scrollbar -->
    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border x:Name="bd" CornerRadius="4" Background="%Neutral%"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="%Subtle%"/></Trigger>
              <Trigger Property="IsDragging" Value="True"><Setter TargetName="bd" Property="Background" Value="%Accent%"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ScrollPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <ControlTemplate x:Key="VScrollTemplate" TargetType="ScrollBar">
      <Border Background="%Surface%" CornerRadius="5" Margin="2,0,0,0">
        <Track x:Name="PART_Track" IsDirectionReversed="True">
          <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Style="{StaticResource ScrollPage}"/></Track.DecreaseRepeatButton>
          <Track.Thumb><Thumb Style="{StaticResource ScrollThumb}" Margin="2"/></Track.Thumb>
          <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Style="{StaticResource ScrollPage}"/></Track.IncreaseRepeatButton>
        </Track>
      </Border>
    </ControlTemplate>
    <ControlTemplate x:Key="HScrollTemplate" TargetType="ScrollBar">
      <Border Background="%Surface%" CornerRadius="5" Margin="0,2,0,0">
        <Track x:Name="PART_Track">
          <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageLeftCommand" Style="{StaticResource ScrollPage}"/></Track.DecreaseRepeatButton>
          <Track.Thumb><Thumb Style="{StaticResource ScrollThumb}" Margin="2"/></Track.Thumb>
          <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageRightCommand" Style="{StaticResource ScrollPage}"/></Track.IncreaseRepeatButton>
        </Track>
      </Border>
    </ControlTemplate>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="Height" Value="Auto"/>
      <Setter Property="Template" Value="{StaticResource VScrollTemplate}"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="Height" Value="12"/>
          <Setter Property="Template" Value="{StaticResource HScrollTemplate}"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- Buttons -->
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Padding" Value="14,9"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" CornerRadius="8" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.7"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="WinBtn" TargetType="Button">
      <Setter Property="Foreground" Value="%Muted%"/>
      <Setter Property="Width" Value="42"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#33FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Inputs, progress bar, radio buttons -->
    <Style x:Key="Input" TargetType="TextBox">
      <Setter Property="Background" Value="%Surface%"/>
      <Setter Property="Foreground" Value="%Text%"/>
      <Setter Property="CaretBrush" Value="White"/>
      <Setter Property="BorderBrush" Value="%Border%"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,6"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border CornerRadius="6" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Bar" TargetType="ProgressBar">
      <Setter Property="Height" Value="10"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" CornerRadius="5" Background="%Surface%"/>
              <Border x:Name="PART_Indicator" CornerRadius="5" HorizontalAlignment="Left" Background="{TemplateBinding Foreground}"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="RadioButton">
      <Setter Property="Foreground" Value="%TextSoft%"/>
      <Setter Property="Margin" Value="0,0,18,0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>

  </Window.Resources>

  <Border CornerRadius="12" Background="%Bg%" BorderBrush="%Card%" BorderThickness="1">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="44"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>

      <!-- Title bar -->
      <Border x:Name="TitleBar" Grid.Row="0" CornerRadius="12,12,0,0" Background="%Surface%">
        <Grid>
          <StackPanel Orientation="Horizontal" Margin="16,0,0,0" VerticalAlignment="Center">
            <Border Width="10" Height="10" CornerRadius="5" Background="%Accent%" Margin="0,0,10,0"/>
            <TextBlock Text="CORTEX" Foreground="%Text%" FontWeight="Bold" FontSize="13"/>
            <TextBlock Text="  Diagnostic Tool" Foreground="%Subtle%" FontSize="12"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="BtnUpdates" Style="{StaticResource WinBtn}" Width="145" Content="Check for updates" ToolTip="Check GitHub Releases for a newer version of Cortex"/>
            <Button x:Name="BtnRefresh" Style="{StaticResource WinBtn}" Content="&#x21BB;" ToolTip="Refresh"/>
            <Button x:Name="BtnMin" Style="{StaticResource WinBtn}" Content="&#x2014;"/>
            <Button x:Name="BtnClose" Style="{StaticResource WinBtn}" Content="&#x2715;"/>
          </StackPanel>
        </Grid>
      </Border>

      <!-- Body -->
      <Grid Grid.Row="1" Margin="16">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="470"/>
          <ColumnDefinition Width="16"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <!-- Left: information cards are added from PowerShell -->
        <ScrollViewer Grid.Column="0" VerticalScrollBarVisibility="Auto">
          <StackPanel x:Name="LeftPanel" Margin="0,0,6,0"/>
        </ScrollViewer>

        <!-- Right: network diagnostics -->
        <Border Grid.Column="2" Background="%Card%" CornerRadius="10" Padding="18">
          <Grid>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="*"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <TextBlock Grid.Row="0" Text="NETWORK DIAGNOSTICS" Foreground="%Accent%" FontWeight="Bold" FontSize="13" Margin="0,0,0,12"/>

            <Grid Grid.Row="1">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/><ColumnDefinition Width="10"/>
                <ColumnDefinition Width="110"/><ColumnDefinition Width="10"/>
                <ColumnDefinition Width="170"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <TextBlock Text="Target (IP / FQDN)" Foreground="%Muted%" Margin="0,0,0,4"/>
                <TextBox x:Name="TbTarget" Style="{StaticResource Input}"/>
              </StackPanel>
              <StackPanel Grid.Column="2">
                <TextBlock Text="Port (optional)" Foreground="%Muted%" Margin="0,0,0,4"/>
                <TextBox x:Name="TbPort" Style="{StaticResource Input}"/>
              </StackPanel>
              <StackPanel Grid.Column="4">
                <TextBlock Text="DNS Server (optional)" Foreground="%Muted%" Margin="0,0,0,4"/>
                <TextBox x:Name="TbDns" Style="{StaticResource Input}"/>
              </StackPanel>
            </Grid>

            <WrapPanel Grid.Row="2" Margin="0,14,0,0">
              <RadioButton x:Name="RbPing" Content="Ping" IsChecked="True"/>
              <RadioButton x:Name="RbTrace" Content="Traceroute"/>
              <RadioButton x:Name="RbTnc" Content="Test-NetConnection"/>
              <RadioButton x:Name="RbNs" Content="NSLookup"/>
            </WrapPanel>

            <Grid Grid.Row="3" Margin="0,14,0,12">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/><ColumnDefinition Width="10"/><ColumnDefinition Width="140"/>
              </Grid.ColumnDefinitions>
              <Button x:Name="BtnRun" Grid.Column="0" Style="{StaticResource Btn}" Background="%Success%" Content="Execute Test"/>
              <Button x:Name="BtnClear" Grid.Column="2" Style="{StaticResource Btn}" Background="%Neutral%" Content="Clear Result"/>
            </Grid>

            <TextBlock Grid.Row="4" Text="Output" Foreground="%Muted%" Margin="0,0,0,4"/>
            <TextBox x:Name="Out" Grid.Row="5" Style="{StaticResource Input}" Background="%TermBg%" Foreground="%TermFg%"
                     FontFamily="Consolas" FontSize="12" IsReadOnly="True" AcceptsReturn="True"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" TextWrapping="NoWrap"/>

            <StackPanel Grid.Row="6" Margin="0,14,0,0">
              <TextBlock Text="Custom Command" Foreground="%Muted%" Margin="0,0,0,4"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/><ColumnDefinition Width="10"/><ColumnDefinition Width="160"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="TbCmd" Grid.Column="0" Style="{StaticResource Input}" FontFamily="Consolas"/>
                <Button x:Name="BtnCmd" Grid.Column="2" Style="{StaticResource Btn}" Background="%Info%" Content="Execute Command"/>
              </Grid>
            </StackPanel>
          </Grid>
        </Border>
      </Grid>
    </Grid>
  </Border>
</Window>
'@

$Script:NamedControls = @(
    'TitleBar', 'BtnUpdates', 'BtnRefresh', 'BtnMin', 'BtnClose', 'LeftPanel',
    'TbTarget', 'TbPort', 'TbDns',
    'RbPing', 'RbTrace', 'RbTnc', 'RbNs',
    'BtnRun', 'BtnClear', 'Out', 'TbCmd', 'BtnCmd'
)

function Initialize-Window {
    $text = $Script:XamlTemplate
    foreach ($name in $Script:Theme.Keys) {
        $text = $text.Replace("%$name%", $Script:Theme[$name])
    }

    [xml]$xaml = $text
    $Script:Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
    try {
        $iconPath = Join-Path $Script:AppRoot 'Cortex.ico'
        if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
            $Script:Window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([uri]::new($iconPath))
        }
    } catch { Write-Warning "Cortex icon could not be loaded: $($_.Exception.Message)" }

    foreach ($name in $Script:NamedControls) {
        $Script:Ui[$name] = $Script:Window.FindName($name)
    }
}

#endregion


#region 6. UI builders ----------------------------------------------------------------

# --- Primitives ---
function ConvertTo-Brush {
    param([Parameter(Mandatory)][string]$Hex)
    $Script:BrushConv.ConvertFromString($Hex)
}

function New-Thickness {
    param([double]$Left = 0, [double]$Top = 0, [double]$Right = 0, [double]$Bottom = 0)
    [System.Windows.Thickness]::new($Left, $Top, $Right, $Bottom)
}

# --- Layout: cards, rows, buttons, notes ---
function New-Card {
    param([Parameter(Mandatory)][string]$Title)

    $border = New-Object System.Windows.Controls.Border
    $border.Background   = ConvertTo-Brush $Script:Theme.Card
    $border.CornerRadius = [System.Windows.CornerRadius]::new(10)
    $border.Padding      = New-Thickness 16 16 16 16
    $border.Margin       = New-Thickness 0 0 0 12

    $heading = New-Object System.Windows.Controls.TextBlock
    $heading.Text       = $Title.ToUpper()
    $heading.Foreground = ConvertTo-Brush $Script:Theme.Accent
    $heading.FontWeight = 'Bold'
    $heading.FontSize   = 13
    $heading.Margin     = New-Thickness 0 0 0 10

    $stack = New-Object System.Windows.Controls.StackPanel
    [void]$stack.Children.Add($heading)

    $border.Child = $stack
    [void]$Script:Ui.LeftPanel.Children.Add($border)
    $stack
}

function Add-InfoRow {
    param(
        [Parameter(Mandatory)]$Panel,
        [Parameter(Mandatory)][string]$Label,
        [string]$Value,
        [string]$Name          # optional: register the value box in $Script:Ui under this name
    )

    $labelCol = New-Object System.Windows.Controls.ColumnDefinition
    $labelCol.Width = [System.Windows.GridLength]::new($Script:Config.LabelWidth)
    $valueCol = New-Object System.Windows.Controls.ColumnDefinition
    $valueCol.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)

    $row = New-Object System.Windows.Controls.Grid
    $row.Margin = New-Thickness 0 0 0 7
    [void]$row.ColumnDefinitions.Add($labelCol)
    [void]$row.ColumnDefinitions.Add($valueCol)

    $caption = New-Object System.Windows.Controls.TextBlock
    $caption.Text              = $Label
    $caption.Foreground        = ConvertTo-Brush $Script:Theme.Muted
    $caption.VerticalAlignment = 'Center'

    $field = New-Object System.Windows.Controls.TextBox
    $field.Text       = $Value
    $field.IsReadOnly = $true
    $field.Style      = $Script:Window.Resources['Input']
    [System.Windows.Controls.Grid]::SetColumn($field, 1)

    [void]$row.Children.Add($caption)
    [void]$row.Children.Add($field)
    [void]$Panel.Children.Add($row)
    if ($Name) { $Script:Ui[$Name] = $field }
}

function Add-ActionButton {
    param(
        [Parameter(Mandatory)]$Panel,
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Color,
        [Parameter(Mandatory)][scriptblock]$OnClick,
        [object]$Tag
    )

    $button = New-Object System.Windows.Controls.Button
    $button.Content    = $Text
    $button.Background = ConvertTo-Brush $Color
    $button.Style      = $Script:Window.Resources['Btn']
    $button.Margin     = New-Thickness 0 0 0 8
    $button.Tag        = $Tag
    $button.Add_Click($OnClick)
    [void]$Panel.Children.Add($button)
}

function Add-NoteRow {
    param([Parameter(Mandatory)]$Panel, [Parameter(Mandatory)][string]$Text)

    $note = New-Object System.Windows.Controls.TextBlock
    $note.Text         = $Text
    $note.Foreground   = ConvertTo-Brush $Script:Theme.Subtle
    $note.FontSize     = 11
    $note.TextWrapping = 'Wrap'
    $note.Margin       = New-Thickness 0 4 0 0
    [void]$Panel.Children.Add($note)
}

# --- Status colors ---
function Get-UsageColor {
    param([int]$Percent)
    if     ($Percent -ge $Script:Config.DiskCritPct) { $Script:Theme.Danger }
    elseif ($Percent -ge $Script:Config.DiskWarnPct) { $Script:Theme.Warn }
    else                                             { $Script:Theme.Good }
}

function Get-HealthColor {
    param([string]$Level)
    switch ($Level) {
        'Good'    { $Script:Theme.Good }
        'Caution' { $Script:Theme.Warn }
        'Bad'     { $Script:Theme.Danger }
        default   { $Script:Theme.Muted }
    }
}

# --- Storage rows: usage bar and drive health ---
function Add-DiskRow {
    param([Parameter(Mandatory)]$Panel, [Parameter(Mandatory)]$Disk)

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text       = "Drive $($Disk.Drive)\"
    $title.Foreground = ConvertTo-Brush $Script:Theme.Text
    $title.FontWeight = 'SemiBold'

    $bar = New-Object System.Windows.Controls.ProgressBar
    $bar.Style      = $Script:Window.Resources['Bar']
    $bar.Minimum    = 0
    $bar.Maximum    = 100
    $bar.Value      = [double]$Disk.Percent
    $bar.Foreground = ConvertTo-Brush (Get-UsageColor $Disk.Percent)
    $bar.Margin     = New-Thickness 0 5 0 4

    $summary = New-Object System.Windows.Controls.TextBlock
    $summary.Text       = $Disk.Summary
    $summary.Foreground = ConvertTo-Brush $Script:Theme.Muted
    $summary.FontSize   = 11
    $summary.Margin     = New-Thickness 0 0 0 12

    foreach ($control in $title, $bar, $summary) { [void]$Panel.Children.Add($control) }
}

function Add-HealthRow {
    param([Parameter(Mandatory)]$Panel, [Parameter(Mandatory)]$Disk)

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text         = "$($Disk.Name)  ($($Disk.Type), $($Disk.SizeGB) GB)"
    $title.Foreground   = ConvertTo-Brush $Script:Theme.Text
    $title.FontWeight   = 'SemiBold'
    $title.TextWrapping = 'Wrap'

    $status = New-Object System.Windows.Controls.TextBlock
    $status.Text         = $Disk.Summary
    $status.Foreground   = ConvertTo-Brush (Get-HealthColor $Disk.Level)
    $status.FontWeight   = 'SemiBold'
    $status.TextWrapping = 'Wrap'
    $status.Margin       = New-Thickness 0 4 0 12

    [void]$Panel.Children.Add($title)
    [void]$Panel.Children.Add($status)
}

#endregion


#region 7. Popup windows --------------------------------------------------------------

# --- Shared ---
function New-PopupWindow {
    param([Parameter(Mandatory)][string]$Title, [int]$Width = 680, [int]$Height = 540)

    $scrollKey = [System.Windows.Controls.Primitives.ScrollBar]

    $popup = New-Object System.Windows.Window
    $popup.Title                 = $Title
    $popup.Width                 = $Width
    $popup.Height                = $Height
    $popup.Owner                 = $Script:Window
    $popup.Icon                  = $Script:Window.Icon
    $popup.WindowStartupLocation = 'CenterOwner'
    $popup.Background            = ConvertTo-Brush $Script:Theme.Bg
    $popup.Resources.Add($scrollKey, $Script:Window.Resources[$scrollKey])   # reuse dark scrollbar style
    $popup
}

function New-ReportBox {
    $box = New-Object System.Windows.Controls.TextBox
    $box.Style                         = $Script:Window.Resources['Input']
    $box.IsReadOnly                    = $true
    $box.AcceptsReturn                 = $true
    $box.FontFamily                    = 'Consolas'
    $box.FontSize                      = 12
    $box.VerticalScrollBarVisibility   = 'Auto'
    $box.HorizontalScrollBarVisibility = 'Auto'
    $box
}

# --- Text report (About PC) ---
function Show-TextWindow {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Text)

    $popup = New-PopupWindow -Title $Title
    $box   = New-ReportBox
    $box.Text   = $Text
    $box.Margin = New-Thickness 12 12 12 12

    $popup.Content = $box
    [void]$popup.ShowDialog()
}

function Show-Report {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][scriptblock]$Generator)

    try   { $text = & $Generator }
    catch { $text = "Failed to collect data:`r`n$($_.Exception.Message)" }
    Show-TextWindow -Title $Title -Text ([string]$text)
}

# --- Full device report and export ---
function New-DeviceReport {
    param([datetime]$Timestamp = (Get-Date))

    $sections = @(
        @{ Title = 'HOST AND ENDPOINT INFORMATION'; Generate = {
            $info = Get-HostInfo
            @(
                "Hostname      : $($info.Hostname)"
                "Domain        : $($info.Domain)"
                "Username      : $($info.Username)"
                "Log On Server : $($info.LogOn)"
                "DNS Server    : $($info.Dns)"
                "Device Model  : $($info.Model)"
                "Serial Number : $($info.Serial)"
            ) -join "`r`n"
        } }
        @{ Title = 'SYSTEM INFORMATION AND UPTIME'; Generate = { Get-SystemReport } }
        @{ Title = 'BATTERY HEALTH'; Generate = { Get-BatteryReport } }
        @{ Title = 'STORAGE INFORMATION'; Generate = {
            foreach ($disk in Get-DiskInfo) { "$($disk.Drive) - $($disk.Summary)" }
        } }
        @{ Title = 'DRIVE HEALTH'; Generate = {
            foreach ($disk in Get-DiskHealthInfo) {
                "$($disk.Name) | $($disk.Type) | $($disk.SizeGB) GB | $($disk.Level) | $($disk.Summary)"
            }
        } }
        @{ Title = 'PROXY INFORMATION'; Generate = {
            $proxy = Get-ProxyInfo
            @(
                "Status       : $($proxy.Status)"
                "Proxy Server : $($proxy.Server)"
                "Proxy Port   : $($proxy.Port)"
                "Bypass List  : $($proxy.Bypass)"
            ) -join "`r`n"
        } }
        @{ Title = 'NETWORK ADAPTERS (ALL)'; Generate = { Get-AdapterReport $true } }
        @{ Title = 'CURRENT DIAGNOSTIC OUTPUT'; Generate = { $Script:Ui.Out.Text } }
    )

    $report = New-Object System.Text.StringBuilder
    [void]$report.AppendLine('CORTEX - DEVICE INFORMATION')
    [void]$report.AppendLine("Device: $env:COMPUTERNAME")
    [void]$report.AppendLine("Generated: $($Timestamp.ToString('yyyy-MM-dd HH:mm:ss zzz'))")
    foreach ($section in $sections) {
        [void]$report.AppendLine()
        [void]$report.AppendLine(('=' * 64))
        [void]$report.AppendLine($section.Title)
        [void]$report.AppendLine(('=' * 64))
        try {
            $ErrorActionPreference = 'Stop'
            $content = (& $section.Generate) -join "`r`n"
            if ([string]::IsNullOrWhiteSpace($content)) { $content = 'No information available.' }
            [void]$report.AppendLine($content.TrimEnd())
        }
        catch { [void]$report.AppendLine("Unable to collect information: $($_.Exception.Message)") }
    }
    $report.ToString()
}

function Export-DeviceReport {
    $timestamp = Get-Date
    $dialog = New-Object Microsoft.Win32.SaveFileDialog
    $dialog.Title = 'Export Device Information'
    $dialog.Filter = 'Text files (*.txt)|*.txt'
    $dialog.DefaultExt = '.txt'
    $dialog.AddExtension = $true
    $dialog.OverwritePrompt = $true
    $dialog.FileName = '{0}.{1}.txt' -f $env:COMPUTERNAME, $timestamp.ToString('yyyy-MM-dd.HH-mm-ss')
    if ($dialog.ShowDialog($Script:Window) -ne $true) { return }

    try {
        $report = New-DeviceReport -Timestamp $timestamp
        [System.IO.File]::WriteAllText($dialog.FileName, $report, [System.Text.Encoding]::UTF8)
        Write-AuditLog "EXPORT $($dialog.FileName)"
        [void][System.Windows.MessageBox]::Show($Script:Window, "Report saved to:`r`n$($dialog.FileName)", 'Cortex', 'OK', 'Information')
    }
    catch {
        [void][System.Windows.MessageBox]::Show($Script:Window, "Export failed:`r`n$($_.Exception.Message)", 'Cortex', 'OK', 'Error')
    }
}

# --- Network adapters ---
function Update-AdapterView {
    param([bool]$ShowAll)

    try   { $text = Get-AdapterReport $ShowAll }
    catch { $text = "Failed to collect data:`r`n$($_.Exception.Message)" }
    $Script:AdapterView.Box.Text = [string]$text

    $active   = ConvertTo-Brush $Script:Theme.Info
    $inactive = ConvertTo-Brush $Script:Theme.Neutral
    $Script:AdapterView.BtnConnected.Background = if ($ShowAll) { $inactive } else { $active }
    $Script:AdapterView.BtnAll.Background       = if ($ShowAll) { $active }   else { $inactive }
}

function Show-AdapterWindow {
    $popup = New-PopupWindow -Title 'Network Adapters' -Width 720 -Height 600

    $btnConnected = New-Object System.Windows.Controls.Button
    $btnConnected.Content = 'Connected'
    $btnConnected.Style   = $Script:Window.Resources['Btn']
    $btnConnected.Width   = 130
    $btnConnected.Margin  = New-Thickness 0 0 8 0
    $btnConnected.Add_Click({ Update-AdapterView $false })

    $btnAll = New-Object System.Windows.Controls.Button
    $btnAll.Content = 'All adapters'
    $btnAll.Style   = $Script:Window.Resources['Btn']
    $btnAll.Width   = 130
    $btnAll.Add_Click({ Update-AdapterView $true })

    $toolbar = New-Object System.Windows.Controls.StackPanel
    $toolbar.Orientation = 'Horizontal'
    $toolbar.Margin      = New-Thickness 12 12 12 0
    [void]$toolbar.Children.Add($btnConnected)
    [void]$toolbar.Children.Add($btnAll)

    $box = New-ReportBox
    $box.Margin = New-Thickness 12 12 12 12

    $rowToolbar = New-Object System.Windows.Controls.RowDefinition
    $rowToolbar.Height = [System.Windows.GridLength]::Auto
    $rowBody = New-Object System.Windows.Controls.RowDefinition
    $rowBody.Height = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)

    $grid = New-Object System.Windows.Controls.Grid
    [void]$grid.RowDefinitions.Add($rowToolbar)
    [void]$grid.RowDefinitions.Add($rowBody)
    [System.Windows.Controls.Grid]::SetRow($box, 1)
    [void]$grid.Children.Add($toolbar)
    [void]$grid.Children.Add($box)

    $Script:AdapterView.Box          = $box
    $Script:AdapterView.BtnConnected = $btnConnected
    $Script:AdapterView.BtnAll       = $btnAll

    Update-AdapterView $false          # default: connected adapters only
    $popup.Content = $grid
    [void]$popup.ShowDialog()
}

#endregion


#region 8. Dashboard (left-hand cards) ------------------------------------------------

# --- Cards ---
function Build-HostCard {
    param($Info)

    $card = New-Card 'Host Information'
    Add-InfoRow $card 'Hostname'      $Info.Hostname
    Add-InfoRow $card 'Domain'        $Info.Domain
    Add-InfoRow $card 'Username'      $Info.Username
    Add-InfoRow $card 'Log On Server' $Info.LogOn
    Add-InfoRow $card 'DNS Server'    $Info.Dns

    Add-ActionButton $card 'Network Adapters' $Script:Theme.Info { Show-AdapterWindow }
    Add-ActionButton $card 'About PC' $Script:Theme.Neutral {
        Show-Report 'About PC' { Get-SystemReport }
    }
    Add-ActionButton $card 'Export Device Information (TXT)' $Script:Theme.Info { Export-DeviceReport }
}

function Build-UptimeCard {
    $span = Get-UptimeSpan

    # Anchor the live counter: base uptime now + stopwatch time since this refresh.
    $Script:UptimeBase  = $span
    $Script:UptimeClock = [System.Diagnostics.Stopwatch]::StartNew()

    $bootTime = (Get-Date).Subtract($span).ToString('ddd, MMM d, yyyy h:mm tt')

    $card = New-Card 'System Uptime'
    Add-InfoRow $card 'Uptime'    (Format-Uptime $span) 'Uptime'
    Add-InfoRow $card 'Last Boot' $bootTime
}

function Build-ToolsCard {
    $card = New-Card 'Quick Tools'
    foreach ($tool in $Script:QuickTools) {
        Add-ActionButton -Panel $card -Text $tool.Label -Color $Script:Theme.Neutral -Tag $tool -OnClick {
            param($sender, $e)
            Open-QuickTool -File $sender.Tag.File -Arguments $sender.Tag.Arguments
        }
    }
}

function Build-EndpointCard {
    param($Info)

    $card = New-Card 'Endpoint Information'
    Add-InfoRow $card 'Model'         $Info.Model
    Add-InfoRow $card 'Serial Number' $Info.Serial
    Add-ActionButton $card 'Battery Health Report' $Script:Theme.Neutral {
        Show-Report 'Battery Health Report' { Get-BatteryReport }
    }
}

function Build-StorageCard {
    $card = New-Card 'Storage Information'
    foreach ($disk in Get-DiskInfo) { Add-DiskRow $card $disk }
}

function Build-HealthCard {
    $card  = New-Card 'Drive Health'
    $disks = @(Get-DiskHealthInfo)

    if ($disks.Count -eq 0) {
        Add-NoteRow $card 'No drive data available on this system.'
        return
    }

    foreach ($disk in $disks) { Add-HealthRow $card $disk }

    Add-NoteRow $card 'Basic drive health status reported by Windows. For wear percentage and detailed SMART data, use CrystalDiskInfo or Hard Disk Sentinel.'
}

function Build-ProxyCard {
    $proxy = Get-ProxyInfo

    $card = New-Card 'Proxy Information'
    Add-InfoRow $card 'Status'       $proxy.Status
    Add-InfoRow $card 'Proxy Server' $proxy.Server
    Add-InfoRow $card 'Proxy Port'   $proxy.Port
    Add-InfoRow $card 'Bypass List'  $proxy.Bypass
}

# --- Quick tool launcher ---
function Open-QuickTool {
    param(
        [Parameter(Mandatory)][string]$File,        # e.g. 'control.exe'
        [string]$Arguments                          # e.g. 'appwiz.cpl'
    )

    try {
        Write-AuditLog "OPEN $File $Arguments"
        if ($Arguments) { Start-Process -FilePath $File -ArgumentList $Arguments -ErrorAction Stop }
        else            { Start-Process -FilePath $File -ErrorAction Stop }
    }
    catch {
        Show-TextWindow -Title 'Could not open' -Text "Failed to open ${File} ${Arguments}:`r`n$($_.Exception.Message)"
    }
}

# --- Build / refresh ---
function Build-Dashboard {
    $hostInfo = Get-HostInfo
    Build-HostCard     $hostInfo
    Build-UptimeCard
    Build-ToolsCard
    Build-EndpointCard $hostInfo
    Build-StorageCard
    Build-HealthCard
    Build-ProxyCard
}

function Update-Dashboard {
    $Script:Ui.LeftPanel.Children.Clear()
    Build-Dashboard
}

# --- Live uptime ---
function Update-Uptime {
    if (-not ($Script:Ui.Uptime -and $Script:UptimeClock)) { return }
    $Script:Ui.Uptime.Text = Format-Uptime ($Script:UptimeBase + $Script:UptimeClock.Elapsed)
}

#endregion


#region 9. Diagnostics engine ---------------------------------------------------------

# --- Console output and UI state ---
function Add-ConsoleText {
    param([string]$Text)
    if (-not $Text) { return }
    $normalized = $Text -replace "(?<!`r)`n", "`r`n"
    $Script:Ui.Out.AppendText($normalized)
    $Script:Ui.Out.ScrollToEnd()
}

function Set-UiBusy {
    param([bool]$Busy)
    $Script:Ui.BtnRun.IsEnabled = -not $Busy
    $Script:Ui.BtnCmd.IsEnabled = -not $Busy
}

# --- Command construction ---
function ConvertTo-EncodedCommand {
    param([Parameter(Mandatory)][string]$Command)
    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
}

function Get-SelectedTestType {
    if     ($Script:Ui.RbPing.IsChecked)  { 'Ping' }
    elseif ($Script:Ui.RbTrace.IsChecked) { 'Traceroute' }
    elseif ($Script:Ui.RbTnc.IsChecked)   { 'Test-NetConnection' }
    else                                  { 'NSLookup' }
}

function Get-TestCommand {
    param([string]$Type, [string]$Target, [string]$Port, [string]$Dns)

    switch ($Type) {
        'Ping' {
            @{ File = 'ping.exe'; Arguments = "-n $($Script:Config.PingCount) $Target" }
        }
        'Traceroute' {
            @{ File = 'tracert.exe'; Arguments = "-d -h $($Script:Config.MaxHops) $Target" }
        }
        'NSLookup' {
            $nsArgs = if ($Dns) { "$Target $Dns" } else { $Target }
            @{ File = 'nslookup.exe'; Arguments = $nsArgs }
        }
        'Test-NetConnection' {
            $cmd = "Test-NetConnection -ComputerName '$Target'"
            if ($Port) { $cmd += " -Port $([int]$Port)" }
            $cmd += ' | Format-List *'
            @{ File = 'powershell.exe'; Arguments = "-NoProfile -NonInteractive -EncodedCommand $(ConvertTo-EncodedCommand $cmd)" }
        }
    }
}

# --- Process lifecycle ---
function Start-Diagnostic {
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$Arguments)

    Stop-Diagnostic
    Set-UiBusy $true
    $Script:Runner = New-Object ProcRunner
    try {
        $Script:Runner.Start($File, $Arguments)
        $Script:Active = $true
        $Script:Timer.Start()
    }
    catch {
        Add-ConsoleText "Failed to start: $($_.Exception.Message)`r`n"
        Stop-Diagnostic
    }
}

function Stop-Diagnostic {
    $Script:Active = $false
    $Script:Timer.Stop()
    if ($Script:Runner) {
        $Script:Runner.Stop()
        $Script:Runner.Discard()
        $Script:Runner = $null
    }
    Set-UiBusy $false
}

function Update-DiagnosticOutput {
    if (-not ($Script:Active -and $Script:Runner)) { return }

    Add-ConsoleText $Script:Runner.Drain()
    if (-not $Script:Runner.Running) {
        $Script:Runner.P.WaitForExit()              # flush async output
        Add-ConsoleText $Script:Runner.Drain()
        Add-ConsoleText "`r`n[done]`r`n"
        Stop-Diagnostic
    }
}

# --- Actions ---
function Invoke-NetworkTest {
    $target = $Script:Ui.TbTarget.Text.Trim()
    $port   = $Script:Ui.TbPort.Text.Trim()
    $dns    = $Script:Ui.TbDns.Text.Trim()

    if (-not (Test-ValidTarget $target))        { Add-ConsoleText "Invalid target.`r`n";     return }
    if ($port -and -not (Test-ValidPort $port)) { Add-ConsoleText "Invalid port.`r`n";       return }
    if ($dns  -and -not (Test-ValidIp $dns))    { Add-ConsoleText "Invalid DNS server.`r`n"; return }

    $type = Get-SelectedTestType
    Write-AuditLog "TEST $type target=$target port=$port dns=$dns"
    Add-ConsoleText "> $type $target`r`n"

    $cmd = Get-TestCommand -Type $type -Target $target -Port $port -Dns $dns
    Start-Diagnostic -File $cmd.File -Arguments $cmd.Arguments
}

function Invoke-CustomCommand {
    $command = $Script:Ui.TbCmd.Text.Trim()
    if (-not $command) { return }

    Write-AuditLog "CUSTOM $command"
    Add-ConsoleText "PS> $command`r`n"
    Start-Diagnostic -File 'powershell.exe' `
        -Arguments "-NoProfile -NonInteractive -EncodedCommand $(ConvertTo-EncodedCommand $command)"
}

function Clear-DiagnosticResult {
    $wasRunning = $Script:Active
    Stop-Diagnostic
    $Script:Ui.Out.Clear()
    if ($wasRunning) { Add-ConsoleText "[stopped]`r`n" }
}

#endregion


#region 10. Event wiring --------------------------------------------------------------

function Register-WindowEvents {
    $Script:Ui.TitleBar.Add_MouseLeftButtonDown({ $Script:Window.DragMove() })
    $Script:Ui.BtnMin.Add_Click({ $Script:Window.WindowState = 'Minimized' })
    $Script:Ui.BtnClose.Add_Click({ $Script:Window.Close() })
    $Script:Window.Add_Closing({
        Stop-Diagnostic
        $Script:UptimeTimer.Stop()
    })
}

function Register-DashboardEvents {
    $Script:UptimeTimer = New-Object System.Windows.Threading.DispatcherTimer
    $Script:UptimeTimer.Interval = [TimeSpan]::FromMilliseconds($Script:Config.UptimeTickMs)
    $Script:UptimeTimer.Add_Tick({ Update-Uptime })
    $Script:UptimeTimer.Start()

    $Script:Ui.BtnRefresh.Add_Click({ Update-Dashboard })
}

function Register-DiagnosticEvents {
    $Script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $Script:Timer.Interval = [TimeSpan]::FromMilliseconds($Script:Config.PollIntervalMs)
    $Script:Timer.Add_Tick({ Update-DiagnosticOutput })

    $Script:Ui.BtnRun.Add_Click({ Invoke-NetworkTest })
    $Script:Ui.BtnClear.Add_Click({ Clear-DiagnosticResult })
    $Script:Ui.BtnCmd.Add_Click({ Invoke-CustomCommand })
    $Script:Ui.TbCmd.Add_KeyDown({
        if ($_.Key -eq 'Return' -and $Script:Ui.BtnCmd.IsEnabled) { Invoke-CustomCommand }
    })
}

#endregion


#region 11. Application updates ------------------------------------------------------

function Register-UpdateEvents {
    $Script:Ui.BtnUpdates.Add_Click({
        if ($Script:Active) {
            [void][System.Windows.MessageBox]::Show($Script:Window, 'Finish or stop the active diagnostic before checking for updates.', 'Cortex')
            return
        }
        $Script:Ui.BtnUpdates.IsEnabled = $false
        try {
            Import-Module (Join-Path $Script:AppRoot 'Updater.psm1') -Global -Force -DisableNameChecking -ErrorAction Stop
            $result = Show-CortexUpdater $Script:Window $Script:AppVersion
            if ($result) {
                $Script:PendingInstaller = $result
                $Script:Window.Close()
            }
        }
        catch { [void][System.Windows.MessageBox]::Show($Script:Window, "Unable to check for updates: $($_.Exception.Message)", 'Cortex') }
        finally { $Script:Ui.BtnUpdates.IsEnabled = $true }
    })
}

#endregion


#region 12. Entry point ---------------------------------------------------------------

function Start-Cortex {
    Initialize-TaskbarIdentity     # must run before creating the WPF window
    Initialize-Window
    Build-Dashboard
    Register-DiagnosticEvents      # creates the diagnostics timer
    Register-DashboardEvents       # creates the uptime timer and Refresh handler
    Register-WindowEvents          # closing handler stops both timers, so it goes last
    Register-UpdateEvents
    [void]$Script:Window.ShowDialog()
    if ($Script:PendingInstaller) {
        try {
            [void](Test-CortexInstaller $Script:PendingInstaller.Update $Script:PendingInstaller.Path)
            Start-Process -FilePath $Script:PendingInstaller.Path -ErrorAction Stop
        }
        catch { [void][System.Windows.MessageBox]::Show("Unable to open the verified installer: $($_.Exception.Message)", 'Cortex') }
    }
}

Start-Cortex

#endregion
