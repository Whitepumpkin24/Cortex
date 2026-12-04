# Cortex

<p align="center">
  <img src="Cortex.ico" alt="Cortex logo" width="64" />
</p>

Cortex is a lightweight Windows endpoint diagnostic and troubleshooting toolkit built with PowerShell and WPF. It brings commonly used IT support diagnostics together in a single dark-themed dashboard.

## Features

- Host and endpoint information, including hostname, domain, DNS, device model and serial number.
- Hardware and operating system details, including CPU, RAM, graphics and Windows version.
- Live system uptime and last boot time.
- Storage usage and Windows-reported physical drive health.
- Battery health report using the built-in Windows powercfg battery report for design capacity, full charge capacity, wear and cycle count. Live system charge, power status and estimated runtime are retrieved through the Windows power API, where available.
- Network adapter details, including IP addresses, MAC addresses, gateways, DNS and DHCP.
- Proxy configuration information.
- Built-in Ping, Traceroute, Test-NetConnection and NSLookup diagnostics.
- Local PowerShell command console with streamed output.
- Quick access to Task Manager, Resource Monitor, Reliability Monitor and Programs & Features.
- Timestamped TXT device information reports.
- Local audit logging with automatic size-based log rotation.
- Optional manual GitHub release checks with verified installer downloads.

## Requirements

- Windows 10 or Windows 11.
- Windows PowerShell 5.1 and built-in WPF components.
- Administrator access for the supplied launcher and operations that require elevation.

No additional third-party runtime or diagnostic utility is bundled or required.

## Installation

1. Download `Cortex-Setup-1.2.3.exe` from the repository's **Releases** page.
2. Run the installer and approve the Windows UAC prompt.
3. Launch Cortex from the Start menu or the optional desktop shortcut.

Alternatively, obtain `Cortex.ps1`, `Cortex.bat`, `Cortex.ico` and `Updater.psm1`, keep them in the same folder, and launch `Cortex.bat`. The launcher requests elevation and uses a process-specific PowerShell execution policy without permanently changing system policy. Organization-managed policies and application control may still restrict execution.

## Usage

- Use the dashboard to review endpoint information and open detailed system or adapter information.
- Select **Battery Health Report** under Endpoint Information for battery capacity, health and current power information. Cortex generates a temporary XML report and removes it after reading the installed-battery data.
- In **Network Diagnostics**, select a test, enter its target and any applicable optional fields, then select **Execute Test**.
- Use **Clear Result** to clear output or stop a running test.
- Select **Export Device Information (TXT)** to save a diagnostic snapshot to a location of your choice.

Example report filename: `DESKTOP-ABC123.2026-11-30.14-30-00.txt`.

## Updates

Use **Check for updates** in the title bar to check the public GitHub Releases API on demand. The updater accepts newer stable releases from `Whitepumpkin24/Cortex`, validates the exact installer filename, size and GitHub SHA-256 digest, and asks before opening the installer. Unsigned installers display an additional warning. No update request is made at startup. The GitHub digest verifies the downloaded release asset, but is not a substitute for a trusted publisher signature.

Installer downloads use asynchronous .NET streaming with a buffer of up to 4 MiB when the HTTP response provides a valid content length. Other responses use a size-bounded copy. The updater displays download progress, transfer speed, estimated time remaining and verification status; cancellation remains available throughout the transfer.

Enable **Include pre-releases** in the update dialog to also check experimental GitHub releases. This option is unchecked by default and rechecks the selected release channel when changed. Pre-releases must use the same numeric tag and installer naming convention as stable releases (for example, tag `v1.2.4` marked as a pre-release with `Cortex-Setup-1.2.4.exe` attached).

## Logs and privacy

Cortex stores execution audit logs locally in `%LOCALAPPDATA%\Cortex\cortex.log`. The active log rotates at 5 MB and retains up to three archived logs. Reports and logs may contain usernames, hostnames, serial numbers, network addresses and command information. Review them before sharing publicly; custom commands run with the application's current permissions.

Drive health is the basic status reported by Windows. For detailed SMART information or wear estimates, use a dedicated drive health utility separately.

## Build the installer

1. Install Inno Setup 6.3 or later.
2. Keep `Cortex.ps1`, `Cortex.bat`, `Cortex.ico`, `Updater.psm1` and `Cortex.iss` together in the same folder.
3. Open `Cortex.iss` in Inno Setup and compile it.
4. Retrieve `Cortex-Setup-1.2.3.exe` from the generated `dist` folder.

For future releases, keep the PowerShell and installer version numbers synchronized, publish a stable GitHub release tagged `vX.Y.Z`, and attach `Cortex-Setup-X.Y.Z.exe` with that exact name.

## Project files

| File | Description |
| --- | --- |
| `Cortex.ps1` | Application logic, WPF interface and diagnostic functions |
| `Cortex.bat` | Application launcher |
| `Cortex.ico` | Application and installer icon |
| `Cortex.iss` | Inno Setup installer configuration |
| `Updater.psm1` | Optional GitHub release updater |

## About

Developed by **Whitepumpkin24**, an IT Systems Specialist interested in scripting practical tools to improve everyday IT workflows, with the assistance of AI and self-learning.

Use Cortex responsibly on systems you are authorized to administer.
