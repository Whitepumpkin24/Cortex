; Cortex - Inno Setup 6 installer
; Compile from this folder with Inno Setup Compiler.

; --- Application metadata ---
#define MyAppName "Cortex"
#define MyAppVersion "1.2.2"
#define MyAppPublisher "Whitepumpkin24"
#define MyAppLauncher "Cortex.bat"
#define MyAppIcon "Cortex.ico"
#define MyTaskbarId "Whitepumpkin24.Cortex"

; --- Installer configuration ---
[Setup]
AppId={{ACCBE099-BE00-4687-935E-52D07A8A3607}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=admin
MinVersion=10.0
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=dist
OutputBaseFilename=Cortex-Setup-{#MyAppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName={#MyAppName}
SetupIconFile={#MyAppIcon}
UninstallDisplayIcon={app}\{#MyAppIcon}

; --- Installer language ---
[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

; --- Optional shortcuts ---
[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"; Flags: unchecked

; --- Application files (explicit allowlist) ---
[Files]
Source: "Cortex.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyAppLauncher}"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyAppIcon}"; DestDir: "{app}"; Flags: ignoreversion
Source: "Updater.psm1"; DestDir: "{app}"; Flags: ignoreversion

; --- Start menu and desktop shortcuts ---
[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppLauncher}"; WorkingDir: "{app}"; IconFilename: "{app}\{#MyAppIcon}"; AppUserModelID: "{#MyTaskbarId}"; Comment: "Launch Cortex endpoint diagnostics"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppLauncher}"; WorkingDir: "{app}"; IconFilename: "{app}\{#MyAppIcon}"; AppUserModelID: "{#MyTaskbarId}"; Tasks: desktopicon

; --- Optional first launch ---
[Run]
Filename: "{app}\{#MyAppLauncher}"; WorkingDir: "{app}"; Description: "Launch {#MyAppName}"; Flags: shellexec postinstall nowait skipifsilent runasoriginaluser unchecked

; Audit logs and exported reports are intentionally retained on uninstall.
