; Tally Backup - Windows installer (Inno Setup 6)
;
; Build with tools/build-installer.py, which rebuilds Tally-Backup.ps1, reads
; the version from src/00-entry.ps1 and passes it as /DAppVersion=<version>.
; The installer is per-user (no elevation) and installs to the same folder the
; old ps1 launcher used: %LOCALAPPDATA%\Programs\Tally Backup.

#ifndef AppVersion
  #error AppVersion is not defined. Build with tools/build-installer.py (or pass /DAppVersion=1.0.0 to ISCC).
#endif

#define AppName "Tally Backup"
#define AppPublisher "Langhar"

[Setup]
AppId={{2647C931-FC77-49D8-B937-41A02F039F5D}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={localappdata}\Programs\Tally Backup
DisableDirPage=auto
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=..\dist
OutputBaseFilename=Tally-Backup-Setup-{#AppVersion}
SetupIconFile=..\assets\tally-backup.ico
UninstallDisplayIcon={app}\assets\tally-backup.ico
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[InstallDelete]
; A leftover result from an older run would be stale after the upgrade.
Type: files; Name: "{app}\sync-tally-backups.result.json"
; Replace the runtime asset folder cleanly so files dropped from the allowlist
; do not linger. Settings, logs, state and the hash cache live in {app} itself
; and are preserved.
Type: filesandordirs; Name: "{app}\assets"

[Files]
Source: "..\Tally-Backup.ps1"; DestDir: "{app}"
Source: "..\assets\tally-backup.ico"; DestDir: "{app}\assets"
Source: "..\assets\brand-mark.png"; DestDir: "{app}\assets"
Source: "..\assets\tray\tray-error.ico"; DestDir: "{app}\assets\tray"
Source: "..\assets\tray\tray-idle.ico"; DestDir: "{app}\assets\tray"
Source: "..\assets\tray\tray-ok.ico"; DestDir: "{app}\assets\tray"
Source: "..\assets\tray\tray-paused.ico"; DestDir: "{app}\assets\tray"
Source: "..\assets\tray\tray-running.ico"; DestDir: "{app}\assets\tray"
Source: "..\assets\fonts\NexaTextPro-Regular.ttf"; DestDir: "{app}\assets\fonts"
Source: "..\assets\fonts\NexaTextPro-Bold.ttf"; DestDir: "{app}\assets\fonts"
Source: "sync-tally-backups.config.json"; DestDir: "{app}"; Flags: onlyifdoesntexist uninsneveruninstall
Source: "stop-tray.ps1"; DestDir: "{app}\installer"
Source: "stop-tray.ps1"; DestDir: "{tmp}"; Flags: dontcopy

[Icons]
Name: "{userprograms}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"
Name: "{userdesktop}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"; Tasks: desktopicon

[Run]
Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent runhidden; Check: ShouldOfferLaunch

[Code]
var
  TrayWasRunning: Boolean;
  DeleteAppData: Boolean;

function PowerShellExe: String;
begin
  Result := ExpandConstant('{win}\System32\WindowsPowerShell\v1.0\powershell.exe');
end;

function RunPowerShellFile(const ScriptPath: String; var ResultCode: Integer): Boolean;
begin
  Result := Exec(PowerShellExe, '-NoProfile -ExecutionPolicy Bypass -File "' + ScriptPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function StartTray: Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(PowerShellExe, '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + ExpandConstant('{app}\Tally-Backup.ps1') + '" -Tray', ExpandConstant('{app}'), SW_HIDE, ewNoWait, ResultCode);
end;

function ShouldOfferLaunch: Boolean;
begin
  Result := not TrayWasRunning;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
  HelperPath: String;
begin
  Result := '';
  NeedsRestart := False;
  TrayWasRunning := False;
  if FileExists(ExpandConstant('{app}\Tally-Backup.ps1')) then
  begin
    ExtractTemporaryFile('stop-tray.ps1');
    HelperPath := ExpandConstant('{tmp}\stop-tray.ps1');
    if not RunPowerShellFile(HelperPath, ResultCode) then
    begin
      Result := 'Could not run the helper that stops a running Tally Backup. Close Tally Backup from the notification area and run the installer again.';
      Exit;
    end;
    if ResultCode = 10 then
      TrayWasRunning := True
    else if ResultCode <> 0 then
    begin
      Result := 'Tally Backup is still running. Right-click its icon in the notification area, choose Exit, then run the installer again.';
      Exit;
    end;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssDone) and TrayWasRunning then
    StartTray;
end;

function InitializeUninstall: Boolean;
var
  ResultCode: Integer;
  HelperPath: String;
begin
  Result := True;
  RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'LangharTallyBackup');
  HelperPath := ExpandConstant('{app}\installer\stop-tray.ps1');
  if not FileExists(HelperPath) then
    Exit;
  if not RunPowerShellFile(HelperPath, ResultCode) or ((ResultCode <> 0) and (ResultCode <> 10)) then
  begin
    if not UninstallSilent then
      MsgBox('Tally Backup is still running. Right-click its icon in the notification area, choose Exit, then run the uninstaller again.', mbError, MB_OK);
    Result := False;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
  begin
    if UninstallSilent then
      DeleteAppData := True
    else
      DeleteAppData := MsgBox('Also delete Tally Backup settings, logs and sync state?' + #13#10 + #13#10 + 'Backup folders on disk and objects in Google Cloud Storage are not affected.', mbConfirmation, MB_YESNO) = IDYES;
  end
  else if CurUninstallStep = usPostUninstall then
  begin
    if DeleteAppData then
      DelTree(ExpandConstant('{app}'), True, True, True);
  end;
end;
