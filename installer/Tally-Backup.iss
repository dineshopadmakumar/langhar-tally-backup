; Tally Backup - Windows installer (Inno Setup 6)
;
; Build with tools/build-installer.py, which rebuilds Tally-Backup.ps1 and
; passes the release tag version (or, for local builds, the nearest v* git tag
; with $script:AppVersion in src/00-entry.ps1 as fallback) as /DAppVersion.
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

; Old-version file cleanup is done in [Code] (CurStepChanged = ssInstall) so
; user data can be preserved and the previous version can be backed up and
; restored if installation fails.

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

[Icons]
Name: "{userprograms}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"
Name: "{userdesktop}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"; Tasks: desktopicon

[Run]
Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent runhidden; Check: ShouldOfferLaunch

[Code]
var
  TrayWasRunning: Boolean;
  DeleteAppData: Boolean;
  InstallCompleted: Boolean;
  UpgradeBackupDir: String;

function PowerShellExe: String;
begin
  Result := ExpandConstant('{win}\System32\WindowsPowerShell\v1.0\powershell.exe');
end;

function OpenMutexW(dwDesiredAccess: Cardinal; bInheritHandle: Boolean; lpName: String): Cardinal;
  external 'OpenMutexW@kernel32.dll stdcall';
function OpenEventW(dwDesiredAccess: Cardinal; bInheritHandle: Boolean; lpName: String): Cardinal;
  external 'OpenEventW@kernel32.dll stdcall';
function CreateEventW(lpEventAttributes: Cardinal; bManualReset: Boolean; bInitialState: Boolean; lpName: String): Cardinal;
  external 'CreateEventW@kernel32.dll stdcall';
function SetEvent(hEvent: Cardinal): Boolean;
  external 'SetEvent@kernel32.dll stdcall';
function WaitForSingleObject(hHandle: Cardinal; dwMilliseconds: Cardinal): Cardinal;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(hObject: Cardinal): Boolean;
  external 'CloseHandle@kernel32.dll stdcall';

function StopTrayProcess(var Stopped: Boolean): Boolean;
var
  MutexHandle, EventHandle, WaitResult: Cardinal;
begin
  Stopped := False;
  Result := True;
  { Open the tray's single-instance mutex. If it is absent, no tray is running. }
  MutexHandle := OpenMutexW($00100000, False, 'Local\LangharTallyBackupTray');
  if MutexHandle = 0 then
    Exit;

  { Signal the same restart event the tray watches, then wait for the tray to exit. }
  EventHandle := OpenEventW($0002, False, 'Local\LangharTallyBackupTrayRestart');
  if EventHandle = 0 then
    EventHandle := CreateEventW(0, False, False, 'Local\LangharTallyBackupTrayRestart');
  if EventHandle <> 0 then
  begin
    SetEvent(EventHandle);
    CloseHandle(EventHandle);
  end;

  WaitResult := WaitForSingleObject(MutexHandle, 15000);
  CloseHandle(MutexHandle);
  if (WaitResult = 0) or (WaitResult = $00000080) then
  begin
    Stopped := True;
    Result := True;
  end
  else
    Result := False;
end;

function ExtractConfigPath(const Command: String): String;
var
  LoweredCommand, Rest: String;
  Index, StartIndex, EndIndex: Integer;
begin
  Result := '';
  LoweredCommand := LowerCase(Command);
  Index := Pos('-configpath', LoweredCommand);
  if Index = 0 then
    Exit;
  Rest := Copy(Command, Index + Length('-configpath'), Length(Command));
  StartIndex := 1;
  while (StartIndex <= Length(Rest)) and (Copy(Rest, StartIndex, 1) <= ' ') do
    StartIndex := StartIndex + 1;
  if StartIndex > Length(Rest) then
    Exit;
  if Copy(Rest, StartIndex, 1) = '"' then
  begin
    StartIndex := StartIndex + 1;
    EndIndex := Pos('"', Copy(Rest, StartIndex, Length(Rest)));
    if EndIndex = 0 then
      Result := Copy(Rest, StartIndex, Length(Rest))
    else
      Result := Copy(Rest, StartIndex, EndIndex - 1);
  end
  else
  begin
    EndIndex := StartIndex;
    while (EndIndex <= Length(Rest)) and (Copy(Rest, EndIndex, 1) > ' ') do
      EndIndex := EndIndex + 1;
    Result := Copy(Rest, StartIndex, EndIndex - StartIndex);
  end;
end;

function QuoteArgument(const Value: String): String;
begin
  if Value = '' then
    Result := '""'
  else if (Pos(' ', Value) > 0) or (Pos('"', Value) > 0) or (Pos(#9, Value) > 0) then
    Result := '"' + Value + '"'
  else
    Result := Value;
end;

function ResolveStartupConfigPath: String;
var
  ExistingValue, ExistingPath: String;
begin
  Result := ExpandConstant('{app}\sync-tally-backups.config.json');
  ExistingValue := '';
  if RegQueryStringValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'LangharTallyBackup', ExistingValue) then
  begin
    ExistingPath := ExtractConfigPath(ExistingValue);
    if ExistingPath <> '' then
      Result := ExistingPath;
  end;
end;

function ReadStartWithWindows(const ConfigPath: String): Boolean;
var
  ConfigText: AnsiString;
  Rest: String;
  Index: Integer;
begin
  Result := True;
  if not FileExists(ConfigPath) then
    Exit;
  if not LoadStringFromFile(ConfigPath, ConfigText) then
    Exit;
  Rest := Utf8Decode(ConfigText);
  Index := Pos('"StartWithWindows"', Rest);
  if Index = 0 then
    Exit;
  Rest := Copy(Rest, Index + Length('"StartWithWindows"'), Length(Rest));
  while (Length(Rest) > 0) and (Copy(Rest, 1, 1) <= ' ') do
    Rest := Copy(Rest, 2, Length(Rest));
  if (Length(Rest) > 0) and (Copy(Rest, 1, 1) = ':') then
    Rest := Copy(Rest, 2, Length(Rest));
  while (Length(Rest) > 0) and (Copy(Rest, 1, 1) <= ' ') do
    Rest := Copy(Rest, 2, Length(Rest));
  if Copy(LowerCase(Rest), 1, 5) = 'false' then
    Result := False;
end;

function StartTray: Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(PowerShellExe, '-NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File "' + ExpandConstant('{app}\Tally-Backup.ps1') + '" -Tray', ExpandConstant('{app}'), SW_HIDE, ewNoWait, ResultCode);
end;

function ShouldOfferLaunch: Boolean;
begin
  Result := not TrayWasRunning;
end;

function IsPreservedUserDataFile(const FileName: String): Boolean;
var
  LowerName: String;
  NameLength: Integer;
begin
  LowerName := LowerCase(FileName);
  NameLength := Length(LowerName);
  Result := (LowerName = 'sync-tally-backups.log') or
            (LowerName = 'sync-tally-backups.log.old');
  if (not Result) and (NameLength > 13) and (Copy(LowerName, NameLength - 12, 13) = '.json.corrupt') then
    Result := True;
  if (not Result) and (NameLength > 5) and (Copy(LowerName, NameLength - 4, 5) = '.json') then
  begin
    Result := (LowerName <> 'sync-tally-backups.result.json') and
              (LowerName <> 'sync-tally-backups.update.json');
  end;
end;

procedure PrepareUpgradeBackup;
var
  AppDir, BackupDir, OldAssets, OldInstaller: String;
begin
  UpgradeBackupDir := '';
  AppDir := ExpandConstant('{app}');
  if not DirExists(AppDir) then
    Exit;
  BackupDir := AppDir + '\' + '.upgrade-backup';
  if DirExists(BackupDir) then
    DelTree(BackupDir, True, True, True);
  if not ForceDirectories(BackupDir) then
    Exit;
  UpgradeBackupDir := BackupDir;

  if FileExists(AppDir + '\Tally-Backup.ps1') then
    FileCopy(AppDir + '\Tally-Backup.ps1', BackupDir + '\Tally-Backup.ps1', False);

  OldAssets := AppDir + '\assets';
  if DirExists(OldAssets) then
    RenameFile(OldAssets, BackupDir + '\assets');

  OldInstaller := AppDir + '\installer';
  if DirExists(OldInstaller) then
    RenameFile(OldInstaller, BackupDir + '\installer');
end;

procedure CleanOldVersionFiles;
var
  AppDir, EntryPath, LowerName, ToDelete: String;
  FindRec: TFindRec;
  Deleted: Boolean;
begin
  AppDir := ExpandConstant('{app}');
  if not DirExists(AppDir) then
    Exit;
  repeat
    ToDelete := '';
    if FindFirst(AppDir + '\*', FindRec) then
    begin
      repeat
        if (FindRec.Name <> '.') and (FindRec.Name <> '..') and (ToDelete = '') then
        begin
          LowerName := LowerCase(FindRec.Name);
          if (LowerName <> '.upgrade-backup') and
             (not IsPreservedUserDataFile(FindRec.Name)) and
             (Copy(LowerName, 1, 5) <> 'unins') then
            ToDelete := FindRec.Name;
        end;
      until not FindNext(FindRec);
      FindClose(FindRec);
    end;
    if ToDelete <> '' then
    begin
      EntryPath := AppDir + '\' + ToDelete;
      if DirExists(EntryPath) then
        Deleted := DelTree(EntryPath, True, True, True)
      else
        Deleted := DeleteFile(EntryPath);
      if not Deleted then
        Exit;
    end;
  until ToDelete = '';
end;

procedure RestoreUpgradeBackup;
var
  AppDir, BackupDir, ScriptPath, AssetsPath: String;
begin
  if UpgradeBackupDir = '' then
    Exit;
  BackupDir := UpgradeBackupDir;
  if not DirExists(BackupDir) then
    Exit;
  AppDir := ExpandConstant('{app}');
  ScriptPath := AppDir + '\Tally-Backup.ps1';
  AssetsPath := AppDir + '\assets';

  if FileExists(BackupDir + '\Tally-Backup.ps1') then
  begin
    if FileExists(ScriptPath) then
      DeleteFile(ScriptPath);
    FileCopy(BackupDir + '\Tally-Backup.ps1', ScriptPath, False);
  end;
  if DirExists(BackupDir + '\assets') then
  begin
    if DirExists(AssetsPath) then
      DelTree(AssetsPath, True, True, True);
    if not RenameFile(BackupDir + '\assets', AssetsPath) then
      Exit;
  end;
  if DirExists(BackupDir + '\installer') then
  begin
    if DirExists(AppDir + '\installer') then
      DelTree(AppDir + '\installer', True, True, True);
    if not RenameFile(BackupDir + '\installer', AppDir + '\installer') then
      Exit;
  end;
  if DirExists(BackupDir) then
    DelTree(BackupDir, True, True, True);
end;

procedure DeleteUpgradeBackup;
begin
  if UpgradeBackupDir = '' then
    Exit;
  if DirExists(UpgradeBackupDir) then
    DelTree(UpgradeBackupDir, True, True, True);
end;

procedure ApplyStartupRegistration;
var
  ConfigPath, Command: String;
begin
  ConfigPath := ResolveStartupConfigPath;
  if ReadStartWithWindows(ConfigPath) then
  begin
    Command := '"' + PowerShellExe + '" -NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File "' +
      ExpandConstant('{app}\Tally-Backup.ps1') + '" -Tray -ConfigPath ' + QuoteArgument(ConfigPath);
    RegWriteStringValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'LangharTallyBackup', Command);
  end
  else
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'LangharTallyBackup');
end;

function StopTrayForUninstall(var Stopped: Boolean): Boolean;
begin
  Result := StopTrayProcess(Stopped);
end;

procedure WriteUpdateMarker(const Installed: Boolean; const ErrorText: String);
var
  MarkerPath, Version, Body: String;
begin
  try
    MarkerPath := ExpandConstant('{app}\sync-tally-backups.update.json');
    Version := ExpandConstant('{#AppVersion}');
    Body := '{"Version":"' + Version + '","PreviousVersion":"","Installed":';
    if Installed then
      Body := Body + 'true'
    else
      Body := Body + 'false';
    Body := Body + ',"ExitCode":0,"Error":"' + ErrorText + '","TimestampUtc":"' +
      GetDateTimeString('yyyy-mm-dd"T"hh:nn:ss"Z"', '-', ':') + '"}';
    SaveStringToFile(MarkerPath, Body, False);
  except
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  TrayStopped: Boolean;
begin
  Result := '';
  NeedsRestart := False;
  TrayWasRunning := False;
  if not StopTrayProcess(TrayStopped) then
  begin
    Result := 'Tally Backup is still running. Right-click its icon in the notification area, choose Exit, then run the installer again.';
    Exit;
  end;
  TrayWasRunning := TrayStopped;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then
  begin
    InstallCompleted := False;
    PrepareUpgradeBackup;
    CleanOldVersionFiles;
  end
  else if CurStep = ssPostInstall then
  begin
    ApplyStartupRegistration;
  end
  else if CurStep = ssDone then
  begin
    InstallCompleted := True;
    DeleteUpgradeBackup;
    if TrayWasRunning then
    begin
      WriteUpdateMarker(True, '');
      StartTray;
    end;
  end;
end;

procedure DeinitializeSetup;
begin
  if not InstallCompleted then
  begin
    RestoreUpgradeBackup;
    if TrayWasRunning then
    begin
      WriteUpdateMarker(False, 'The installer did not complete.');
      StartTray;
    end;
  end;
end;

function InitializeUninstall: Boolean;
var
  TrayStopped: Boolean;
begin
  Result := True;
  if not StopTrayForUninstall(TrayStopped) then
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
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'LangharTallyBackup');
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
