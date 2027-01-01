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
Source: "stop-tray.ps1"; DestDir: "{app}\installer"
Source: "stop-tray.ps1"; DestDir: "{tmp}"; Flags: dontcopy
Source: "startup-registration.ps1"; DestDir: "{tmp}"; Flags: dontcopy

[Icons]
Name: "{userprograms}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"
Name: "{userdesktop}\Tally Backup"; Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; IconFilename: "{app}\assets\tally-backup.ico"; Comment: "Start Tally Backup in the notification area"; Tasks: desktopicon

[Run]
Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\Tally-Backup.ps1"" -Tray"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent runhidden; Check: ShouldOfferLaunch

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

function RunPowerShellFile(const ScriptPath: String; var ResultCode: Integer): Boolean;
begin
  Result := Exec(PowerShellExe, '-NoProfile -ExecutionPolicy Bypass -File "' + ScriptPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function RunPowerShellScript(const ScriptPath, ExtraArgs: String; var ResultCode: Integer): Boolean;
var
  Args: String;
begin
  Args := '-NoProfile -ExecutionPolicy Bypass -File "' + ScriptPath + '"';
  if ExtraArgs <> '' then
    Args := Args + ' ' + ExtraArgs;
  Result := Exec(PowerShellExe, Args, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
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
  HelperPath: String;
  ExtraArgs: String;
  ResultCode: Integer;
begin
  ExtractTemporaryFile('startup-registration.ps1');
  HelperPath := ExpandConstant('{tmp}\startup-registration.ps1');
  if FileExists(HelperPath) then
  begin
    ExtraArgs := '-InstallDir "' + ExpandConstant('{app}') + '"';
    RunPowerShellScript(HelperPath, ExtraArgs, ResultCode);
  end;
end;

function GetFallbackStopTrayEncoded: String;
begin
  Result := '';
  Result := Result + 'JABFAHIAcgBvAHIAQQBjAHQAaQBvAG4AUAByAGUAZgBlAHIAZQBuAGMAZQAgAD0AIAAiAFMAdABvAHAAIgAKACQAbQB1AHQAZQB4';
  Result := Result + 'AE4AYQBtAGUAIAA9ACAAIgBMAG8AYwBhAGwAXABMAGEAbgBnAGgAYQByAFQAYQBsAGwAeQBCAGEAYwBrAHUAcABUAHIAYQB5ACIA';
  Result := Result + 'CgAkAGUAdgBlAG4AdABOAGEAbQBlACAAPQAgACIATABvAGMAYQBsAFwATABhAG4AZwBoAGEAcgBUAGEAbABsAHkAQgBhAGMAawB1';
  Result := Result + 'AHAAVAByAGEAeQBSAGUAcwB0AGEAcgB0ACIACgBmAHUAbgBjAHQAaQBvAG4AIABUAGUAcwB0AC0AVAByAGEAeQBPAHAAZQBuACAA';
  Result := Result + 'ewAKACAAIAAkAG0AIAA9ACAAJABuAHUAbABsAAoAIAAgAHQAcgB5ACAAewAKACAAIAAgACAAJABtACAAPQAgAFsAUwB5AHMAdABl';
  Result := Result + 'AG0ALgBUAGgAcgBlAGEAZABpAG4AZwAuAE0AdQB0AGUAeABdADoAOgBPAHAAZQBuAEUAeABpAHMAdABpAG4AZwAoACQAbQB1AHQA';
  Result := Result + 'ZQB4AE4AYQBtAGUAKQAKACAAIAAgACAAcgBlAHQAdQByAG4AIAAkAHQAcgB1AGUACgAgACAAfQAKACAAIABjAGEAdABjAGgAIABb';
  Result := Result + 'AFMAeQBzAHQAZQBtAC4AVABoAHIAZQBhAGQAaQBuAGcALgBXAGEAaQB0AEgAYQBuAGQAbABlAEMAYQBuAG4AbwB0AEIAZQBPAHAA';
  Result := Result + 'ZQBuAGUAZABFAHgAYwBlAHAAdABpAG8AbgBdACAAewAgAHIAZQB0AHUAcgBuACAAJABmAGEAbABzAGUAIAB9AAoAIAAgAGMAYQB0';
  Result := Result + 'AGMAaAAgAHsAIAByAGUAdAB1AHIAbgAgACQAdAByAHUAZQAgAH0ACgAgACAAZgBpAG4AYQBsAGwAeQAgAHsAIABpAGYAIAAoACQA';
  Result := Result + 'bQApACAAewAgACQAbQAuAEQAaQBzAHAAbwBzAGUAKAApACAAfQAgAH0ACgB9AAoAaQBmACAAKAAtAG4AbwB0ACAAKABUAGUAcwB0';
  Result := Result + 'AC0AVAByAGEAeQBPAHAAZQBuACkAKQAgAHsAIABlAHgAaQB0ACAAMAAgAH0ACgAkAHMAaQBnAG4AYQBsACAAPQAgACQAbgB1AGwA';
  Result := Result + 'bAAKAHQAcgB5ACAAewAKACAAIAAkAGMAcgBlAGEAdABlAGQATgBlAHcAIAA9ACAAJABmAGEAbABzAGUACgAgACAAdAByAHkAIAB7';
  Result := Result + 'ACAAJABzAGkAZwBuAGEAbAAgAD0AIABbAFMAeQBzAHQAZQBtAC4AVABoAHIAZQBhAGQAaQBuAGcALgBFAHYAZQBuAHQAVwBhAGkA';
  Result := Result + 'dABIAGEAbgBkAGwAZQBdADoAOgBPAHAAZQBuAEUAeABpAHMAdABpAG4AZwAoACQAZQB2AGUAbgB0AE4AYQBtAGUAKQAgAH0ACgAg';
  Result := Result + 'ACAAYwBhAHQAYwBoACAAewAgACQAcwBpAGcAbgBhAGwAIAA9ACAAWwBTAHkAcwB0AGUAbQAuAFQAaAByAGUAYQBkAGkAbgBnAC4A';
  Result := Result + 'RQB2AGUAbgB0AFcAYQBpAHQASABhAG4AZABsAGUAXQA6ADoAbgBlAHcAKAAkAGYAYQBsAHMAZQAsACAAWwBTAHkAcwB0AGUAbQAu';
  Result := Result + 'AFQAaAByAGUAYQBkAGkAbgBnAC4ARQB2AGUAbgB0AFIAZQBzAGUAdABNAG8AZABlAF0AOgA6AEEAdQB0AG8AUgBlAHMAZQB0ACwA';
  Result := Result + 'IAAkAGUAdgBlAG4AdABOAGEAbQBlACwAIABbAHIAZQBmAF0AJABjAHIAZQBhAHQAZQBkAE4AZQB3ACkAIAB9AAoAIAAgAFsAdgBv';
  Result := Result + 'AGkAZABdACQAcwBpAGcAbgBhAGwALgBTAGUAdAAoACkACgB9AAoAYwBhAHQAYwBoACAAewAgAH0ACgBmAGkAbgBhAGwAbAB5ACAA';
  Result := Result + 'ewAgAGkAZgAgACgAJABzAGkAZwBuAGEAbAApACAAewAgACQAcwBpAGcAbgBhAGwALgBEAGkAcwBwAG8AcwBlACgAKQAgAH0AIAB9';
  Result := Result + 'AAoAJABkAGUAYQBkAGwAaQBuAGUAIAA9ACAAKABHAGUAdAAtAEQAYQB0AGUAKQAuAEEAZABkAFMAZQBjAG8AbgBkAHMAKAAxADUA';
  Result := Result + 'KQAKAHcAaABpAGwAZQAgACgAKABHAGUAdAAtAEQAYQB0AGUAKQAgAC0AbAB0ACAAJABkAGUAYQBkAGwAaQBuAGUAKQAgAHsACgAg';
  Result := Result + 'ACAAaQBmACAAKAAtAG4AbwB0ACAAKABUAGUAcwB0AC0AVAByAGEAeQBPAHAAZQBuACkAKQAgAHsAIABlAHgAaQB0ACAAMQAwACAA';
  Result := Result + 'fQAKACAAIABTAHQAYQByAHQALQBTAGwAZQBlAHAAIAAtAE0AaQBsAGwAaQBzAGUAYwBvAG4AZABzACAAMgAwADAACgB9AAoAaQBm';
  Result := Result + 'ACAAKAAtAG4AbwB0ACAAKABUAGUAcwB0AC0AVAByAGEAeQBPAHAAZQBuACkAKQAgAHsAIABlAHgAaQB0ACAAMQAwACAAfQAKAGUA';
  Result := Result + 'eABpAHQAIAAxAAoA';
end;

function StopTrayForUninstall(var ResultCode: Integer): Boolean;
var
  HelperPath: String;
begin
  HelperPath := ExpandConstant('{app}\installer\stop-tray.ps1');
  if FileExists(HelperPath) then
    Result := RunPowerShellScript(HelperPath, '', ResultCode)
  else
    Result := Exec(PowerShellExe, '-NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + GetFallbackStopTrayEncoded, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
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
      StartTray;
  end;
end;

procedure DeinitializeSetup;
begin
  if not InstallCompleted then
  begin
    RestoreUpgradeBackup;
    if TrayWasRunning then
      StartTray;
  end;
end;

function InitializeUninstall: Boolean;
var
  ResultCode: Integer;
begin
  Result := True;
  if not StopTrayForUninstall(ResultCode) or ((ResultCode <> 0) and (ResultCode <> 10)) then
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
