; Inno Setup script for SwiftBrokerWinArmRust (Windows ARM64)
; Build via: iscc /DMyAppVersion=1.0.2 SwiftBrokerWinArmRust.iss

#ifndef MyAppVersion
  #define MyAppVersion "1.0.2"
#endif

#ifndef MyDistDir
  #define MyDistDir "..\dist"
#endif

#ifndef MyExePath
  #define MyExePath "..\target\aarch64-pc-windows-msvc\release\SwiftBrokerWinArmRust.exe"
#endif

#ifndef MyIconPath
  #define MyIconPath "..\app.ico"
#endif

#define MyAppName "Swift ARM64 Mic Broker (Rust)"
#define MyAppExeName "SwiftBrokerWinArmRust.exe"
#define MyAppPublisher "Hebjag / ARM64MicBroker"
#define MyAppURL "https://github.com/Hebjag/ARM64MicBroker"

[Setup]
AppId={{8E92D6F4-4B7A-4C1D-9F3B-2A8E61D4C901}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}/releases
DefaultDirName={localappdata}\Programs\SwiftBrokerWinArmRust
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#MyDistDir}
OutputBaseFilename=SwiftBroker-Win-ARM64-Rust-v{#MyAppVersion}-Installer
SetupIconFile={#MyIconPath}
UninstallDisplayIcon={app}\app.ico
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=arm64compatible
ArchitecturesInstallIn64BitMode=arm64compatible
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "startup"; Description: "Start automatically when I sign in to Windows"; GroupDescription: "Startup:"

[Files]
Source: "{#MyExePath}"; DestDir: "{app}"; DestName: "{#MyAppExeName}"; Flags: ignoreversion
Source: "{#MyIconPath}"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\app.ico"; Comment: "Native Windows ARM64 Rust Mic Broker (http://127.0.0.1:5000)"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\app.ico"; Tasks: desktopicon; Comment: "Native Windows ARM64 Rust Mic Broker (http://127.0.0.1:5000)"
Name: "{userstartup}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\app.ico"; Tasks: startup; Comment: "Native Windows ARM64 Rust Mic Broker (http://127.0.0.1:5000)"

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[Code]
procedure StopRunningApp();
var
  ResultCode: Integer;
begin
  Exec('taskkill.exe', '/F /IM {#MyAppExeName}', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopRunningApp();
  Result := '';
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
    StopRunningApp();
end;
