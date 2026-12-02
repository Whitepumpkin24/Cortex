#requires -Version 5.1
# Cortex optional updater. Only explicit user actions contact GitHub.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

# ---- 01 | Release identity and validation ----
$script:Repository = 'Whitepumpkin24/Cortex'
$script:UpdaterModulePath = $PSCommandPath
$script:LatestUri = [uri]('https://api.github.com/repos/' + $script:Repository + '/releases/latest')
$script:MaxInstallerBytes = 100MB

function Resolve-CortexRelease($Release, [version]$CurrentVersion) {
    if ($Release.draft -or $Release.prerelease -or [string]$Release.tag_name -cnotmatch '^v(\d+\.\d+\.\d+)$') { throw 'No supported stable release was found.' }
    $tag = [string]$Release.tag_name
    $version = [version]$tag.Substring(1)
    if ($version -le $CurrentVersion) { return $null }
    $name = "Cortex-Setup-$version.exe"
    $assets = @($Release.assets | Where-Object { $_.name -ceq $name -and $_.state -eq 'uploaded' })
    if ($assets.Count -ne 1) { throw "The release must include exactly one $name installer." }
    $asset = $assets[0]
    $expected = "https://github.com/$($script:Repository)/releases/download/$tag/$name"
    if ([string]$asset.browser_download_url -cne $expected) { throw 'Unexpected installer download URL.' }
    if ([string]$asset.digest -cnotmatch '^sha256:([a-fA-F0-9]{64})$') { throw 'The release has no valid SHA-256 digest; download refused.' }
    $hash = $Matches[1].ToUpperInvariant()
    $size = [long]$asset.size
    if ($size -le 0 -or $size -gt $script:MaxInstallerBytes) { throw 'Unexpected installer size.' }
    $notes = [string]$Release.body
    if ($notes.Length -gt 12000) { $notes = $notes.Substring(0,12000) + "`r`n[Release notes shortened]" }
    return [pscustomobject]@{ Version=$version; Name=$name; Uri=$expected; Hash=$hash; Size=$size; Notes=$notes }
}

# ---- 02 | Bounded HTTPS requests and approved redirect destinations ----
function New-UpdateClient {
    $handler = New-Object Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $client = New-Object Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(10)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('Cortex-Updater/1.2.2')
    return $client
}

function Get-UpdateResponse($Client, [uri]$Uri, [string[]]$Hosts, $Token) {
    for ($i=0; $i -lt 6; $i++) {
        if ($Uri.Scheme -ne 'https' -or $Uri.Port -ne 443 -or $Uri.UserInfo -or $Uri.Host -notin $Hosts) { throw 'Unapproved update download destination.' }
        $response = $Client.GetAsync($Uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$Token).GetAwaiter().GetResult()
        $code = [int]$response.StatusCode
        if ($code -in @(301,302,303,307,308)) {
            $location = $response.Headers.Location; $response.Dispose()
            if (-not $location) { throw 'Missing redirect destination.' }
            $Uri = [uri]::new($Uri,$location); continue
        }
        if (-not $response.IsSuccessStatusCode) { $response.Dispose(); throw "GitHub returned HTTP $code." }
        return $response
    }
    throw 'Too many update redirects.'
}

function Copy-UpdateContent($Response, $Destination, [long]$Limit, $Token, $Progress) {
    $inputStream = $Response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    try {
        $buffer = New-Object byte[] 65536; $total = [long]0
        while ($true) {
            $Token.ThrowIfCancellationRequested()
            $read = $inputStream.ReadAsync($buffer,0,$buffer.Length,$Token)
            while (-not $read.IsCompleted) { $Token.ThrowIfCancellationRequested(); [Threading.Thread]::Sleep(50) }
            $count = $read.GetAwaiter().GetResult()
            if ($count -eq 0) { break }
            $total += $count
            if ($total -gt $Limit) { throw 'Update response exceeded its allowed size.' }
            $Destination.Write($buffer,0,$count)
            if ($Progress) { $Progress['Bytes'] = $total }
        }
        return $total
    } finally { $inputStream.Dispose() }
}

function Get-CortexUpdate([version]$CurrentVersion, $Token) {
    $client = New-UpdateClient; $response = $null; $memory = New-Object IO.MemoryStream
    try {
        $client.DefaultRequestHeaders.Accept.ParseAdd('application/vnd.github+json')
        $response = Get-UpdateResponse $client $script:LatestUri @('api.github.com') $Token
        [void](Copy-UpdateContent $response $memory 2MB $Token $null)
        $release = [Text.Encoding]::UTF8.GetString($memory.ToArray()) | ConvertFrom-Json
        return (Resolve-CortexRelease $release $CurrentVersion)
    } finally { if ($response) { $response.Dispose() }; $memory.Dispose(); $client.Dispose() }
}

# ---- 03 | Private staging and installer verification ----
function Assert-UpdateLocalPath([string]$Path) {
    if ($Path -notmatch '^[A-Za-z]:[\\/]' -or ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))).DriveType -ne 'Fixed') { throw 'Update staging must be on a local fixed drive.' }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $cursor = $item
    while ($cursor) {
        if ($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Update staging may not use symbolic links or junctions.' }
        if ($cursor -is [IO.FileInfo]) { $cursor = $cursor.Directory } else { $cursor = $cursor.Parent }
    }
}

function Test-CortexInstaller($Update, [string]$Path) {
    Assert-UpdateLocalPath $Path
    if ((Get-Item -LiteralPath $Path).Length -ne $Update.Size) { throw 'Downloaded installer size does not match.' }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Update.Hash) { throw 'Installer SHA-256 verification failed.' }
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -notin @('Valid','NotSigned')) { throw 'Installer has an invalid or untrusted digital signature.' }
    return [string]$signature.Status
}

function Receive-CortexUpdate($Update, $Token, $Progress) {
    if (-not $Update -or $Update.Name -cne "Cortex-Setup-$($Update.Version).exe" -or $Update.Hash -cnotmatch '^[A-F0-9]{64}$' -or $Update.Size -le 0 -or $Update.Size -gt $script:MaxInstallerBytes) { throw 'Invalid update metadata.' }
    $expected = "https://github.com/$($script:Repository)/releases/download/v$($Update.Version)/$($Update.Name)"
    if ($Update.Uri -cne $expected) { throw 'Unexpected update URL.' }
    $base = Join-Path $env:LOCALAPPDATA 'Cortex\Updates'
    [void][IO.Directory]::CreateDirectory($base); Assert-UpdateLocalPath $base
    $folder = Join-Path $base ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($folder); Assert-UpdateLocalPath $folder
    $path = Join-Path $folder $Update.Name
    $client = New-UpdateClient; $response = $null; $file = $null; $success = $false
    try {
        $response = Get-UpdateResponse $client ([uri]$expected) @('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com') $Token
        $length = $response.Content.Headers.ContentLength
        if ($null -ne $length -and $length -ne $Update.Size) { throw 'Unexpected download content length.' }
        $file = [IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $total = Copy-UpdateContent $response $file $Update.Size $Token $Progress
        $file.Dispose(); $file = $null
        if ($total -ne $Update.Size) { throw 'Incomplete installer download.' }
        $signature = Test-CortexInstaller $Update $path
        $success = $true
        return [pscustomobject]@{ Path=$path; Update=$Update; Signature=$signature }
    } finally {
        if ($file) { $file.Dispose() }; if ($response) { $response.Dispose() }; $client.Dispose()
        if (-not $success) { try { if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }; [IO.Directory]::Delete($folder) } catch {} }
    }
}

# ---- 04 | Offline tests (no network access or installer execution) ----
function Test-CortexUpdater {
    $release = [pscustomobject]@{ draft=$false; prerelease=$false; tag_name='v1.1.0'; body='Test'; assets=@([pscustomobject]@{name='Cortex-Setup-1.1.0.exe';state='uploaded';browser_download_url='https://github.com/Whitepumpkin24/Cortex/releases/download/v1.1.0/Cortex-Setup-1.1.0.exe';digest=('sha256:' + ('a'*64));size=123}) }
    $update = Resolve-CortexRelease $release ([version]'1.0.0')
    if ($update.Version -ne [version]'1.1.0' -or $update.Size -ne 123) { throw 'Version or release asset selection failed.' }
    if (Resolve-CortexRelease $release ([version]'1.1.0')) { throw 'Equal-version check failed.' }
    if (Resolve-CortexRelease $release ([version]'1.2.0')) { throw 'Downgrade check failed.' }
    $release.assets[0].digest = ''; $rejected=$false
    try { [void](Resolve-CortexRelease $release ([version]'1.0.0')) } catch { $rejected=$true }
    if (-not $rejected) { throw 'Missing digest was accepted.' }
    $release.assets[0].digest = 'sha256:' + ('a'*64)
    $release.assets[0].browser_download_url = 'https://example.invalid/Cortex-Setup-1.1.0.exe'
    $rejected=$false
    try { [void](Resolve-CortexRelease $release ([version]'1.0.0')) } catch { $rejected=$true }
    if (-not $rejected) { throw 'Unexpected repository URL was accepted.' }
    'Updater release validation passed.'
}
# ---- 05 | Non-blocking, user-confirmed WPF update dialog ----
function Start-UpdateOperation([string]$Stage) {
    $s = $script:DialogState
    $s.Stage = $Stage; $s.Progress['Bytes'] = [long]0
    $s.TokenSource = New-Object Threading.CancellationTokenSource
    $s.TokenSource.CancelAfter($(if ($Stage -eq 'check') { 20000 } else { 600000 }))
    $s.Worker = [powershell]::Create()
    [void]$s.Worker.AddScript({
        param($ModulePath,$Stage,$Version,$Update,$Token,$Progress)
        $ErrorActionPreference = 'Stop'
        Import-Module $ModulePath -Force -DisableNameChecking
        if ($Stage -eq 'check') { Get-CortexUpdate $Version $Token }
        else { Receive-CortexUpdate $Update $Token $Progress }
    }).AddArgument($script:UpdaterModulePath).AddArgument($Stage).AddArgument($s.Version).AddArgument($s.Update).AddArgument($s.TokenSource.Token).AddArgument($s.Progress)
    $s.Handle = $s.Worker.BeginInvoke()
    $s.UpdateButton.IsEnabled = $false; $s.CloseButton.Content = 'Cancel'
    $s.Bar.IsIndeterminate = ($Stage -eq 'check'); $s.Bar.Value = 0
    $s.Status.Text = if ($Stage -eq 'check') { 'Checking GitHub for the latest release...' } else { 'Downloading and verifying installer...' }
    $s.Timer.Start()
}

function Show-CortexUpdater($Owner, [version]$CurrentVersion, [switch]$ValidateUI) {
    [xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Cortex - Updates" Width="540" Height="420" ResizeMode="NoResize" WindowStartupLocation="CenterOwner" Background="#0F172A" Foreground="#E2E8F0" FontFamily="Segoe UI" FontSize="13" ShowInTaskbar="False">
 <Grid Margin="24"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBlock Text="Check for updates" FontSize="26" FontWeight="SemiBold" Foreground="#E2E8F0"/>
  <TextBlock x:Name="Status" Grid.Row="1" TextWrapping="Wrap" Foreground="#94A3B8" Margin="0,12,0,12"/>
  <Border Grid.Row="2" Background="#1E293B" CornerRadius="10" Padding="12"><TextBox x:Name="Notes" Style="{x:Null}" Background="#1E293B" Foreground="#E2E8F0" BorderThickness="0" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" AcceptsReturn="True"/></Border>
  <ProgressBar x:Name="Bar" Grid.Row="3" Height="6" Minimum="0" Maximum="100" Foreground="#06B6D4" Background="#334155" BorderThickness="0" Margin="0,14,0,14"/>
  <WrapPanel Grid.Row="4" HorizontalAlignment="Right"><Button x:Name="UpdateButton" Content="Update now" Background="#0284C7" Foreground="White" Padding="18,9" IsEnabled="False" Margin="0,0,8,0"/><Button x:Name="CloseButton" Content="Close" Background="#334155" Foreground="#E2E8F0" Padding="18,9"/></WrapPanel>
 </Grid>
</Window>
'@
    $reader = New-Object Xml.XmlNodeReader $xaml
    $dialog = [Windows.Markup.XamlReader]::Load($reader)
    # Share the main window's theme, rather than using the default Windows controls.
    $dialog.Resources.MergedDictionaries.Add($Owner.Resources)
    foreach ($name in 'UpdateButton','CloseButton') {
        $dialog.FindName($name).Style = $Owner.FindResource('Btn')
    }
    $dialog.FindName('Bar').Style = $Owner.FindResource('Bar')
    $dialog.Icon = $Owner.Icon
    if ($ValidateUI) {
        foreach ($name in 'Status','Notes','Bar','UpdateButton','CloseButton') { if (-not $dialog.FindName($name)) { throw "Missing update dialog control: $name" } }
        foreach ($name in 'UpdateButton','CloseButton','Bar') {
            $control = $dialog.FindName($name)
            if (-not $control.Style) { throw "Missing shared theme: $name" }
            [void]$control.ApplyTemplate()
        }
        'Updater dialog validation passed.'; return
    }
    $dialog.Owner = $Owner
    $script:DialogState = @{ Window=$dialog; Version=$CurrentVersion; Update=$null; Result=$null; Worker=$null; Handle=$null; TokenSource=$null; Stage=''; Progress=[hashtable]::Synchronized(@{Bytes=[long]0}); Timer=(New-Object Windows.Threading.DispatcherTimer) }
    $s = $script:DialogState
    foreach ($name in 'Status','Notes','Bar','UpdateButton','CloseButton') { $s[$name] = $dialog.FindName($name) }
    $s.Notes.Text = "Installed version: $CurrentVersion`r`n`r`nUpdate source: github.com/Whitepumpkin24/Cortex"
    $s.Timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $s.Timer.Add_Tick({
        $s = $script:DialogState
        if ($s.Stage -eq 'download' -and $s.Update) {
            $s.Bar.Value = [math]::Min(99,100.0 * $s.Progress['Bytes'] / $s.Update.Size)
            $s.Status.Text = 'Downloading: {0:N1} / {1:N1} MiB' -f ($s.Progress['Bytes']/1MB),($s.Update.Size/1MB)
        }
        if (-not $s.Handle.IsCompleted) { return }
        $s.Timer.Stop(); $s.Bar.IsIndeterminate = $false
        try {
            $result = @($s.Worker.EndInvoke($s.Handle))
            if ($s.TokenSource.IsCancellationRequested) { throw 'Update cancelled or timed out.' }
            if ($s.Stage -eq 'check') {
                if ($result.Count -eq 0 -or -not $result[0]) { $s.Status.Text = "Cortex $($s.Version) is up to date." }
                else {
                    $s.Update = $result[0]
                    $s.Status.Text = "Version $($s.Update.Version) is available."
                    $s.Notes.Text = "Installed: $($s.Version)`r`nLatest: $($s.Update.Version)`r`nSize: $([math]::Round($s.Update.Size/1MB,1)) MiB`r`n`r`n$($s.Update.Notes)`r`n`r`nThe installer will open normally after verification. Unsigned installers require your additional confirmation."
                    $s.UpdateButton.IsEnabled = $true
                }
            } else {
                if ($result.Count -ne 1) { throw 'No verified installer was returned.' }
                $s.Result = $result[0]; $s.Bar.Value = 100; $s.Status.Text = 'Installer downloaded and verified.'
            }
        } catch { $s.Status.Text = if ($s.TokenSource.IsCancellationRequested) { 'Update check or download cancelled/timed out.' } else { 'Update unavailable: ' + $_.Exception.Message }; $s.Result = $null }
        finally { $s.Worker.Dispose(); $s.TokenSource.Dispose(); $s.Worker=$null; $s.Handle=$null; $s.TokenSource=$null; $s.CloseButton.Content='Close' }
        if ($s.Result) {
            $confirmation = if ($s.Result.Signature -eq 'NotSigned') {
                [Windows.MessageBox]::Show($s.Window,'The installer matches the SHA-256 digest published by GitHub, but is not digitally signed. Continue only if you trust this repository. Close Cortex and open the installer?','Confirm unsigned update','YesNo','Warning')
            } else { [Windows.MessageBox]::Show($s.Window,'The installer has passed verification. Close Cortex and open the installer?','Confirm update','YesNo','Question') }
            if ($confirmation -eq 'Yes') { $s.Window.Close() } else { $s.Result=$null; $s.Status.Text='Installation declined. The downloaded installer is retained in the local Updates folder.' }
        }
    })
    $s.UpdateButton.Add_Click({ Start-UpdateOperation 'download' })
    $s.CloseButton.Add_Click({ if ($script:DialogState.Worker) { $script:DialogState.TokenSource.Cancel(); $script:DialogState.Status.Text='Cancelling...' } else { $script:DialogState.Window.Close() } })
    $dialog.Add_Closing({ param($sender,$e) if ($script:DialogState.Worker) { $e.Cancel=$true; $script:DialogState.TokenSource.Cancel() } })
    Start-UpdateOperation 'check'
    [void]$dialog.ShowDialog()
    $result = $script:DialogState.Result; $script:DialogState = $null
    return $result
}

Export-ModuleMember -Function Get-CortexUpdate,Receive-CortexUpdate,Test-CortexInstaller,Test-CortexUpdater,Show-CortexUpdater
