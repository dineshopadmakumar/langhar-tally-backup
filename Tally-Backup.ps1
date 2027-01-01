<#
.SYNOPSIS
Runs the Tally Backup tray app that backs up Tally folders to Google Cloud Storage.

.DESCRIPTION
This script is the Tally Backup runtime: the notification-area tray app and settings
UI, and the Google Cloud Storage sync engine. It is installed by the Tally Backup
Windows installer (Tally-Backup-Setup-<version>.exe), which copies this script and the
runtime assets into %LOCALAPPDATA%\Programs\Tally Backup, creates the Start Menu
shortcut "Tally Backup", registers the app in Windows Settings > Apps, and can remove
everything again. To update, run the new installer; settings, logs, and sync state in
the install folder are preserved. There is no self-installing launcher mode.

Modes:
  Tray (default, -Tray)
    Shows the notification-area icon and settings dialog, runs scheduled syncs, shows
    failure notifications, tails the log, and manages startup registration. The menu
    and tooltip show the app version. While installed, the tray checks the GitHub
    releases of dineshopadmakumar/langhar-tally-backup every 6 hours; when a newer
    release with a Tally-Backup-Setup-<version>.exe asset exists, it downloads the
    installer, waits for running syncs to finish, closes the tray, runs the installer
    silently and restarts the tray. The tray menu has Check for updates... /
    Update to vX... for manual checks, and Settings has an 'Install new releases
    automatically' toggle (config AutoUpdate, default true). First-run Setup opens
    only when the installation is unconfigured: missing credentials on a configured
    install show an error state instead of blocking on Setup. A running sync can be cancelled from the menu, and a
    sync child that exceeds the 240-minute watchdog is terminated and reported as an
    error. A pending run (files still changing) is retried within two minutes instead
    of waiting the full sync interval.

  Sync (-Sync)
    Uploads a completed backup folder to GCS by mirroring the source folder structure
    into the bucket and renaming each uploaded file to a timestamped version name
    (for example FY 26-27/TDBK1800_100000-20261231-223500.001). Existing objects
    are never overwritten: files whose content (MD5) already exists in the bucket
    are skipped. No timestamped snapshot folders or completion markers are created.
    With -DeleteUploadedFiles (or config DeleteUploadedFiles, off by default), local
    files are permanently deleted after the upload completes (not moved to the Recycle
    Bin) and every file is verified present in Cloud Storage (uploaded in this run or
    matched by MD5 against an existing object).
    By default an unchanged local snapshot is re-verified against Cloud Storage every
    24 hours; pass -ForceRemoteVerify (or enable the VerifyRemoteEverySync config /
    Settings checkbox) to check the bucket on every sync and upload any objects that
    were removed outside the app. The tray's Run backup now action also forces this
    verification.
    Files that change during sync, files outside the source folder and files that
    cannot be deleted are kept and reported; empty subfolders are left in place. When
    the option is on, an empty source folder is an unchanged result (exit code 3)
    instead of an error, so the app keeps running after cleanup.
    Sync mode is also selected automatically when sync parameters are supplied
    without -Tray. When -ResultPath is
    supplied, a JSON result (Status, Message, SnapshotUri, FileCount, CompanyName,
    TimestampUtc) is written atomically. Exit codes: 0 = success or dry run, 1 = error,
    2 = pending (files still changing), 3 = unchanged (already uploaded), 4 = another
    sync is running.

Installation (Windows installer)
  Run Tally-Backup-Setup-<version>.exe (built with tools/build-installer.py from
  installer/Tally-Backup.iss; published on GitHub releases by pushing a v<version>
  tag, whose version is stamped into the release build automatically). The installer stops a running tray, installs the
  app files, creates the Start Menu shortcut, and starts the tray again. Installed
  copies update themselves from the latest GitHub release unless AutoUpdate is off.
  Uninstall it from Windows Settings > Apps ("Tally Backup"); the uninstaller stops the tray, removes the
  HKCU Run value "LangharTallyBackup", and asks whether to delete settings, logs and
  sync state. Backup folders on disk and objects in Cloud Storage are never touched.

Tray examples:
  .\Tally-Backup.ps1
  powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File .\Tally-Backup.ps1 -Tray

Sync CLI examples:
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json'
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json' -DryRun
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json' -DeleteUploadedFiles
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json' -ForceRemoteVerify
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Latest' -CompanyName 'Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json'
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme'

Company name resolution (Sync mode)
  The company name comes from -CompanyName and then the backup folder name. It is
  normalised to a lowercased, hyphenated segment (Acme & Co becomes acme-co) and is
  recorded in sync state, the result JSON and Cloud Logging labels. The bucket upload
  path mirrors the folder structure below the source path.

.NOTES
Requires Windows PowerShell 5.1 (or PowerShell 7) on Windows. Authenticates with Google
Cloud Application Default Credentials (ADC): pass -ServiceAccountJson (alias
-CredentialFile), set GOOGLE_APPLICATION_CREDENTIALS, run
'gcloud auth application-default login', or run on a Compute Engine instance with a
service account. The identity needs Storage Object Admin access to the bucket, plus
Logs Writer (roles/logging.logWriter) for Cloud Logging. The bucket must already exist.
When a credentials file is used, sync logs a warning (it does not fail) if accounts
other than the current user, SYSTEM or Administrators can read that file.

Settings are stored in sync-tally-backups.config.json next to this script (override with
-ConfigPath in tray mode). Logs use sync-tally-backups.log (rotated to
sync-tally-backups.log.old when it reaches 5 MB) and state uses
sync-tally-backups.state.json. Local MD5 hashes use
sync-tally-backups.hashcache.json next to the state file (override with
-HashCachePath). New configs default StartWithWindows to true, matching the installer's
fresh-install setup; clear the option in Settings to disable Windows startup.
The sync never deletes local backup files unless DeleteUploadedFiles is enabled in
Settings (or -DeleteUploadedFiles is passed on the command line). Files are deleted
only after a successful upload and after each file is confirmed in Cloud Storage
(uploaded in this run or matched by MD5 against an existing object). Deletion is
permanent (the Recycle Bin is not used). Folders are left in place.

Bucket layout inside the bucket (default gs://langhar-tally-backup):
  <backup-folder>/<name>-<yyyyMMdd-HHmmss>.<ext>  (every uploaded file gets the
                                   upload timestamp in its name, e.g.
                                   FY 26-27/TDBK1800_100000-20261231-223500.001)
  <backup-folder> is the folder structure below the source path (for example
  FY 26-27), or the source folder's own name when files sit directly in it.

Existing objects are never overwritten (uploads use ifGenerationMatch=0). Each sync
lists the target folder once, compares local MD5 with the remote md5Hash, skips files
whose content already exists under a base name or a timestamped (or legacy hashed)
version name, and uploads new content under a timestamped name
(e.g. TDBK1800_100000-20261231-223500.001) so existing objects are never replaced.
No timestamped snapshot folders or completion markers are created. If an upload fails
partway through, objects already written stay in place and are reused on the next run.
Once every 24 hours an unchanged snapshot is re-verified against a bucket listing, so
objects removed outside the app are uploaded again.

Local MD5 cache
  A JSON hash cache lives next to the sync state file (for example
  sync-tally-backups.hashcache.json) or at -HashCachePath. Each entry is keyed by
  relative path plus file length, last-write UTC ticks and creation UTC ticks, so
  unchanged files reuse their MD5 without being read again. Entries are rehashed
  after 30 days, when metadata changes, or when the cache is missing or corrupt.
  Upload responses seed the cache with the object's md5Hash, so the first sync
  does not add an extra full read of every uploaded file. Files that need a fresh
  hash (any file without a valid entry, including files new to the cache) are
  hashed by a small worker pool while remote objects are listed. Runs that find
  nothing to upload also fill missing cache entries, so a deleted or upgraded
  cache is warmed before the next changed sync. The cache file is only rewritten
  when an entry changed or stale keys were pruned. The cache is always stored
  outside the backup source folder and can be deleted safely.

Cloud logging
  When a project ID is available from the service account key, ADC quota_project_id,
  metadata server, or -GcpProjectId, each run writes structured entries to Cloud
  Logging log "tally-backup". jsonPayload.event values: sync_started, sync_completed
  (files uploaded), sync_unchanged, sync_pending, sync_dry_run,
  sync_skipped_already_running, sync_failed, and sync_log. Outcome entries include
  status, exit_code, duration_ms, company, source/destination and file counts.
  Entries carry host/company/run_id labels, UTC millisecond timestamps and an
  insertId. Warnings use severity WARNING; failures use severity ERROR. Create
  a log-based alert on:
    logName="projects/<PROJECT_ID>/logs/tally-backup" AND jsonPayload.event="sync_failed"
  or on severity>=ERROR. For a success heartbeat, alert on absence of a run with
  jsonPayload.status="success" OR jsonPayload.status="unchanged" (sync_completed
  alone only fires when files were actually uploaded). Configure -NoCloudLogging
  to disable Cloud Logging.
  Cloud logging is best-effort and runs off the completion path: the sync result
  is written before the optional Logging flush, which runs in a detached background
  worker capped at 20 seconds total (10s per Logging batch). A slow logging
  endpoint does not delay the result or tray feedback. Dry-run runs also report a
  sync_dry_run entry unless -NoCloudLogging is set.

Source layout
  This installed script is generated from the numbered sources in src\ by
  tools\build.py. Edit the files under src\ and rebuild (python3 tools/build.py);
  python3 tools/build.py --check verifies that Tally-Backup.ps1 matches them.
  Do not edit Tally-Backup.ps1 directly. The Windows installer is built from
  installer\Tally-Backup.iss by python3 tools/build-installer.py (requires Inno Setup 6).
#>

[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)]
    [string]$SourcePath = '',

    [string]$ConfigPath = '',

    [switch]$Tray,
    [switch]$Sync,

    [string]$BucketUri = 'gs://langhar-tally-backup',

    [Alias('CredentialFile')]
    [string]$ServiceAccountJson = '',

    [string]$CompanyName = '',

    [string]$GcpProjectId = '',

    [switch]$NoCloudLogging,

    [int]$StableMinutes = 5,

    [switch]$DryRun,

    [switch]$DeleteUploadedFiles,

    [switch]$ForceRemoteVerify,

    [string]$LogPath = '',

    [string]$StatePath = '',

    [string]$HashCachePath = '',

    [string]$ResultPath = '',

    # Internal: path to a serialized cloud-log job used by the detached flush worker.
    [string]$CloudLogFlushFile = ''
)

$ErrorActionPreference = 'Stop'

# Ensure outbound HTTPS requests use TLS 1.2+ (and TLS 1.3 when the runtime
# supports it) without dropping other protocol flags already configured.
try {
    $tlsProtocols = [Net.ServicePointManager]::SecurityProtocol
    $tls12Flags = $tlsProtocols -bor [Net.SecurityProtocolType]::Tls12
    $tlsFlags = $tls12Flags
    try {
        $tls13Value = [Net.SecurityProtocolType]'Tls13'
        if ($null -ne $tls13Value) {
            $tlsFlags = $tlsFlags -bor $tls13Value
        }
    }
    catch { }
    try {
        [Net.ServicePointManager]::SecurityProtocol = $tlsFlags
    }
    catch {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $tls12Flags
        }
        catch { }
    }
}
catch { }

$script:AppDir = $PSScriptRoot
if (-not $script:AppDir) {
    $script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$script:ScriptPath = $PSCommandPath
if (-not $script:ScriptPath) {
    $script:ScriptPath = Join-Path $script:AppDir 'Tally-Backup.ps1'
}
$script:AssetDir = Join-Path $script:AppDir 'assets'
$script:TrayAssetDir = Join-Path $script:AssetDir 'tray'
$script:AppIconPath = Join-Path $script:AssetDir 'tally-backup.ico'
$script:BrandMarkPath = Join-Path $script:AssetDir 'brand-mark.png'
$script:BrandFontRegularPath = Join-Path (Join-Path $script:AssetDir 'fonts') 'NexaTextPro-Regular.ttf'
$script:BrandFontBoldPath = Join-Path (Join-Path $script:AssetDir 'fonts') 'NexaTextPro-Bold.ttf'
$script:BrandFontCollection = $null
$script:BrandFontFamily = $null

if (-not $LogPath) {
    $LogPath = Join-Path $script:AppDir 'sync-tally-backups.log'
}
if (-not $StatePath) {
    $StatePath = Join-Path $script:AppDir 'sync-tally-backups.state.json'
}
$script:LogPath = $LogPath
$script:StatePath = $StatePath
$script:HashCachePath = $HashCachePath
$script:HashCacheRevalidateDays = 30
$script:HashCacheDirty = $false
$script:RemoteVerifyIntervalHours = 24
$script:LogMaxBytes = [long](5 * 1024 * 1024)
$script:LogInitializedPath = ''
$script:LogLinesSinceRotateCheck = 0
$script:CloudLoggingActive = $true
$script:CloudLoggingBatchTimeoutSec = 10
$script:CloudLogFlushBudgetSeconds = 20
$script:CloudLogFlushDeadlineUtc = [datetime]::MaxValue
$script:SyncRunId = ''
$script:SyncStartedAtUtc = $null
$script:ResolvedCredentialPath = ''
$script:UploadConcurrency = 4
$script:LargeFileUploadConcurrency = 3
$script:HashConcurrency = [Math]::Min(4, [Math]::Max(2, [Environment]::ProcessorCount))
$script:SmallFileUploadThreshold = [long](8 * 1024 * 1024)
$script:LargeFileChunkSize = [long](8 * 1024 * 1024)
$script:LargeFileChunkTimeoutSec = 300
$script:MetadataHttpClient = $null
$script:MetadataProbeContext = $null
$script:CredentialStatusCache = $null
$script:CredentialStatusCacheSeconds = 60
$script:AppVersion = '1.0.2'
$script:TrayMutexName = 'Local\LangharTallyBackupTray'
$script:TrayRestartEventName = 'Local\LangharTallyBackupTrayRestart'
$script:SyncMutexNames = @('Global\LangharTallyBackupSync', 'Local\LangharTallyBackupSync')
$script:SyncWatchdogMinutes = 240

$isCloudLogFlushMode = [bool]($CloudLogFlushFile -and $CloudLogFlushFile.Trim())
$isSyncMode = [bool]$Sync
$isTrayMode = [bool]$Tray
if (-not $isSyncMode -and -not $isTrayMode) {
    $syncParameterNames = @(
        'SourcePath', 'BucketUri', 'ServiceAccountJson', 'CredentialFile', 'CompanyName',
        'GcpProjectId', 'NoCloudLogging',
        'StableMinutes', 'DryRun', 'DeleteUploadedFiles', 'ForceRemoteVerify', 'LogPath', 'StatePath', 'HashCachePath', 'ResultPath'
    )
    foreach ($parameterName in $syncParameterNames) {
        if ($PSBoundParameters.ContainsKey($parameterName)) {
            $isSyncMode = $true
            break
        }
    }
}
# No -Sync or sync parameters selects the tray app (the default mode).
if (-not $isSyncMode -and -not $isTrayMode) {
    $isTrayMode = $true
}
if ($isSyncMode -and $isTrayMode) {
    try {
        [Console]::Error.WriteLine('Use either -Tray or -Sync, not both.')
    }
    catch { }
    exit 1
}
# ===== src/10-core.ps1 =====

function ConvertTo-QuotedArgument {
    param([AllowEmptyString()][string]$Value)

    if ($null -eq $Value) {
        $Value = ''
    }
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    # CommandLineToArgvW rules: escape embedded quotes and trailing backslashes.
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Get-PowerShellExecutable {
    param([switch]$ForCurrentHost)

    if ($ForCurrentHost) {
        $hostExe = ''
        try {
            $hostExe = (Get-Process -Id $PID).Path
        }
        catch {
            $hostExe = ''
        }
        if ($hostExe) {
            return $hostExe
        }
    }

    $exeName = 'powershell.exe'
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $exeName = 'pwsh.exe'
    }
    if ($PSHOME) {
        $candidate = Join-Path $PSHOME $exeName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    if ($env:SystemRoot -and $PSVersionTable.PSEdition -ne 'Core') {
        $candidate = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    return $exeName
}

function Get-DefaultConfig {
    return [pscustomobject]@{
        SourcePath          = ''
        BucketUri           = 'gs://langhar-tally-backup'
        ServiceAccountJson  = ''
        GcpProjectId        = ''
        CloudLoggingEnabled = $true
        StableMinutes       = 5
        SyncIntervalMinutes = 15
        StartWithWindows    = $true
        ShowNotifications   = $true
        AutoUpdate          = $true
        DeleteUploadedFiles = $false
        VerifyRemoteEverySync = $false
    }
}

function ConvertTo-ClampedInt {
    param(
        $Value,
        [int]$Minimum,
        [int]$Maximum,
        [int]$Default
    )

    $number = 0
    if ($null -ne $Value -and [int]::TryParse([string]$Value, [ref]$number)) {
        if ($number -lt $Minimum) { return $Minimum }
        if ($number -gt $Maximum) { return $Maximum }
        return $number
    }
    return $Default
}

function Write-AtomicTextFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $tempPath = '{0}.{1}.tmp' -f $Path, [guid]::NewGuid().ToString('N')
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tempPath, $Content, $utf8NoBom)
        Move-Item -LiteralPath $tempPath -Destination $Path -Force
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-BucketUri {
    param([AllowEmptyString()][string]$BucketUri = '')

    return ($BucketUri -match '^gs://[^/]+(/.*)?$')
}

function Test-GcpProjectId {
    param([AllowEmptyString()][string]$GcpProjectId = '')

    if (-not $GcpProjectId -or -not $GcpProjectId.Trim()) {
        return $true
    }
    return ($GcpProjectId.Trim() -match '^[A-Za-z0-9][A-Za-z0-9.:-]*$')
}

function Test-HasProperty {
    param(
        [AllowNull()]$InputObject,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $InputObject) {
        return $false
    }
    return ($null -ne $InputObject.PSObject.Properties[$Name])
}

function Get-LastMatchingLine {
    param(
        [AllowNull()][object[]]$Lines,
        [Parameter(Mandatory = $true)][string]$Pattern
    )

    if ($null -eq $Lines) {
        return $null
    }
    for ($index = $Lines.Count - 1; $index -ge 0; $index--) {
        $line = [string]$Lines[$index]
        if ($line -match $Pattern) {
            return $line
        }
    }
    return $null
}

function Read-ConfigFromPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $config = Get-DefaultConfig
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $config
    }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        if (-not $raw -or -not $raw.Trim()) {
            return $config
        }
        $loaded = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $loaded) {
            return $config
        }
        if ($null -ne $loaded.SourcePath) {
            $config.SourcePath = [string]$loaded.SourcePath
        }
        if ($null -ne $loaded.BucketUri -and [string]$loaded.BucketUri) {
            $config.BucketUri = [string]$loaded.BucketUri
        }
        if ($null -ne $loaded.ServiceAccountJson) {
            $config.ServiceAccountJson = [string]$loaded.ServiceAccountJson
        }
        if ($null -ne $loaded.GcpProjectId) {
            $config.GcpProjectId = [string]$loaded.GcpProjectId
        }
        if ($null -ne $loaded.CloudLoggingEnabled) {
            $config.CloudLoggingEnabled = [bool]$loaded.CloudLoggingEnabled
        }
        $config.StableMinutes = ConvertTo-ClampedInt -Value $loaded.StableMinutes -Minimum 0 -Maximum 1440 -Default $config.StableMinutes
        $config.SyncIntervalMinutes = ConvertTo-ClampedInt -Value $loaded.SyncIntervalMinutes -Minimum 1 -Maximum 1440 -Default $config.SyncIntervalMinutes
        if ($null -ne $loaded.StartWithWindows) {
            $config.StartWithWindows = [bool]$loaded.StartWithWindows
        }
        if ($null -ne $loaded.ShowNotifications) {
            $config.ShowNotifications = [bool]$loaded.ShowNotifications
        }
        if ($null -ne $loaded.AutoUpdate) {
            $config.AutoUpdate = [bool]$loaded.AutoUpdate
        }
        if ($null -ne $loaded.DeleteUploadedFiles) {
            $config.DeleteUploadedFiles = [bool]$loaded.DeleteUploadedFiles
        }
        if ($null -ne $loaded.VerifyRemoteEverySync) {
            $config.VerifyRemoteEverySync = [bool]$loaded.VerifyRemoteEverySync
        }
    }
    catch {
        # Preserve a corrupt config file so the user can recover settings, then
        # fall back to defaults instead of failing.
        try {
            $corruptPath = '{0}.corrupt' -f $Path
            Move-Item -LiteralPath $Path -Destination $corruptPath -Force -ErrorAction Stop
            Write-LocalLogWarning ("Config file '{0}' could not be parsed ({1}); preserved as '{2}' and using defaults." -f $Path, $_.Exception.Message, $corruptPath)
        }
        catch { }
    }
    return $config
}

function Read-Config {
    return (Read-ConfigFromPath -Path $script:ConfigPath)
}

function Save-Config {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$Path = ''
    )

    Clear-CredentialStatusCache
    $targetPath = $Path
    if (-not $targetPath) {
        $targetPath = $script:ConfigPath
    }
    $json = $Config | ConvertTo-Json -Depth 4
    Write-AtomicTextFile -Path $targetPath -Content $json
}

function Get-StartupCommand {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string]$ConfigPath = ''
    )

    $command = '"{0}" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{1}" -Tray' -f (Get-PowerShellExecutable), $ScriptPath
    if ($ConfigPath -and $ConfigPath.Trim()) {
        $command += ' -ConfigPath {0}' -f (ConvertTo-QuotedArgument $ConfigPath.Trim())
    }
    return $command
}

function Set-StartupRegistration {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string]$ConfigPath = '',
        [bool]$Enabled
    )

    $runKeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $valueName = 'LangharTallyBackup'
    if (-not (Test-Path -Path $runKeyPath)) {
        New-Item -Path $runKeyPath -Force | Out-Null
    }
    if ($Enabled) {
        Set-ItemProperty -Path $runKeyPath -Name $valueName -Value (Get-StartupCommand -ScriptPath $ScriptPath -ConfigPath $ConfigPath)
    }
    else {
        Remove-ItemProperty -Path $runKeyPath -Name $valueName -ErrorAction SilentlyContinue
    }
}

function Get-FullPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function ConvertTo-CompanyPathSegment {
    param([AllowEmptyString()][string]$Name)

    if (-not $Name -or -not $Name.Trim()) {
        return ''
    }

    $decomposed = $Name.Trim().Normalize([System.Text.NormalizationForm]::FormD)
    $withoutMarks = [regex]::Replace($decomposed, '\p{Mn}', '')

    # GCS-safe segment: lowercase ASCII letters, digits, and hyphens only.
    $segment = [regex]::Replace($withoutMarks.ToLowerInvariant(), '[^a-z0-9]+', '-')
    $segment = $segment.Trim([char[]]@('-'))
    if ($segment.Length -gt 63) {
        $segment = $segment.Substring(0, 63).TrimEnd([char[]]@('-'))
    }
    return $segment
}

function Get-CompanySegmentFromSourcePath {
    param([AllowEmptyString()][string]$Path)

    if (-not $Path -or -not $Path.Trim()) {
        return ''
    }
    try {
        $fullPath = Get-FullPath -Path $Path.Trim()
    }
    catch {
        return ''
    }
    $trimmed = $fullPath.TrimEnd([char[]]@('\', '/'))
    if (-not $trimmed -or $trimmed -eq '/' -or $trimmed -match '^[A-Za-z]:$') {
        return ''
    }
    $leaf = Split-Path -Leaf $trimmed
    return (ConvertTo-CompanyPathSegment -Name $leaf)
}

function Get-BackupMirrorFolderPath {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$RelativePath,
        [AllowEmptyString()][string]$SourceLeaf = '',
        [bool]$FilesInSubfolders = $false,
        [AllowEmptyString()][string]$BucketFolderPrefix = ''
    )

    $normalized = $RelativePath.Replace('\', '/').TrimStart([char[]]@('/'))
    $lastSlash = $normalized.LastIndexOf('/')
    if ($lastSlash -ge 0) {
        $folderPath = $normalized.Substring(0, $lastSlash).Trim('/')
    }
    elseif ($FilesInSubfolders) {
        # The source folder contains backup subfolders (for example FY 26-27),
        # so a file sitting directly in the source root is mirrored at the
        # bucket root instead of getting the source folder's name as a folder.
        $folderPath = ''
    }
    else {
        $folderPath = $SourceLeaf
    }
    $prefix = $BucketFolderPrefix.Trim([char[]]@('/'))
    if ($prefix) {
        if ($folderPath) {
            return ('{0}/{1}' -f $prefix, $folderPath)
        }
        return $prefix
    }
    return $folderPath
}

function Join-GcsObjectName {
    param(
        [AllowEmptyString()][string]$FolderPath = '',
        [Parameter(Mandatory = $true)][string]$FileName
    )

    $folder = $FolderPath.Trim([char[]]@('/'))
    if ($folder) {
        return ('{0}/{1}' -f $folder, $FileName)
    }
    return $FileName
}

function Update-DestinationLabel {
    param([hashtable]$Ui)

    if (-not $Ui -or -not $Ui.LblDestination) {
        return
    }
    $bucketText = ([string]$Ui.TxtBucket.Text).Trim().TrimEnd('/')
    if ($bucketText) {
        $Ui.LblDestination.Text = 'Uploads to: {0} (folder structure preserved)' -f $bucketText
    }
    else {
        $Ui.LblDestination.Text = 'Uploads to: <bucket> (folder structure preserved)'
    }
}

function Resolve-ComparablePath {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
    }
    catch {
        return $Path
    }

    # Resolve the deepest existing ancestor via Resolve-Path/GetFullPath so
    # paths that exist (or their normalized/canonical form as PowerShell
    # reports it) are compared consistently, while still supporting paths
    # (like the log or state file) that do not exist yet. This does not
    # guarantee dereferencing every symlink/junction on Windows PowerShell 5.1.
    $existing = $fullPath
    $suffix = ''
    while ($existing -and -not (Test-Path -LiteralPath $existing)) {
        $leaf = Split-Path -Leaf $existing
        $parent = Split-Path -Parent $existing
        if (-not $leaf -or -not $parent -or $parent -eq $existing) {
            break
        }
        if ($suffix) {
            $suffix = Join-Path $leaf $suffix
        }
        else {
            $suffix = $leaf
        }
        $existing = $parent
    }
    if ($existing -and (Test-Path -LiteralPath $existing)) {
        try {
            $resolved = (Resolve-Path -LiteralPath $existing).Path
            if ($suffix) {
                return [System.IO.Path]::GetFullPath((Join-Path $resolved $suffix))
            }
            return [System.IO.Path]::GetFullPath($resolved)
        }
        catch { }
    }
    return $fullPath
}

function Test-PathIsWithin {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ParentPath
    )

    $comparison = if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
        [System.StringComparison]::OrdinalIgnoreCase
    }
    else {
        [System.StringComparison]::Ordinal
    }

    $parent = (Resolve-ComparablePath -Path $ParentPath).TrimEnd([char[]]@('\', '/'))
    $candidate = (Resolve-ComparablePath -Path $Path).TrimEnd([char[]]@('\', '/'))

    if ($candidate.Equals($parent, $comparison)) {
        return $true
    }
    return $candidate.StartsWith($parent + [System.IO.Path]::DirectorySeparatorChar, $comparison)
}

function Register-TaskCleanup {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [AllowEmptyCollection()][System.IDisposable[]]$Resources = @()
    )

    try {
        if (-not ('TallyBackup.TaskCleanupHelper' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Threading.Tasks;
namespace TallyBackup {
    public static class TaskCleanupHelper {
        public static void ObserveAndDispose(Task task, IDisposable[] resources) {
            Action<Task> cleanup = completed => {
                try { var ignored = completed.Exception; } catch { }
                try {
                    if (!completed.IsFaulted && !completed.IsCanceled) {
                        var resultProperty = completed.GetType().GetProperty("Result");
                        if (resultProperty != null) {
                            var result = resultProperty.GetValue(completed, null) as IDisposable;
                            if (result != null) { try { result.Dispose(); } catch { } }
                        }
                    }
                } catch { }
                if (resources != null) {
                    foreach (var resource in resources) {
                        try { if (resource != null) resource.Dispose(); } catch { }
                    }
                }
            };
            if (task.IsCompleted) { cleanup(task); return; }
            try { task.ContinueWith(cleanup, TaskContinuationOptions.ExecuteSynchronously); } catch { }
        }
    }
}
'@
        }
        [TallyBackup.TaskCleanupHelper]::ObserveAndDispose($Task, $Resources)
        return $true
    }
    catch {
        return $false
    }
}

function Initialize-LogFile {
    $logDirectory = Split-Path -Parent $script:LogPath
    if ($logDirectory -and -not (Test-Path -LiteralPath $logDirectory)) {
        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }

    if ($script:LogMaxBytes -le 0 -or -not (Test-Path -LiteralPath $script:LogPath -PathType Leaf)) {
        return
    }
    $logFile = Get-Item -LiteralPath $script:LogPath
    if ($logFile.Length -lt $script:LogMaxBytes) {
        return
    }

    $rotatedPath = $script:LogPath + '.old'
    if (Test-Path -LiteralPath $rotatedPath -PathType Leaf) {
        Remove-Item -LiteralPath $rotatedPath -Force
    }
    [System.IO.File]::Move($script:LogPath, $rotatedPath)
}

function Add-LocalLogLine {
    param([Parameter(Mandatory = $true)][string]$Line)

    if ($script:LogInitializedPath -ne $script:LogPath) {
        try {
            Initialize-LogFile
            $script:LogInitializedPath = $script:LogPath
            $script:LogLinesSinceRotateCheck = 0
        }
        catch { }
    }
    elseif ([int]$script:LogLinesSinceRotateCheck -ge 64) {
        # Rotation is also re-checked while a single long-running tray or sync
        # process keeps writing, not only when the log is first opened.
        $script:LogLinesSinceRotateCheck = 0
        try { Initialize-LogFile } catch { }
    }
    $script:LogLinesSinceRotateCheck = [int]$script:LogLinesSinceRotateCheck + 1

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Line + [System.Environment]::NewLine)

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $stream = $null
        try {
            $stream = [System.IO.FileStream]::new($script:LogPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
            return
        }
        catch {
            if ($attempt -eq 3) {
                return
            }
        }
        finally {
            if ($stream) {
                $stream.Dispose()
            }
        }
        Start-Sleep -Milliseconds (50 * $attempt)
    }
}

function Write-LocalLogWarning {
    param([Parameter(Mandatory = $true)][string]$Message)

    try {
        $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
        Add-LocalLogLine -Line ('{0} WARN: {1}' -f $timestamp, $Message)
    }
    catch { }
    # Test the buffer for $null, not truthiness: an empty ArrayList is falsy, so
    # the first entry could never be buffered.
    if ($null -ne $script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
        try {
            Add-CloudLogBufferEntry -Message $Message -Severity 'WARNING' -Event '' -Fields $null
        }
        catch { }
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [AllowEmptyString()][string]$Event = '',
        [AllowEmptyString()][string]$Severity = '',
        $Fields = $null
    )

    $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
    Add-LocalLogLine -Line ('{0} {1}' -f $timestamp, $Message)

    if ($null -ne $script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
        try {
            Add-CloudLogBufferEntry -Message $Message -Severity $Severity -Event $Event -Fields $Fields
        }
        catch { }
    }
}

function Test-IsVolatileFilePath {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path)

    if (-not $Path) {
        return $false
    }
    $leaf = [System.IO.Path]::GetFileName($Path)
    if (-not $leaf) {
        return $false
    }
    $lowerLeaf = $leaf.ToLowerInvariant()
    if ($lowerLeaf -eq '.ds_store' -or $lowerLeaf -eq 'thumbs.db') {
        return $true
    }
    if ($leaf.StartsWith('~$', [System.StringComparison]::Ordinal)) {
        return $true
    }
    if ($lowerLeaf.EndsWith('.tmp') -or $lowerLeaf.EndsWith('.temp') -or $lowerLeaf.EndsWith('.lck') -or $lowerLeaf.EndsWith('.lock') -or $lowerLeaf.EndsWith('.crdownload') -or $lowerLeaf.EndsWith('.part')) {
        return $true
    }
    return $false
}

function Get-BackupSourceFiles {
    param([Parameter(Mandatory = $true)][string]$SourcePath)

    $results = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $root = $SourcePath
    try {
        $root = (Resolve-Path -LiteralPath $SourcePath).Path
    }
    catch {
        throw ("Failed to resolve backup source path '{0}': {1}" -f $SourcePath, $_.Exception.Message)
    }
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        $filePaths = @()
        try {
            $filePaths = @([System.IO.Directory]::EnumerateFiles($current))
        }
        catch {
            throw ("Failed to enumerate files in backup folder '{0}': {1}" -f $current, $_.Exception.Message)
        }
        foreach ($filePath in $filePaths) {
            # Inlined Test-IsVolatileFilePath: this runs once per file and a
            # PowerShell function call per file is measurable on large folders.
            $leaf = [System.IO.Path]::GetFileName($filePath)
            if ($leaf) {
                $lowerLeaf = $leaf.ToLowerInvariant()
                if ($lowerLeaf -eq '.ds_store' -or $lowerLeaf -eq 'thumbs.db' -or
                    $leaf.StartsWith('~$', [System.StringComparison]::Ordinal) -or
                    $lowerLeaf.EndsWith('.tmp') -or $lowerLeaf.EndsWith('.temp') -or
                    $lowerLeaf.EndsWith('.lck') -or $lowerLeaf.EndsWith('.lock') -or
                    $lowerLeaf.EndsWith('.crdownload') -or $lowerLeaf.EndsWith('.part')) {
                    continue
                }
            }
            try {
                $fileInfo = [System.IO.FileInfo]::new($filePath)
                $null = $fileInfo.Length
                # Skip symlinked files too, not just reparse-point directories.
                # Log the skip so cloud-backed placeholder files or links are not
                # silently omitted from backups.
                if (($fileInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    Write-LocalLogWarning ("Skipping reparse-point file (symbolic link, junction, or cloud placeholder): {0}" -f $filePath)
                    continue
                }
            }
            catch {
                throw ("Failed to inspect backup file '{0}': {1}" -f $filePath, $_.Exception.Message)
            }
            [void]$results.Add($fileInfo)
        }
        $dirPaths = @()
        try {
            $dirPaths = @([System.IO.Directory]::EnumerateDirectories($current))
        }
        catch {
            throw ("Failed to enumerate folders in backup folder '{0}': {1}" -f $current, $_.Exception.Message)
        }
        foreach ($dirPath in $dirPaths) {
            $attributes = $null
            try {
                $attributes = [System.IO.File]::GetAttributes($dirPath)
            }
            catch {
                throw ("Failed to inspect backup folder '{0}': {1}" -f $dirPath, $_.Exception.Message)
            }
            if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                Write-LocalLogWarning ("Skipping reparse-point folder (symbolic link or junction): {0}" -f $dirPath)
                continue
            }
            $stack.Push($dirPath)
        }
    }
    $count = $results.Count
    if ($count -eq 0) {
        return @()
    }
    # Sort with a .NET comparer instead of the Sort-Object pipeline: same
    # case-insensitive culture ordering, far less overhead on big folders.
    $sortedFiles = New-Object System.IO.FileInfo[] $count
    $sortKeys = New-Object string[] $count
    for ($index = 0; $index -lt $count; $index++) {
        $sortedFiles[$index] = $results[$index]
        $sortKeys[$index] = $results[$index].FullName
    }
    [System.Array]::Sort($sortKeys, $sortedFiles, [System.Collections.IComparer][System.StringComparer]::CurrentCultureIgnoreCase)
    return $sortedFiles
}

function Get-BackupFingerprint {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.IO.FileInfo[]]$Files,
        [Parameter(Mandatory = $true)][string]$RootPath
    )

    $root = $RootPath.TrimEnd([char[]]@('\', '/'))
    $manifest = New-Object System.Text.StringBuilder
    $orderedFiles = @()
    if ($null -ne $Files) {
        $orderedFiles = @($Files)
    }
    foreach ($file in $orderedFiles) {
        $relativePath = $file.FullName.Substring($root.Length).TrimStart([char[]]@('\', '/'))
        [void]$manifest.AppendLine(
            ('{0}|{1}|{2}' -f $relativePath, $file.Length, $file.LastWriteTimeUtc.Ticks)
        )
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($manifest.ToString())
        $hash = $sha256.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

function Get-FileLength {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        try {
            return [long](Get-Item -LiteralPath $Path).Length
        }
        catch {
            return [long]0
        }
    }
    return [long]0
}

function Get-NewLogLines {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][long]$Offset
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($Offset -gt $stream.Length) {
            $Offset = 0
        }
        [void]$stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $reader = [System.IO.StreamReader]::new($stream)
        $text = $reader.ReadToEnd()
        if (-not $text) {
            return @()
        }
        return @($text -split "\r?\n" | Where-Object { $_.Trim() })
    }
    catch {
        return @()
    }
    finally {
        if ($reader) {
            $reader.Dispose()
        }
        elseif ($stream) {
            $stream.Dispose()
        }
    }
}
# ===== src/20-auth-gcs.ps1 =====

function Get-CredentialSharedReaders {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Returns the accounts that can read the credential file besides the current
    # user, NT AUTHORITY\SYSTEM and BUILTIN\Administrators. Returns nothing when
    # the permissions cannot be read (for example a non-NTFS volume).
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    }
    catch {
        return @()
    }
    if ($null -eq $acl) {
        return @()
    }

    $allowedSids = New-Object 'System.Collections.Generic.HashSet[string]'
    try {
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($currentUser -and $currentUser.User) {
            [void]$allowedSids.Add($currentUser.User.Value)
        }
    }
    catch { }
    [void]$allowedSids.Add('S-1-5-18')      # NT AUTHORITY\SYSTEM
    [void]$allowedSids.Add('S-1-5-32-544')  # BUILTIN\Administrators

    $sharedReaders = New-Object 'System.Collections.Generic.List[string]'
    $seenSids = New-Object 'System.Collections.Generic.HashSet[string]'
    $readDataMask = [int][System.Security.AccessControl.FileSystemRights]::ReadData
    foreach ($rule in @($acl.Access)) {
        if ($null -eq $rule) {
            continue
        }
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            continue
        }
        if (([int]$rule.FileSystemRights -band $readDataMask) -eq 0) {
            continue
        }
        $sid = ''
        $displayName = ''
        try {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            $displayName = [string]$rule.IdentityReference.Value
        }
        catch {
            $sid = [string]$rule.IdentityReference.Value
            $displayName = $sid
        }
        if ($allowedSids.Contains($sid)) {
            continue
        }
        if ($seenSids.Add($sid)) {
            $sharedReaders.Add($displayName)
        }
    }
    return @($sharedReaders.ToArray())
}

function Write-CredentialFilePermissionWarning {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $sharedReaders = @(Get-CredentialSharedReaders -Path $Path)
        if ($sharedReaders.Count -eq 0) {
            return
        }
        Write-LocalLogWarning ("Google Cloud credentials file '{0}' can be read by other accounts: {1}. Restrict its permissions to the current user and Administrators." -f $Path, ($sharedReaders -join ', '))
    }
    catch { }
}

function Initialize-SyncCredential {
    param([AllowEmptyString()][string]$ServiceAccountJson = '')

    $credentialPath = [string]$ServiceAccountJson
    if (-not $credentialPath -or -not $credentialPath.Trim()) {
        $credentialPath = [string]$env:GOOGLE_APPLICATION_CREDENTIALS
    }
    if ($credentialPath -and $credentialPath.Trim()) {
        $credentialPath = Get-FullPath -Path $credentialPath.Trim()
        if (-not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) {
            throw "Google Cloud credentials file was not found: $credentialPath"
        }
        $script:ResolvedCredentialPath = $credentialPath
        Write-CredentialFilePermissionWarning -Path $credentialPath
        $script:Credential = Read-GoogleCredential -Path $credentialPath
        return
    }
    $adcPath = Get-GcloudAdcPath
    if ($adcPath) {
        $script:ResolvedCredentialPath = $adcPath
        Write-CredentialFilePermissionWarning -Path $adcPath
        $script:Credential = Read-GoogleCredential -Path $adcPath
        return
    }
    if (-not (Test-MetadataServerAvailable -Synchronous)) {
        throw "No Google Cloud credentials were found. Pass -ServiceAccountJson, set GOOGLE_APPLICATION_CREDENTIALS, run 'gcloud auth application-default login' for Application Default Credentials, or run on a Compute Engine instance with a service account."
    }
    $script:Credential = [pscustomobject]@{
        Kind      = 'MetadataServer'
        TokenUri  = (Get-MetadataServerTokenUri)
        ProjectId = ''
        Source    = 'Compute metadata server'
    }
}

function Get-GcloudAdcPath {
    $cloudsdkConfig = [string]$env:CLOUDSDK_CONFIG
    if ($cloudsdkConfig -and $cloudsdkConfig.Trim()) {
        $configuredPath = Join-Path $cloudsdkConfig.Trim() 'application_default_credentials.json'
        if (Test-Path -LiteralPath $configuredPath -PathType Leaf) {
            return $configuredPath
        }
        return ''
    }

    $appData = [string]$env:APPDATA
    if ($appData -and $appData.Trim()) {
        $roamingPath = Join-Path (Join-Path $appData.Trim() 'gcloud') 'application_default_credentials.json'
        if (Test-Path -LiteralPath $roamingPath -PathType Leaf) {
            return $roamingPath
        }
    }

    $configRoot = [string]$env:XDG_CONFIG_HOME
    if (-not $configRoot -or -not $configRoot.Trim()) {
        $homeDir = [string]$env:USERPROFILE
        if (-not $homeDir -or -not $homeDir.Trim()) {
            $homeDir = [string]$env:HOME
        }
        if ($homeDir -and $homeDir.Trim()) {
            $configRoot = Join-Path $homeDir.Trim() '.config'
        }
    }
    if ($configRoot -and $configRoot.Trim()) {
        $unixPath = Join-Path (Join-Path $configRoot.Trim() 'gcloud') 'application_default_credentials.json'
        if (Test-Path -LiteralPath $unixPath -PathType Leaf) {
            return $unixPath
        }
    }
    return ''
}

function Get-MetadataHttpClient {
    if ($null -ne $script:MetadataHttpClient) {
        return $script:MetadataHttpClient
    }
    $handler = $null
    try {
        if (-not ('System.Net.Http.HttpClient' -as [type])) {
            Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        }
        # The metadata server is link-local (metadata.google.internal / 169.254.169.254)
        # and must never be reached through a system or environment proxy.
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.UseProxy = $false
        $handler.Proxy = $null
        $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
        $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
        $handler = $null
        $script:MetadataHttpClient = $client
        return $client
    }
    catch {
        if ($null -ne $handler) {
            try { $handler.Dispose() } catch { }
        }
        return $null
    }
}

function Start-MetadataServerProbe {
    if ($null -ne $script:MetadataProbeContext) {
        return
    }
    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        return
    }
    $request = $null
    $cts = $null
    try {
        $uri = Get-MetadataServerTokenUri
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri]$uri)
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([TimeSpan]::FromSeconds(3))
        $task = $client.SendAsync($request, $cts.Token)
        $script:MetadataProbeContext = [pscustomobject]@{
            Task      = $task
            Request   = $request
            Cts       = $cts
            StartedAt = Get-Date
        }
    }
    catch {
        if ($request) { try { $request.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        $script:MetadataProbeContext = $null
    }
}

function Complete-MetadataServerProbe {
    $context = $script:MetadataProbeContext
    if ($null -eq $context) {
        return $null
    }
    $task = $context.Task
    if ($null -eq $task -or -not $task.IsCompleted) {
        return $null
    }
    $available = $false
    try {
        if ($task.IsFaulted) {
            try { $null = $task.Exception } catch { }
            $available = $false
        }
        elseif ($task.IsCanceled) {
            $available = $false
        }
        else {
            $response = $task.Result
            try {
                if ($null -ne $response -and $response.IsSuccessStatusCode) {
                    $bodyText = ''
                    try {
                        if ($null -ne $response.Content) {
                            $readTask = $response.Content.ReadAsStringAsync()
                            if ($readTask.IsCompleted) {
                                $bodyText = [string]$readTask.GetAwaiter().GetResult()
                            }
                        }
                    }
                    catch {
                        $bodyText = ''
                    }
                    if ($bodyText -and $bodyText.Trim()) {
                        try {
                            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
                            if ($null -ne $parsed -and $parsed.PSObject.Properties['access_token'] -and $parsed.access_token) {
                                $available = $true
                            }
                        }
                        catch {
                            $available = $false
                        }
                    }
                }
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
            }
        }
    }
    catch {
        $available = $false
    }
    finally {
        if ($context.Request) { try { $context.Request.Dispose() } catch { } }
        if ($context.Cts) { try { $context.Cts.Dispose() } catch { } }
        $script:MetadataProbeContext = $null
    }
    $script:MetadataAvailable = $available
    $script:MetadataAvailableChecked = Get-Date
    Clear-CredentialStatusCache
    return $available
}

function Test-MetadataServerAvailable {
    param([switch]$Synchronous)

    if ($Synchronous) {
        $checkedAt = $script:MetadataAvailableChecked
        if ($checkedAt -and ((Get-Date) - $checkedAt).TotalSeconds -lt 60) {
            return [bool]$script:MetadataAvailable
        }
        $available = $false
        try {
            $null = Get-MetadataServerToken -TimeoutSec 3
            $available = $true
        }
        catch {
            $available = $false
        }
        $script:MetadataAvailable = $available
        $script:MetadataAvailableChecked = Get-Date
        Clear-CredentialStatusCache
        return $available
    }

    if ($null -ne $script:MetadataProbeContext) {
        $context = $script:MetadataProbeContext
        if ($context.StartedAt -and ((Get-Date) - $context.StartedAt).TotalSeconds -gt 10) {
            try { if ($context.Cts) { $context.Cts.Cancel() } } catch { }
            $resources = New-Object System.Collections.Generic.List[System.IDisposable]
            if ($context.Request) { [void]$resources.Add($context.Request) }
            if ($context.Cts) { [void]$resources.Add($context.Cts) }
            $registered = $false
            if ($null -ne $context.Task) {
                try { $registered = Register-TaskCleanup -Task $context.Task -Resources $resources.ToArray() } catch { $registered = $false }
            }
            if (-not $registered -and ($null -eq $context.Task -or $context.Task.IsCompleted)) {
                try { if ($context.Request) { $context.Request.Dispose() } } catch { }
                try { if ($context.Cts) { $context.Cts.Dispose() } } catch { }
            }
            $script:MetadataProbeContext = $null
            $context = $null
        }
        else {
            $completed = Complete-MetadataServerProbe
            if ($null -ne $completed) {
                return [bool]$completed
            }
            return [bool]$script:MetadataAvailable
        }
    }

    $checkedAt = $script:MetadataAvailableChecked
    if ($checkedAt -and ((Get-Date) - $checkedAt).TotalSeconds -lt 60) {
        return [bool]$script:MetadataAvailable
    }

    Start-MetadataServerProbe
    if ($null -ne $script:MetadataProbeContext) {
        return [bool]$script:MetadataAvailable
    }
    $script:MetadataAvailable = $false
    $script:MetadataAvailableChecked = Get-Date
    Clear-CredentialStatusCache
    return $false
}

function Clear-CredentialStatusCache {
    $script:CredentialStatusCache = $null
}

function Get-ConfiguredCredentialStatus {
    param(
        [switch]$IgnoreConfig,
        [switch]$Synchronous
    )

    if (-not $IgnoreConfig -and $null -ne $script:CredentialStatusCache) {
        $cached = $script:CredentialStatusCache
        $cachedAt = $cached.CheckedAt
        if ($cachedAt -and ((Get-Date) - $cachedAt).TotalSeconds -lt $script:CredentialStatusCacheSeconds) {
            return $cached.Status
        }
        $script:CredentialStatusCache = $null
    }

    $status = $null
    $explicitPath = ''
    if (-not $IgnoreConfig -and $script:Config) {
        $explicitPath = [string]$script:Config.ServiceAccountJson
    }
    if (-not $explicitPath -or -not $explicitPath.Trim()) {
        $explicitPath = [string]$env:GOOGLE_APPLICATION_CREDENTIALS
    }
    if ($explicitPath -and $explicitPath.Trim()) {
        $resolvedPath = $explicitPath.Trim()
        if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'file'; Path = $resolvedPath }
        }
        else {
            $status = [pscustomobject]@{ Ready = $false; Source = 'file'; Path = $resolvedPath }
        }
    }
    else {
        $adcPath = Get-GcloudAdcPath
        if ($adcPath) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'adc'; Path = $adcPath }
        }
        elseif (Test-MetadataServerAvailable -Synchronous:$Synchronous) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'metadata'; Path = '' }
        }
        else {
            $status = [pscustomobject]@{ Ready = $false; Source = 'none'; Path = '' }
        }
    }

    if (-not $IgnoreConfig) {
        $script:CredentialStatusCache = [pscustomobject]@{
            Status    = $status
            CheckedAt = Get-Date
        }
    }
    return $status
}

function ConvertTo-Base64Url {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    return [Convert]::ToBase64String($Bytes).TrimEnd([char[]]@('=')).Replace('+', '-').Replace('/', '_')
}

function Read-DerElement {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Data,
        [Parameter(Mandatory = $true)][int]$Offset
    )

    if ($Offset -lt 0 -or $Offset -ge $Data.Length) {
        throw 'Invalid RSA private key: unexpected end of data.'
    }
    $tag = [int]$Data[$Offset]
    $position = $Offset + 1
    if ($position -ge $Data.Length) {
        throw 'Invalid RSA private key: unexpected end of data.'
    }
    $lengthByte = [int]$Data[$position]
    $position++
    if (($lengthByte -band 0x80) -eq 0) {
        $length = $lengthByte
    }
    else {
        $lengthByteCount = $lengthByte -band 0x7F
        if ($lengthByteCount -lt 1 -or $lengthByteCount -gt 4) {
            throw 'Invalid RSA private key: unsupported DER length.'
        }
        $length = 0
        for ($index = 0; $index -lt $lengthByteCount; $index++) {
            if ($position -ge $Data.Length) {
                throw 'Invalid RSA private key: unexpected end of data.'
            }
            $length = ($length * 256) + [int]$Data[$position]
            $position++
        }
    }
    if ($length -lt 0 -or ($position + $length) -gt $Data.Length) {
        throw 'Invalid RSA private key: DER element exceeds the data length.'
    }
    $content = New-Object byte[] $length
    [Array]::Copy($Data, $position, $content, 0, $length)
    return [pscustomobject]@{
        Tag        = $tag
        Content    = $content
        NextOffset = $position + $length
    }
}

function ConvertFrom-DerIntegerBytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    if ($Bytes.Length -eq 0) {
        return ,(New-Object byte[] 0)
    }
    $start = 0
    while ($start -lt ($Bytes.Length - 1) -and [int]$Bytes[$start] -eq 0) {
        $start++
    }
    $length = $Bytes.Length - $start
    $result = New-Object byte[] $length
    [Array]::Copy($Bytes, $start, $result, 0, $length)
    return ,$result
}

function Get-PaddedBytes {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [Parameter(Mandatory = $true)][int]$Length
    )

    if ($Bytes.Length -gt $Length) {
        throw 'Invalid RSA private key: a key parameter has an unexpected length.'
    }
    if ($Bytes.Length -eq $Length) {
        return ,$Bytes
    }
    $padded = New-Object byte[] $Length
    [Array]::Copy($Bytes, 0, $padded, ($Length - $Bytes.Length), $Bytes.Length)
    return ,$padded
}

function ConvertFrom-Pkcs1PrivateKey {
    param([Parameter(Mandatory = $true)][byte[]]$Der)

    $sequence = Read-DerElement -Data $Der -Offset 0
    if ($sequence.Tag -ne 0x30) {
        throw 'Invalid RSA private key: expected a SEQUENCE.'
    }
    $data = $sequence.Content
    $position = 0
    $values = New-Object System.Collections.ArrayList
    while ($position -lt $data.Length -and $values.Count -lt 9) {
        $element = Read-DerElement -Data $data -Offset $position
        if ($element.Tag -ne 0x02) {
            throw 'Invalid RSA private key: expected an INTEGER.'
        }
        [void]$values.Add((ConvertFrom-DerIntegerBytes -Bytes $element.Content))
        $position = $element.NextOffset
    }
    if ($values.Count -lt 9) {
        throw 'Invalid RSA private key: the key data is incomplete.'
    }

    $modulus = $values[1]
    $halfLength = [int][Math]::Ceiling($modulus.Length / 2.0)
    $parameters = New-Object System.Security.Cryptography.RSAParameters
    $parameters.Modulus = $modulus
    $parameters.Exponent = $values[2]
    $parameters.D = Get-PaddedBytes -Bytes $values[3] -Length $modulus.Length
    $parameters.P = Get-PaddedBytes -Bytes $values[4] -Length $halfLength
    $parameters.Q = Get-PaddedBytes -Bytes $values[5] -Length $halfLength
    $parameters.DP = Get-PaddedBytes -Bytes $values[6] -Length $halfLength
    $parameters.DQ = Get-PaddedBytes -Bytes $values[7] -Length $halfLength
    $parameters.InverseQ = Get-PaddedBytes -Bytes $values[8] -Length $halfLength
    return $parameters
}

function ConvertFrom-Pkcs8PrivateKey {
    param([Parameter(Mandatory = $true)][byte[]]$Der)

    $outer = Read-DerElement -Data $Der -Offset 0
    if ($outer.Tag -ne 0x30) {
        throw 'Invalid RSA private key: expected a SEQUENCE.'
    }
    $data = $outer.Content
    $version = Read-DerElement -Data $data -Offset 0
    $algorithm = Read-DerElement -Data $data -Offset $version.NextOffset
    $privateKey = Read-DerElement -Data $data -Offset $algorithm.NextOffset
    if ($privateKey.Tag -ne 0x04) {
        throw 'Invalid RSA private key: expected an OCTET STRING.'
    }
    return (ConvertFrom-Pkcs1PrivateKey -Der $privateKey.Content)
}

function ConvertFrom-PemPrivateKey {
    param([Parameter(Mandatory = $true)][string]$PemText)

    $match = [regex]::Match($PemText, '-----BEGIN (?<kind>RSA )?PRIVATE KEY-----(?<body>[\s\S]*?)-----END (?:RSA )?PRIVATE KEY-----')
    if (-not $match.Success) {
        throw 'The private_key is not a PEM encoded RSA private key.'
    }
    $base64 = [regex]::Replace($match.Groups['body'].Value, '\s+', '')
    $der = [Convert]::FromBase64String($base64)
    if ($match.Groups['kind'].Success) {
        return (ConvertFrom-Pkcs1PrivateKey -Der $der)
    }
    return (ConvertFrom-Pkcs8PrivateKey -Der $der)
}

function Read-ServiceAccount {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Json
    )

    $clientEmail = ''
    if ($Json.PSObject.Properties['client_email'] -and $Json.client_email) {
        $clientEmail = [string]$Json.client_email
    }
    $privateKey = ''
    if ($Json.PSObject.Properties['private_key'] -and $Json.private_key) {
        $privateKey = [string]$Json.private_key
    }
    if (-not $clientEmail -or -not $privateKey) {
        throw "Service account JSON is missing client_email or private_key: $Path"
    }
    $defaultTokenUri = 'https://oauth2.googleapis.com/token'
    $tokenUri = $defaultTokenUri
    if ($Json.PSObject.Properties['token_uri'] -and $Json.token_uri) {
        $candidateTokenUri = ([string]$Json.token_uri).Trim()
        $tokenUriTrusted = $false
        try {
            $parsedTokenUri = [Uri]$candidateTokenUri
            if ($parsedTokenUri.IsAbsoluteUri -and $parsedTokenUri.Scheme -eq 'https') {
                $tokenHost = $parsedTokenUri.Host.ToLowerInvariant()
                if ($tokenHost -eq 'oauth2.googleapis.com' -or $tokenHost.EndsWith('.googleapis.com', [System.StringComparison]::Ordinal)) {
                    $tokenUriTrusted = $true
                }
            }
        }
        catch {
            $tokenUriTrusted = $false
        }
        if ($tokenUriTrusted) {
            $tokenUri = $candidateTokenUri
        }
        else {
            Write-LocalLogWarning ("Ignoring untrusted token_uri '{0}' in service account JSON; using {1}." -f $candidateTokenUri, $defaultTokenUri)
        }
    }
    $projectId = ''
    if ($Json.PSObject.Properties['project_id'] -and $Json.project_id) {
        $projectId = [string]$Json.project_id
    }

    return [pscustomobject]@{
        Kind          = 'ServiceAccount'
        ClientEmail   = $clientEmail
        TokenUri      = $tokenUri
        ProjectId     = $projectId
        KeyParameters = (ConvertFrom-PemPrivateKey -PemText $privateKey)
        Source        = $Path
    }
}

function Read-AuthorizedUserCredential {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Json
    )

    $clientId = ''
    if ($Json.PSObject.Properties['client_id'] -and $Json.client_id) {
        $clientId = [string]$Json.client_id
    }
    $clientSecret = ''
    if ($Json.PSObject.Properties['client_secret'] -and $Json.client_secret) {
        $clientSecret = [string]$Json.client_secret
    }
    $refreshToken = ''
    if ($Json.PSObject.Properties['refresh_token'] -and $Json.refresh_token) {
        $refreshToken = [string]$Json.refresh_token
    }
    if (-not $clientId -or -not $clientSecret -or -not $refreshToken) {
        throw "Authorized user credentials are missing client_id, client_secret, or refresh_token: $Path"
    }
    $projectId = ''
    if ($Json.PSObject.Properties['quota_project_id'] -and $Json.quota_project_id) {
        $projectId = [string]$Json.quota_project_id
    }

    return [pscustomobject]@{
        Kind         = 'AuthorizedUser'
        ClientId     = $clientId
        ClientSecret = $clientSecret
        RefreshToken = $refreshToken
        TokenUri     = 'https://oauth2.googleapis.com/token'
        ProjectId    = $projectId
        Source       = $Path
    }
}

function Read-GoogleCredential {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        $json = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Google Cloud credentials could not be read: $Path ($($_.Exception.Message))"
    }
    if ($null -eq $json) {
        throw "Google Cloud credentials file is empty: $Path"
    }

    $credentialType = ''
    if ($json.PSObject.Properties['type'] -and $json.type) {
        $credentialType = [string]$json.type
    }
    if (-not $credentialType) {
        if ($json.PSObject.Properties['client_email'] -and $json.client_email) {
            $credentialType = 'service_account'
        }
        elseif ($json.PSObject.Properties['refresh_token'] -and $json.refresh_token) {
            $credentialType = 'authorized_user'
        }
    }

    if ($credentialType -eq 'service_account') {
        return (Read-ServiceAccount -Path $Path -Json $json)
    }
    if ($credentialType -eq 'authorized_user') {
        return (Read-AuthorizedUserCredential -Path $Path -Json $json)
    }
    throw "Unsupported Google Cloud credential type '$credentialType' in $Path. Use a service account key file or a gcloud Application Default Credentials file."
}

function Get-JwtSignatureBytes {
    param(
        [Parameter(Mandatory = $true)][string]$SigningInput,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.RSAParameters]$KeyParameters
    )

    $signingBytes = [System.Text.Encoding]::UTF8.GetBytes($SigningInput)
    $rsa = $null
    try {
        if ($PSVersionTable.PSEdition -ne 'Core') {
            # Windows PowerShell 5.1: use the AES provider so SHA-256 signing works.
            $cspParameters = [System.Security.Cryptography.CspParameters]::new()
            $cspParameters.ProviderType = 24
            $rsa = [System.Security.Cryptography.RSACryptoServiceProvider]::new(2048, $cspParameters)
            $rsa.PersistKeyInCsp = $false
            $rsa.ImportParameters($KeyParameters)
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha256.ComputeHash($signingBytes)
            }
            finally {
                $sha256.Dispose()
            }
            $signature = $rsa.SignHash($hash, [System.Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256'))
            return ,$signature
        }

        $rsa = [System.Security.Cryptography.RSA]::Create()
        $rsa.ImportParameters($KeyParameters)
        $signature = $rsa.SignData($signingBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        return ,$signature
    }
    finally {
        if ($rsa) {
            $rsa.Dispose()
        }
    }
}

function New-HttpErrorInfo {
    param(
        [AllowNull()]$ErrorRecord = $null,
        [AllowEmptyString()][string]$Message = '',
        [int]$StatusCode = 0
    )

    if (-not $Message -and $null -ne $ErrorRecord) {
        try {
            $Message = [string]$ErrorRecord.Exception.Message
        }
        catch {
            $Message = ''
        }
    }
    if (-not $Message) {
        $Message = 'The request failed.'
    }
    return [pscustomobject]@{
        StatusCode = $StatusCode
        Message    = $Message
        RetryAfter = ''
    }
}

function Get-ApiErrorInfo {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    $statusCode = 0
    $message = ''
    $exception = $null
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        $exception = $ErrorRecord.Exception
    }
    else {
        $exception = $ErrorRecord
    }

    $response = $null
    if ($null -ne $exception -and $exception.PSObject.Properties['Response']) {
        $response = $exception.Response
    }
    if ($null -ne $response) {
        try {
            if ($response.PSObject.Properties['StatusCode'] -and $null -ne $response.StatusCode) {
                $statusCode = [int]$response.StatusCode
            }
        }
        catch { }
    }

    $bodyText = ''
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord] -and $null -ne $ErrorRecord.ErrorDetails) {
        $details = [string]$ErrorRecord.ErrorDetails.Message
        if ($details.TrimStart().StartsWith('{')) {
            $bodyText = $details
        }
    }
    if (-not $bodyText -and $null -ne $response) {
        try {
            if ($response.PSObject.Methods['GetResponseStream']) {
                $stream = $response.GetResponseStream()
                if ($null -ne $stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    try {
                        $bodyText = $reader.ReadToEnd()
                    }
                    finally {
                        $reader.Dispose()
                    }
                }
            }
        }
        catch { }
    }

    if ($bodyText) {
        try {
            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed) {
                if ($parsed.PSObject.Properties['error'] -and $null -ne $parsed.error) {
                    if ($parsed.error -is [string]) {
                        $message = [string]$parsed.error
                        if ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                            $message = [string]$parsed.error_description
                        }
                    }
                    elseif ($parsed.error.PSObject.Properties['message'] -and $parsed.error.message) {
                        $message = [string]$parsed.error.message
                    }
                }
                elseif ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                    $message = [string]$parsed.error_description
                }
            }
        }
        catch { }
        if (-not $message) {
            $message = $bodyText.Trim()
            if ($message.Length -gt 500) {
                $message = $message.Substring(0, 500)
            }
        }
    }
    if (-not $message -and $null -ne $exception) {
        $message = $exception.Message
    }
    if (-not $message) {
        $message = 'Unknown error.'
    }
    $retryAfter = ''
    if ($null -ne $response) {
        try {
            if ($response.PSObject.Properties['Headers'] -and $null -ne $response.Headers) {
                $retryAfter = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Retry-After'
            }
        }
        catch { }
        if (-not $retryAfter) {
            try {
                if ($response.PSObject.Properties['Content'] -and $null -ne $response.Content -and $response.Content.PSObject.Properties['Headers'] -and $null -ne $response.Content.Headers) {
                    $retryAfter = Get-ResponseHeaderValue -Headers $response.Content.Headers -Name 'Retry-After'
                }
            }
            catch { }
        }
    }
    return [pscustomobject]@{
        StatusCode = $statusCode
        Message    = $message
        RetryAfter = $retryAfter
    }
}

function Test-TransientStatusCode {
    param([Parameter(Mandatory = $true)][int]$StatusCode)

    return ($StatusCode -eq 0 -or $StatusCode -eq 408 -or $StatusCode -eq 429 -or $StatusCode -eq 500 -or $StatusCode -eq 502 -or $StatusCode -eq 503 -or $StatusCode -eq 504)
}

function Get-RetryDelaySeconds {
    param(
        [Parameter(Mandatory = $true)][int]$Attempt,
        [AllowEmptyString()][string]$RetryAfter = ''
    )

    # Seed per call from a GUID: the default System.Random seed is the tick
    # count, so parallel uploads failing in the same tick could otherwise draw
    # identical jitter and keep retrying in lock-step.
    $seedBytes = ([System.Guid]::NewGuid()).ToByteArray()
    $seed = [System.BitConverter]::ToInt32($seedBytes, 0) -band 0x7FFFFFFF
    $random = New-Object System.Random -ArgumentList $seed

    if ($RetryAfter -and $RetryAfter.Trim()) {
        $retryAfterText = $RetryAfter.Trim()
        $retryAfterSeconds = 0
        if ([int]::TryParse($retryAfterText, [ref]$retryAfterSeconds) -and $retryAfterSeconds -ge 0) {
            $retryAfterSeconds = [int][Math]::Min(60, $retryAfterSeconds)
            $jitterMax = [int][Math]::Min(5, [Math]::Max(1, [Math]::Ceiling($retryAfterSeconds / 10.0)))
            return [int][Math]::Min(60, $retryAfterSeconds + $random.Next(0, $jitterMax + 1))
        }
        $retryAfterDate = [DateTimeOffset]::MinValue
        try {
            if ([DateTimeOffset]::TryParse($retryAfterText, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$retryAfterDate)) {
                $retryAfterDelta = [int][Math]::Ceiling(($retryAfterDate - [DateTimeOffset]::UtcNow).TotalSeconds)
                if ($retryAfterDelta -lt 0) {
                    $retryAfterDelta = 0
                }
                $retryAfterDelta = [int][Math]::Min(60, $retryAfterDelta)
                $jitterMax = [int][Math]::Min(5, [Math]::Max(1, [Math]::Ceiling($retryAfterDelta / 10.0)))
                return [int][Math]::Min(60, $retryAfterDelta + $random.Next(0, $jitterMax + 1))
            }
        }
        catch { }
    }
    $baseSeconds = [int][Math]::Min(30, [Math]::Pow(2, [Math]::Max(0, $Attempt - 1)))
    # Full jitter over [1, base] so concurrent uploads spread out instead of
    # sleeping identically and retrying in synchronized waves.
    return [int][Math]::Max(1, $random.Next(0, $baseSeconds + 1))
}

function Get-ResponseHeaderValue {
    param(
        $Headers,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $Headers) {
        return ''
    }
    $value = $null
    try {
        $value = $Headers[$Name]
    }
    catch {
        $value = $null
    }
    if ($null -eq $value) {
        try {
            foreach ($entry in $Headers.GetEnumerator()) {
                if ([string]$entry.Key -eq $Name) {
                    $value = $entry.Value
                    break
                }
            }
        }
        catch { }
    }
    if ($null -eq $value) {
        return ''
    }
    if ($value -is [string]) {
        return $value
    }
    foreach ($item in @($value)) {
        if ($null -ne $item) {
            return [string]$item
        }
    }
    return ''
}

function Get-GcsHttpClient {
    if ($null -ne $script:GcsHttpClient) {
        return $script:GcsHttpClient
    }
    try {
        if (-not ('System.Net.Http.HttpClient' -as [type])) {
            Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        }
    }
    catch { }
    # Headroom above the concurrent upload slots (small + large workers) so
    # listing and retry requests do not queue behind uploads on WinPS 5.1.
    $connectionLimit = 16
    try {
        if ([System.Net.ServicePointManager]::DefaultConnectionLimit -lt $connectionLimit) {
            [System.Net.ServicePointManager]::DefaultConnectionLimit = $connectionLimit
        }
    }
    catch { }
    $handler = $null
    try {
        $handler = New-Object System.Net.Http.HttpClientHandler
        try {
            $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        }
        catch { }
        try {
            $handler.MaxConnectionsPerServer = $connectionLimit
        }
        catch { }
        $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
        $handler = $null
    }
    catch {
        if ($null -ne $handler) {
            try { $handler.Dispose() } catch { }
        }
        $client = New-Object System.Net.Http.HttpClient
    }
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $script:GcsHttpClient = $client
    return $client
}

function Invoke-HttpClientRequest {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][System.Net.Http.HttpRequestMessage]$Request,
        [double]$TimeoutSec = 120
    )

    $cts = New-Object System.Threading.CancellationTokenSource
    try {
        $effectiveTimeoutSec = [Math]::Max(0.05, [double]$TimeoutSec)
        $flushRemainingSec = Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc
        if ($flushRemainingSec -le 0) {
            throw 'Cloud logging flush budget exhausted.'
        }
        if ($flushRemainingSec -lt $effectiveTimeoutSec) {
            $effectiveTimeoutSec = [Math]::Max(0.05, $flushRemainingSec)
        }
        $cts.CancelAfter([TimeSpan]::FromSeconds($effectiveTimeoutSec))
        $task = $Client.SendAsync($Request, $cts.Token)
        return $task.GetAwaiter().GetResult()
    }
    finally {
        $cts.Dispose()
    }
}

function Get-HttpResponseErrorInfo {
    param([Parameter(Mandatory = $true)][System.Net.Http.HttpResponseMessage]$Response)

    $statusCode = 0
    $message = ''
    $retryAfter = ''
    try { $statusCode = [int]$Response.StatusCode } catch { }
    try {
        if ($null -ne $Response.Headers) {
            $retryAfter = Get-ResponseHeaderValue -Headers $Response.Headers -Name 'Retry-After'
        }
    }
    catch { }
    $bodyText = ''
    try {
        if ($null -ne $Response.Content) {
            $readTask = $Response.Content.ReadAsStringAsync()
            $bodyText = [string]$readTask.GetAwaiter().GetResult()
        }
    }
    catch { }
    if ($bodyText -and $bodyText.Trim()) {
        try {
            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed) {
                if ($parsed.PSObject.Properties['error'] -and $null -ne $parsed.error) {
                    if ($parsed.error -is [string]) {
                        $message = [string]$parsed.error
                        if ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                            $message = [string]$parsed.error_description
                        }
                    }
                    elseif ($parsed.error.PSObject.Properties['message'] -and $parsed.error.message) {
                        $message = [string]$parsed.error.message
                    }
                }
                elseif ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                    $message = [string]$parsed.error_description
                }
            }
        }
        catch { }
        if (-not $message) {
            $message = $bodyText.Trim()
            if ($message.Length -gt 500) {
                $message = $message.Substring(0, 500)
            }
        }
    }
    if (-not $message) {
        try {
            $message = ('HTTP {0} {1}' -f $statusCode, $Response.ReasonPhrase).Trim()
        }
        catch {
            $message = 'Unknown error.'
        }
    }
    return [pscustomobject]@{
        StatusCode = $statusCode
        Message    = $message
        RetryAfter = $retryAfter
    }
}

function Read-HttpResponseText {
    param([Parameter(Mandatory = $true)][System.Net.Http.HttpResponseMessage]$Response)

    $bodyText = ''
    try {
        if ($null -ne $Response.Content) {
            $readTask = $Response.Content.ReadAsStringAsync()
            $bodyText = [string]$readTask.GetAwaiter().GetResult()
        }
    }
    catch { }
    return $bodyText
}

function Get-GcsResponseMd5Hash {
    param([AllowNull()][System.Net.Http.HttpResponseMessage]$Response)

    if ($null -eq $Response) {
        return ''
    }
    $bodyText = Read-HttpResponseText -Response $Response
    if (-not $bodyText -or -not $bodyText.Trim()) {
        return ''
    }
    try {
        $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
        if ($null -ne $parsed -and $parsed.PSObject.Properties['md5Hash'] -and $parsed.md5Hash) {
            return [string]$parsed.md5Hash
        }
    }
    catch { }
    return ''
}

function Get-MetadataServerHost {
    $metadataHost = 'metadata.google.internal'
    $configured = [string]$env:GCE_METADATA_HOST
    if (-not $configured -or -not $configured.Trim()) {
        return $metadataHost
    }
    $candidate = $configured.Trim()
    # Only accept a bare host (optionally host:port) without scheme, path,
    # userinfo or whitespace so the override cannot inject another URL.
    if ($candidate -match '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:\d{1,5})?$') {
        $hostOnly = $candidate
        $portValid = $true
        $colonIndex = $hostOnly.LastIndexOf(':')
        if ($colonIndex -gt 0) {
            $hostOnly = $hostOnly.Substring(0, $colonIndex)
            $portText = $candidate.Substring($colonIndex + 1)
            $portNumber = 0
            if (-not [int]::TryParse($portText, [ref]$portNumber)) {
                $portValid = $false
            }
            elseif ($portNumber -lt 1 -or $portNumber -gt 65535) {
                $portValid = $false
            }
        }
        if ($portValid) {
            $normalizedHost = $hostOnly.ToLowerInvariant()
            if ($normalizedHost -eq 'metadata.google.internal' -or $normalizedHost -eq 'localhost' -or $normalizedHost -match '^\d{1,3}(\.\d{1,3}){3}$') {
                return $candidate
            }
        }
    }
    Write-LocalLogWarning ("Ignoring invalid GCE_METADATA_HOST '{0}'; using metadata.google.internal." -f $candidate)
    return $metadataHost
}

function Get-MetadataServerTokenUri {
    $metadataHost = Get-MetadataServerHost
    return ('http://{0}/computeMetadata/v1/instance/service-accounts/default/token' -f $metadataHost)
}

function Get-MetadataServerToken {
    param([int]$TimeoutSec = 30)

    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        throw 'Could not create the metadata server HTTP client.'
    }
    $request = $null
    $response = $null
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri](Get-MetadataServerTokenUri))
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec $TimeoutSec
        if (-not $response.IsSuccessStatusCode) {
            throw ('The metadata server returned HTTP {0}.' -f [int]$response.StatusCode)
        }
        $bodyText = Read-HttpResponseText -Response $response
        if (-not $bodyText -or -not $bodyText.Trim()) {
            throw 'The metadata server response did not include an access token.'
        }
        $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed -or -not $parsed.PSObject.Properties['access_token'] -or -not $parsed.access_token) {
            throw 'The metadata server response did not include an access token.'
        }
        return $parsed
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($request) { try { $request.Dispose() } catch { } }
    }
}

function Get-MetadataServerProjectId {
    $metadataHost = Get-MetadataServerHost
    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        return ''
    }
    $request = $null
    $response = $null
    try {
        $uri = 'http://{0}/computeMetadata/v1/project/project-id' -f $metadataHost
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri]$uri)
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 3
        if (-not $response.IsSuccessStatusCode) {
            return ''
        }
        $bodyText = Read-HttpResponseText -Response $response
        return ([string]$bodyText).Trim()
    }
    catch {
        return ''
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($request) { try { $request.Dispose() } catch { } }
    }
}

function Resolve-GcpProjectId {
    param([AllowEmptyString()][string]$Configured = '')

    if ($Configured -and $Configured.Trim()) {
        return $Configured.Trim()
    }
    if ($script:Credential) {
        $projectId = ''
        if ($script:Credential.PSObject.Properties['ProjectId'] -and $script:Credential.ProjectId) {
            $projectId = ([string]$script:Credential.ProjectId).Trim()
        }
        if ($projectId) {
            return $projectId
        }
        if ([string]$script:Credential.Kind -eq 'MetadataServer') {
            return (Get-MetadataServerProjectId)
        }
    }
    return ''
}

function Invoke-OAuthTokenRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$FormBody
    )

    $client = Get-GcsHttpClient
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($FormBody)
    $attempt = 0
    while ($true) {
        $attempt++
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$Uri)
            $content = [System.Net.Http.ByteArrayContent]::new($bodyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/x-www-form-urlencoded')
            $request.Content = $content
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $bodyText = Read-HttpResponseText -Response $response
                if ($bodyText -and $bodyText.Trim()) {
                    return ($bodyText | ConvertFrom-Json)
                }
                return $null
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = New-HttpErrorInfo -ErrorRecord $_
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = New-HttpErrorInfo -Message 'Google authentication request failed.'
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            $retryDelaySec = Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter
            if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc) -le $retryDelaySec) {
                throw "Google authentication failed: $($errorInfo.Message) (cloud logging flush budget exhausted)"
            }
            Start-Sleep -Seconds $retryDelaySec
            continue
        }
        throw "Google authentication failed: $($errorInfo.Message)"
    }
}

function Get-AuthToken {
    param([switch]$ForceRefresh)

    if (-not $script:Credential) {
        throw 'Google Cloud credentials were not loaded.'
    }
    if (-not $ForceRefresh -and $script:AccessToken -and [DateTime]::UtcNow -lt $script:AccessTokenRefreshAt) {
        return $script:AccessToken
    }

    $response = $null
    switch ($script:Credential.Kind) {
        'ServiceAccount' {
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $headerJson = [ordered]@{ alg = 'RS256'; typ = 'JWT' } | ConvertTo-Json -Compress
            # Request Cloud Logging scope only when cloud logging is enabled for this run.
            $oauthScope = 'https://www.googleapis.com/auth/devstorage.read_write'
            if ($script:CloudLoggingActive -ne $false) {
                $oauthScope += ' https://www.googleapis.com/auth/logging.write'
            }
            $claimsJson = [ordered]@{
                iss   = $script:Credential.ClientEmail
                scope = $oauthScope
                aud   = $script:Credential.TokenUri
                iat   = [long]$now
                exp   = [long]($now + 3600)
            } | ConvertTo-Json -Compress
            $headerPart = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($headerJson))
            $claimsPart = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($claimsJson))
            $signingInput = '{0}.{1}' -f $headerPart, $claimsPart
            $signature = Get-JwtSignatureBytes -SigningInput $signingInput -KeyParameters $script:Credential.KeyParameters
            $assertion = '{0}.{1}' -f $signingInput, (ConvertTo-Base64Url -Bytes $signature)
            $formBody = 'grant_type={0}&assertion={1}' -f [Uri]::EscapeDataString('urn:ietf:params:oauth:grant-type:jwt-bearer'), [Uri]::EscapeDataString($assertion)
            $response = Invoke-OAuthTokenRequest -Uri $script:Credential.TokenUri -FormBody $formBody
        }
        'AuthorizedUser' {
            $encodedClientId = [Uri]::EscapeDataString($script:Credential.ClientId)
            $encodedClientSecret = [Uri]::EscapeDataString($script:Credential.ClientSecret)
            $encodedRefreshToken = [Uri]::EscapeDataString($script:Credential.RefreshToken)
            $formBody = 'grant_type=refresh_token&client_id={0}&client_secret={1}&refresh_token={2}' -f $encodedClientId, $encodedClientSecret, $encodedRefreshToken
            $response = Invoke-OAuthTokenRequest -Uri $script:Credential.TokenUri -FormBody $formBody
        }
        'MetadataServer' {
            $attempt = 0
            while ($true) {
                $attempt++
                try {
                    $remainingSec = Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc
                    if ($remainingSec -le 0) {
                        throw 'Cloud logging flush budget exhausted.'
                    }
                    $metadataTimeoutSec = 30
                    if ($remainingSec -lt $metadataTimeoutSec) {
                        $metadataTimeoutSec = [Math]::Max(1, [int][Math]::Ceiling($remainingSec))
                    }
                    $response = Get-MetadataServerToken -TimeoutSec $metadataTimeoutSec
                    break
                }
                catch {
                    $errorInfo = Get-ApiErrorInfo -ErrorRecord $_
                    if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
                        $retryDelaySec = Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter
                        if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc) -le $retryDelaySec) {
                            throw "Google metadata server authentication failed: $($errorInfo.Message) (cloud logging flush budget exhausted)"
                        }
                        Start-Sleep -Seconds $retryDelaySec
                        continue
                    }
                    throw "Google metadata server authentication failed: $($errorInfo.Message)"
                }
            }
        }
        default {
            throw "Unsupported Google Cloud credential type '$($script:Credential.Kind)'."
        }
    }

    if ($null -eq $response -or -not $response.PSObject.Properties['access_token'] -or -not $response.access_token) {
        throw 'Google authentication response did not include an access token.'
    }
    $script:AccessToken = [string]$response.access_token
    $expiresIn = 3600
    if ($response.PSObject.Properties['expires_in'] -and $response.expires_in) {
        $expiresIn = [int]$response.expires_in
    }
    $script:AccessTokenRefreshAt = [DateTime]::UtcNow.AddSeconds([Math]::Max(60, $expiresIn - 300))
    return $script:AccessToken
}

function Invoke-GcsJsonRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Uri
    )

    $client = Get-GcsHttpClient
    $attempt = 0
    while ($true) {
        $attempt++
        $token = Get-AuthToken
        $request = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), [Uri]$Uri)
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $contentText = Read-HttpResponseText -Response $response
                if ($contentText -and $contentText.Trim()) {
                    return ($contentText | ConvertFrom-Json)
                }
                return $null
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = New-HttpErrorInfo -ErrorRecord $_
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = New-HttpErrorInfo -Message 'Cloud Storage request failed.'
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
            [void](Get-AuthToken -ForceRefresh)
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
            continue
        }
        throw ('Cloud Storage request {0} {1} failed (HTTP {2}): {3}' -f $Method, $Uri, $errorInfo.StatusCode, $errorInfo.Message)
    }
}

function New-GcsResumableSession {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][string]$InitUri,
        [Parameter(Mandatory = $true)][string]$Metadata,
        [Parameter(Mandatory = $true)][string]$ObjectName
    )

    $attempt = 0
    $forceRefresh = $false
    $sessionUri = ''
    while (-not $sessionUri) {
        $attempt++
        $token = Get-AuthToken -ForceRefresh:$forceRefresh
        $forceRefresh = $false
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$InitUri)
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            [void]$request.Headers.TryAddWithoutValidation('X-Upload-Content-Type', 'application/octet-stream')
            $metadataBytes = [System.Text.Encoding]::UTF8.GetBytes($Metadata)
            $content = [System.Net.Http.ByteArrayContent]::new($metadataBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
            $request.Content = $content
            $response = Invoke-HttpClientRequest -Client $Client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $location = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Location'
                if ($location) {
                    $sessionUri = $location
                }
                else {
                    $errorInfo = New-HttpErrorInfo -Message 'The resumable upload session did not return a Location header.'
                }
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
        catch {
            $errorInfo = New-HttpErrorInfo -ErrorRecord $_
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($sessionUri) {
            break
        }
        if ($null -eq $errorInfo) {
            $errorInfo = New-HttpErrorInfo -Message 'Upload session creation failed.'
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
            $forceRefresh = $true
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
            continue
        }
        throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
    }
    return $sessionUri
}
# ===== src/30-sync-engine.ps1 =====

function Write-SyncResultFile {
    param(
        [AllowEmptyString()][string]$Path = '',
        [Parameter(Mandatory = $true)][string]$Status,
        [AllowEmptyString()][string]$Message = '',
        [AllowEmptyString()][string]$SnapshotUri = '',
        $FileCount = $null,
        [AllowEmptyString()][string]$CompanyName = ''
    )

    if (-not $Path -or -not $Path.Trim()) {
        return
    }
    try {
        $targetPath = $Path.Trim()
        $fileCountValue = $null
        if ($null -ne $FileCount) {
            $fileCountValue = [int]$FileCount
        }
        $payload = [ordered]@{
            Status      = $Status
            Message     = [string]$Message
            SnapshotUri = [string]$SnapshotUri
            FileCount   = $fileCountValue
            CompanyName = [string]$CompanyName
            TimestampUtc = [DateTime]::UtcNow.ToString('o')
        } | ConvertTo-Json -Depth 4
        Write-AtomicTextFile -Path $targetPath -Content $payload
    }
    catch { }
}

function Read-GcsUploadFileBytes {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][long]$Offset,
        [Parameter(Mandatory = $true)][long]$Count,
        [Parameter(Mandatory = $true)][long]$ExpectedLength
    )

    # Read exactly the bytes declared in Content-Length. Streaming an unbounded
    # FileStream can write past Content-Length when the file grows during the
    # upload or when only one chunk of a larger file is being sent.
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $fileLength = [long]$stream.Length
        if ($fileLength -ne $ExpectedLength) {
            throw ('The source backup changed during upload: {0}' -f $FilePath)
        }
        if ($Count -le 0) {
            return ,([byte[]]@())
        }
        if ($Offset -gt 0) {
            [void]$stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        }
        $buffer = New-Object byte[] ([int]$Count)
        $readTotal = 0
        while ($readTotal -lt $buffer.Length) {
            $read = $stream.Read($buffer, $readTotal, ($buffer.Length - $readTotal))
            if ($read -le 0) {
                throw ('The source backup changed during upload: {0}' -f $FilePath)
            }
            $readTotal += $read
        }
        return ,$buffer
    }
    finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Send-GcsFile {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$ObjectName,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][long]$Length
    )

    $encodedBucket = [Uri]::EscapeDataString($Bucket)
    $encodedName = [Uri]::EscapeDataString($ObjectName)
    # Existing objects are never overwritten.
    $precondition = '&ifGenerationMatch=0'
    $client = Get-GcsHttpClient
    $smallFileThreshold = [long]$script:SmallFileUploadThreshold

    if ($Length -le $smallFileThreshold) {
        # Small files (including empty ones) use a single streamed media upload.
        $mediaUri = '{0}/b/{1}/o?uploadType=media&name={2}{3}' -f $script:GcsUploadBase, $encodedBucket, $encodedName, $precondition
        $attempt = 0
        $forceRefresh = $false
        while ($true) {
            $attempt++
            $fileInfo = [System.IO.FileInfo]::new($FilePath)
            if (-not $fileInfo.Exists) {
                throw ('Upload of ''{0}'' failed: file not found: {1}' -f $ObjectName, $FilePath)
            }
            $actualLength = [long]$fileInfo.Length
            $token = Get-AuthToken -ForceRefresh:$forceRefresh
            $forceRefresh = $false
            $request = $null
            $content = $null
            $fileStream = $null
            $response = $null
            $errorInfo = $null
            try {
                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$mediaUri)
                [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
                if ($actualLength -le 0) {
                    $emptyBytes = [byte[]]@()
                    $content = [System.Net.Http.ByteArrayContent]::new($emptyBytes)
                    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                    $content.Headers.ContentLength = [long]0
                }
                else {
                    $fileBytes = Read-GcsUploadFileBytes -FilePath $FilePath -Offset 0 -Count $actualLength -ExpectedLength $actualLength
                    $content = [System.Net.Http.ByteArrayContent]::new($fileBytes)
                    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                    $content.Headers.ContentLength = [long]$actualLength
                }
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
                $statusCode = [int]$response.StatusCode
                if ($statusCode -ge 200 -and $statusCode -lt 300) {
                    return (Get-GcsResponseMd5Hash -Response $response)
                }
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
            catch {
                $errorInfo = New-HttpErrorInfo -ErrorRecord $_
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
                if ($content) { try { $content.Dispose() } catch { } }
                if ($fileStream) { try { $fileStream.Dispose() } catch { } }
                if ($request) { try { $request.Dispose() } catch { } }
            }
            if ($null -eq $errorInfo) {
                $errorInfo = New-HttpErrorInfo -Message 'Upload failed with no response.'
            }
            if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
                $forceRefresh = $true
                continue
            }
            if ($errorInfo.Message -match '(?i)source backup changed') {
                throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
            }
            if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
                Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
                continue
            }
            throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
        }
    }

    # Larger files use a resumable session created once and resumed by offset.
    $chunkSize = [long]$script:LargeFileChunkSize
    if ($chunkSize -le 0) {
        $chunkSize = [long](8 * 1024 * 1024)
    }
    $chunkTimeoutSec = [Math]::Max(1, [int]$script:LargeFileChunkTimeoutSec)
    $initUri = '{0}/b/{1}/o?uploadType=resumable{2}' -f $script:GcsUploadBase, $encodedBucket, $precondition
    $metadata = [ordered]@{ name = $ObjectName } | ConvertTo-Json -Compress
    $forceRefresh = $false
    $sessionUri = New-GcsResumableSession -Client $client -InitUri $initUri -Metadata $metadata -ObjectName $ObjectName

    $committedOffset = [long]0
    $needsStatusQuery = $false
    $failureCount = 0
    $fullRangeConfirmCount = 0
    $sessionRecreateCount = 0
    $maxSessionRecreates = 2
    $maxNoProgressAttempts = [Math]::Max(1, [int]$script:MaxAttempts)
    while ($true) {
        $token = Get-AuthToken -ForceRefresh:$forceRefresh
        $forceRefresh = $false
        $errorInfo = $null
        $fatalError = $null
        $progressMade = $false
        $fullRangeWait = $false
        $putNoProgress = $false

        if ($needsStatusQuery) {
            $request = $null
            $content = $null
            $response = $null
            try {
                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Put, [Uri]$sessionUri)
                [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
                $content = [System.Net.Http.StringContent]::new('')
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                $content.Headers.ContentLength = [long]0
                [void]$content.Headers.TryAddWithoutValidation('Content-Range', ('bytes */{0}' -f $Length))
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
                $statusCode = [int]$response.StatusCode
                if ($statusCode -eq 200 -or $statusCode -eq 201) {
                    return (Get-GcsResponseMd5Hash -Response $response)
                }
                if ($statusCode -eq 308) {
                    $queriedOffset = [long]0
                    $rangeHeader = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Range'
                    if ($rangeHeader -and ($rangeHeader -match 'bytes=0-(\d+)')) {
                        $queriedOffset = [long]$Matches[1] + 1
                    }
                    if ($queriedOffset -gt $committedOffset) {
                        $progressMade = $true
                    }
                    $committedOffset = $queriedOffset
                    if ($committedOffset -ge $Length) {
                        # Full range reported by a 308 is not final success; require
                        # an explicit 200/201 from a subsequent status query.
                        $needsStatusQuery = $true
                        $fullRangeWait = $true
                        $fullRangeConfirmCount++
                        if ($fullRangeConfirmCount -ge $maxNoProgressAttempts) {
                            $fatalError = New-HttpErrorInfo -Message 'The resumable upload did not complete.'
                        }
                    }
                    else {
                        $fullRangeConfirmCount = 0
                        $needsStatusQuery = $false
                    }
                }
                else {
                    $errorInfo = Get-HttpResponseErrorInfo -Response $response
                }
            }
            catch {
                $errorInfo = New-HttpErrorInfo -ErrorRecord $_
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
                if ($content) { try { $content.Dispose() } catch { } }
                if ($request) { try { $request.Dispose() } catch { } }
            }
        }

        if ($progressMade) {
            $failureCount = 0
        }

        if ($null -eq $errorInfo -and $null -eq $fatalError -and -not $needsStatusQuery) {
            $request = $null
            $content = $null
            $fileStream = $null
            $response = $null
            try {
                $rangeStart = $committedOffset
                $rangeEnd = [Math]::Min(($Length - 1), ($rangeStart + $chunkSize - 1))
                $chunkLength = [long]($rangeEnd - $rangeStart + 1)
                $chunkBytes = Read-GcsUploadFileBytes -FilePath $FilePath -Offset $rangeStart -Count $chunkLength -ExpectedLength $Length
                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Put, [Uri]$sessionUri)
                [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
                $content = [System.Net.Http.ByteArrayContent]::new($chunkBytes)
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                $content.Headers.ContentLength = [long]$chunkLength
                [void]$content.Headers.TryAddWithoutValidation('Content-Range', ('bytes {0}-{1}/{2}' -f $rangeStart, $rangeEnd, $Length))
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec $chunkTimeoutSec
                $statusCode = [int]$response.StatusCode
                if ($statusCode -ge 200 -and $statusCode -lt 300) {
                    return (Get-GcsResponseMd5Hash -Response $response)
                }
                if ($statusCode -eq 308) {
                    $rangeHeader = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Range'
                    $newOffset = [long]0
                    if ($rangeHeader -and ($rangeHeader -match 'bytes=0-(\d+)')) {
                        $newOffset = [long]$Matches[1] + 1
                    }
                    if ($newOffset -gt $committedOffset) {
                        $committedOffset = $newOffset
                        $progressMade = $true
                        $failureCount = 0
                        $fullRangeConfirmCount = 0
                        if ($committedOffset -ge $Length) {
                            # Full range from PUT still needs explicit 200/201 confirmation.
                            $needsStatusQuery = $true
                            $fullRangeWait = $true
                            $fullRangeConfirmCount = 1
                            if ($fullRangeConfirmCount -ge $maxNoProgressAttempts) {
                                $fatalError = New-HttpErrorInfo -Message 'The resumable upload did not complete.'
                            }
                        }
                        else {
                            $needsStatusQuery = $false
                        }
                    }
                    else {
                        # 308 without forward progress: bound retries and back off.
                        $needsStatusQuery = $true
                        $putNoProgress = $true
                    }
                }
                else {
                    $errorInfo = Get-HttpResponseErrorInfo -Response $response
                }
            }
            catch {
                $errorInfo = New-HttpErrorInfo -ErrorRecord $_
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
                if ($content) { try { $content.Dispose() } catch { } }
                if ($fileStream) { try { $fileStream.Dispose() } catch { } }
                if ($request) { try { $request.Dispose() } catch { } }
            }
        }

        if ($null -ne $fatalError) {
            throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $fatalError.StatusCode, $fatalError.Message)
        }

        if ($null -ne $errorInfo) {
            if ($errorInfo.StatusCode -eq 404 -or $errorInfo.StatusCode -eq 410) {
                if ($sessionRecreateCount -lt $maxSessionRecreates) {
                    $sessionRecreateCount++
                    Write-LocalLogWarning ("Resumable upload session for '{0}' was lost (HTTP {1}); recreating session ({2}/{3})." -f $ObjectName, $errorInfo.StatusCode, $sessionRecreateCount, $maxSessionRecreates)
                    try {
                        $sessionUri = New-GcsResumableSession -Client $client -InitUri $initUri -Metadata $metadata -ObjectName $ObjectName
                    }
                    catch {
                        throw ('Upload of ''{0}'' failed: could not recreate resumable upload session after HTTP {1}: {2}' -f $ObjectName, $errorInfo.StatusCode, $_.Exception.Message)
                    }
                    $committedOffset = [long]0
                    $needsStatusQuery = $false
                    $failureCount = 0
                    $fullRangeConfirmCount = 0
                    continue
                }
                throw ('Upload of ''{0}'' failed (HTTP {1}): resumable upload session expired and could not be recreated: {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
            }
            if ($errorInfo.StatusCode -eq 401) {
                $failureCount++
                if ($failureCount -lt $maxNoProgressAttempts) {
                    $forceRefresh = $true
                    $needsStatusQuery = $true
                    continue
                }
            }
            if ($errorInfo.Message -match '(?i)source backup changed') {
                throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
            }
            if (Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) {
                $failureCount++
                if ($failureCount -lt $maxNoProgressAttempts) {
                    $needsStatusQuery = $true
                    Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $failureCount -RetryAfter $errorInfo.RetryAfter)
                    continue
                }
            }
            throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
        }

        if ($putNoProgress) {
            $failureCount++
            if ($failureCount -ge $maxNoProgressAttempts) {
                throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, 0, 'The resumable upload did not complete.')
            }
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $failureCount)
            continue
        }

        if ($progressMade) {
            $failureCount = 0
        }

        if ($fullRangeWait) {
            Start-Sleep -Seconds ([Math]::Min(5, [Math]::Max(1, $fullRangeConfirmCount)))
            continue
        }

        # A 308 with remaining bytes (or a status query showing partial progress):
        # continue the progress loop without counting it against the failure budget.
        continue
    }
}

function New-GcsSmallUploadContext {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$ObjectName,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$Token,
        [int]$TimeoutSec = 120
    )

    $request = $null
    $content = $null
    $fileStream = $null
    $cts = $null
    try {
        $encodedBucket = [Uri]::EscapeDataString($Bucket)
        $encodedName = [Uri]::EscapeDataString($ObjectName)
        $precondition = '&ifGenerationMatch=0'
        $mediaUri = '{0}/b/{1}/o?uploadType=media&name={2}{3}' -f $script:GcsUploadBase, $encodedBucket, $encodedName, $precondition
        $fileStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $actualLength = [long]$fileStream.Length
        $fileStream.Dispose()
        $fileStream = $null
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$mediaUri)
        [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token")
        if ($actualLength -le 0) {
            $emptyBytes = [byte[]]@()
            $content = [System.Net.Http.ByteArrayContent]::new($emptyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
            $content.Headers.ContentLength = [long]0
        }
        else {
            $fileBytes = Read-GcsUploadFileBytes -FilePath $FilePath -Offset 0 -Count $actualLength -ExpectedLength $actualLength
            $content = [System.Net.Http.ByteArrayContent]::new($fileBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
            $content.Headers.ContentLength = [long]$actualLength
        }
        $request.Content = $content
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([TimeSpan]::FromSeconds([Math]::Max(1, $TimeoutSec)))
        $task = $Client.SendAsync($request, $cts.Token)
        return [pscustomobject]@{
            Task       = $task
            Request    = $request
            Content    = $content
            FileStream = $fileStream
            Cts        = $cts
            ErrorInfo  = $null
        }
    }
    catch {
        $exception = $_.Exception
        $fatalMessage = ''
        if ($exception -is [System.IO.FileNotFoundException] -or $exception -is [System.IO.DirectoryNotFoundException]) {
            $fatalMessage = ('Upload of ''{0}'' failed: file not found: {1}' -f $ObjectName, $FilePath)
        }
        elseif ($exception -is [System.UnauthorizedAccessException]) {
            $fatalMessage = ('Upload of ''{0}'' failed: access denied: {1}' -f $ObjectName, $FilePath)
        }
        elseif ($exception.Message -match '(?i)source backup changed') {
            $fatalMessage = ('Upload of ''{0}'' failed: {1}' -f $ObjectName, $exception.Message)
        }
        if ($request) { try { $request.Dispose() } catch { } }
        if ($content) { try { $content.Dispose() } catch { } }
        if ($fileStream) { try { $fileStream.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        $errorInfo = New-HttpErrorInfo -Message $exception.Message
        if ($fatalMessage) {
            $errorInfo | Add-Member -NotePropertyName FatalMessage -NotePropertyValue $fatalMessage
        }
        return [pscustomobject]@{
            Task       = $null
            Request    = $null
            Content    = $null
            FileStream = $null
            Cts        = $null
            ErrorInfo  = $errorInfo
        }
    }
}

function Complete-GcsSmallUploadContext {
    param([Parameter(Mandatory = $true)]$Context)

    $success = $false
    $errorInfo = $null
    $response = $null
    $md5Hash = ''
    try {
        if ($null -eq $Context.Task) {
            if ($null -ne $Context.ErrorInfo) {
                $errorInfo = $Context.ErrorInfo
            }
            else {
                $errorInfo = New-HttpErrorInfo -Message 'Upload failed with no response.'
            }
        }
        elseif ($Context.Task.IsFaulted) {
            $message = 'Upload request failed.'
            try {
                $exception = $Context.Task.Exception
                if ($null -ne $exception) {
                    $baseException = $exception.GetBaseException()
                    if ($baseException -and $baseException.Message) {
                        $message = [string]$baseException.Message
                    }
                }
            }
            catch { }
            $errorInfo = New-HttpErrorInfo -Message $message
        }
        elseif ($Context.Task.IsCanceled) {
            $errorInfo = New-HttpErrorInfo -Message 'The upload request timed out or was canceled.'
        }
        else {
            $response = $Context.Task.GetAwaiter().GetResult()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $success = $true
                $md5Hash = Get-GcsResponseMd5Hash -Response $response
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
    }
    catch {
        $errorInfo = New-HttpErrorInfo -ErrorRecord $_
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($Context.Content) { try { $Context.Content.Dispose() } catch { } }
        if ($Context.FileStream) { try { $Context.FileStream.Dispose() } catch { } }
        if ($Context.Request) { try { $Context.Request.Dispose() } catch { } }
        if ($Context.Cts) { try { $Context.Cts.Dispose() } catch { } }
    }
    return [pscustomobject]@{
        Success   = $success
        ErrorInfo = $errorInfo
        Md5Hash   = $md5Hash
    }
}

function ConvertTo-PowerShellSingleQuotedLiteral {
    param([AllowEmptyString()][string]$Value)

    if ($null -eq $Value) {
        $Value = ''
    }
    return ("'{0}'" -f $Value.Replace("'", "''"))
}

function Get-GcsLargeUploadBootstrapScript {
    $functionNames = @(
        'Get-CloudLogFlushRemainingSeconds',
        'Get-GcsHttpClient',
        'Invoke-HttpClientRequest',
        'Get-HttpResponseErrorInfo',
        'Read-HttpResponseText',
        'Get-GcsResponseMd5Hash',
        'Get-ResponseHeaderValue',
        'Get-ApiErrorInfo',
        'Get-MetadataHttpClient',
        'Get-MetadataServerHost',
        'Get-MetadataServerTokenUri',
        'Get-MetadataServerToken',
        'ConvertTo-Base64Url',
        'Get-JwtSignatureBytes',
        'Test-TransientStatusCode',
        'Get-RetryDelaySeconds',
        'Invoke-OAuthTokenRequest',
        'Get-AuthToken',
        'New-GcsResumableSession',
        'New-HttpErrorInfo',
        'Initialize-LogFile',
        'Add-LocalLogLine',
        'Write-LocalLogWarning',
        'Add-CloudLogBufferEntry',
        'Get-CloudLogEventName',
        'Read-GcsUploadFileBytes',
        'Send-GcsFile'
    )
    $builder = New-Object System.Text.StringBuilder
    foreach ($name in $functionNames) {
        $command = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
        if ($null -eq $command) {
            continue
        }
        # Bind script-scoped variables to the runspace global scope so the
        # injected functions read the shared upload configuration and client.
        $definitionText = ([string]$command.Definition).Replace('$script:', '$global:')
        if ($definitionText -match '^\s*function\s+') {
            # Register the helpers in the worker's global scope so one runspace
            # can upload every file assigned to it without re-injecting them.
            $definitionText = [regex]::Replace($definitionText, '^(\s*function\s+)', '${1}global:')
            [void]$builder.AppendLine($definitionText)
        }
        else {
            [void]$builder.AppendLine(('function global:{0} {{' -f $name))
            [void]$builder.AppendLine($definitionText)
            [void]$builder.AppendLine('}')
        }
        [void]$builder.AppendLine()
    }
    return $builder.ToString()
}

function New-GcsLargeUploadWorker {
    param()

    $client = Get-GcsHttpClient
    $runspace = $null
    $bootstrapPowerShell = $null
    try {
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.Open()
        $state = $runspace.SessionStateProxy
        $state.SetVariable('GcsUploadBase', $script:GcsUploadBase)
        $state.SetVariable('MaxAttempts', [int]$script:MaxAttempts)
        $state.SetVariable('SmallFileUploadThreshold', [long]$script:SmallFileUploadThreshold)
        $state.SetVariable('LargeFileChunkSize', [long]$script:LargeFileChunkSize)
        $state.SetVariable('LargeFileChunkTimeoutSec', [int]$script:LargeFileChunkTimeoutSec)
        $state.SetVariable('CloudLoggingActive', [bool]$script:CloudLoggingActive)
        $state.SetVariable('CloudLogFlushDeadlineUtc', [datetime]::MaxValue)
        $state.SetVariable('Credential', $script:Credential)
        $state.SetVariable('GcsHttpClient', $client)
        $state.SetVariable('MetadataHttpClient', (Get-MetadataHttpClient))
        $state.SetVariable('AccessToken', [string]$script:AccessToken)
        $state.SetVariable('AccessTokenRefreshAt', $script:AccessTokenRefreshAt)
        $state.SetVariable('LogPath', $script:LogPath)
        $state.SetVariable('LogInitializedPath', $script:LogInitializedPath)
        $state.SetVariable('LogMaxBytes', [long]$script:LogMaxBytes)

        # Execute the helper definitions once in the runspace's global scope.
        $bootstrapPowerShell = [System.Management.Automation.PowerShell]::Create()
        $bootstrapPowerShell.Runspace = $runspace
        [void]$bootstrapPowerShell.AddScript((Get-GcsLargeUploadBootstrapScript))
        [void]$bootstrapPowerShell.Invoke()
        if ($bootstrapPowerShell.Streams.Error.Count -gt 0) {
            $firstBootstrapError = $bootstrapPowerShell.Streams.Error[0]
            throw ('Could not initialize large upload worker: {0}' -f $firstBootstrapError.Exception.Message)
        }

        return [pscustomobject]@{
            Runspace   = $runspace
            Busy       = $false
            TokenEpoch = 0
        }
    }
    catch {
        if ($runspace) {
            try { $runspace.Close() } catch { }
            try { $runspace.Dispose() } catch { }
        }
        throw
    }
    finally {
        if ($bootstrapPowerShell) { try { $bootstrapPowerShell.Dispose() } catch { } }
    }
}

function Start-GcsLargeUploadEntry {
    param(
        [Parameter(Mandatory = $true)]$Worker,
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)]$Item
    )

    $lengthText = ([long]$Item.Length).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    $callStatement = 'Send-GcsFile -Bucket {0} -ObjectName {1} -FilePath {2} -Length {3}' -f `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Bucket), `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Item.ObjectName), `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Item.FilePath), `
        $lengthText
    $powerShell = [System.Management.Automation.PowerShell]::Create()
    try {
        $powerShell.Runspace = $Worker.Runspace
        [void]$powerShell.AddScript($callStatement)
        $asyncResult = $powerShell.BeginInvoke()
        return [pscustomobject]@{
            Item        = $Item
            Worker      = $Worker
            PowerShell  = $powerShell
            AsyncResult = $asyncResult
        }
    }
    catch {
        if ($powerShell) { try { $powerShell.Dispose() } catch { } }
        throw
    }
}

function Close-GcsLargeUploadEntry {
    param($Entry)

    if ($null -eq $Entry) {
        return
    }
    if ($Entry.PowerShell) { try { $Entry.PowerShell.Dispose() } catch { } }
    if ($Entry.Worker) {
        $Entry.Worker.Busy = $false
    }
}

function Close-GcsLargeUploadWorker {
    param($Worker)

    if ($null -eq $Worker) {
        return
    }
    if ($Worker.Runspace) {
        try { $Worker.Runspace.Close() } catch { }
        try { $Worker.Runspace.Dispose() } catch { }
        $Worker.Runspace = $null
    }
}

function Get-LocalFileMd5Info {
    param([Parameter(Mandatory = $true)][string]$Path)

    $md5 = [System.Security.Cryptography.MD5]::Create()
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $hash = $md5.ComputeHash($stream)
    }
    finally {
        if ($stream) { $stream.Dispose() }
        $md5.Dispose()
    }
    return [pscustomobject]@{
        Base64 = [Convert]::ToBase64String($hash)
        Hex    = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    }
}

function Resolve-HashCachePath {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [AllowEmptyString()][string]$HashCachePath = ''
    )

    if ($HashCachePath -and $HashCachePath.Trim()) {
        return $HashCachePath.Trim()
    }
    $stateLeaf = Split-Path -Leaf $StatePath
    if (-not $stateLeaf) {
        return ''
    }
    if ($stateLeaf -match '\.state\.json$') {
        $cacheLeaf = $stateLeaf.Substring(0, $stateLeaf.Length - '.state.json'.Length) + '.hashcache.json'
    }
    else {
        $cacheLeaf = $stateLeaf + '.hashcache.json'
    }
    $stateDirectory = Split-Path -Parent $StatePath
    if ($stateDirectory) {
        return (Join-Path $stateDirectory $cacheLeaf)
    }
    return $cacheLeaf
}

function Get-LocalMd5CacheScope {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [AllowEmptyString()][string]$BucketName = '',
        [AllowEmptyString()][string]$BucketFolderPrefix = '',
        [AllowEmptyString()][string]$CompanySegment = ''
    )

    $sourceRoot = $SourcePath.Trim()
    if ($sourceRoot) {
        $sourceRoot = (Resolve-ComparablePath -Path $sourceRoot).TrimEnd([char[]]@('\', '/'))
        if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
            $sourceRoot = $sourceRoot.ToLowerInvariant()
        }
    }
    # The cache is scoped to one source/destination pair so pointing the app
    # at another source folder or bucket never reuses hashes from the old one.
    return ('v1|source={0}|bucket={1}|prefix={2}|company={3}' -f $sourceRoot, ([string]$BucketName).Trim().ToLowerInvariant(), ([string]$BucketFolderPrefix).Trim([char[]]@('/')), ([string]$CompanySegment).Trim())
}

function Get-BackupFileIdentity {
    param([Parameter(Mandatory = $true)][string]$Path)

    $info = [System.IO.FileInfo]::new($Path)
    return [pscustomobject]@{
        Length            = [long]$info.Length
        LastWriteUtcTicks = [long]$info.LastWriteTimeUtc.Ticks
        CreationUtcTicks  = [long]$info.CreationTimeUtc.Ticks
    }
}

function Test-BackupFileIdentityEqual {
    param(
        [AllowNull()]$First,
        [AllowNull()]$Second
    )

    if ($null -eq $First -or $null -eq $Second) {
        return $false
    }
    try {
        return (([long]$First.Length -eq [long]$Second.Length) -and
            ([long]$First.LastWriteUtcTicks -eq [long]$Second.LastWriteUtcTicks) -and
            ([long]$First.CreationUtcTicks -eq [long]$Second.CreationUtcTicks))
    }
    catch {
        return $false
    }
}

function Remove-UploadedLocalBackupFiles {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()]$Entries,
        [Parameter(Mandatory = $true)][string]$SourcePath
    )

    $deletedCount = 0
    $skippedCount = 0
    $deletedBytes = [long]0
    $failed = New-Object System.Collections.Generic.List[object]

    $sourceRoot = $SourcePath.TrimEnd([char[]]@('\', '/'))
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $file = $null
        if ($entry.PSObject.Properties['File']) { $file = $entry.File }
        if ($null -eq $file) { continue }
        $path = [string]$file.FullName
        if (-not $path) { continue }

        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $skippedCount++
            continue
        }

        # Never delete outside the configured backup folder, even if an entry
        # was tampered with or the path was replaced by a link.
        $isWithinSource = $false
        try {
            $isWithinSource = Test-PathIsWithin -Path $path -ParentPath $sourceRoot
        }
        catch {
            $isWithinSource = $false
        }
        if (-not $isWithinSource) {
            [void]$failed.Add([pscustomobject]@{
                Path   = $path
                Reason = 'The file is outside the backup source folder.'
            })
            continue
        }

        $expectedIdentity = $null
        $currentIdentity = $null
        try {
            $attributes = [System.IO.File]::GetAttributes($path)
            if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [void]$failed.Add([pscustomobject]@{
                    Path   = $path
                    Reason = 'The file is a symbolic link or reparse point.'
                })
                continue
            }
            $expectedIdentity = [pscustomobject]@{
                Length            = [long]$file.Length
                LastWriteUtcTicks = [long]$file.LastWriteTimeUtc.Ticks
                CreationUtcTicks  = [long]$file.CreationTimeUtc.Ticks
            }
            $currentIdentity = Get-BackupFileIdentity -Path $path
        }
        catch {
            [void]$failed.Add([pscustomobject]@{
                Path   = $path
                Reason = $_.Exception.Message
            })
            continue
        }
        if (-not (Test-BackupFileIdentityEqual -First $expectedIdentity -Second $currentIdentity)) {
            [void]$failed.Add([pscustomobject]@{
                Path   = $path
                Reason = 'The file changed after it was uploaded.'
            })
            continue
        }

        $deleteSucceeded = $false
        $lastDeleteError = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                # Delete permanently; System.IO.File.Delete never uses the Recycle
                # Bin. Clear the read-only attribute first because .NET refuses to
                # delete read-only files on Windows.
                $deleteAttributes = [System.IO.File]::GetAttributes($path)
                if (($deleteAttributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    $updatedAttributes = [System.IO.FileAttributes]([int]$deleteAttributes -band (-bnot [int][System.IO.FileAttributes]::ReadOnly))
                    [System.IO.File]::SetAttributes($path, $updatedAttributes)
                }
                [System.IO.File]::Delete($path)
                $lastDeleteError = $null
            }
            catch {
                $lastDeleteError = $_
            }
            if (-not (Test-Path -LiteralPath $path)) {
                $deleteSucceeded = $true
                break
            }
            # Tally or antivirus scanning can briefly hold a freshly written
            # backup open; retry before reporting that it could not be deleted.
            if ($attempt -lt 3) {
                Start-Sleep -Milliseconds (150 * $attempt)
            }
        }
        if (-not $deleteSucceeded) {
            $deleteReason = 'The file still exists after deletion.'
            if ($null -ne $lastDeleteError) {
                $deleteReason = [string]$lastDeleteError.Exception.Message
            }
            [void]$failed.Add([pscustomobject]@{
                Path   = $path
                Reason = $deleteReason
            })
            continue
        }
        $deletedCount++
        $deletedBytes += [long]$expectedIdentity.Length
    }

    return [pscustomobject]@{
        DeletedCount = $deletedCount
        DeletedBytes = $deletedBytes
        SkippedCount = $skippedCount
        FailedCount  = $failed.Count
        Failed       = @($failed.ToArray())
    }
}

function Get-Md5HexFromBase64 {
    param([AllowEmptyString()][string]$Base64 = '')

    if (-not $Base64) {
        return ''
    }
    try {
        $bytes = [Convert]::FromBase64String($Base64)
    }
    catch {
        return ''
    }
    if ($bytes.Length -ne 16) {
        return ''
    }
    return ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
}

function Set-LocalMd5CacheEntry {
    param(
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)][long]$Length,
        [Parameter(Mandatory = $true)][long]$LastWriteUtcTicks,
        [Parameter(Mandatory = $true)][long]$CreationUtcTicks,
        [Parameter(Mandatory = $true)][string]$Md5Base64,
        [Parameter(Mandatory = $true)][long]$ValidatedUtcTicks
    )

    $hex = Get-Md5HexFromBase64 -Base64 $Md5Base64
    if (-not $hex) {
        return
    }
    $Cache[$RelativePath] = [pscustomobject]@{
        Path              = $RelativePath
        Length            = [long]$Length
        LastWriteUtcTicks = [long]$LastWriteUtcTicks
        CreationUtcTicks  = [long]$CreationUtcTicks
        Md5Base64         = [string]$Md5Base64
        Md5Hex            = $hex
        ValidatedUtcTicks = [long]$ValidatedUtcTicks
    }
    $script:HashCacheDirty = $true
}

function Get-LocalMd5CacheEntry {
    param(
        [AllowNull()]$Cache,
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)]$Identity,
        [int]$RevalidateDays = 30
    )

    if ($null -eq $Cache -or -not $Cache.ContainsKey($RelativePath)) {
        return $null
    }
    $entry = $Cache[$RelativePath]
    if ($null -eq $entry) {
        return $null
    }
    if (([long]$entry.Length -ne [long]$Identity.Length) -or
        ([long]$entry.LastWriteUtcTicks -ne [long]$Identity.LastWriteUtcTicks) -or
        ([long]$entry.CreationUtcTicks -ne [long]$Identity.CreationUtcTicks)) {
        return $null
    }
    if (-not $entry.Md5Base64 -or -not $entry.Md5Hex) {
        return $null
    }
    if ($RevalidateDays -le 0) {
        return $null
    }
    try {
        $ageTicks = [DateTime]::UtcNow.Ticks - [long]$entry.ValidatedUtcTicks
        $maxAgeTicks = [TimeSpan]::FromDays($RevalidateDays).Ticks
        if ($ageTicks -lt 0 -or $ageTicks -gt $maxAgeTicks) {
            return $null
        }
    }
    catch {
        return $null
    }
    return $entry
}

function Get-LocalFileMd5InfoCached {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [int]$RevalidateDays = 30,
        [AllowNull()][System.Collections.Generic.Dictionary[string,object]]$PrecomputedHashes = $null
    )

    $identity = Get-BackupFileIdentity -Path $Path
    if ($null -ne $PrecomputedHashes -and $PrecomputedHashes.ContainsKey($RelativePath)) {
        $precomputed = $PrecomputedHashes[$RelativePath]
        if ($null -ne $precomputed) {
            $precomputedIdentity = [pscustomobject]@{
                Length            = [long]$precomputed.Length
                LastWriteUtcTicks = [long]$precomputed.LastWriteUtcTicks
                CreationUtcTicks  = [long]$precomputed.CreationUtcTicks
            }
            if (Test-BackupFileIdentityEqual -First $precomputedIdentity -Second $identity) {
                $precomputedHex = Get-Md5HexFromBase64 -Base64 ([string]$precomputed.Md5Base64)
                if ($precomputedHex) {
                    Set-LocalMd5CacheEntry -Cache $Cache -RelativePath $RelativePath `
                        -Length $identity.Length -LastWriteUtcTicks $identity.LastWriteUtcTicks `
                        -CreationUtcTicks $identity.CreationUtcTicks `
                        -Md5Base64 ([string]$precomputed.Md5Base64) `
                        -ValidatedUtcTicks ([DateTime]::UtcNow.Ticks)
                    return [pscustomobject]@{
                        Base64 = [string]$precomputed.Md5Base64
                        Hex    = $precomputedHex
                    }
                }
            }
        }
    }

    $cachedEntry = Get-LocalMd5CacheEntry -Cache $Cache -RelativePath $RelativePath -Identity $identity -RevalidateDays $RevalidateDays
    if ($null -ne $cachedEntry) {
        return [pscustomobject]@{
            Base64 = [string]$cachedEntry.Md5Base64
            Hex    = [string]$cachedEntry.Md5Hex
        }
    }

    $localHash = Get-LocalFileMd5Info -Path $Path
    $identityAfterHash = Get-BackupFileIdentity -Path $Path
    if (Test-BackupFileIdentityEqual -First $identity -Second $identityAfterHash) {
        Set-LocalMd5CacheEntry -Cache $Cache -RelativePath $RelativePath `
            -Length $identityAfterHash.Length -LastWriteUtcTicks $identityAfterHash.LastWriteUtcTicks `
            -CreationUtcTicks $identityAfterHash.CreationUtcTicks `
            -Md5Base64 $localHash.Base64 -ValidatedUtcTicks ([DateTime]::UtcNow.Ticks)
    }
    return $localHash
}

function Set-LocalMd5CacheFromUpload {
    param(
        [AllowNull()][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [AllowNull()]$Item,
        [AllowEmptyString()][string]$Md5Base64 = ''
    )

    if ($null -eq $Cache -or $null -eq $Item -or -not $Md5Base64) {
        return
    }
    $relativePath = ''
    if ($Item.PSObject.Properties['RelativePath'] -and $Item.RelativePath) {
        $relativePath = [string]$Item.RelativePath
    }
    if (-not $relativePath) {
        return
    }
    $identityBefore = $null
    if ($Item.PSObject.Properties['IdentityBefore']) {
        $identityBefore = $Item.IdentityBefore
    }
    if ($null -eq $identityBefore) {
        return
    }
    $identityAfter = $null
    try {
        $identityAfter = Get-BackupFileIdentity -Path ([string]$Item.FilePath)
    }
    catch {
        return
    }
    if (-not (Test-BackupFileIdentityEqual -First $identityBefore -Second $identityAfter)) {
        return
    }
    if (-not (Get-Md5HexFromBase64 -Base64 $Md5Base64)) {
        return
    }
    Set-LocalMd5CacheEntry -Cache $Cache -RelativePath $relativePath `
        -Length $identityAfter.Length -LastWriteUtcTicks $identityAfter.LastWriteUtcTicks `
        -CreationUtcTicks $identityAfter.CreationUtcTicks -Md5Base64 $Md5Base64 `
        -ValidatedUtcTicks ([DateTime]::UtcNow.Ticks)
}

function Read-LocalMd5Cache {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowEmptyString()][string]$CacheScope = ''
    )

    $entries = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
    $result = [pscustomobject]@{
        Entries = $entries
        Exists  = $false
        Loaded  = $false
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $result
    }
    $result.Exists = $true
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        if (-not $raw -or -not $raw.Trim()) {
            return $result
        }
        $document = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $document) {
            return $result
        }
        $version = 0
        if ($document.PSObject.Properties['Version']) {
            try { $version = [int]$document.Version } catch { $version = 0 }
        }
        if ($version -ne 1) {
            Write-LocalLogWarning ("Ignoring MD5 cache '{0}' with unsupported version {1}." -f $Path, $version)
            return $result
        }
        $documentScope = ''
        if ($document.PSObject.Properties['Scope'] -and $null -ne $document.Scope) {
            $documentScope = [string]$document.Scope
        }
        if ($CacheScope -and ($documentScope -cne $CacheScope)) {
            # The cache belongs to a different source/destination (or predates
            # cache scoping). Discard it and mark it dirty so the next save
            # rewrites the file with the current scope.
            $script:HashCacheDirty = $true
            return $result
        }
        $rawEntries = @()
        if ($document.PSObject.Properties['Entries'] -and $null -ne $document.Entries) {
            $rawEntries = @($document.Entries)
        }
        foreach ($rawEntry in $rawEntries) {
            if ($null -eq $rawEntry) { continue }
            if (-not $rawEntry.PSObject.Properties['Path'] -or -not $rawEntry.Path) { continue }
            if (-not $rawEntry.PSObject.Properties['Md5Base64'] -or -not $rawEntry.Md5Base64) { continue }
            $relativePath = [string]$rawEntry.Path
            $md5Base64 = [string]$rawEntry.Md5Base64
            $md5Hex = Get-Md5HexFromBase64 -Base64 $md5Base64
            if (-not $md5Hex) { continue }
            $length = [long]0
            $lastWriteTicks = [long]0
            $creationTicks = [long]0
            $validatedTicks = [long]0
            if (-not $rawEntry.PSObject.Properties['Length']) { continue }
            if (-not $rawEntry.PSObject.Properties['LastWriteUtcTicks']) { continue }
            if (-not $rawEntry.PSObject.Properties['CreationUtcTicks']) { continue }
            if (-not $rawEntry.PSObject.Properties['ValidatedUtcTicks']) { continue }
            if (-not [long]::TryParse([string]$rawEntry.Length, [ref]$length)) { continue }
            if (-not [long]::TryParse([string]$rawEntry.LastWriteUtcTicks, [ref]$lastWriteTicks)) { continue }
            if (-not [long]::TryParse([string]$rawEntry.CreationUtcTicks, [ref]$creationTicks)) { continue }
            if (-not [long]::TryParse([string]$rawEntry.ValidatedUtcTicks, [ref]$validatedTicks)) { continue }
            if ($length -lt 0 -or $lastWriteTicks -lt 0 -or $creationTicks -lt 0 -or $validatedTicks -le 0) { continue }
            $entries[$relativePath] = [pscustomobject]@{
                Path              = $relativePath
                Length            = $length
                LastWriteUtcTicks = $lastWriteTicks
                CreationUtcTicks  = $creationTicks
                Md5Base64         = $md5Base64
                Md5Hex            = $md5Hex
                ValidatedUtcTicks = $validatedTicks
            }
        }
        $result.Loaded = $true
    }
    catch {
        $entries.Clear()
        Write-LocalLogWarning ("Ignoring unreadable MD5 cache '{0}': {1}" -f $Path, $_.Exception.Message)
    }
    return $result
}

function Save-LocalMd5Cache {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [AllowNull()][string[]]$CurrentRelativePaths = $null,
        [AllowEmptyString()][string]$CacheScope = ''
    )

    if (-not $Path) {
        return
    }
    if ($null -ne $CurrentRelativePaths) {
        $keep = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::Ordinal)
        foreach ($relativePath in $CurrentRelativePaths) {
            if ($relativePath) { [void]$keep.Add([string]$relativePath) }
        }
        $removedAny = $false
        foreach ($key in @($Cache.Keys)) {
            if (-not $keep.Contains([string]$key)) {
                [void]$Cache.Remove($key)
                $removedAny = $true
            }
        }
        if ($removedAny) {
            $script:HashCacheDirty = $true
        }
    }
    # Save only when an entry changed or stale keys were pruned; unchanged
    # runs and no-op phases skip the full JSON rewrite.
    if (-not $script:HashCacheDirty) {
        return
    }
    try {
        $entryList = New-Object System.Collections.Generic.List[object]
        $sortedKeys = New-Object string[] $Cache.Count
        $Cache.Keys.CopyTo($sortedKeys, 0)
        [System.Array]::Sort($sortedKeys, [System.Collections.IComparer][System.StringComparer]::Ordinal)
        foreach ($key in $sortedKeys) {
            $entry = $Cache[$key]
            if ($null -eq $entry) { continue }
            [void]$entryList.Add([ordered]@{
                Path              = [string]$entry.Path
                Length            = ([long]$entry.Length).ToString([System.Globalization.CultureInfo]::InvariantCulture)
                LastWriteUtcTicks = ([long]$entry.LastWriteUtcTicks).ToString([System.Globalization.CultureInfo]::InvariantCulture)
                CreationUtcTicks  = ([long]$entry.CreationUtcTicks).ToString([System.Globalization.CultureInfo]::InvariantCulture)
                Md5Base64         = [string]$entry.Md5Base64
                ValidatedUtcTicks = ([long]$entry.ValidatedUtcTicks).ToString([System.Globalization.CultureInfo]::InvariantCulture)
            })
        }
        $document = [ordered]@{
            Version = 1
            Scope   = $CacheScope
            Entries = @($entryList.ToArray())
        }
        $json = $document | ConvertTo-Json -Depth 5
        Write-AtomicTextFile -Path $Path -Content $json
        $script:HashCacheDirty = $false
    }
    catch {
        Write-LocalLogWarning ("Could not save MD5 cache '{0}': {1}" -f $Path, $_.Exception.Message)
    }
}

function Get-LocalMd5CacheHashCandidates {
    param(
        [Parameter(Mandatory = $true)]$Entries,
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [int]$RevalidateDays = 30
    )

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $Entries) {
        if (-not $entry.PSObject.Properties['RelativePath'] -or -not $entry.RelativePath) {
            continue
        }
        $relativePath = [string]$entry.RelativePath
        $identity = $null
        try {
            $identity = Get-BackupFileIdentity -Path $entry.File.FullName
        }
        catch {
            continue
        }
        if ($null -ne (Get-LocalMd5CacheEntry -Cache $Cache -RelativePath $relativePath -Identity $identity -RevalidateDays $RevalidateDays)) {
            continue
        }
        # Paths missing from the cache are candidates too: after a cache delete,
        # corruption or upgrade the cache is empty and these are the files that
        # would otherwise be hashed synchronously one at a time.
        $baseObjectName = ''
        $folderPath = ''
        $fileName = ''
        if ($entry.PSObject.Properties['FolderPath'] -and $entry.FolderPath) {
            $folderPath = [string]$entry.FolderPath
        }
        if ($entry.PSObject.Properties['FileName'] -and $entry.FileName) {
            $fileName = [string]$entry.FileName
        }
        if ($fileName) {
            $baseObjectName = Join-GcsObjectName -FolderPath $folderPath -FileName $fileName
        }
        [void]$candidates.Add([pscustomobject]@{
            RelativePath   = $relativePath
            Path           = $entry.File.FullName
            BaseObjectName = $baseObjectName
            FolderPath     = $folderPath
            FileName       = $fileName
        })
    }
    return @($candidates.ToArray())
}

function Start-LocalMd5HashJob {
    param([Parameter(Mandatory = $true)]$Items)

    $itemList = @($Items)
    if ($itemList.Count -eq 0) {
        return $null
    }
    $workerCount = [int]$script:HashConcurrency
    if ($workerCount -lt 1) { $workerCount = 1 }
    if ($workerCount -gt $itemList.Count) { $workerCount = $itemList.Count }
    $runspacePool = $null
    $workers = New-Object System.Collections.Generic.List[object]
    try {
        $scriptText = @'
param($Items)
$results = New-Object System.Collections.Generic.List[object]
foreach ($item in @($Items)) {
    try {
        $path = [string]$item.Path
        $relativePath = [string]$item.RelativePath
        if (-not $path -or -not $relativePath) { continue }
        $info = [System.IO.FileInfo]::new($path)
        $length = [long]$info.Length
        $lastWriteTicks = [long]$info.LastWriteTimeUtc.Ticks
        $creationTicks = [long]$info.CreationTimeUtc.Ticks
        $md5 = [System.Security.Cryptography.MD5]::Create()
        $stream = $null
        try {
            $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            $hash = $md5.ComputeHash($stream)
        }
        finally {
            if ($stream) { $stream.Dispose() }
            $md5.Dispose()
        }
        $afterInfo = [System.IO.FileInfo]::new($path)
        if (([long]$afterInfo.Length -ne $length) -or
            ([long]$afterInfo.LastWriteTimeUtc.Ticks -ne $lastWriteTicks) -or
            ([long]$afterInfo.CreationTimeUtc.Ticks -ne $creationTicks)) {
            continue
        }
        [void]$results.Add([pscustomobject]@{
            RelativePath      = $relativePath
            Length            = $length
            LastWriteUtcTicks = $lastWriteTicks
            CreationUtcTicks  = $creationTicks
            Md5Base64         = [Convert]::ToBase64String($hash)
        })
    }
    catch { }
}
$results
'@
        $runspacePool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $workerCount)
        $runspacePool.Open()
        for ($workerIndex = 0; $workerIndex -lt $workerCount; $workerIndex++) {
            # Deal the items round-robin so one worker does not get all the big files.
            $chunk = New-Object System.Collections.Generic.List[object]
            for ($itemIndex = $workerIndex; $itemIndex -lt $itemList.Count; $itemIndex += $workerCount) {
                [void]$chunk.Add($itemList[$itemIndex])
            }
            if ($chunk.Count -eq 0) { continue }
            $powerShell = [System.Management.Automation.PowerShell]::Create()
            $powerShell.RunspacePool = $runspacePool
            [void]$powerShell.AddScript($scriptText).AddArgument($chunk.ToArray())
            $asyncResult = $powerShell.BeginInvoke()
            [void]$workers.Add([pscustomobject]@{
                PowerShell  = $powerShell
                AsyncResult = $asyncResult
            })
        }
        return [pscustomobject]@{
            Workers = $workers
            Pool    = $runspacePool
        }
    }
    catch {
        foreach ($worker in $workers) {
            if ($null -eq $worker -or $null -eq $worker.PowerShell) { continue }
            try { $worker.PowerShell.Stop() } catch { }
            try { $worker.PowerShell.Dispose() } catch { }
        }
        if ($runspacePool) {
            try { $runspacePool.Close() } catch { }
            try { $runspacePool.Dispose() } catch { }
        }
        throw
    }
}

function Stop-LocalMd5HashJob {
    param([AllowNull()]$Job)

    if ($null -eq $Job) {
        return
    }
    $workers = $Job.Workers
    if ($null -eq $workers) { $workers = @() }
    foreach ($worker in $workers) {
        if ($null -eq $worker -or $null -eq $worker.PowerShell) { continue }
        try { $worker.PowerShell.Stop() } catch { }
        try { $worker.PowerShell.Dispose() } catch { }
    }
    if ($Job.Pool) {
        try { $Job.Pool.Close() } catch { }
        try { $Job.Pool.Dispose() } catch { }
    }
}

function Merge-LocalMd5HashResults {
    param(
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [AllowNull()]$Results
    )

    if ($null -eq $Results) {
        return
    }
    $nowTicks = [DateTime]::UtcNow.Ticks
    foreach ($key in @($Results.Keys)) {
        $item = $Results[$key]
        if ($null -eq $item) { continue }
        Set-LocalMd5CacheEntry -Cache $Cache -RelativePath ([string]$key) `
            -Length ([long]$item.Length) -LastWriteUtcTicks ([long]$item.LastWriteUtcTicks) `
            -CreationUtcTicks ([long]$item.CreationUtcTicks) -Md5Base64 ([string]$item.Md5Base64) `
            -ValidatedUtcTicks $nowTicks
    }
}

function Complete-LocalMd5HashJob {
    param([Parameter(Mandatory = $true)]$Job)

    $results = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
    $errorMessage = ''
    $workers = $Job.Workers
    if ($null -eq $workers) { $workers = @() }
    try {
        foreach ($worker in $workers) {
            if ($null -eq $worker -or $null -eq $worker.PowerShell) { continue }
            try {
                $output = @($worker.PowerShell.EndInvoke($worker.AsyncResult))
                foreach ($item in $output) {
                    if ($null -eq $item) { continue }
                    if (-not $item.PSObject.Properties['RelativePath'] -or -not $item.RelativePath) { continue }
                    if (-not $item.PSObject.Properties['Md5Base64'] -or -not $item.Md5Base64) { continue }
                    $relativePath = [string]$item.RelativePath
                    $md5Base64 = [string]$item.Md5Base64
                    if (-not (Get-Md5HexFromBase64 -Base64 $md5Base64)) { continue }
                    try {
                        $length = [long]$item.Length
                        $lastWriteTicks = [long]$item.LastWriteUtcTicks
                        $creationTicks = [long]$item.CreationUtcTicks
                    }
                    catch { continue }
                    $results[$relativePath] = [pscustomobject]@{
                        RelativePath      = $relativePath
                        Length            = $length
                        LastWriteUtcTicks = $lastWriteTicks
                        CreationUtcTicks  = $creationTicks
                        Md5Base64         = $md5Base64
                    }
                }
                if (-not $errorMessage -and $worker.PowerShell.Streams.Error.Count -gt 0) {
                    $errorMessage = [string]$worker.PowerShell.Streams.Error[0]
                }
            }
            catch {
                # One failed worker must not discard the hashes the others computed.
                if (-not $errorMessage) {
                    $errorMessage = $_.Exception.Message
                }
            }
            finally {
                try { $worker.PowerShell.Dispose() } catch { }
            }
        }
    }
    finally {
        if ($Job.Pool) {
            try { $Job.Pool.Close() } catch { }
            try { $Job.Pool.Dispose() } catch { }
        }
    }
    if ($errorMessage) {
        Write-LocalLogWarning ("Background MD5 hashing failed; continuing with cached/synchronous hashes: {0}" -f $errorMessage)
    }
    return [pscustomobject]@{ Entries = $results }
}

function Get-VersionedFileName {
    param(
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][string]$VersionSuffix
    )

    $extension = [System.IO.Path]::GetExtension($FileName)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    if (-not $baseName) {
        return ('{0}-{1}' -f $FileName, $VersionSuffix)
    }
    return ('{0}-{1}{2}' -f $baseName, $VersionSuffix, $extension)
}

function Get-VersionNameParts {
    param(
        [Parameter(Mandatory = $true)][string]$FileName
    )

    $extension = [System.IO.Path]::GetExtension($FileName)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    if (-not $baseName) {
        return [pscustomobject]@{ Prefix = ('{0}-' -f $FileName); Extension = '' }
    }
    return [pscustomobject]@{ Prefix = ('{0}-' -f $baseName); Extension = $extension }
}

function Get-VersionedLeafObjectName {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FolderPath,
        [Parameter(Mandatory = $true)][string]$Prefix,
        [AllowEmptyString()][string]$Extension = '',
        [Parameter(Mandatory = $true)][string]$Leaf
    )

    if (-not $Leaf.StartsWith($Prefix, [System.StringComparison]::Ordinal)) {
        return ''
    }
    if ($Extension -and -not $Leaf.EndsWith($Extension, [System.StringComparison]::Ordinal)) {
        return ''
    }
    if ($Leaf.Length -le ($Prefix.Length + $Extension.Length)) {
        return ''
    }
    $suffixLength = $Leaf.Length - $Prefix.Length - $Extension.Length
    $versionSuffixPart = $Leaf.Substring($Prefix.Length, $suffixLength)
    # Timestamped names (yyyyMMdd-HHmmss with an optional -N collision
    # counter) and legacy content-hash names (12 or 32 hex digits).
    if ($versionSuffixPart -notmatch '^(\d{8}-\d{6}(-\d+)?|[0-9a-f]{12}|[0-9a-f]{32})$') {
        return ''
    }
    if ($FolderPath) {
        return ('{0}/{1}' -f $FolderPath, $Leaf)
    }
    return $Leaf
}

function Get-VersionedObjectNames {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FolderPath,
        [Parameter(Mandatory = $true)][string]$FileName,
        [AllowNull()][System.Collections.Generic.List[string]]$FolderLeaves
    )

    $names = New-Object System.Collections.Generic.List[string]
    if ($null -eq $FolderLeaves) {
        return @()
    }
    $parts = Get-VersionNameParts -FileName $FileName
    foreach ($leaf in $FolderLeaves) {
        $objectName = Get-VersionedLeafObjectName -FolderPath $FolderPath -Prefix $parts.Prefix -Extension $parts.Extension -Leaf $leaf
        if ($objectName) {
            [void]$names.Add($objectName)
        }
    }
    return @($names.ToArray())
}

function Get-VersionedObjectNamesFromSortedLeaves {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FolderPath,
        [Parameter(Mandatory = $true)][string]$FileName,
        [AllowNull()][string[]]$SortedLeaves
    )

    $names = New-Object System.Collections.Generic.List[string]
    if ($null -eq $SortedLeaves -or $SortedLeaves.Length -eq 0) {
        return @()
    }
    $parts = Get-VersionNameParts -FileName $FileName
    # Lower-bound binary search for the first leaf at or after the version
    # prefix so a folder with many objects is not rescanned for every file.
    $low = 0
    $high = $SortedLeaves.Length
    while ($low -lt $high) {
        $mid = [int](($low + $high) / 2)
        if ([System.StringComparer]::Ordinal.Compare($SortedLeaves[$mid], $parts.Prefix) -lt 0) {
            $low = $mid + 1
        }
        else {
            $high = $mid
        }
    }
    for ($index = $low; $index -lt $SortedLeaves.Length; $index++) {
        $leaf = $SortedLeaves[$index]
        if (-not $leaf.StartsWith($parts.Prefix, [System.StringComparison]::Ordinal)) {
            break
        }
        $objectName = Get-VersionedLeafObjectName -FolderPath $FolderPath -Prefix $parts.Prefix -Extension $parts.Extension -Leaf $leaf
        if ($objectName) {
            [void]$names.Add($objectName)
        }
    }
    return @($names.ToArray())
}

function Add-GcsExistingObjects {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$JsonBase,
        [Parameter(Mandatory = $true)][string[]]$Prefixes,
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Map
    )

    $encodedBucket = [Uri]::EscapeDataString($Bucket)
    $seenPrefixes = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::Ordinal)
    foreach ($prefixValue in $Prefixes) {
        $prefix = ([string]$prefixValue).Trim([char[]]@('/'))
        $prefixWithSlash = if ($prefix) { $prefix + '/' } else { '' }
        if (-not $seenPrefixes.Add($prefixWithSlash)) {
            continue
        }
        $pageToken = ''
        $pageCount = 0
        do {
            $pageCount++
            if ($pageCount -gt 1000) {
                throw ("Too many object listing pages under '{0}'." -f $prefixWithSlash)
            }
            $query = 'prefix={0}&fields={1}' -f [Uri]::EscapeDataString($prefixWithSlash), [Uri]::EscapeDataString('items(name,md5Hash,size),nextPageToken')
            if (-not $prefix) {
                # Bucket-root files: list only top-level objects, not every folder.
                $query += '&delimiter=' + [Uri]::EscapeDataString('/')
            }
            if ($pageToken) {
                $query += '&pageToken={0}' -f [Uri]::EscapeDataString($pageToken)
            }
            $listUri = '{0}/b/{1}/o?{2}' -f $JsonBase, $encodedBucket, $query
            $listing = Invoke-GcsJsonRequest -Method Get -Uri $listUri
            if ($null -eq $listing) {
                break
            }
            if ($listing.PSObject.Properties['items'] -and $null -ne $listing.items) {
                foreach ($item in @($listing.items)) {
                    $objectName = ''
                    if ($item.PSObject.Properties['name'] -and $item.name) {
                        $objectName = [string]$item.name
                    }
                    if (-not $objectName) {
                        continue
                    }
                    $md5Hash = ''
                    if ($item.PSObject.Properties['md5Hash'] -and $item.md5Hash) {
                        $md5Hash = [string]$item.md5Hash
                    }
                    $size = [long]-1
                    if ($item.PSObject.Properties['size'] -and $null -ne $item.size -and [string]$item.size) {
                        try { $size = [long][string]$item.size } catch { $size = [long]-1 }
                    }
                    $Map[$objectName] = [pscustomobject]@{
                        Md5Hash = $md5Hash
                        Size    = $size
                    }
                }
            }
            $pageToken = ''
            if ($listing.PSObject.Properties['nextPageToken'] -and $listing.nextPageToken) {
                $pageToken = [string]$listing.nextPageToken
            }
        } while ($pageToken)
    }
}

function Get-LocalHashForPlanEntry {
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [AllowEmptyString()][string]$RelativePath = '',
        [Parameter(Mandatory = $true)][System.Collections.Generic.Dictionary[string,object]]$Cache,
        [int]$RevalidateDays = 30,
        [AllowNull()][System.Collections.Generic.Dictionary[string,object]]$PrecomputedHashes = $null
    )

    if ($RelativePath) {
        return (Get-LocalFileMd5InfoCached -Path $Entry.File.FullName -RelativePath $RelativePath `
            -Cache $Cache -RevalidateDays $RevalidateDays -PrecomputedHashes $PrecomputedHashes)
    }
    return (Get-LocalFileMd5Info -Path $Entry.File.FullName)
}

function New-GcsMirrorUploadPlan {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$JsonBase,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()]$Entries,
        [Parameter(Mandatory = $true)][string[]]$UploadFolders,
        [AllowNull()][System.Collections.Generic.Dictionary[string,object]]$HashCache = $null,
        [int]$HashCacheRevalidateDays = 30,
        [string]$VersionTimestamp = ''
    )

    if (-not $VersionTimestamp) {
        $VersionTimestamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
    }

    # Existing objects are never overwritten. Each local file either matches an
    # existing object under its base name or a timestamped/legacy version name
    # (skip), or is uploaded under a new timestamped version name.
    $existing = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
    $cacheEntries = $HashCache
    if ($null -eq $cacheEntries) {
        $cacheEntries = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
    }
    $hashJob = $null
    $hashCandidates = @()
    $precomputedHashes = $null
    if ($null -ne $HashCache) {
        $hashCandidates = @(Get-LocalMd5CacheHashCandidates -Entries $Entries -Cache $cacheEntries -RevalidateDays $HashCacheRevalidateDays)
        if ($hashCandidates.Count -gt 0) {
            try {
                $hashJob = Start-LocalMd5HashJob -Items $hashCandidates
            }
            catch {
                $hashJob = $null
                Write-LocalLogWarning ("Could not start background MD5 hashing; continuing synchronously: {0}" -f $_.Exception.Message)
            }
        }
    }
    try {
        Add-GcsExistingObjects -Bucket $Bucket -JsonBase $JsonBase -Prefixes $UploadFolders -Map $existing
        $existingLeafsByFolder = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' -ArgumentList ([System.StringComparer]::Ordinal)
        foreach ($existingName in $existing.Keys) {
            $slashIndex = $existingName.LastIndexOf('/')
            if ($slashIndex -ge 0) {
                $existingFolder = $existingName.Substring(0, $slashIndex)
                $existingLeaf = $existingName.Substring($slashIndex + 1)
            }
            else {
                $existingFolder = ''
                $existingLeaf = $existingName
            }
            if (-not $existingLeafsByFolder.ContainsKey($existingFolder)) {
                $existingLeafsByFolder[$existingFolder] = New-Object System.Collections.Generic.List[string]
            }
            [void]$existingLeafsByFolder[$existingFolder].Add($existingLeaf)
        }
        # Sorted per-folder leaf index for binary-search lookups during planning.
        $existingSortedLeafsByFolder = New-Object 'System.Collections.Generic.Dictionary[string,string[]]' -ArgumentList ([System.StringComparer]::Ordinal)
        foreach ($folderKey in @($existingLeafsByFolder.Keys)) {
            $sortedLeaves = $existingLeafsByFolder[$folderKey].ToArray()
            [System.Array]::Sort($sortedLeaves, [System.Collections.IComparer][System.StringComparer]::Ordinal)
            $existingSortedLeafsByFolder[$folderKey] = $sortedLeaves
        }
        if ($null -ne $hashJob) {
            # Hashes are only compared against files that already have an object
            # in the bucket (base name, timestamped version or legacy hash name).
            # When the listing shows none of the candidates have one (for example
            # the very first sync), skip the pre-hash work.
            $hashNeeded = $false
            foreach ($candidate in $hashCandidates) {
                if ($candidate.BaseObjectName -and $existing.ContainsKey($candidate.BaseObjectName)) {
                    $hashNeeded = $true
                    break
                }
                if ($candidate.FileName) {
                    $candidateFolderPath = [string]$candidate.FolderPath
                    $candidateLeaves = $null
                    if ($existingSortedLeafsByFolder.ContainsKey($candidateFolderPath)) {
                        $candidateLeaves = $existingSortedLeafsByFolder[$candidateFolderPath]
                    }
                    if (@(Get-VersionedObjectNamesFromSortedLeaves -FolderPath $candidateFolderPath -FileName ([string]$candidate.FileName) -SortedLeaves $candidateLeaves).Count -gt 0) {
                        $hashNeeded = $true
                        break
                    }
                }
            }
            if (-not $hashNeeded) {
                Stop-LocalMd5HashJob -Job $hashJob
                $hashJob = $null
            }
            else {
                $precomputedHashes = (Complete-LocalMd5HashJob -Job $hashJob).Entries
                $hashJob = $null
                if ($null -ne $HashCache) {
                    Merge-LocalMd5HashResults -Cache $cacheEntries -Results $precomputedHashes
                }
            }
        }
    }
    catch {
        if ($null -ne $hashJob) {
            Stop-LocalMd5HashJob -Job $hashJob
            $hashJob = $null
        }
        throw
    }

    $uploadEntries = New-Object System.Collections.Generic.List[object]
    $skippedCount = 0
    $newVersionCount = 0
    :entryLoop foreach ($entry in $Entries) {
        $relativePath = ''
        if ($entry.PSObject.Properties['RelativePath'] -and $entry.RelativePath) {
            $relativePath = [string]$entry.RelativePath
        }
        $entryFolderPath = [string]$entry.FolderPath
        $baseObjectName = Join-GcsObjectName -FolderPath $entryFolderPath -FileName ([string]$entry.FileName)
        $hasBaseObject = $existing.ContainsKey($baseObjectName)
        $localHash = $null
        if ($hasBaseObject) {
            $baseObject = $existing[$baseObjectName]
            $localHash = Get-LocalHashForPlanEntry -Entry $entry -RelativePath $relativePath -Cache $cacheEntries -RevalidateDays $HashCacheRevalidateDays -PrecomputedHashes $precomputedHashes
            $remoteHash = ''
            if ($baseObject.PSObject.Properties['Md5Hash'] -and $baseObject.Md5Hash) {
                $remoteHash = [string]$baseObject.Md5Hash
            }
            $remoteSize = [long]-1
            if ($baseObject.PSObject.Properties['Size'] -and $null -ne $baseObject.Size) {
                $remoteSize = [long]$baseObject.Size
            }
            if ($remoteHash -and ($remoteHash -ceq $localHash.Base64) -and (($remoteSize -lt 0) -or ($remoteSize -eq [long]$entry.File.Length))) {
                $skippedCount++
                continue
            }
        }

        # A previous run may already have uploaded this exact content under a
        # timestamped or legacy content-hashed version name. Reuse it instead of
        # uploading the same bytes again.
        $folderLeaves = $null
        if ($existingSortedLeafsByFolder.ContainsKey($entryFolderPath)) {
            $folderLeaves = $existingSortedLeafsByFolder[$entryFolderPath]
        }
        $versionObjectNames = @(Get-VersionedObjectNamesFromSortedLeaves -FolderPath $entryFolderPath -FileName $entry.FileName -SortedLeaves $folderLeaves)
        if ($versionObjectNames.Count -gt 0) {
            if ($null -eq $localHash) {
                $localHash = Get-LocalHashForPlanEntry -Entry $entry -RelativePath $relativePath -Cache $cacheEntries -RevalidateDays $HashCacheRevalidateDays -PrecomputedHashes $precomputedHashes
            }
            $alreadyUploaded = $false
            foreach ($existingVersionObjectName in $versionObjectNames) {
                if (-not $existing.ContainsKey($existingVersionObjectName)) {
                    continue
                }
                $existingVersion = $existing[$existingVersionObjectName]
                $existingVersionHash = ''
                if ($existingVersion.PSObject.Properties['Md5Hash'] -and $existingVersion.Md5Hash) {
                    $existingVersionHash = [string]$existingVersion.Md5Hash
                }
                $existingVersionSize = [long]-1
                if ($existingVersion.PSObject.Properties['Size'] -and $null -ne $existingVersion.Size) {
                    $existingVersionSize = [long]$existingVersion.Size
                }
                if ($existingVersionHash -and ($existingVersionHash -ceq $localHash.Base64) -and (($existingVersionSize -lt 0) -or ($existingVersionSize -eq [long]$entry.File.Length))) {
                    $alreadyUploaded = $true
                    break
                }
            }
            if ($alreadyUploaded) {
                $skippedCount++
                continue entryLoop
            }
        }

        # Upload every file under a timestamped name so each version sorts
        # chronologically and existing objects stay untouched.
        $versionAttempt = 1
        $versionSuffix = $VersionTimestamp
        while ($true) {
            $candidateName = Get-VersionedFileName -FileName $entry.FileName -VersionSuffix $versionSuffix
            $candidateObjectName = Join-GcsObjectName -FolderPath ([string]$entry.FolderPath) -FileName $candidateName
            if (-not $existing.ContainsKey($candidateObjectName)) {
                break
            }
            if ($null -eq $localHash) {
                $localHash = Get-LocalHashForPlanEntry -Entry $entry -RelativePath $relativePath -Cache $cacheEntries -RevalidateDays $HashCacheRevalidateDays -PrecomputedHashes $precomputedHashes
            }
            $existingCandidate = $existing[$candidateObjectName]
            $candidateHash = ''
            if ($existingCandidate.PSObject.Properties['Md5Hash'] -and $existingCandidate.Md5Hash) {
                $candidateHash = [string]$existingCandidate.Md5Hash
            }
            if ($candidateHash -and ($candidateHash -ceq $localHash.Base64)) {
                $skippedCount++
                continue entryLoop
            }
            $versionAttempt++
            $versionSuffix = '{0}-{1}' -f $VersionTimestamp, $versionAttempt
        }

        $isNewVersion = ($hasBaseObject -or ($versionObjectNames.Count -gt 0))
        [void]$uploadEntries.Add([pscustomobject]@{
            File           = $entry.File
            FolderPath     = $entry.FolderPath
            FileName       = $candidateName
            SourceFileName = $entry.FileName
            IsNewVersion   = $isNewVersion
            RelativePath   = $relativePath
        })
        $existingMd5 = ''
        if ($null -ne $localHash) {
            $existingMd5 = $localHash.Base64
        }
        $existing[$candidateObjectName] = [pscustomobject]@{
            Md5Hash = $existingMd5
            Size    = [long]$entry.File.Length
        }
        if ($isNewVersion) {
            $newVersionCount++
        }
    }

    return [pscustomobject]@{
        UploadEntries   = $uploadEntries
        SkippedCount    = $skippedCount
        NewVersionCount = $newVersionCount
        ExistingCount   = $existing.Count
    }
}

function Send-GcsUploadBatch {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()]$Entries,
        [AllowNull()][System.Collections.Generic.Dictionary[string,object]]$HashCache = $null
    )

    if (@($Entries).Count -eq 0) {
        return 0
    }

    $client = Get-GcsHttpClient
    $smallThreshold = [long]$script:SmallFileUploadThreshold
    $smallConcurrency = [Math]::Max(1, [int]$script:UploadConcurrency)
    $largeConcurrency = [Math]::Max(1, [int]$script:LargeFileUploadConcurrency)
    $smallItems = New-Object System.Collections.Generic.List[object]
    $largeItems = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $Entries) {
        $objectName = Join-GcsObjectName -FolderPath ([string]$entry.FolderPath) -FileName ([string]$entry.FileName)
        $relativePath = ''
        if ($entry.PSObject.Properties['RelativePath'] -and $entry.RelativePath) {
            $relativePath = [string]$entry.RelativePath
        }
        $item = [pscustomobject]@{
            ObjectName     = $objectName
            FilePath       = $entry.File.FullName
            Length         = [long]$entry.File.Length
            RelativePath   = $relativePath
            IdentityBefore = $null
        }
        if ($item.Length -le $smallThreshold) {
            [void]$smallItems.Add($item)
        }
        else {
            [void]$largeItems.Add($item)
        }
    }

    $uploadedCount = 0
    $smallPending = New-Object System.Collections.Generic.List[object]
    foreach ($item in $smallItems) {
        [void]$smallPending.Add([pscustomobject]@{ Item = $item; Attempt = 0; ReadyAt = [DateTime]::UtcNow })
    }
    $smallInFlight = New-Object System.Collections.Generic.List[object]
    $largeWorkers = New-Object System.Collections.Generic.List[object]
    $largeActive = New-Object System.Collections.Generic.List[object]
    $nextLargeIndex = 0
    $largeTokenEpoch = 0
    $currentToken = $null
    $tokenRefreshNeeded = $false
    $fatalMessage = ''
    # Reused wait lists so the upload poll loop does not allocate every pass.
    $smallTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
    $largeWaitHandles = New-Object System.Collections.Generic.List[System.Threading.WaitHandle]
    $cleanupTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]

    # Large uploads share a fixed pool of runspaces. Each worker injects the
    # helper functions once and then uploads every file assigned to it. The
    # pool is fed by the same scheduler as small uploads, so neither phase waits
    # for the other to drain and combined in-flight stays within
    # UploadConcurrency + LargeFileUploadConcurrency.
    if ($smallItems.Count -gt 0 -or $largeItems.Count -gt 0) {
        $currentToken = Get-AuthToken
    }

    try {
        if ($largeItems.Count -gt 0) {
            $largeWorkerCount = [Math]::Min($largeConcurrency, $largeItems.Count)
            for ($workerIndex = 0; $workerIndex -lt $largeWorkerCount; $workerIndex++) {
                [void]$largeWorkers.Add((New-GcsLargeUploadWorker))
            }
        }

        while (-not $fatalMessage -and (($smallPending.Count -gt 0) -or ($smallInFlight.Count -gt 0) -or ($largeActive.Count -gt 0) -or ($nextLargeIndex -lt $largeItems.Count))) {
            for ($index = $largeActive.Count - 1; $index -ge 0; $index--) {
                $entry = $largeActive[$index]
                if ($null -ne $entry.AsyncResult -and -not $entry.AsyncResult.IsCompleted) {
                    continue
                }
                $largeActive.RemoveAt($index)
                $entryFailure = ''
                $entryMd5Hash = ''
                try {
                    $uploadResults = $entry.PowerShell.EndInvoke($entry.AsyncResult)
                    foreach ($uploadResult in @($uploadResults)) {
                        if ($null -eq $uploadResult) { continue }
                        if ($uploadResult -is [string]) {
                            $entryMd5Hash = [string]$uploadResult
                        }
                        elseif ($uploadResult.PSObject.Properties['Md5Hash']) {
                            $entryMd5Hash = [string]$uploadResult.Md5Hash
                        }
                    }
                    if ($entry.PowerShell.Streams.Error.Count -gt 0) {
                        $firstError = $entry.PowerShell.Streams.Error[0]
                        $entryFailure = [string]$firstError.Exception.Message
                    }
                }
                catch {
                    $entryFailure = $_.Exception.Message
                }
                finally {
                    Close-GcsLargeUploadEntry -Entry $entry
                }
                if ($entryFailure) {
                    if (-not $fatalMessage) {
                        $fatalMessage = $entryFailure
                    }
                }
                else {
                    $uploadedCount++
                    if ($null -ne $HashCache -and $entryMd5Hash) {
                        Set-LocalMd5CacheFromUpload -Cache $HashCache -Item $entry.Item -Md5Base64 $entryMd5Hash
                    }
                }
            }
            if ($fatalMessage) {
                break
            }

            for ($index = $smallInFlight.Count - 1; $index -ge 0; $index--) {
                $context = $smallInFlight[$index]
                if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                    continue
                }
                $smallInFlight.RemoveAt($index)
                $outcome = Complete-GcsSmallUploadContext -Context $context
                if ($outcome.Success) {
                    $uploadedCount++
                    if ($null -ne $HashCache) {
                        Set-LocalMd5CacheFromUpload -Cache $HashCache -Item $context.Item.Item -Md5Base64 ([string]$outcome.Md5Hash)
                    }
                    continue
                }
                $errorInfo = $outcome.ErrorInfo
                if ($null -eq $errorInfo) {
                    $errorInfo = New-HttpErrorInfo -Message 'Upload failed with no response.'
                }
                if ($errorInfo.PSObject.Properties['FatalMessage'] -and $errorInfo.FatalMessage) {
                    $fatalMessage = [string]$errorInfo.FatalMessage
                    break
                }
                if ($errorInfo.StatusCode -eq 401) {
                    if ($context.Item.Attempt -lt $script:MaxAttempts) {
                        $context.Item.ReadyAt = [DateTime]::UtcNow
                        [void]$smallPending.Add($context.Item)
                        $tokenRefreshNeeded = $true
                        continue
                    }
                    $fatalMessage = ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $context.Item.Item.ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
                    break
                }
                if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $context.Item.Attempt -lt $script:MaxAttempts) {
                    $delaySeconds = Get-RetryDelaySeconds -Attempt $context.Item.Attempt -RetryAfter $errorInfo.RetryAfter
                    $context.Item.ReadyAt = [DateTime]::UtcNow.AddSeconds($delaySeconds)
                    [void]$smallPending.Add($context.Item)
                    continue
                }
                $fatalMessage = ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $context.Item.Item.ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
                break
            }
            if ($fatalMessage) {
                break
            }

            if ($tokenRefreshNeeded -and $smallInFlight.Count -eq 0) {
                try {
                    [void](Get-AuthToken -ForceRefresh)
                    $currentToken = Get-AuthToken
                    $tokenRefreshNeeded = $false
                    $largeTokenEpoch++
                }
                catch {
                    $fatalMessage = 'Google authentication failed: ' + $_.Exception.Message
                    break
                }
            }

            # Hold new large work while a small 401 refresh is pending. After
            # the refresh, reused workers pick up the new token before their
            # next upload instead of starting with the rejected one.
            while (-not $fatalMessage -and -not $tokenRefreshNeeded -and $nextLargeIndex -lt $largeItems.Count) {
                $worker = $null
                foreach ($candidate in $largeWorkers) {
                    if (-not $candidate.Busy) {
                        $worker = $candidate
                        break
                    }
                }
                if ($null -eq $worker) {
                    break
                }
                $item = $largeItems[$nextLargeIndex]
                $nextLargeIndex++
                try {
                    $item.IdentityBefore = $null
                    try {
                        $item.IdentityBefore = Get-BackupFileIdentity -Path $item.FilePath
                    }
                    catch {
                        $item.IdentityBefore = $null
                    }
                    if ([int]$worker.TokenEpoch -lt $largeTokenEpoch) {
                        $workerState = $worker.Runspace.SessionStateProxy
                        $workerState.SetVariable('AccessToken', [string]$script:AccessToken)
                        $workerState.SetVariable('AccessTokenRefreshAt', $script:AccessTokenRefreshAt)
                        $worker.TokenEpoch = $largeTokenEpoch
                    }
                    $worker.Busy = $true
                    $entry = Start-GcsLargeUploadEntry -Worker $worker -Bucket $Bucket -Item $item
                    [void]$largeActive.Add($entry)
                }
                catch {
                    $worker.Busy = $false
                    $fatalMessage = ('Upload of ''{0}'' failed: {1}' -f $item.ObjectName, $_.Exception.Message)
                    break
                }
            }
            if ($fatalMessage) {
                break
            }

            if (-not $tokenRefreshNeeded) {
                while ($smallInFlight.Count -lt $smallConcurrency) {
                    $now = [DateTime]::UtcNow
                    $readyIndex = -1
                    for ($pendingIndex = 0; $pendingIndex -lt $smallPending.Count; $pendingIndex++) {
                        if ($smallPending[$pendingIndex].ReadyAt -le $now) {
                            $readyIndex = $pendingIndex
                            break
                        }
                    }
                    if ($readyIndex -lt 0) {
                        break
                    }
                    $workItem = $smallPending[$readyIndex]
                    $smallPending.RemoveAt($readyIndex)
                    $workItem.Attempt++
                    $workItem.Item.IdentityBefore = $null
                    try {
                        $workItem.Item.IdentityBefore = Get-BackupFileIdentity -Path $workItem.Item.FilePath
                    }
                    catch {
                        $workItem.Item.IdentityBefore = $null
                    }
                    $context = New-GcsSmallUploadContext -Client $client -Bucket $Bucket -ObjectName $workItem.Item.ObjectName -FilePath $workItem.Item.FilePath -Token $currentToken -TimeoutSec 120
                    $context | Add-Member -NotePropertyName Item -NotePropertyValue $workItem
                    [void]$smallInFlight.Add($context)
                }
            }

            $waitMs = 250
            if (-not $tokenRefreshNeeded -and $smallPending.Count -gt 0 -and $smallInFlight.Count -lt $smallConcurrency) {
                $now = [DateTime]::UtcNow
                foreach ($pendingItem in $smallPending) {
                    $remainingMs = [int][Math]::Ceiling(($pendingItem.ReadyAt - $now).TotalMilliseconds)
                    if ($remainingMs -le 0) {
                        $waitMs = 1
                        break
                    }
                    if ($remainingMs -lt $waitMs) {
                        $waitMs = $remainingMs
                    }
                }
            }

            $smallTasks.Clear()
            foreach ($context in $smallInFlight) {
                if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                    [void]$smallTasks.Add($context.Task)
                }
            }
            if ($smallTasks.Count -gt 0) {
                try {
                    [void][System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$smallTasks.ToArray(), [int]$waitMs)
                }
                catch {
                    Start-Sleep -Milliseconds $waitMs
                }
                continue
            }

            if ($smallInFlight.Count -gt 0) {
                # A request finished between the drain pass and building the
                # task list; poll again promptly instead of sleeping to a retry deadline.
                Start-Sleep -Milliseconds 10
                continue
            }

            $largeWaitHandles.Clear()
            foreach ($entry in $largeActive) {
                if ($null -ne $entry.AsyncResult) {
                    [void]$largeWaitHandles.Add($entry.AsyncResult.AsyncWaitHandle)
                }
            }
            if ($largeWaitHandles.Count -gt 0) {
                try {
                    [void][System.Threading.WaitHandle]::WaitAny([System.Threading.WaitHandle[]]$largeWaitHandles.ToArray(), [int]$waitMs)
                }
                catch {
                    Start-Sleep -Milliseconds $waitMs
                }
                continue
            }

            if ($smallPending.Count -gt 0) {
                $earliest = [DateTime]::MaxValue
                foreach ($pendingItem in $smallPending) {
                    if ($pendingItem.ReadyAt -lt $earliest) {
                        $earliest = $pendingItem.ReadyAt
                    }
                }
                $retryWaitMs = [int][Math]::Ceiling(($earliest - [DateTime]::UtcNow).TotalMilliseconds)
                if ($retryWaitMs -lt 10) {
                    $retryWaitMs = 10
                }
                if ($retryWaitMs -gt 1000) {
                    $retryWaitMs = 1000
                }
                Start-Sleep -Milliseconds $retryWaitMs
                continue
            }

            Start-Sleep -Milliseconds 10
        }

        if ($fatalMessage) {
            throw $fatalMessage
        }
    }
    finally {
        if ($smallInFlight.Count -gt 0) {
            foreach ($context in $smallInFlight) {
                try {
                    if ($context.Cts) { $context.Cts.Cancel() }
                }
                catch { }
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while ([DateTime]::UtcNow -lt $deadline) {
                $cleanupTasks.Clear()
                foreach ($context in $smallInFlight) {
                    if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                        [void]$cleanupTasks.Add($context.Task)
                    }
                }
                if ($cleanupTasks.Count -eq 0) {
                    break
                }
                $remainingMs = [int][Math]::Ceiling(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                if ($remainingMs -le 0) {
                    break
                }
                try {
                    [void][System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$cleanupTasks.ToArray(), [int]$remainingMs)
                }
                catch {
                    break
                }
            }
            foreach ($context in $smallInFlight) {
                if ($null -eq $context.Task -or $context.Task.IsCompleted) {
                    try {
                        $cleanupOutcome = Complete-GcsSmallUploadContext -Context $context
                        if ($cleanupOutcome.Success -and $null -ne $HashCache) {
                            Set-LocalMd5CacheFromUpload -Cache $HashCache -Item $context.Item.Item -Md5Base64 ([string]$cleanupOutcome.Md5Hash)
                        }
                    }
                    catch { }
                }
                else {
                    Write-LocalLogWarning ('Upload request still running during cleanup; deferring resource disposal until it completes.')
                    $resources = New-Object System.Collections.Generic.List[System.IDisposable]
                    if ($context.Content) { [void]$resources.Add($context.Content) }
                    if ($context.FileStream) { [void]$resources.Add($context.FileStream) }
                    if ($context.Request) { [void]$resources.Add($context.Request) }
                    if ($context.Cts) { [void]$resources.Add($context.Cts) }
                    $registered = $false
                    try {
                        $registered = Register-TaskCleanup -Task $context.Task -Resources $resources.ToArray()
                    }
                    catch {
                        $registered = $false
                    }
                    if (-not $registered) {
                        Write-LocalLogWarning ('Could not register deferred upload cleanup; resources will be left for GC.')
                    }
                }
            }
            $smallInFlight.Clear()
        }
        if ($largeActive.Count -gt 0) {
            foreach ($entry in $largeActive) {
                try { if ($entry.PowerShell) { $entry.PowerShell.Stop() } } catch { }
                Close-GcsLargeUploadEntry -Entry $entry
            }
            $largeActive.Clear()
        }
        if ($largeWorkers.Count -gt 0) {
            foreach ($worker in $largeWorkers) {
                Close-GcsLargeUploadWorker -Worker $worker
            }
            $largeWorkers.Clear()
        }
    }
    return $uploadedCount
}
# ===== src/40-cloud-logging.ps1 =====

function Get-CloudLogEventName {
    param([Parameter(Mandatory = $true)][string]$Message)

    if ($Message.StartsWith('ERROR:', [System.StringComparison]::Ordinal)) { return 'sync_failed' }
    if ($Message.StartsWith('Sync completed:', [System.StringComparison]::Ordinal)) { return 'sync_completed' }
    if ($Message.StartsWith('Skipped:', [System.StringComparison]::Ordinal)) { return 'sync_skipped' }
    if ($Message.StartsWith('Syncing backup folder', [System.StringComparison]::Ordinal)) { return 'sync_started' }
    if ($Message.StartsWith('DRY-RUN:', [System.StringComparison]::Ordinal)) { return 'sync_dry_run' }
    return 'sync_log'
}

function ConvertTo-CloudLogLabelValue {
    param([AllowEmptyString()][string]$Value = '')

    if (-not $Value -or -not $Value.Trim()) {
        return ''
    }
    $decomposed = $Value.Trim().Normalize([System.Text.NormalizationForm]::FormD)
    $withoutMarks = [regex]::Replace($decomposed, '\p{Mn}', '')
    # Cloud Logging labels allow only lowercase letters, digits, underscores and
    # dashes (max 63 chars). Machine names such as "DESKTOP-ABC123" would
    # otherwise make the whole entries:write request fail with HTTP 400.
    $label = [regex]::Replace($withoutMarks.ToLowerInvariant(), '[^a-z0-9_-]+', '-')
    $label = $label.Trim([char[]]@('-', '_'))
    if ($label.Length -gt 63) {
        $label = $label.Substring(0, 63).TrimEnd([char[]]@('-', '_'))
    }
    return $label
}

function Get-SyncDurationMs {
    if ($script:SyncStartedAtUtc) {
        try {
            $elapsed = ([DateTime]::UtcNow - [datetime]$script:SyncStartedAtUtc).TotalMilliseconds
            if ($elapsed -lt 0) {
                return 0
            }
            return [int][Math]::Round($elapsed)
        }
        catch { }
    }
    return 0
}

function Get-SyncErrorType {
    param(
        [AllowEmptyString()][string]$Message = '',
        [bool]$PathsValidated = $false,
        [bool]$UploadStarted = $false
    )

    $text = [string]$Message
    if ($text -match '(?i)credential|unauthorized|forbidden|permission|scope|authenticat|\b401\b|\b403\b') {
        return 'auth'
    }
    if (-not $PathsValidated) {
        return 'validation'
    }
    if ($text -match '(?i)source backup changed') {
        return 'source_changed'
    }
    if ($text -match '(?i)timed out|timeout|name resolution|connection|network|service unavailable|HTTP 5[0-9][0-9]|\b429\b') {
        return 'network'
    }
    if ($UploadStarted) {
        return 'upload'
    }
    return 'sync'
}

function Add-CloudLogBufferEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [AllowEmptyString()][string]$Severity = '',
        [AllowEmptyString()][string]$Event = '',
        $Fields = $null
    )

    # Check for $null rather than truthiness: an empty ArrayList is falsy in
    # PowerShell, which would reject the very first buffered entry.
    if ($null -eq $script:CloudLogBuffer -or $script:CloudLogFlushed) {
        return
    }
    $resolvedSeverity = ''
    if ($Severity -and $Severity.Trim()) {
        $resolvedSeverity = $Severity.Trim().ToUpperInvariant()
    }
    elseif ($Message.StartsWith('ERROR:', [System.StringComparison]::Ordinal)) {
        $resolvedSeverity = 'ERROR'
    }
    elseif ($Message.StartsWith('WARNING:', [System.StringComparison]::Ordinal) -or $Message.StartsWith('WARN:', [System.StringComparison]::Ordinal)) {
        $resolvedSeverity = 'WARNING'
    }
    else {
        $resolvedSeverity = 'INFO'
    }
    $resolvedEvent = ''
    if ($Event -and $Event.Trim()) {
        $resolvedEvent = $Event.Trim()
    }
    else {
        $resolvedEvent = Get-CloudLogEventName -Message $Message
    }
    $fieldCopy = [ordered]@{}
    if ($null -ne $Fields) {
        if ($Fields -is [System.Collections.IDictionary]) {
            foreach ($key in $Fields.Keys) {
                $fieldCopy[[string]$key] = $Fields[$key]
            }
        }
        else {
            foreach ($property in $Fields.PSObject.Properties) {
                $fieldCopy[[string]$property.Name] = $property.Value
            }
        }
    }
    [void]$script:CloudLogBuffer.Add([pscustomobject]@{
        Timestamp = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        Severity  = $resolvedSeverity
        Event     = $resolvedEvent
        Message   = $Message
        InsertId  = [guid]::NewGuid().ToString('N')
        Fields    = $fieldCopy
    })
}

function Get-CloudLogFlushRemainingSeconds {
    param([datetime]$DeadlineUtc = [datetime]::MaxValue)

    if ($DeadlineUtc.Ticks -eq [datetime]::MaxValue.Ticks) {
        return [double]::PositiveInfinity
    }
    $target = $DeadlineUtc
    if ($target.Kind -eq [System.DateTimeKind]::Local) {
        $target = $target.ToUniversalTime()
    }
    return ($target - [DateTime]::UtcNow).TotalSeconds
}

function Send-CloudLogEntries {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectId,
        [Parameter(Mandatory = $true)][object[]]$Entries,
        [double]$TimeoutSec = 10,
        [datetime]$DeadlineUtc = [datetime]::MaxValue
    )

    $machineName = ''
    try {
        $machineName = [System.Environment]::MachineName
    }
    catch { }

    $logEntries = New-Object System.Collections.ArrayList
    foreach ($entry in $Entries) {
        $payload = [ordered]@{
            message     = [string]$entry.Message
            event       = [string]$entry.Event
            application = 'tally-backup'
        }
        if ($script:SyncRunId) {
            $payload['run_id'] = [string]$script:SyncRunId
        }
        if ($machineName) {
            $payload['host'] = $machineName
        }
        if ($script:CloudCompanySegment) {
            $payload['company'] = [string]$script:CloudCompanySegment
        }
        if ($entry.PSObject.Properties['Fields'] -and $null -ne $entry.Fields) {
            $fields = $entry.Fields
            if ($fields -is [System.Collections.IDictionary]) {
                foreach ($key in $fields.Keys) {
                    $payload[[string]$key] = $fields[$key]
                }
            }
            else {
                foreach ($property in $fields.PSObject.Properties) {
                    $payload[[string]$property.Name] = $property.Value
                }
            }
        }
        $labels = [ordered]@{ application = 'tally-backup' }
        $hostLabel = ConvertTo-CloudLogLabelValue -Value ([string]$machineName)
        if ($hostLabel) {
            $labels['host'] = $hostLabel
        }
        $companyLabel = ConvertTo-CloudLogLabelValue -Value ([string]$script:CloudCompanySegment)
        if ($companyLabel) {
            $labels['company'] = $companyLabel
        }
        $runIdLabel = ConvertTo-CloudLogLabelValue -Value ([string]$script:SyncRunId)
        if ($runIdLabel) {
            $labels['run_id'] = $runIdLabel
        }
        $insertId = ''
        if ($entry.PSObject.Properties['InsertId'] -and $entry.InsertId) {
            $insertId = [string]$entry.InsertId
        }
        else {
            $insertId = [guid]::NewGuid().ToString('N')
        }
        [void]$logEntries.Add([ordered]@{
            severity    = [string]$entry.Severity
            timestamp   = [string]$entry.Timestamp
            insertId    = $insertId
            labels      = $labels
            jsonPayload = $payload
        })
    }

    $body = ([ordered]@{
        logName  = ('projects/{0}/logs/tally-backup' -f $ProjectId)
        resource = [ordered]@{
            type   = 'global'
            labels = [ordered]@{ project_id = $ProjectId }
        }
        entries = @($logEntries.ToArray())
    } | ConvertTo-Json -Depth 8 -Compress)
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)

    $client = Get-GcsHttpClient
    $attempt = 0
    $forceRefresh = $false
    while ($true) {
        $attempt++
        $remainingSec = Get-CloudLogFlushRemainingSeconds -DeadlineUtc $DeadlineUtc
        if ($remainingSec -le 0) {
            throw 'Cloud Logging request skipped: cloud logging flush budget exhausted.'
        }
        $requestTimeoutSec = [Math]::Min([Math]::Max(0.05, $TimeoutSec), [Math]::Max(0.05, $remainingSec))
        $token = Get-AuthToken -ForceRefresh:$forceRefresh
        $forceRefresh = $false
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]'https://logging.googleapis.com/v2/entries:write')
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            $content = [System.Net.Http.ByteArrayContent]::new($bodyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
            $request.Content = $content
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec $requestTimeoutSec
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $responseText = Read-HttpResponseText -Response $response
                if ($responseText -and $responseText.Trim()) {
                    try {
                        $parsedResponse = $responseText | ConvertFrom-Json -ErrorAction Stop
                        if ($null -ne $parsedResponse -and $parsedResponse.PSObject.Properties['partialSuccess'] -and $null -ne $parsedResponse.partialSuccess) {
                            $errorCount = 0
                            if ($parsedResponse.partialSuccess.PSObject.Properties['errorCount'] -and $null -ne $parsedResponse.partialSuccess.errorCount) {
                                $errorCount = [int]$parsedResponse.partialSuccess.errorCount
                            }
                            if ($errorCount -gt 0) {
                                $detail = ''
                                try {
                                    if ($parsedResponse.partialSuccess.PSObject.Properties['logEntryErrors'] -and $parsedResponse.partialSuccess.logEntryErrors) {
                                        $entryErrors = @($parsedResponse.partialSuccess.logEntryErrors)
                                        if ($entryErrors.Count -gt 0 -and $null -ne $entryErrors[0] -and $entryErrors[0].PSObject.Properties['error'] -and $null -ne $entryErrors[0].error -and $entryErrors[0].error.PSObject.Properties['message']) {
                                            $detail = [string]$entryErrors[0].error.message
                                        }
                                    }
                                }
                                catch { }
                                if (-not $detail) {
                                    $detail = 'see Cloud Logging error details'
                                }
                                Write-LocalLogWarning ('Cloud Logging partially rejected {0} of {1} entries: {2}' -f $errorCount, $Entries.Count, $detail)
                            }
                        }
                    }
                    catch { }
                }
                return
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = New-HttpErrorInfo -ErrorRecord $_
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = New-HttpErrorInfo -Message 'Cloud Logging request failed.'
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt 2) {
            if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $DeadlineUtc) -le 0) {
                throw 'Cloud Logging request failed: cloud logging flush budget exhausted before token refresh.'
            }
            Write-Log ('Cloud Logging request returned HTTP 401; refreshing the access token and retrying ({0} entry/entries).' -f $Entries.Count)
            $forceRefresh = $true
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt 2) {
            $retryDelaySec = Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter
            if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $DeadlineUtc) -le $retryDelaySec) {
                throw ('Cloud Logging request failed (HTTP {0}): {1} (cloud logging flush budget exhausted before retry)' -f $errorInfo.StatusCode, $errorInfo.Message)
            }
            Write-Log ('Cloud Logging request failed (HTTP {0}): {1}; retrying in {2:N1} second(s).' -f $errorInfo.StatusCode, $errorInfo.Message, $retryDelaySec)
            Start-Sleep -Seconds $retryDelaySec
            continue
        }
        throw ('Cloud Logging request failed (HTTP {0}): {1}' -f $errorInfo.StatusCode, $errorInfo.Message)
    }
}

function Invoke-CloudLoggingFlush {
    param(
        [Parameter(Mandatory = $true)][object[]]$Entries,
        [datetime]$DeadlineUtc = [datetime]::MaxValue
    )

    $entryList = @($Entries)
    if ($entryList.Count -eq 0) {
        return
    }

    $effectiveDeadline = $DeadlineUtc
    if ($effectiveDeadline.Ticks -eq [datetime]::MaxValue.Ticks) {
        $effectiveDeadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, [int]$script:CloudLogFlushBudgetSeconds))
    }
    elseif ($effectiveDeadline.Kind -eq [System.DateTimeKind]::Local) {
        $effectiveDeadline = $effectiveDeadline.ToUniversalTime()
    }

    $script:CloudLogFlushDeadlineUtc = $effectiveDeadline
    try {
        if ($script:CloudLoggingProjectId) {
            try {
                $batchSize = 500
                $sentCount = 0
                $budgetExhausted = $false
                Write-Log ('Cloud Logging push started: sending {0} entry/entries to project {1}.' -f $entryList.Count, $script:CloudLoggingProjectId)
                for ($start = 0; $start -lt $entryList.Count; $start += $batchSize) {
                    if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $effectiveDeadline) -le 0) {
                        Write-Log ('WARNING: Cloud Logging write skipped: cloud logging flush budget of {0} second(s) exhausted.' -f $script:CloudLogFlushBudgetSeconds)
                        $budgetExhausted = $true
                        break
                    }
                    $end = [Math]::Min($start + $batchSize - 1, $entryList.Count - 1)
                    $batch = @($entryList[$start..$end])
                    Send-CloudLogEntries -ProjectId $script:CloudLoggingProjectId -Entries $batch -TimeoutSec $script:CloudLoggingBatchTimeoutSec -DeadlineUtc $effectiveDeadline
                    $sentCount += $batch.Count
                }
                if (-not $budgetExhausted -and $sentCount -gt 0) {
                    Write-Log ('Cloud Logging wrote {0} of {1} entries to project {2}.' -f $sentCount, $entryList.Count, $script:CloudLoggingProjectId)
                }
            }
            catch {
                Write-Log ('WARNING: Cloud Logging write failed: {0}' -f $_.Exception.Message)
            }
        }
    }
    finally {
        $script:CloudLogFlushDeadlineUtc = [datetime]::MaxValue
    }
}

function Get-CloudLogScratchDirectory {
    $base = ''
    $localAppData = [string]$env:LOCALAPPDATA
    if ($localAppData -and $localAppData.Trim()) {
        # %LOCALAPPDATA% is per-user, unlike the shared temp directory.
        $base = Join-Path $localAppData.Trim() 'Tally Backup\cloudlog'
    }
    if (-not $base) {
        $base = Join-Path ([System.IO.Path]::GetTempPath()) 'Tally Backup cloudlog'
    }
    try {
        if (-not (Test-Path -LiteralPath $base -PathType Container)) {
            New-Item -ItemType Directory -Path $base -Force | Out-Null
        }
        return $base
    }
    catch {
        return [System.IO.Path]::GetTempPath()
    }
}

function Start-CloudLoggingFlushProcess {
    param([Parameter(Mandatory = $true)][object[]]$Entries)

    if (-not $script:CloudLoggingProjectId) {
        Write-LocalLogWarning 'Cloud Logging skipped: no Google Cloud project ID was found. Set the project ID in Settings or pass -GcpProjectId.'
        return
    }
    if ($null -eq $script:Credential) {
        Write-LocalLogWarning 'Skipping cloud logging flush: credentials were not available.'
        return
    }

    $jobPath = ''
    try {
        $deadlineUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, [int]$script:CloudLogFlushBudgetSeconds))
        $credentialKind = ''
        if ($script:Credential.PSObject.Properties['Kind'] -and $script:Credential.Kind) {
            $credentialKind = [string]$script:Credential.Kind
        }
        $job = [ordered]@{
            FormatVersion    = 2
            DeadlineUtc      = $deadlineUtc.ToString('o')
            LogPath          = [string]$script:LogPath
            RunId            = [string]$script:SyncRunId
            ProjectId        = [string]$script:CloudLoggingProjectId
            CompanySegment   = [string]$script:CloudCompanySegment
            CredentialKind   = $credentialKind
            CredentialPath   = [string]$script:ResolvedCredentialPath
            Entries          = @($Entries)
        }
        $jobJson = $job | ConvertTo-Json -Depth 8
        $tempRoot = Get-CloudLogScratchDirectory
        $jobPath = Join-Path $tempRoot ('tally-backup-cloudlog-{0}.json' -f [guid]::NewGuid().ToString('N'))
        Write-AtomicTextFile -Path $jobPath -Content $jobJson

        # Run the flush from the installed script's internal worker mode.
        $workerArguments = @(
            '-NoProfile',
            '-NonInteractive',
            '-ExecutionPolicy', 'Bypass',
            '-File', (ConvertTo-QuotedArgument $script:ScriptPath),
            '-CloudLogFlushFile', (ConvertTo-QuotedArgument $jobPath)
        )
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PowerShellExecutable -ForCurrentHost
        $startInfo.Arguments = ($workerArguments -join ' ')
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.WorkingDirectory = $script:AppDir
        # Detach the worker's standard handles so a caller capturing this
        # process's output does not wait for the background flush to finish.
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $workerProcess = [System.Diagnostics.Process]::Start($startInfo)
        if ($workerProcess) {
            # Close the parent's ends of the redirected pipes so a chatty worker
            # can never block on a full pipe buffer. The worker writes to the
            # log file, not to its console streams.
            try { if ($workerProcess.StandardInput) { $workerProcess.StandardInput.Close() } } catch { }
            try { if ($workerProcess.StandardOutput) { $workerProcess.StandardOutput.Close() } } catch { }
            try { if ($workerProcess.StandardError) { $workerProcess.StandardError.Close() } } catch { }
            $workerPid = 0
            try { $workerPid = $workerProcess.Id } catch { }
            try { $workerProcess.Dispose() } catch { }
            if ($workerPid -gt 0) {
                Write-Log ('Cloud Logging push scheduled: {0} entry/entries to project {1} (worker pid {2}).' -f @($Entries).Count, $script:CloudLoggingProjectId, $workerPid)
            }
            else {
                Write-Log ('Cloud Logging push scheduled: {0} entry/entries to project {1}.' -f @($Entries).Count, $script:CloudLoggingProjectId)
            }
        }
    }
    catch {
        if ($jobPath -and (Test-Path -LiteralPath $jobPath)) {
            try { Remove-Item -LiteralPath $jobPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        Write-LocalLogWarning ('Could not start cloud logging flush worker: {0}' -f $_.Exception.Message)
    }
}

function Complete-CloudLogging {
    if ($script:CloudLogFlushed) {
        return
    }
    $script:CloudLogFlushed = $true
    $entries = @()
    if ($null -ne $script:CloudLogBuffer -and $script:CloudLogBuffer.Count -gt 0) {
        $entries = @($script:CloudLogBuffer.ToArray())
    }
    if ($entries.Count -eq 0) {
        return
    }

    Start-CloudLoggingFlushProcess -Entries $entries
}

function Invoke-CloudLogFlushWorkerJob {
    param([Parameter(Mandatory = $true)][string]$JobPath)

    $ProgressPreference = 'SilentlyContinue'
    $script:LogInitializedPath = ''
    $script:LogLinesSinceRotateCheck = 0
    $script:LogMaxBytes = [long](5 * 1024 * 1024)
    $script:CloudLogBuffer = $null
    $script:CloudLogFlushed = $true
    $script:CloudLoggingActive = $true
    $script:CloudLoggingProjectId = ''
    $script:CloudCompanySegment = ''
    $script:GcsUploadBase = 'https://storage.googleapis.com/upload/storage/v1'
    $script:GcsJsonBase = 'https://storage.googleapis.com/storage/v1'
    $script:GcsHttpClient = $null
    $script:MaxAttempts = 4
    $script:Credential = $null
    $script:AccessToken = ''
    $script:AccessTokenRefreshAt = [DateTime]::MinValue
    $script:CloudLogFlushDeadlineUtc = [datetime]::MaxValue
    $script:CloudLogFlushBudgetSeconds = 20
    $script:CloudLoggingBatchTimeoutSec = 10
    $script:SyncRunId = ''
    $script:ResolvedCredentialPath = ''
    $flushJobPath = ''

    try {
        $flushJobPath = Get-FullPath -Path $JobPath.Trim()
        $rawFlushJob = Get-Content -LiteralPath $flushJobPath -Raw -Encoding UTF8 -ErrorAction Stop
        $flushJob = $rawFlushJob | ConvertFrom-Json -ErrorAction Stop

        if ($flushJob.PSObject.Properties['LogPath'] -and $flushJob.LogPath) {
            $script:LogPath = [string]$flushJob.LogPath
        }
        if ($flushJob.PSObject.Properties['RunId'] -and $flushJob.RunId) {
            $script:SyncRunId = [string]$flushJob.RunId
        }
        if ($flushJob.PSObject.Properties['ProjectId'] -and $flushJob.ProjectId) {
            $script:CloudLoggingProjectId = [string]$flushJob.ProjectId
        }
        if ($flushJob.PSObject.Properties['CompanySegment'] -and $flushJob.CompanySegment) {
            $script:CloudCompanySegment = [string]$flushJob.CompanySegment
        }

        $flushDeadlineUtc = [datetime]::MaxValue
        if ($flushJob.PSObject.Properties['DeadlineUtc'] -and $flushJob.DeadlineUtc) {
            $flushDeadlineUtc = [DateTime]::Parse([string]$flushJob.DeadlineUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }

        $flushCredentialKind = ''
        if ($flushJob.PSObject.Properties['CredentialKind'] -and $flushJob.CredentialKind) {
            $flushCredentialKind = [string]$flushJob.CredentialKind
        }
        $flushCredentialPath = ''
        if ($flushJob.PSObject.Properties['CredentialPath'] -and $flushJob.CredentialPath) {
            $flushCredentialPath = [string]$flushJob.CredentialPath
        }
        if ($flushCredentialPath -and (Test-Path -LiteralPath $flushCredentialPath -PathType Leaf)) {
            $script:ResolvedCredentialPath = $flushCredentialPath
            $script:Credential = Read-GoogleCredential -Path $flushCredentialPath
        }
        elseif ($flushCredentialKind -eq 'MetadataServer') {
            $script:Credential = [pscustomobject]@{
                Kind      = 'MetadataServer'
                TokenUri  = (Get-MetadataServerTokenUri)
                ProjectId = ''
                Source    = 'Compute metadata server'
            }
        }
        else {
            throw 'Cloud logging flush job did not include usable credentials.'
        }

        $flushEntries = @()
        if ($flushJob.PSObject.Properties['Entries'] -and $flushJob.Entries) {
            $flushEntries = @($flushJob.Entries)
        }
        Invoke-CloudLoggingFlush -Entries $flushEntries -DeadlineUtc $flushDeadlineUtc
    }
    catch {
        Write-LocalLogWarning ('Cloud logging flush worker failed: {0}' -f $_.Exception.Message)
    }
    finally {
        if ($flushJobPath -and (Test-Path -LiteralPath $flushJobPath)) {
            try { Remove-Item -LiteralPath $flushJobPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        if ($script:GcsHttpClient) {
            try { $script:GcsHttpClient.Dispose() } catch { }
            $script:GcsHttpClient = $null
        }
    }
}
# ===== src/45-update.ps1 =====

# Update checking and automatic installation from GitHub releases.

$script:UpdateRepo = 'dineshopadmakumar/langhar-tally-backup'
$script:UpdateMarkerFileName = 'sync-tally-backups.update.json'
$script:UpdateCheckIntervalHours = 6
$script:UpdateFirstCheckDelaySeconds = 20
$script:UpdateRetryDelayMinutes = 60
$script:UpdateCheckTimeoutSeconds = 20
$script:UpdateDownloadTimeoutMinutes = 10
$script:UpdateMaxInstallerBytes = [long](200 * 1024 * 1024)
$script:UpdateCheckContext = $null
$script:UpdateDownloadContext = $null
$script:UpdateAvailable = $null
$script:UpdateAvailableVersion = ''
$script:PendingUpdateInstall = $null
$script:UpdateState = 'idle'
$script:UpdateStateMessage = ''
$script:UpdatingVersion = ''
$script:LastUpdateCheckAt = $null
$script:NextUpdateCheckAt = $null
$script:LastUpdateError = ''
$script:NotifiedUpdateVersion = ''
$script:DeclinedUpdateVersion = ''

function Test-AppVersionString {
    param([AllowEmptyString()][string]$Version = '')

    $text = ([string]$Version).Trim()
    if (-not $text) {
        return $false
    }
    return ($text -match '^v?\d+\.\d+(?:\.\d+)?(?:[-+][0-9A-Za-z.-]+)?$')
}

function ConvertTo-AppVersionParts {
    param([AllowEmptyString()][string]$Version = '')

    $text = ([string]$Version).Trim()
    if ($text.StartsWith('v', [System.StringComparison]::OrdinalIgnoreCase)) {
        $text = $text.Substring(1)
    }
    $plusIndex = $text.IndexOf('+')
    if ($plusIndex -ge 0) {
        $text = $text.Substring(0, $plusIndex)
    }
    $prerelease = ''
    $dashIndex = $text.IndexOf('-')
    if ($dashIndex -ge 0) {
        $prerelease = $text.Substring($dashIndex + 1)
        $text = $text.Substring(0, $dashIndex)
    }
    $numbers = @(0, 0, 0)
    $chunks = @($text.Split('.'))
    for ($index = 0; $index -lt 3 -and $index -lt $chunks.Count; $index++) {
        $parsed = 0
        if ([int]::TryParse([string]$chunks[$index], [ref]$parsed)) {
            $numbers[$index] = $parsed
        }
    }
    return [pscustomobject]@{
        Numbers    = $numbers
        Prerelease = $prerelease
    }
}

function Compare-AppVersion {
    param(
        [AllowEmptyString()][string]$Left = '',
        [AllowEmptyString()][string]$Right = ''
    )

    $leftParts = ConvertTo-AppVersionParts -Version $Left
    $rightParts = ConvertTo-AppVersionParts -Version $Right
    for ($index = 0; $index -lt 3; $index++) {
        if ($leftParts.Numbers[$index] -lt $rightParts.Numbers[$index]) { return -1 }
        if ($leftParts.Numbers[$index] -gt $rightParts.Numbers[$index]) { return 1 }
    }
    # A release version is newer than a prerelease of the same number.
    if (-not $leftParts.Prerelease -and -not $rightParts.Prerelease) { return 0 }
    if (-not $leftParts.Prerelease) { return 1 }
    if (-not $rightParts.Prerelease) { return -1 }
    return [string]::Compare($leftParts.Prerelease, $rightParts.Prerelease, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-AppUpdateAvailable {
    param(
        [AllowEmptyString()][string]$CurrentVersion = '',
        [AllowEmptyString()][string]$LatestVersion = ''
    )

    if (-not (Test-AppVersionString -Version $CurrentVersion)) {
        return $false
    }
    if (-not (Test-AppVersionString -Version $LatestVersion)) {
        return $false
    }
    return ((Compare-AppVersion -Left $LatestVersion -Right $CurrentVersion) -gt 0)
}

function Get-GitHubLatestReleaseUri {
    return ('https://api.github.com/repos/{0}/releases/latest' -f $script:UpdateRepo)
}

function ConvertTo-UpdateInfoFromRelease {
    param($Release)

    if ($null -eq $Release) {
        return $null
    }
    $tagName = ''
    if (Test-HasProperty -InputObject $Release -Name 'tag_name') {
        $tagName = ([string]$Release.tag_name).Trim()
    }
    if (-not $tagName) {
        return $null
    }
    $version = $tagName
    if ($version.StartsWith('v', [System.StringComparison]::OrdinalIgnoreCase)) {
        $version = $version.Substring(1)
    }
    if (-not (Test-AppVersionString -Version $version)) {
        return $null
    }

    $expectedAssetName = 'Tally-Backup-Setup-{0}.exe' -f $version
    $selectedAsset = $null
    if (Test-HasProperty -InputObject $Release -Name 'assets') {
        foreach ($asset in @($Release.assets)) {
            if ($null -eq $asset) {
                continue
            }
            $assetName = ''
            if (Test-HasProperty -InputObject $asset -Name 'name') {
                $assetName = [string]$asset.name
            }
            if ($assetName -ieq $expectedAssetName) {
                $selectedAsset = $asset
                break
            }
        }
    }
    if ($null -eq $selectedAsset) {
        return $null
    }

    $downloadUrl = ''
    if (Test-HasProperty -InputObject $selectedAsset -Name 'browser_download_url') {
        $downloadUrl = ([string]$selectedAsset.browser_download_url).Trim()
    }
    if ($downloadUrl -notmatch '^https://github\.com/[^/\s]+/[^/\s]+/releases/download/[^/\s]+/[^/\s]+$') {
        return $null
    }
    $digest = ''
    if (Test-HasProperty -InputObject $selectedAsset -Name 'digest') {
        $digest = ([string]$selectedAsset.digest).Trim()
    }
    $size = [long]0
    if (Test-HasProperty -InputObject $selectedAsset -Name 'size') {
        try { $size = [long]$selectedAsset.size } catch { $size = [long]0 }
    }
    $releaseUrl = ''
    if (Test-HasProperty -InputObject $Release -Name 'html_url') {
        $releaseUrl = ([string]$Release.html_url).Trim()
    }
    return [pscustomobject]@{
        Version     = $version
        TagName     = $tagName
        AssetName   = $expectedAssetName
        DownloadUrl = $downloadUrl
        Digest      = $digest
        Size        = $size
        ReleaseUrl  = $releaseUrl
    }
}

function Get-BytesSha256Hex {
    param([AllowNull()][byte[]]$Bytes = $null)

    if ($null -eq $Bytes) {
        return ''
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
    }
    finally {
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
}

function Test-UpdateDigestMatch {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes,
        [AllowEmptyString()][string]$Digest = ''
    )

    $digestText = ([string]$Digest).Trim()
    if (-not $digestText) {
        # Releases uploaded without a digest cannot be verified; TLS still protects the download.
        return $true
    }
    if ($digestText -notmatch '^sha256:([0-9a-fA-F]{64})$') {
        return $false
    }
    $expected = $Matches[1].ToLowerInvariant()
    $actual = Get-BytesSha256Hex -Bytes $Bytes
    return ($actual -ceq $expected)
}

function Test-TallyBackupInstalled {
    if (-not $env:LOCALAPPDATA) {
        return $false
    }
    try {
        $installRoot = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'Tally Backup'))
        $appDir = [System.IO.Path]::GetFullPath([string]$script:AppDir)
    }
    catch {
        return $false
    }
    $installRoot = $installRoot.TrimEnd([char[]]@('\', '/'))
    $appDir = $appDir.TrimEnd([char[]]@('\', '/'))
    return $appDir.Equals($installRoot, [System.StringComparison]::OrdinalIgnoreCase)
}

function New-UpdateHttpClient {
    param([double]$TimeoutMinutes = 10)

    if (-not ('System.Net.Http.HttpClient' -as [type])) {
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [TimeSpan]::FromMinutes([Math]::Max(0.5, $TimeoutMinutes))
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', ('Tally-Backup/' + $script:AppVersion))
    return $client
}

function Show-UpdateNotification {
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$Message,
        [switch]$IsError
    )

    if (-not $script:Config -or -not $script:Config.ShowNotifications) {
        return
    }
    if (-not $script:NotifyIcon) {
        return
    }
    $bodyText = ([string]$Message).Trim()
    if ($bodyText.Length -gt 255) {
        $bodyText = $bodyText.Substring(0, 252) + '...'
    }
    $icon = [System.Windows.Forms.ToolTipIcon]::Info
    if ($IsError) {
        $icon = [System.Windows.Forms.ToolTipIcon]::Error
    }
    $script:NotifyIcon.ShowBalloonTip(6000, $Title, $bodyText, $icon)
}

function Start-UpdateCheck {
    param([switch]$Manual)

    if ($null -ne $script:UpdateCheckContext -or $null -ne $script:UpdateDownloadContext) {
        return $false
    }
    if ($script:UpdateState -eq 'applying') {
        return $false
    }

    $client = $null
    $request = $null
    $cts = $null
    try {
        $client = New-UpdateHttpClient -TimeoutMinutes 1
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri](Get-GitHubLatestReleaseUri))
        [void]$request.Headers.TryAddWithoutValidation('Accept', 'application/vnd.github+json')
        [void]$request.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28')
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([TimeSpan]::FromSeconds([int]$script:UpdateCheckTimeoutSeconds))
        $task = $client.SendAsync($request, $cts.Token)
        $script:UpdateCheckContext = [pscustomobject]@{
            Task      = $task
            Request   = $request
            Cts       = $cts
            Client    = $client
            Manual    = [bool]$Manual
            StartedAt = Get-Date
        }
        $script:UpdateState = 'checking'
        $script:UpdateStateMessage = 'Checking for updates...'
        $script:LastUpdateError = ''
        Update-TrayUi
        return $true
    }
    catch {
        if ($request) { try { $request.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        if ($client) { try { $client.Dispose() } catch { } }
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:LastUpdateError = $_.Exception.Message
        return $false
    }
}

function Complete-UpdateCheck {
    $context = $script:UpdateCheckContext
    if ($null -eq $context) {
        return $null
    }
    $task = $context.Task
    if ($null -eq $task -or -not $task.IsCompleted) {
        return $null
    }

    $result = [pscustomobject]@{
        Ok      = $false
        Status  = 'Error'
        Info    = $null
        Message = ''
        Manual  = [bool]$context.Manual
    }
    $response = $null
    try {
        if ($task.IsFaulted) {
            $exceptionMessage = ''
            try { $exceptionMessage = $task.Exception.GetBaseException().Message } catch { $exceptionMessage = '' }
            if (-not $exceptionMessage) { $exceptionMessage = 'The request failed.' }
            $result.Message = $exceptionMessage
        }
        elseif ($task.IsCanceled) {
            $result.Message = 'The update check timed out.'
        }
        else {
            $response = $task.Result
            if ($null -eq $response) {
                $result.Message = 'No response from GitHub.'
            }
            elseif (-not $response.IsSuccessStatusCode) {
                $statusCode = [int]$response.StatusCode
                if ($statusCode -eq 404) {
                    $result.Status = 'NoRelease'
                    $result.Ok = $true
                    $result.Message = 'No published release was found on GitHub.'
                }
                else {
                    $result.Message = ('GitHub returned HTTP {0}.' -f $statusCode)
                }
            }
            else {
                $bodyText = ''
                try {
                    if ($null -ne $response.Content) {
                        $readTask = $response.Content.ReadAsStringAsync()
                        if ($readTask.IsCompleted) {
                            $bodyText = [string]$readTask.GetAwaiter().GetResult()
                        }
                    }
                }
                catch {
                    $bodyText = ''
                }
                if (-not $bodyText -or -not $bodyText.Trim()) {
                    $result.Message = 'GitHub returned an empty release response.'
                }
                else {
                    $parsed = $null
                    try { $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
                    if ($null -eq $parsed) {
                        $result.Message = 'GitHub returned an unreadable release response.'
                    }
                    else {
                        $info = ConvertTo-UpdateInfoFromRelease -Release $parsed
                        if ($null -eq $info) {
                            $result.Ok = $true
                            $result.Status = 'NoInstaller'
                            $result.Message = 'The latest GitHub release does not include a Windows installer.'
                        }
                        elseif (Test-AppUpdateAvailable -CurrentVersion $script:AppVersion -LatestVersion $info.Version) {
                            $result.Ok = $true
                            $result.Status = 'Available'
                            $result.Info = $info
                        }
                        else {
                            $result.Ok = $true
                            $result.Status = 'UpToDate'
                        }
                    }
                }
            }
        }
    }
    catch {
        $result.Ok = $false
        $result.Status = 'Error'
        $result.Message = $_.Exception.Message
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($context.Request) { try { $context.Request.Dispose() } catch { } }
        if ($context.Cts) { try { $context.Cts.Dispose() } catch { } }
        if ($context.Client) { try { $context.Client.Dispose() } catch { } }
        $script:UpdateCheckContext = $null
    }
    return $result
}

function Start-UpdateDownload {
    param([Parameter(Mandatory = $true)]$Info)

    if ($null -ne $script:UpdateDownloadContext) {
        return $false
    }
    if ($script:UpdateState -eq 'applying') {
        return $false
    }
    $client = $null
    try {
        $client = New-UpdateHttpClient -TimeoutMinutes ([double]$script:UpdateDownloadTimeoutMinutes)
        $task = $client.GetByteArrayAsync([Uri]([string]$Info.DownloadUrl))
        $script:UpdateDownloadContext = [pscustomobject]@{
            Task      = $task
            Client    = $client
            Info      = $Info
            StartedAt = Get-Date
        }
        $script:UpdatingVersion = [string]$Info.Version
        $script:UpdateState = 'downloading'
        $script:UpdateStateMessage = 'Downloading update v{0}...' -f $Info.Version
        Update-TrayUi
        return $true
    }
    catch {
        if ($client) { try { $client.Dispose() } catch { } }
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:UpdatingVersion = ''
        $script:LastUpdateError = $_.Exception.Message
        $script:NextUpdateCheckAt = (Get-Date).AddMinutes([int]$script:UpdateRetryDelayMinutes)
        Write-LocalLogWarning ('Update download to v{0} could not start: {1}' -f $Info.Version, $_.Exception.Message)
        Update-TrayUi
        return $false
    }
}

function Get-UpdateDownloadDirectory {
    $localAppData = [string]$env:LOCALAPPDATA
    $base = ''
    if ($localAppData -and $localAppData.Trim()) {
        $base = Join-Path $localAppData.Trim() 'Tally Backup\updates'
    }
    else {
        $base = Join-Path ([System.IO.Path]::GetTempPath()) 'Tally Backup updates'
    }
    try {
        if (-not (Test-Path -LiteralPath $base -PathType Container)) {
            New-Item -ItemType Directory -Path $base -Force | Out-Null
        }
        return $base
    }
    catch {
        return [System.IO.Path]::GetTempPath()
    }
}

function Complete-UpdateDownload {
    $context = $script:UpdateDownloadContext
    if ($null -eq $context) {
        return $false
    }
    $task = $context.Task
    if ($null -eq $task -or -not $task.IsCompleted) {
        return $false
    }

    $info = $context.Info
    $bytes = $null
    $errorMessage = ''
    try {
        if ($task.IsFaulted) {
            try { $errorMessage = $task.Exception.GetBaseException().Message } catch { $errorMessage = '' }
            if (-not $errorMessage) { $errorMessage = 'The download failed.' }
        }
        elseif ($task.IsCanceled) {
            $errorMessage = 'The download timed out.'
        }
        else {
            $bytes = $task.Result
        }
    }
    catch {
        $errorMessage = $_.Exception.Message
    }
    finally {
        if ($context.Client) { try { $context.Client.Dispose() } catch { } }
        $script:UpdateDownloadContext = $null
    }

    if (-not $errorMessage) {
        if ($null -eq $bytes -or $bytes.Length -eq 0) {
            $errorMessage = 'The downloaded installer was empty.'
        }
        elseif ($bytes.Length -gt $script:UpdateMaxInstallerBytes) {
            $errorMessage = 'The downloaded installer was larger than expected.'
        }
        elseif (-not (Test-UpdateDigestMatch -Bytes $bytes -Digest ([string]$info.Digest))) {
            $errorMessage = 'The downloaded installer did not match the release checksum.'
        }
    }

    if ($errorMessage) {
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:UpdatingVersion = ''
        $script:LastUpdateError = $errorMessage
        $script:NextUpdateCheckAt = (Get-Date).AddMinutes([int]$script:UpdateRetryDelayMinutes)
        Write-LocalLogWarning ('Update to v{0} failed: {1}' -f $info.Version, $errorMessage)
        Show-UpdateNotification -Title 'Tally Backup update failed' -Message ('Could not download update v{0}. {1}' -f $info.Version, $errorMessage) -IsError
        Update-TrayUi
        return $true
    }

    try {
        $installerPath = Join-Path (Get-UpdateDownloadDirectory) ('Tally-Backup-Setup-{0}.exe' -f $info.Version)
        if (Test-Path -LiteralPath $installerPath -PathType Leaf) {
            Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
        }
        [System.IO.File]::WriteAllBytes($installerPath, $bytes)
        $script:PendingUpdateInstall = [pscustomobject]@{
            Info          = $info
            InstallerPath = $installerPath
            DownloadedAt  = Get-Date
        }
        $script:UpdateAvailable = $info
        $script:UpdateState = 'ready'
        $script:UpdateStateMessage = 'Update v{0} ready to install' -f $info.Version
        Write-Log ('Update v{0} downloaded and will be installed when no backup sync is running.' -f $info.Version)
        Update-TrayUi
        return $true
    }
    catch {
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:UpdatingVersion = ''
        $script:LastUpdateError = $_.Exception.Message
        $script:NextUpdateCheckAt = (Get-Date).AddMinutes([int]$script:UpdateRetryDelayMinutes)
        Write-LocalLogWarning ('Update to v{0} failed: {1}' -f $info.Version, $_.Exception.Message)
        Show-UpdateNotification -Title 'Tally Backup update failed' -Message ('Could not save update v{0}. {1}' -f $info.Version, $_.Exception.Message) -IsError
        Update-TrayUi
        return $true
    }
}

function Handle-UpdateCheckResult {
    param([Parameter(Mandatory = $true)]$Result)

    $script:LastUpdateCheckAt = Get-Date
    $script:NextUpdateCheckAt = (Get-Date).AddHours([int]$script:UpdateCheckIntervalHours)

    if ($Result.Status -eq 'Error') {
        $script:LastUpdateError = [string]$Result.Message
        if ($Result.Manual) {
            $messageText = "Could not check for updates.`n`n" + [string]$Result.Message
            [System.Windows.Forms.MessageBox]::Show($messageText, 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        }
        else {
            Write-LocalLogWarning ('Update check failed: {0}' -f $Result.Message)
        }
        return
    }

    if ($Result.Status -eq 'Available' -and $null -ne $Result.Info) {
        $info = $Result.Info
        $version = [string]$info.Version
        $script:UpdateAvailable = $info
        $script:UpdateAvailableVersion = $version
        Write-Log ('Update available: v{0} (current v{1}).' -f $version, $script:AppVersion)

        $installed = Test-TallyBackupInstalled
        $autoUpdate = $false
        if ($script:Config -and (Test-HasProperty -InputObject $script:Config -Name 'AutoUpdate')) {
            $autoUpdate = [bool]$script:Config.AutoUpdate
        }

        if ($Result.Manual) {
            if (-not $installed) {
                $prompt = "Tally Backup v{0} is available (installed version v{1}).`n`nOpen the GitHub release page to download the installer?" -f $version, $script:AppVersion
                $answer = [System.Windows.Forms.MessageBox]::Show($prompt, 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Information)
                if ($answer -eq [System.Windows.Forms.DialogResult]::Yes -and $info.ReleaseUrl) {
                    try { Start-Process -FilePath ([string]$info.ReleaseUrl) } catch { }
                }
                return
            }
            $prompt = "Tally Backup v{0} is available (installed version v{1}).`n`nInstall it now? The tray app closes briefly and restarts after installing." -f $version, $script:AppVersion
            $answer = [System.Windows.Forms.MessageBox]::Show($prompt, 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Information)
            if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
                [void](Start-UpdateDownload -Info $info)
            }
            else {
                $script:DeclinedUpdateVersion = $version
            }
            return
        }

        if ($autoUpdate -and $installed -and ($script:DeclinedUpdateVersion -ne $version)) {
            if ($script:NotifiedUpdateVersion -ne $version) {
                $script:NotifiedUpdateVersion = $version
                Show-UpdateNotification -Title 'Tally Backup update' -Message ('Version {0} is available and will be installed automatically.' -f $version)
            }
            [void](Start-UpdateDownload -Info $info)
            return
        }
        if ($installed -and ($script:NotifiedUpdateVersion -ne $version)) {
            $script:NotifiedUpdateVersion = $version
            Show-UpdateNotification -Title 'Tally Backup update' -Message ('Version {0} is available. Choose "Update to v{0}" in the tray menu to install it.' -f $version)
        }
        return
    }

    if ($Result.Manual) {
        if ($Result.Status -eq 'UpToDate') {
            $messageText = 'Tally Backup v{0} is up to date.' -f $script:AppVersion
            [System.Windows.Forms.MessageBox]::Show($messageText, 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        }
        else {
            $messageText = [string]$Result.Message
            if (-not $messageText) { $messageText = 'No update is available.' }
            [System.Windows.Forms.MessageBox]::Show($messageText, 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        }
    }
}

function Invoke-UpdateInstall {
    param([Parameter(Mandatory = $true)]$Pending)

    if ($script:UpdateState -eq 'applying') {
        return
    }
    if ($null -eq $Pending -or -not $Pending.InstallerPath -or -not (Test-Path -LiteralPath $Pending.InstallerPath -PathType Leaf)) {
        $script:PendingUpdateInstall = $null
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:UpdatingVersion = ''
        Update-TrayUi
        return
    }

    $version = [string]$Pending.Info.Version
    $script:UpdateState = 'applying'
    $script:UpdateStateMessage = 'Installing update v{0}...' -f $version
    $script:UpdatingVersion = $version
    Update-TrayUi

    $installerArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    try {
        $installerProcess = Start-Process -FilePath ([string]$Pending.InstallerPath) -ArgumentList $installerArgs -PassThru
        if ($null -eq $installerProcess) {
            throw 'The update installer could not be started.'
        }
    }
    catch {
        # Do not leave the ready pending installer in place: Update-TrayUpdateState
        # retries a ready pending install on every timer tick, which would turn
        # a persistent launch failure into a once-per-second retry loop.
        $failedInstallerPath = ''
        if ($Pending -and (Test-HasProperty -InputObject $Pending -Name 'InstallerPath')) {
            $failedInstallerPath = [string]$Pending.InstallerPath
        }
        if ($failedInstallerPath) {
            try { Remove-Item -LiteralPath $failedInstallerPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        $script:PendingUpdateInstall = $null
        $script:UpdateState = 'idle'
        $script:UpdateStateMessage = ''
        $script:UpdatingVersion = ''
        $script:LastUpdateError = $_.Exception.Message
        $script:NextUpdateCheckAt = (Get-Date).AddMinutes([int]$script:UpdateRetryDelayMinutes)
        Write-LocalLogWarning ('Update to v{0} could not start: {1}' -f $version, $_.Exception.Message)
        Show-UpdateNotification -Title 'Tally Backup update failed' -Message ('Could not start the update installer. ' + $_.Exception.Message) -IsError
        Update-TrayUi
        return
    }

    # Wait for the installer's stop-tray helper to signal the tray restart
    # event before closing. The installer records that the tray was running
    # from that handshake and starts it again after installing; exiting
    # immediately could make the installer think no tray was running.
    if ($script:RestartEvent) {
        try { [void]$script:RestartEvent.WaitOne(30000) } catch { }
    }
    else {
        Start-Sleep -Milliseconds 1500
    }

    $script:PendingUpdateInstall = $null
    Write-Log ('Installing Tally Backup v{0} from GitHub release.' -f $version)
    Exit-TrayForUpdate
}

function Invoke-UpdateMenuAction {
    if ($script:UpdateState -eq 'checking' -or $script:UpdateState -eq 'downloading' -or $script:UpdateState -eq 'applying') {
        return
    }
    if (-not (Test-TallyBackupInstalled)) {
        if ($script:UpdateAvailable) {
            $releaseUrl = ''
            if (Test-HasProperty -InputObject $script:UpdateAvailable -Name 'ReleaseUrl') {
                $releaseUrl = [string]$script:UpdateAvailable.ReleaseUrl
            }
            if ($releaseUrl) {
                try { Start-Process -FilePath $releaseUrl } catch { }
            }
            return
        }
        [void](Start-UpdateCheck -Manual)
        return
    }
    if ($script:UpdateAvailable) {
        if ($script:UpdateState -eq 'ready' -and $null -ne $script:PendingUpdateInstall) {
            if ($null -ne $script:SyncProcess) {
                [System.Windows.Forms.MessageBox]::Show('A backup sync is running. The update is installed automatically as soon as it finishes.', 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
                return
            }
            Invoke-UpdateInstall -Pending $script:PendingUpdateInstall
            return
        }
        if ($script:SyncProcess) {
            [System.Windows.Forms.MessageBox]::Show('A backup sync is running. Wait for it to finish, then install the update.', 'Tally Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
            return
        }
        [void](Start-UpdateDownload -Info $script:UpdateAvailable)
        return
    }
    [void](Start-UpdateCheck -Manual)
}

function Update-TrayUpdateState {
    if ($script:Exiting) {
        return
    }
    $changed = $false

    if ($null -ne $script:UpdateCheckContext) {
        $checkResult = Complete-UpdateCheck
        if ($null -ne $checkResult) {
            $script:UpdateState = 'idle'
            $script:UpdateStateMessage = ''
            Handle-UpdateCheckResult -Result $checkResult
            $changed = $true
        }
    }
    if ($null -ne $script:UpdateDownloadContext) {
        if (Complete-UpdateDownload) {
            $changed = $true
        }
    }
    if ($null -ne $script:PendingUpdateInstall -and $script:UpdateState -eq 'ready') {
        if ($null -eq $script:SyncProcess -and -not $script:SettingsOpen) {
            Invoke-UpdateInstall -Pending $script:PendingUpdateInstall
            return
        }
    }
    if ($null -eq $script:UpdateCheckContext -and $null -eq $script:UpdateDownloadContext -and $script:UpdateState -eq 'idle') {
        if ($script:NextUpdateCheckAt -and (Get-Date) -ge $script:NextUpdateCheckAt) {
            if ($null -eq $script:PendingUpdateInstall) {
                if (Start-UpdateCheck) {
                    $changed = $true
                }
            }
            else {
                $script:NextUpdateCheckAt = (Get-Date).AddHours([int]$script:UpdateCheckIntervalHours)
            }
        }
    }
    if ($changed) {
        Update-TrayUi
    }
}

function Complete-UpdateMarkerNotification {
    $markerPath = Join-Path $script:AppDir $script:UpdateMarkerFileName
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        return
    }
    $marker = $null
    try {
        $raw = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 -ErrorAction Stop
        if ($raw -and $raw.Trim()) {
            $marker = $raw | ConvertFrom-Json -ErrorAction Stop
        }
    }
    catch {
        $marker = $null
    }
    try { Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue } catch { }
    if ($null -eq $marker) {
        return
    }
    $version = ''
    if (Test-HasProperty -InputObject $marker -Name 'Version') {
        $version = [string]$marker.Version
    }
    $installed = $false
    if (Test-HasProperty -InputObject $marker -Name 'Installed') {
        $installed = [bool]$marker.Installed
    }
    if ($installed -and $version -and ((Compare-AppVersion -Left $script:AppVersion -Right $version) -ge 0)) {
        Write-Log ('Tally Backup updated to v{0}.' -f $script:AppVersion)
        Show-UpdateNotification -Title 'Tally Backup updated' -Message ('Tally Backup was updated to v{0}.' -f $script:AppVersion)
    }
    elseif (-not $installed) {
        $errorText = ''
        if (Test-HasProperty -InputObject $marker -Name 'Error') {
            $errorText = [string]$marker.Error
        }
        if (-not $errorText) {
            $errorText = 'The installer did not complete.'
        }
        Write-LocalLogWarning ('Tally Backup update to v{0} failed: {1}' -f $version, $errorText)
        Show-UpdateNotification -Title 'Tally Backup update failed' -Message ('Update to v{0} did not install. {1}' -f $version, $errorText) -IsError
    }
}

function Remove-StaleUpdateTempFiles {
    param([double]$MinimumAgeHours = 24)

    $directories = New-Object System.Collections.Generic.List[string]
    $tempDir = ''
    try { $tempDir = [System.IO.Path]::GetTempPath() } catch { $tempDir = '' }
    if ($tempDir) {
        [void]$directories.Add($tempDir)
    }
    $updateDir = ''
    try {
        $localAppData = [string]$env:LOCALAPPDATA
        if ($localAppData -and $localAppData.Trim()) {
            $updateDir = Join-Path $localAppData.Trim() 'Tally Backup\updates'
        }
    }
    catch { $updateDir = '' }
    if ($updateDir -and ($directories -notcontains $updateDir) -and (Test-Path -LiteralPath $updateDir -PathType Container)) {
        [void]$directories.Add($updateDir)
    }
    $cutoff = [DateTime]::UtcNow.AddHours(-1 * [Math]::Max(1, $MinimumAgeHours))
    $pendingPath = ''
    if ($script:PendingUpdateInstall -and (Test-HasProperty -InputObject $script:PendingUpdateInstall -Name 'InstallerPath')) {
        $pendingPath = [string]$script:PendingUpdateInstall.InstallerPath
    }
    foreach ($directory in $directories) {
        foreach ($pattern in @('Tally-Backup-Setup-*.exe', 'TallyBackupUpdate-*.ps1')) {
            $files = @()
            try {
                $files = @(Get-ChildItem -LiteralPath $directory -Filter $pattern -File -ErrorAction SilentlyContinue)
            }
            catch {
                $files = @()
            }
            foreach ($file in $files) {
                if ($null -eq $file) {
                    continue
                }
                if ($pendingPath -and $file.FullName.Trim() -ieq $pendingPath.Trim()) {
                    continue
                }
                try {
                    if ($file.LastWriteTimeUtc -gt $cutoff) {
                        continue
                    }
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                }
                catch { }
            }
        }
    }
}

function Stop-UpdateActivity {
    $checkContext = $script:UpdateCheckContext
    $script:UpdateCheckContext = $null
    if ($checkContext) {
        try { if ($checkContext.Cts) { $checkContext.Cts.Cancel() } } catch { }
        try { if ($checkContext.Request) { $checkContext.Request.Dispose() } } catch { }
        try { if ($checkContext.Cts) { $checkContext.Cts.Dispose() } } catch { }
        try { if ($checkContext.Client) { $checkContext.Client.Dispose() } } catch { }
    }
    $downloadContext = $script:UpdateDownloadContext
    $script:UpdateDownloadContext = $null
    if ($downloadContext) {
        try { if ($downloadContext.Client) { $downloadContext.Client.Dispose() } } catch { }
    }
    if ($script:PendingUpdateInstall) {
        $pendingInstaller = ''
        if (Test-HasProperty -InputObject $script:PendingUpdateInstall -Name 'InstallerPath') {
            $pendingInstaller = [string]$script:PendingUpdateInstall.InstallerPath
        }
        if ($pendingInstaller) {
            try { Remove-Item -LiteralPath $pendingInstaller -Force -ErrorAction SilentlyContinue } catch { }
        }
        $script:PendingUpdateInstall = $null
    }
}
# ===== src/50-tray.ps1 =====

$script:TrayStateColors = @{
    idle    = '#2563EB'
    running = '#D97706'
    ok      = '#16A34A'
    error   = '#DC2626'
    paused  = '#6B7280'
}

function Enable-ProcessDpiAwareness {
    # Without this the process is DPI-unaware, so Windows bitmap-scales the
    # settings dialog on 125%/150% displays and WinForms never sees the real DPI.
    # Must run before the first window is created.
    try {
        if (-not ('TallyBackup.NativeDpi' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace TallyBackup {
    public static class NativeDpi {
        [DllImport("user32.dll")]
        private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        public static bool Enable() {
            try {
                // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 (-4), Windows 10 1703+.
                // Thread-level succeeds even after the host console window exists.
                if (SetThreadDpiAwarenessContext(new IntPtr(-4)) != IntPtr.Zero) {
                    return true;
                }
            }
            catch { }
            try {
                return SetProcessDPIAware();
            }
            catch {
                return false;
            }
        }
    }
}
'@
        }
        return [TallyBackup.NativeDpi]::Enable()
    }
    catch {
        return $false
    }
}

function New-TrayIcon {
    param(
        [ValidateSet('idle', 'running', 'ok', 'error', 'paused')]
        [string]$State = 'idle',
        [System.Drawing.Color]$Color = [System.Drawing.Color]::FromArgb(37, 99, 235)
    )

    if ($script:TrayAssetDir -and $State) {
        $iconPath = Join-Path $script:TrayAssetDir ('tray-{0}.ico' -f $State)
        if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
            $loadedIcon = $null
            try {
                try {
                    $loadedIcon = [System.Drawing.Icon]::new($iconPath, [System.Windows.Forms.SystemInformation]::SmallIconSize)
                }
                catch {
                    $loadedIcon = [System.Drawing.Icon]::new($iconPath)
                }
                if ($loadedIcon) {
                    return [pscustomobject]@{
                        Icon   = $loadedIcon
                        Bitmap = $null
                    }
                }
            }
            catch {
                if ($loadedIcon) {
                    try { $loadedIcon.Dispose() } catch { }
                    $loadedIcon = $null
                }
            }
        }
    }

    $size = 32
    $bitmap = [System.Drawing.Bitmap]::new($size, $size)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $graphics.Clear([System.Drawing.Color]::Transparent)

            $circleBrush = [System.Drawing.SolidBrush]::new($Color)
            try {
                $graphics.FillEllipse($circleBrush, 2, 2, $size - 4, $size - 4)
            }
            finally {
                $circleBrush.Dispose()
            }

            $glyphBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
            $glyphPen = $null
            try {
                switch ($State) {
                    'ok' {
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.5)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
                        $checkPoints = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(9, 16),
                            [System.Drawing.PointF]::new(14, 21),
                            [System.Drawing.PointF]::new(23, 11)
                        )
                        $graphics.DrawLines($glyphPen, $checkPoints)
                    }
                    'error' {
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.4)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $graphics.DrawLine($glyphPen, 16, 9, 16, 18)
                        $graphics.FillEllipse($glyphBrush, 14, 21, 4, 4)
                    }
                    'paused' {
                        $graphics.FillRectangle($glyphBrush, 10, 10, 4, 12)
                        $graphics.FillRectangle($glyphBrush, 18, 10, 4, 12)
                    }
                    'running' {
                        # Circular sync arrows, distinct from the idle upload arrow.
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.2)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $arcRect = [System.Drawing.RectangleF]::new(8, 8, 16, 16)
                        $graphics.DrawArc($glyphPen, $arcRect, 200, 110)
                        $graphics.DrawArc($glyphPen, $arcRect, 20, 110)
                        $topArrow = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(18, 6),
                            [System.Drawing.PointF]::new(25, 11),
                            [System.Drawing.PointF]::new(19, 14)
                        )
                        $graphics.FillPolygon($glyphBrush, $topArrow)
                        $bottomArrow = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(14, 26),
                            [System.Drawing.PointF]::new(7, 21),
                            [System.Drawing.PointF]::new(13, 18)
                        )
                        $graphics.FillPolygon($glyphBrush, $bottomArrow)
                    }
                    default {
                        $arrowPoints = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(16, 7),
                            [System.Drawing.PointF]::new(24, 16),
                            [System.Drawing.PointF]::new(19, 16),
                            [System.Drawing.PointF]::new(19, 25),
                            [System.Drawing.PointF]::new(13, 25),
                            [System.Drawing.PointF]::new(13, 16),
                            [System.Drawing.PointF]::new(8, 16)
                        )
                        $graphics.FillPolygon($glyphBrush, $arrowPoints)
                    }
                }
            }
            finally {
                if ($glyphPen) {
                    $glyphPen.Dispose()
                }
                $glyphBrush.Dispose()
            }
        }
        finally {
            $graphics.Dispose()
        }

        $hIcon = $bitmap.GetHicon()
        $iconFromHandle = [System.Drawing.Icon]::FromHandle($hIcon)
        # Icon.FromHandle does not own the HICON, so clone it into an owned icon
        # and release the native handle. If DestroyIcon is unavailable the small
        # handle leak is bounded to the few cached tray icons.
        $ownedIcon = [System.Drawing.Icon]::new($iconFromHandle, $iconFromHandle.Size)
        $iconFromHandle.Dispose()
        try {
            if (-not ('TallyBackup.NativeIconMethods' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace TallyBackup {
    public static class NativeIconMethods {
        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool DestroyIcon(IntPtr hIcon);
    }
}
'@
            }
            [void][TallyBackup.NativeIconMethods]::DestroyIcon($hIcon)
        }
        catch { }
        return [pscustomobject]@{
            Icon   = $ownedIcon
            Bitmap = $bitmap
        }
    }
    catch {
        try { $bitmap.Dispose() } catch { }
        throw
    }
}

function New-NumberBox {
    param(
        [int]$Value,
        [int]$Minimum,
        [int]$Maximum
    )

    $box = New-Object System.Windows.Forms.NumericUpDown
    $box.Minimum = [decimal]$Minimum
    $box.Maximum = [decimal]$Maximum
    $box.Value = [decimal]$Value
    $box.Width = 110
    return $box
}

function Initialize-BrandFontCollection {
    if ($script:BrandFontFamily -and $script:BrandFontCollection) {
        return
    }
    $collection = $null
    try {
        $regularPath = [string]$script:BrandFontRegularPath
        $boldPath = [string]$script:BrandFontBoldPath
        if (-not $regularPath -or -not $boldPath) {
            return
        }
        if (-not (Test-Path -LiteralPath $regularPath -PathType Leaf)) {
            return
        }
        if (-not (Test-Path -LiteralPath $boldPath -PathType Leaf)) {
            return
        }
        $collection = New-Object System.Drawing.Text.PrivateFontCollection
        $collection.AddFontFile($regularPath)
        $collection.AddFontFile($boldPath)
        $family = $null
        $families = @($collection.Families)
        foreach ($candidate in $families) {
            if ($candidate -and $candidate.Name -eq 'Nexa Text Pro') {
                $family = $candidate
                break
            }
        }
        if (-not $family) {
            foreach ($candidate in $families) {
                if ($candidate) {
                    $family = $candidate
                    break
                }
            }
        }
        if (-not $family) {
            return
        }
        # Keep both the collection and family alive for the app lifetime so the
        # private fonts remain usable; they are not disposed here.
        $script:BrandFontCollection = $collection
        $script:BrandFontFamily = $family
        $collection = $null
    }
    catch {
        $script:BrandFontCollection = $null
        $script:BrandFontFamily = $null
    }
    finally {
        if ($collection) {
            try { $collection.Dispose() } catch { }
        }
    }
}

function New-BrandFont {
    param(
        [Parameter(Mandatory = $true)][single]$Size,
        [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular
    )

    $effectiveStyle = [System.Drawing.FontStyle]::Regular
    if ((([int]$Style -band [int][System.Drawing.FontStyle]::Bold) -ne 0)) {
        $effectiveStyle = [System.Drawing.FontStyle]::Bold
    }

    Initialize-BrandFontCollection
    if ($script:BrandFontFamily) {
        try {
            if ($script:BrandFontFamily.IsStyleAvailable($effectiveStyle)) {
                return [System.Drawing.Font]::new($script:BrandFontFamily, $Size, $effectiveStyle)
            }
        }
        catch { }
        if ($effectiveStyle -ne [System.Drawing.FontStyle]::Bold) {
            try {
                if ($script:BrandFontFamily.IsStyleAvailable([System.Drawing.FontStyle]::Regular)) {
                    return [System.Drawing.Font]::new($script:BrandFontFamily, $Size, [System.Drawing.FontStyle]::Regular)
                }
                return [System.Drawing.Font]::new($script:BrandFontFamily, $Size)
            }
            catch { }
        }
    }
    try {
        return [System.Drawing.Font]::new('Segoe UI', $Size, $effectiveStyle)
    }
    catch {
        return [System.Drawing.Font]::new('Segoe UI', $Size)
    }
}

function New-SettingsTextBox {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [AllowEmptyString()][string]$Text = '',
        [Parameter(Mandatory = $true)][System.Drawing.Font]$Font
    )

    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = $Text
    $box.Font = $Font
    $box.Margin = [System.Windows.Forms.Padding]::new(0)
    if (-not $Palette.HighContrast) {
        $box.BackColor = $Palette.Input
        $box.ForeColor = $Palette.InputText
    }
    return $box
}

function New-SecondaryButton {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text
    )

    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    $button.Size = [System.Drawing.Size]::new(88, 30)
    $button.MinimumSize = [System.Drawing.Size]::new(86, 30)
    $button.Margin = [System.Windows.Forms.Padding]::new(0)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.UseVisualStyleBackColor = $false
    $button.FlatAppearance.BorderSize = 1
    $button.FlatAppearance.BorderColor = $Palette.SecondaryBorder
    $button.BackColor = $Palette.SecondaryBack
    $button.ForeColor = $Palette.SecondaryText
    $button.FlatAppearance.MouseOverBackColor = $Palette.Hover
    $button.FlatAppearance.MouseDownBackColor = $Palette.Pressed
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Palette.HighContrast) {
        $button.FlatStyle = [System.Windows.Forms.FlatStyle]::System
        $button.UseVisualStyleBackColor = $true
        $button.BackColor = [System.Drawing.SystemColors]::Control
        $button.ForeColor = [System.Drawing.SystemColors]::ControlText
    }
    return $button
}

function New-PrimaryButton {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][System.Drawing.Font]$Font,
        [int]$Width = 148
    )

    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    $button.Size = [System.Drawing.Size]::new($Width, 36)
    $button.MinimumSize = [System.Drawing.Size]::new(132, 36)
    $button.Margin = [System.Windows.Forms.Padding]::new(0)
    $button.Font = $Font
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.UseVisualStyleBackColor = $false
    $button.FlatAppearance.BorderSize = 0
    $button.BackColor = $Palette.Accent
    $button.ForeColor = $Palette.PrimaryText
    $button.FlatAppearance.MouseOverBackColor = $Palette.AccentDark
    $button.FlatAppearance.MouseDownBackColor = $Palette.AccentPressed
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Palette.HighContrast) {
        $button.FlatStyle = [System.Windows.Forms.FlatStyle]::System
        $button.UseVisualStyleBackColor = $true
        $button.BackColor = [System.Drawing.SystemColors]::Highlight
        $button.ForeColor = [System.Drawing.SystemColors]::HighlightText
    }
    return $button
}

function Add-CardRow {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Forms.TableLayoutPanel]$Card,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control
    )

    $row = $Card.RowCount
    $Card.RowCount = $row + 1
    [void]$Card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$Card.Controls.Add($Control, 0, $row)
}

function New-SettingsCard {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][System.Drawing.Font]$TitleFont
    )

    $card = New-Object System.Windows.Forms.TableLayoutPanel
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.AutoSize = $true
    $card.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $card.ColumnCount = 1
    $card.RowCount = 1
    $card.BackColor = $Palette.Card
    $card.Padding = [System.Windows.Forms.Padding]::new(18, 15, 18, 17)
    $card.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 14)
    $card.TabStop = $false
    [void]$card.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $card.Add_Paint({
        param($sender, $e)
        $pens = $script:SettingsPens
        if ($null -eq $pens -or $null -eq $pens.CardBorder) {
            return
        }
        $e.Graphics.DrawRectangle($pens.CardBorder, 0, 0, $sender.Width - 1, $sender.Height - 1)
    })

    $titleRow = New-Object System.Windows.Forms.TableLayoutPanel
    $titleRow.Dock = [System.Windows.Forms.DockStyle]::Fill
    $titleRow.AutoSize = $true
    $titleRow.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $titleRow.ColumnCount = 2
    $titleRow.RowCount = 1
    $titleRow.BackColor = $Palette.Card
    $titleRow.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 12)
    $titleRow.TabStop = $false
    [void]$titleRow.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$titleRow.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$titleRow.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $accentBar = New-Object System.Windows.Forms.Panel
    $accentBar.Size = [System.Drawing.Size]::new(4, 16)
    $accentBar.Margin = [System.Windows.Forms.Padding]::new(0, 3, 10, 0)
    $accentBar.BackColor = $Palette.Accent
    $accentBar.TabStop = $false

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $Title
    $titleLabel.AutoSize = $true
    $titleLabel.Font = $TitleFont
    $titleLabel.ForeColor = $Palette.Text
    $titleLabel.BackColor = $Palette.Card
    $titleLabel.Margin = [System.Windows.Forms.Padding]::new(0)
    $titleLabel.UseMnemonic = $false

    [void]$titleRow.Controls.Add($accentBar, 0, 0)
    [void]$titleRow.Controls.Add($titleLabel, 1, 0)
    [void]$card.Controls.Add($titleRow, 0, 0)
    return $card
}

function New-FieldRow {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$LabelText,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control,
        [int]$LabelWidth = 215
    )

    $row = New-Object System.Windows.Forms.TableLayoutPanel
    $row.Dock = [System.Windows.Forms.DockStyle]::Fill
    $row.AutoSize = $true
    $row.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $row.ColumnCount = 2
    $row.RowCount = 1
    $row.BackColor = $Palette.Card
    $row.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 10)
    $row.TabStop = $false
    [void]$row.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, $LabelWidth))
    [void]$row.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$row.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $LabelText
    $label.AutoSize = $true
    $label.MaximumSize = [System.Drawing.Size]::new([Math]::Max(80, $LabelWidth - 14), 0)
    $label.ForeColor = $Palette.Text
    $label.BackColor = $Palette.Card
    $label.Margin = [System.Windows.Forms.Padding]::new(0, 6, 12, 0)
    $label.UseMnemonic = $false
    $Control.Margin = [System.Windows.Forms.Padding]::new(0)
    [void]$row.Controls.Add($label, 0, 0)
    [void]$row.Controls.Add($Control, 1, 0)
    return $row
}

function New-SettingsHintLabel {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][System.Drawing.Font]$Font,
        [Parameter(Mandatory = $true)][int]$MaxWidth,
        [System.Windows.Forms.Padding]$Margin
    )

    if (-not $PSBoundParameters.ContainsKey('Margin')) {
        $Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
    }
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.AutoSize = $true
    $label.MaximumSize = [System.Drawing.Size]::new($MaxWidth, 0)
    $label.Font = $Font
    $label.ForeColor = $Palette.Muted
    $label.BackColor = $Palette.Card
    $label.Margin = $Margin
    $label.UseMnemonic = $false
    return $label
}

function New-SettingsCheckBox {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text,
        [bool]$Checked = $false,
        [System.Windows.Forms.Padding]$Margin
    )

    if (-not $PSBoundParameters.ContainsKey('Margin')) {
        $Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 0)
    }
    $box = New-Object System.Windows.Forms.CheckBox
    $box.Text = $Text
    $box.AutoSize = $true
    $box.Checked = $Checked
    $box.ForeColor = $Palette.Text
    $box.BackColor = $Palette.Card
    $box.Margin = $Margin
    $box.UseMnemonic = $false
    $box.AccessibleName = $Text
    return $box
}

function New-StackPanel {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control[]]$Controls
    )

    $stack = New-Object System.Windows.Forms.TableLayoutPanel
    $stack.Dock = [System.Windows.Forms.DockStyle]::Fill
    $stack.AutoSize = $true
    $stack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $stack.ColumnCount = 1
    $stack.RowCount = $Controls.Count
    $stack.BackColor = $Palette.Card
    $stack.Margin = [System.Windows.Forms.Padding]::new(0)
    $stack.TabStop = $false
    [void]$stack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    for ($i = 0; $i -lt $Controls.Count; $i++) {
        [void]$stack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$stack.Controls.Add($Controls[$i], 0, $i)
    }
    return $stack
}

function New-PathPickerPanel {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$TextBox,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Button
    )

    $panel = New-Object System.Windows.Forms.TableLayoutPanel
    $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $panel.AutoSize = $true
    $panel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $panel.ColumnCount = 2
    $panel.RowCount = 1
    $panel.BackColor = $Palette.Card
    $panel.Margin = [System.Windows.Forms.Padding]::new(0)
    $panel.TabStop = $false
    [void]$panel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$panel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$panel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$panel.Controls.Add($TextBox, 0, 0)
    [void]$panel.Controls.Add($Button, 1, 0)
    return $panel
}

function Show-SettingsWarning {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Forms.Form]$Form,
        [Parameter(Mandatory = $true)][string]$Message,
        [System.Windows.Forms.Control]$Focus = $null
    )

    [System.Windows.Forms.MessageBox]::Show($Form, $Message, $Form.Text, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    if ($null -ne $Focus) {
        $Focus.Focus()
    }
}

function Show-SettingsDialog {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$FirstRun
    )

    $ui = @{}

    $ownedFonts = New-Object System.Collections.ArrayList
    $ownedImages = New-Object System.Collections.ArrayList
    $ownedIcons = New-Object System.Collections.ArrayList
    $form = $null
    $tips = $null
    $script:SettingsUi = $null
    $script:SettingsPens = $null

    try {
        $highContrast = [bool][System.Windows.Forms.SystemInformation]::HighContrast
        $palette = @{
            HighContrast   = $highContrast
            Surface        = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#F4F7FB') })
            Card           = $(if ($highContrast) { [System.Drawing.SystemColors]::Window } else { [System.Drawing.ColorTranslator]::FromHtml('#FFFFFF') })
            Text           = $(if ($highContrast) { [System.Drawing.SystemColors]::WindowText } else { [System.Drawing.ColorTranslator]::FromHtml('#0F172A') })
            Muted          = $(if ($highContrast) { [System.Drawing.SystemColors]::GrayText } else { [System.Drawing.ColorTranslator]::FromHtml('#64748B') })
            Accent         = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#2563EB') })
            AccentDark     = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#1D4ED8') })
            AccentPressed  = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDarkDark } else { [System.Drawing.ColorTranslator]::FromHtml('#1E40AF') })
            PrimaryText    = $(if ($highContrast) { [System.Drawing.SystemColors]::HighlightText } else { [System.Drawing.Color]::White })
            Header         = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#1E3A8A') })
            HeaderStripe   = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#3B82F6') })
            HeaderText     = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.Color]::White })
            HeaderMuted    = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#DBEAFE') })
            BadgeBack      = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#DBEAFE') })
            BadgeText      = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#1E3A8A') })
            CalloutBack    = $(if ($highContrast) { [System.Drawing.SystemColors]::Info } else { [System.Drawing.ColorTranslator]::FromHtml('#EFF6FF') })
            CalloutText    = $(if ($highContrast) { [System.Drawing.SystemColors]::InfoText } else { [System.Drawing.ColorTranslator]::FromHtml('#1D4ED8') })
            Footer         = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.Color]::White })
            SecondaryBack  = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.Color]::White })
            SecondaryText  = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#334155') })
            SecondaryBorder = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#CBD5E1') })
            Hover          = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#F1F5F9') })
            Pressed        = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0') })
            Input          = $(if ($highContrast) { [System.Drawing.SystemColors]::Window } else { [System.Drawing.Color]::White })
            InputText      = $(if ($highContrast) { [System.Drawing.SystemColors]::WindowText } else { [System.Drawing.ColorTranslator]::FromHtml('#0F172A') })
            CardBorder     = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0') })
            FooterBorder   = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0') })
            CalloutBar     = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#2563EB') })
        }

        # Shared GDI resources for the custom-painted chrome; created once per
        # dialog instead of allocating a pen/brush on every repaint.
        $script:SettingsPens = @{
            CardBorder   = [System.Drawing.Pen]::new($palette.CardBorder)
            FooterBorder = [System.Drawing.Pen]::new($palette.FooterBorder)
            CalloutBar   = [System.Drawing.SolidBrush]::new($palette.CalloutBar)
        }

        # Layout widths derived from the dialog width so wrapped hint text and
        # the field rows stay aligned if the form width ever changes.
        $dialogWidth = 680
        $bodyPaddingWidth = 40
        $cardPaddingWidth = 36
        $fieldLabelWidth = 215
        $cardInnerWidth = $dialogWidth - $bodyPaddingWidth - $cardPaddingWidth
        $fieldControlWidth = $cardInnerWidth - $fieldLabelWidth

        $form = New-Object System.Windows.Forms.Form
        $ui.Form = $form
        if ($FirstRun) {
            $form.Text = 'Tally Backup - Setup'
        }
        else {
            $form.Text = 'Tally Backup Settings'
        }
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.ShowInTaskbar = $true
        $form.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
        $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
        $form.ClientSize = [System.Drawing.Size]::new($dialogWidth, 820)
        # FixedDialog prevents user resizing; keep MinimumSize unconstrained so DPI-screen clamping is never blocked.
        $form.MinimumSize = [System.Drawing.Size]::Empty
        $form.BackColor = $palette.Surface
        $form.ForeColor = $palette.Text
        $form.Add_Load({
            param($sender, $e)
            try {
                $area = [System.Windows.Forms.Screen]::FromControl($sender).WorkingArea
                if (-not $area -or $area.Width -le 0 -or $area.Height -le 0) {
                    return
                }
                $marginWidth = 40
                $marginHeight = 48
                $floorWidth = 420
                $floorHeight = 360
                $maxWidth = [Math]::Max($floorWidth, $area.Width - $marginWidth)
                $maxHeight = [Math]::Max($floorHeight, $area.Height - $marginHeight)
                $targetWidth = [Math]::Min($sender.ClientSize.Width, $maxWidth)
                $targetHeight = $sender.ClientSize.Height
                # Grow the dialog to fit its cards so they are visible without
                # scrolling on typical displays; smaller screens still scroll.
                $currentUi = $script:SettingsUi
                if ($currentUi -and $currentUi.HeaderPanel -and $currentUi.FooterPanel -and $currentUi.BodyPanel -and $currentUi.BodyLayout) {
                    $contentHeight = $currentUi.HeaderPanel.Height + $currentUi.FooterPanel.Height + $currentUi.BodyLayout.PreferredSize.Height + $currentUi.BodyPanel.Padding.Vertical
                    $targetHeight = [Math]::Max($floorHeight, $contentHeight)
                }
                $targetHeight = [Math]::Min($targetHeight, $maxHeight)
                if ($targetWidth -ne $sender.ClientSize.Width -or $targetHeight -ne $sender.ClientSize.Height) {
                    $sender.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                    $sender.ClientSize = [System.Drawing.Size]::new($targetWidth, $targetHeight)
                    $x = $area.X + [Math]::Max(0, [int](($area.Width - $sender.Width) / 2))
                    $y = $area.Y + [Math]::Max(0, [int](($area.Height - $sender.Height) / 2))
                    $sender.Location = [System.Drawing.Point]::new($x, $y)
                }
            }
            catch { }
        })

        $formFont = New-BrandFont -Size ([single]9)
        $headerTitleFont = New-BrandFont -Size ([single]17) -Style ([System.Drawing.FontStyle]::Bold)
        $headerSubtitleFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Regular)
        $badgeFont = New-BrandFont -Size ([single]7.5) -Style ([System.Drawing.FontStyle]::Bold)
        $sectionFont = New-BrandFont -Size ([single]11) -Style ([System.Drawing.FontStyle]::Bold)
        $hintFont = New-BrandFont -Size ([single]8.5) -Style ([System.Drawing.FontStyle]::Regular)
        $inputFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Regular)
        $calloutFont = New-BrandFont -Size ([single]9) -Style ([System.Drawing.FontStyle]::Bold)
        $primaryButtonFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Bold)
        foreach ($font in @($formFont, $headerTitleFont, $headerSubtitleFont, $badgeFont, $sectionFont, $hintFont, $inputFont, $calloutFont, $primaryButtonFont)) {
            [void]$ownedFonts.Add($font)
        }
        $form.Font = $formFont

        $brandedIconLoaded = $false
        if ($script:AppIconPath -and (Test-Path -LiteralPath $script:AppIconPath -PathType Leaf)) {
            $brandedIcon = $null
            try {
                $brandedIcon = [System.Drawing.Icon]::new($script:AppIconPath)
                [void]$ownedIcons.Add($brandedIcon)
                $form.Icon = $brandedIcon
                $brandedIconLoaded = $true
            }
            catch {
                if ($brandedIcon) {
                    try { $brandedIcon.Dispose() } catch { }
                }
            }
        }
        if (-not $brandedIconLoaded) {
            if ($script:IconCache -and $script:IconCache['idle'] -and $script:IconCache['idle'].Icon) {
                $form.Icon = $script:IconCache['idle'].Icon
            }
            else {
                try {
                    $fallbackEntry = New-TrayIcon -State 'idle' -Color $palette.Accent
                    if ($fallbackEntry) {
                        if ($fallbackEntry.Icon) {
                            [void]$ownedIcons.Add($fallbackEntry.Icon)
                            $form.Icon = $fallbackEntry.Icon
                        }
                        if ($fallbackEntry.Bitmap) {
                            [void]$ownedImages.Add($fallbackEntry.Bitmap)
                        }
                    }
                }
                catch { }
            }
        }

        $headerPanel = New-Object System.Windows.Forms.Panel
        $headerPanel.Dock = [System.Windows.Forms.DockStyle]::Top
        $headerPanel.Height = 96
        $headerPanel.BackColor = $palette.Header
        $headerPanel.TabIndex = 2

        $headerLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $headerLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
        $headerLayout.BackColor = $palette.Header
        $headerLayout.ColumnCount = 3
        $headerLayout.RowCount = 1
        $headerLayout.Padding = [System.Windows.Forms.Padding]::new(24, 13, 24, 12)
        $headerLayout.TabStop = $false
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, 68))
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$headerLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))

        $brandPicture = New-Object System.Windows.Forms.PictureBox
        $brandPicture.Size = [System.Drawing.Size]::new(52, 52)
        $brandPicture.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
        $brandPicture.BackColor = $palette.Header
        $brandPicture.Margin = [System.Windows.Forms.Padding]::new(0, 0, 14, 0)
        $brandPicture.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $brandPicture.TabStop = $false
        $brandPicture.AccessibleName = 'Tally Backup logo'
        $brandLoaded = $false
        try {
            if ($script:BrandMarkPath -and (Test-Path -LiteralPath $script:BrandMarkPath -PathType Leaf)) {
                $loadedBrand = [System.Drawing.Image]::FromFile($script:BrandMarkPath)
                try {
                    $brandBitmap = [System.Drawing.Bitmap]::new($loadedBrand)
                }
                finally {
                    $loadedBrand.Dispose()
                }
                [void]$ownedImages.Add($brandBitmap)
                $brandPicture.Image = $brandBitmap
                $brandLoaded = $true
            }
        }
        catch {
            $brandLoaded = $false
        }
        if (-not $brandLoaded) {
            $brandPicture.Visible = $false
            $headerLayout.ColumnStyles[0].Width = 0
        }

        $titleStack = New-Object System.Windows.Forms.TableLayoutPanel
        $titleStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $titleStack.BackColor = $palette.Header
        $titleStack.ColumnCount = 1
        $titleStack.RowCount = 2
        $titleStack.Margin = [System.Windows.Forms.Padding]::new(0, 4, 16, 0)
        $titleStack.TabStop = $false
        [void]$titleStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$titleStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$titleStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

        $lblTitle = New-Object System.Windows.Forms.Label
        $lblTitle.Text = 'Tally Backup'
        $lblTitle.AutoSize = $true
        $lblTitle.Font = $headerTitleFont
        $lblTitle.ForeColor = $palette.HeaderText
        $lblTitle.BackColor = $palette.Header
        $lblTitle.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 2)
        $lblTitle.UseMnemonic = $false

        $lblSubtitle = New-Object System.Windows.Forms.Label
        $lblSubtitle.Text = 'Secure Tally backups to Google Cloud Storage'
        $lblSubtitle.AutoSize = $true
        $lblSubtitle.Font = $headerSubtitleFont
        $lblSubtitle.ForeColor = $palette.HeaderMuted
        $lblSubtitle.BackColor = $palette.Header
        $lblSubtitle.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblSubtitle.UseMnemonic = $false

        [void]$titleStack.Controls.Add($lblTitle, 0, 0)
        [void]$titleStack.Controls.Add($lblSubtitle, 0, 1)

        $badgeText = 'SETTINGS'
        if ($FirstRun) {
            $badgeText = 'FIRST-TIME SETUP'
        }
        $lblBadge = New-Object System.Windows.Forms.Label
        $lblBadge.Text = $badgeText
        $lblBadge.AutoSize = $true
        $lblBadge.Font = $badgeFont
        $lblBadge.ForeColor = $palette.BadgeText
        $lblBadge.BackColor = $palette.BadgeBack
        $lblBadge.Padding = [System.Windows.Forms.Padding]::new(8, 4, 8, 4)
        $lblBadge.Margin = [System.Windows.Forms.Padding]::new(8, 4, 0, 0)
        $lblBadge.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
        $lblBadge.UseMnemonic = $false

        [void]$headerLayout.Controls.Add($brandPicture, 0, 0)
        [void]$headerLayout.Controls.Add($titleStack, 1, 0)
        [void]$headerLayout.Controls.Add($lblBadge, 2, 0)

        $headerStripe = New-Object System.Windows.Forms.Panel
        $headerStripe.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $headerStripe.Height = 3
        $headerStripe.BackColor = $palette.HeaderStripe
        $headerStripe.TabStop = $false

        [void]$headerPanel.Controls.Add($headerLayout)
        [void]$headerPanel.Controls.Add($headerStripe)

        $footerPanel = New-Object System.Windows.Forms.Panel
        $footerPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $footerPanel.Height = 72
        $footerPanel.BackColor = $palette.Footer
        $footerPanel.TabIndex = 1
        $footerPanel.Add_Paint({
            param($sender, $e)
            $pens = $script:SettingsPens
            if ($null -eq $pens -or $null -eq $pens.FooterBorder) {
                return
            }
            $e.Graphics.DrawLine($pens.FooterBorder, 0, 0, $sender.Width, 0)
        })

        $footerLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $footerLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
        $footerLayout.BackColor = $palette.Footer
        $footerLayout.ColumnCount = 3
        $footerLayout.RowCount = 1
        $footerLayout.Padding = [System.Windows.Forms.Padding]::new(24, 12, 24, 12)
        $footerLayout.TabStop = $false
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$footerLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))

        $lblFooterHint = New-Object System.Windows.Forms.Label
        $lblFooterHint.Text = 'Tally Backup v{0}. Settings are saved on this PC.' -f $script:AppVersion
        $lblFooterHint.AutoSize = $false
        $lblFooterHint.Dock = [System.Windows.Forms.DockStyle]::Fill
        $lblFooterHint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        $lblFooterHint.Font = $hintFont
        $lblFooterHint.ForeColor = $palette.Muted
        $lblFooterHint.BackColor = $palette.Footer
        $lblFooterHint.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblFooterHint.UseMnemonic = $false
        $lblFooterHint.TabIndex = 0

        $btnCancel = New-SecondaryButton -Palette $palette -Text 'Cancel'
        $btnCancel.Size = [System.Drawing.Size]::new(96, 36)
        $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $btnCancel.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnCancel.Anchor = [System.Windows.Forms.AnchorStyles]::None
        $btnCancel.TabIndex = 1

        $saveText = '&Save settings'
        if ($FirstRun) {
            $saveText = '&Finish setup'
        }
        $btnSave = New-PrimaryButton -Palette $palette -Text $saveText -Font $primaryButtonFont
        $btnSave.Margin = [System.Windows.Forms.Padding]::new(10, 0, 0, 0)
        $btnSave.Anchor = [System.Windows.Forms.AnchorStyles]::None
        $btnSave.TabIndex = 2

        [void]$footerLayout.Controls.Add($lblFooterHint, 0, 0)
        [void]$footerLayout.Controls.Add($btnCancel, 1, 0)
        [void]$footerLayout.Controls.Add($btnSave, 2, 0)
        [void]$footerPanel.Controls.Add($footerLayout)

        $form.AcceptButton = $btnSave
        $form.CancelButton = $btnCancel

        $bodyPanel = New-Object System.Windows.Forms.Panel
        $bodyPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $bodyPanel.AutoScroll = $true
        $bodyPanel.BackColor = $palette.Surface
        $bodyPanel.Padding = [System.Windows.Forms.Padding]::new(20, 18, 20, 18)
        $bodyPanel.TabIndex = 0

        $bodyLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $bodyLayout.Dock = [System.Windows.Forms.DockStyle]::Top
        $bodyLayout.AutoSize = $true
        $bodyLayout.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $bodyLayout.ColumnCount = 1
        $bodyLayout.RowCount = 0
        $bodyLayout.BackColor = $palette.Surface
        $bodyLayout.TabStop = $false
        [void]$bodyLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$bodyPanel.Controls.Add($bodyLayout)

        # Backup section card.
        $cardBackup = New-SettingsCard -Palette $palette -Title 'Backup' -TitleFont $sectionFont
        $cardBackup.TabIndex = 0

        $txtSource = New-SettingsTextBox -Palette $palette -Text ([string]$Config.SourcePath) -Font $inputFont
        $txtSource.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
        $txtSource.AccessibleName = 'Backup folder path'
        $txtSource.TabIndex = 0
        $ui.TxtSource = $txtSource

        $btnBrowse = New-SecondaryButton -Palette $palette -Text 'Browse...'
        $btnBrowse.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnBrowse.TabIndex = 1
        $btnBrowse.AccessibleName = 'Browse for backup folder'

        $sourcePanel = New-PathPickerPanel -Palette $palette -TextBox $txtSource -Button $btnBrowse

        $rowSource = New-FieldRow -Palette $palette -LabelText 'Backup folder' -Control $sourcePanel
        $rowSource.TabIndex = 1
        Add-CardRow -Card $cardBackup -Control $rowSource

        $txtBucket = New-SettingsTextBox -Palette $palette -Text ([string]$Config.BucketUri) -Font $inputFont
        $txtBucket.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtBucket.AccessibleName = 'Cloud Storage bucket URI'
        $txtBucket.TabIndex = 0
        $ui.TxtBucket = $txtBucket

        $lblBucketHint = New-SettingsHintLabel -Palette $palette -Text 'The folder structure below the backup folder is mirrored into the bucket.' -Font $hintFont -MaxWidth $fieldControlWidth
        $bucketStack = New-StackPanel -Palette $palette -Controls @($txtBucket, $lblBucketHint)

        $rowBucket = New-FieldRow -Palette $palette -LabelText 'GCS bucket URI' -Control $bucketStack
        $rowBucket.TabIndex = 2
        Add-CardRow -Card $cardBackup -Control $rowBucket

        $calloutPanel = New-Object System.Windows.Forms.TableLayoutPanel
        $calloutPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $calloutPanel.AutoSize = $true
        $calloutPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $calloutPanel.ColumnCount = 1
        $calloutPanel.RowCount = 1
        $calloutPanel.BackColor = $palette.CalloutBack
        $calloutPanel.Padding = [System.Windows.Forms.Padding]::new(18, 10, 12, 10)
        $calloutPanel.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 12)
        $calloutPanel.TabStop = $false
        [void]$calloutPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$calloutPanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        $calloutPanel.Add_Paint({
            param($sender, $e)
            $pens = $script:SettingsPens
            if ($null -eq $pens -or $null -eq $pens.CalloutBar) {
                return
            }
            $e.Graphics.FillRectangle($pens.CalloutBar, 0, 0, 4, $sender.Height)
        })

        $lblDestination = New-Object System.Windows.Forms.Label
        $lblDestination.AutoSize = $true
        $lblDestination.MaximumSize = [System.Drawing.Size]::new(($cardInnerWidth - 30), 0)
        $lblDestination.Font = $calloutFont
        $lblDestination.ForeColor = $palette.CalloutText
        $lblDestination.BackColor = $palette.CalloutBack
        $lblDestination.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblDestination.UseMnemonic = $false
        $lblDestination.AccessibleName = 'Upload destination preview'
        $ui.LblDestination = $lblDestination
        [void]$calloutPanel.Controls.Add($lblDestination, 0, 0)
        Update-DestinationLabel -Ui $ui
        $calloutPanel.TabIndex = 3
        Add-CardRow -Card $cardBackup -Control $calloutPanel

        $txtServiceAccount = New-SettingsTextBox -Palette $palette -Text ([string]$Config.ServiceAccountJson) -Font $inputFont
        $txtServiceAccount.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
        $txtServiceAccount.AccessibleName = 'Google Cloud credentials JSON file path'
        $txtServiceAccount.TabIndex = 0
        $ui.TxtServiceAccount = $txtServiceAccount

        $btnBrowseServiceAccount = New-SecondaryButton -Palette $palette -Text 'Browse...'
        $btnBrowseServiceAccount.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnBrowseServiceAccount.TabIndex = 1
        $btnBrowseServiceAccount.AccessibleName = 'Browse for Google Cloud credentials JSON file'

        $serviceAccountPanel = New-PathPickerPanel -Palette $palette -TextBox $txtServiceAccount -Button $btnBrowseServiceAccount

        $lblServiceAccountHint = New-SettingsHintLabel -Palette $palette -Text 'Optional. Service account key or gcloud ADC file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server.' -Font $hintFont -MaxWidth $fieldControlWidth
        $credentialsStack = New-StackPanel -Palette $palette -Controls @($serviceAccountPanel, $lblServiceAccountHint)

        $rowCredentials = New-FieldRow -Palette $palette -LabelText 'Google Cloud credentials JSON' -Control $credentialsStack
        $rowCredentials.Margin = [System.Windows.Forms.Padding]::new(0)
        $rowCredentials.TabIndex = 4
        Add-CardRow -Card $cardBackup -Control $rowCredentials

        $chkDeleteUploaded = New-SettingsCheckBox -Palette $palette -Text 'Delete local backup files after they are uploaded' -Checked ([bool]$Config.DeleteUploadedFiles) -Margin ([System.Windows.Forms.Padding]::new(0, 4, 0, 0))
        $chkDeleteUploaded.TabIndex = 5
        $ui.ChkDeleteUploaded = $chkDeleteUploaded

        $lblDeleteUploadedHint = New-SettingsHintLabel -Palette $palette -Text 'Only files confirmed in Cloud Storage are deleted, and deletion is permanent (not moved to the Recycle Bin). Folders are kept, and files that change during a sync stay on this PC.' -Font $hintFont -MaxWidth $cardInnerWidth -Margin ([System.Windows.Forms.Padding]::new(0, 6, 0, 0))
        $deleteUploadedStack = New-StackPanel -Palette $palette -Controls @($chkDeleteUploaded, $lblDeleteUploadedHint)

        $rowDeleteUploaded = New-FieldRow -Palette $palette -LabelText 'After upload' -Control $deleteUploadedStack
        $rowDeleteUploaded.Margin = [System.Windows.Forms.Padding]::new(0)
        $rowDeleteUploaded.TabIndex = 5
        Add-CardRow -Card $cardBackup -Control $rowDeleteUploaded

        $chkVerifyRemote = New-SettingsCheckBox -Palette $palette -Text 'Check Cloud Storage before skipping unchanged backups' -Checked ([bool]$Config.VerifyRemoteEverySync) -Margin ([System.Windows.Forms.Padding]::new(0, 4, 0, 0))
        $chkVerifyRemote.TabIndex = 0
        $ui.ChkVerifyRemote = $chkVerifyRemote

        $lblVerifyRemoteHint = New-SettingsHintLabel -Palette $palette -Text 'Lists the bucket on every sync and re-uploads files that were deleted from Cloud Storage outside the app. When off, an unchanged backup checks the bucket every 24 hours.' -Font $hintFont -MaxWidth $cardInnerWidth -Margin ([System.Windows.Forms.Padding]::new(0, 6, 0, 0))
        $verifyRemoteStack = New-StackPanel -Palette $palette -Controls @($chkVerifyRemote, $lblVerifyRemoteHint)

        $rowVerifyRemote = New-FieldRow -Palette $palette -LabelText 'Cloud verification' -Control $verifyRemoteStack
        $rowVerifyRemote.Margin = [System.Windows.Forms.Padding]::new(0)
        $rowVerifyRemote.TabIndex = 6
        Add-CardRow -Card $cardBackup -Control $rowVerifyRemote

        $txtSource.Add_TextChanged({ Update-DestinationLabel -Ui $script:SettingsUi })
        $txtBucket.Add_TextChanged({ Update-DestinationLabel -Ui $script:SettingsUi })
        Add-CardRow -Card $bodyLayout -Control $cardBackup

        # Schedule section card.
        $cardSchedule = New-SettingsCard -Palette $palette -Title 'Schedule' -TitleFont $sectionFont
        $cardSchedule.TabIndex = 1

        $numInterval = New-NumberBox -Value $Config.SyncIntervalMinutes -Minimum 1 -Maximum 1440
        $numInterval.Font = $inputFont
        $numInterval.AccessibleName = 'Check interval in minutes'
        $ui.NumInterval = $numInterval
        $rowInterval = New-FieldRow -Palette $palette -LabelText 'Check interval (minutes)' -Control $numInterval
        $rowInterval.TabIndex = 1
        Add-CardRow -Card $cardSchedule -Control $rowInterval

        $numStable = New-NumberBox -Value $Config.StableMinutes -Minimum 0 -Maximum 1440
        $numStable.Font = $inputFont
        $numStable.AccessibleName = 'Stability wait in minutes'
        $ui.NumStable = $numStable
        $rowStable = New-FieldRow -Palette $palette -LabelText 'Wait for stable backup (minutes)' -Control $numStable
        $rowStable.TabIndex = 2
        Add-CardRow -Card $cardSchedule -Control $rowStable

        $chkStartup = New-SettingsCheckBox -Palette $palette -Text 'Start Tally Backup automatically when I sign in to Windows' -Checked ([bool]$Config.StartWithWindows) -Margin ([System.Windows.Forms.Padding]::new(0, 2, 0, 6))
        $chkStartup.AccessibleName = 'Start Tally Backup automatically when signing in to Windows'
        $chkStartup.TabIndex = 3
        $ui.ChkStartup = $chkStartup
        Add-CardRow -Card $cardSchedule -Control $chkStartup

        $chkRunNow = New-SettingsCheckBox -Palette $palette -Text 'Run a backup immediately after saving' -Checked ([bool]$FirstRun) -Margin ([System.Windows.Forms.Padding]::new(0, 4, 0, 0))
        $chkRunNow.TabIndex = 4
        $ui.ChkRunNow = $chkRunNow
        Add-CardRow -Card $cardSchedule -Control $chkRunNow

        Add-CardRow -Card $bodyLayout -Control $cardSchedule

        # Notifications section card.
        $cardNotifications = New-SettingsCard -Palette $palette -Title 'Notifications' -TitleFont $sectionFont
        $cardNotifications.TabIndex = 2

        $chkNotify = New-SettingsCheckBox -Palette $palette -Text 'Show a desktop notification when a backup fails' -Checked ([bool]$Config.ShowNotifications)
        $chkNotify.TabIndex = 0
        $ui.ChkNotify = $chkNotify

        $lblNotifyHint = New-SettingsHintLabel -Palette $palette -Text 'Alerts are shown only for failures. Successful backups update the tray icon silently, and clicking an alert opens the log.' -Font $hintFont -MaxWidth $cardInnerWidth -Margin ([System.Windows.Forms.Padding]::new(0, 6, 0, 0))
        $notifyStack = New-StackPanel -Palette $palette -Controls @($chkNotify, $lblNotifyHint)

        Add-CardRow -Card $cardNotifications -Control $notifyStack
        Add-CardRow -Card $bodyLayout -Control $cardNotifications

        # Updates section card.
        $cardUpdates = New-SettingsCard -Palette $palette -Title 'Updates' -TitleFont $sectionFont
        $cardUpdates.TabIndex = 3

        $chkAutoUpdate = New-SettingsCheckBox -Palette $palette -Text 'Install new releases automatically' -Checked ([bool]$Config.AutoUpdate)
        $chkAutoUpdate.TabIndex = 0
        $ui.ChkAutoUpdate = $chkAutoUpdate

        $lblUpdateHint = New-SettingsHintLabel -Palette $palette -Text ('Tally Backup v{0} checks GitHub for new releases and installs the latest installer automatically. Turning this off still lets you check for updates from the tray menu.' -f $script:AppVersion) -Font $hintFont -MaxWidth $cardInnerWidth -Margin ([System.Windows.Forms.Padding]::new(0, 6, 0, 0))
        $updateStack = New-StackPanel -Palette $palette -Controls @($chkAutoUpdate, $lblUpdateHint)

        Add-CardRow -Card $cardUpdates -Control $updateStack
        Add-CardRow -Card $bodyLayout -Control $cardUpdates

        # Cloud logging section card.
        $cardCloudLogging = New-SettingsCard -Palette $palette -Title 'Cloud logging' -TitleFont $sectionFont
        $cardCloudLogging.TabIndex = 4

        $chkCloudLogging = New-SettingsCheckBox -Palette $palette -Text 'Send sync logs to Google Cloud Logging' -Checked ([bool]$Config.CloudLoggingEnabled) -Margin ([System.Windows.Forms.Padding]::new(0, 2, 0, 6))
        $chkCloudLogging.TabIndex = 1
        $ui.ChkCloudLogging = $chkCloudLogging
        Add-CardRow -Card $cardCloudLogging -Control $chkCloudLogging

        $txtGcpProjectId = New-SettingsTextBox -Palette $palette -Text ([string]$Config.GcpProjectId) -Font $inputFont
        $txtGcpProjectId.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtGcpProjectId.AccessibleName = 'Google Cloud project ID for Cloud Logging'
        $txtGcpProjectId.TabIndex = 0
        $ui.TxtGcpProjectId = $txtGcpProjectId

        $lblGcpProjectIdHint = New-SettingsHintLabel -Palette $palette -Text 'Optional. Read from the service account key when blank. Required for Cloud Logging with ADC unless quota_project_id is set.' -Font $hintFont -MaxWidth $fieldControlWidth
        $projectIdStack = New-StackPanel -Palette $palette -Controls @($txtGcpProjectId, $lblGcpProjectIdHint)

        $rowGcpProjectId = New-FieldRow -Palette $palette -LabelText 'GCP project ID' -Control $projectIdStack
        $rowGcpProjectId.TabIndex = 2
        Add-CardRow -Card $cardCloudLogging -Control $rowGcpProjectId

        Add-CardRow -Card $bodyLayout -Control $cardCloudLogging

        $tips = New-Object System.Windows.Forms.ToolTip
        $tips.SetToolTip($txtSource, 'Folder containing the completed Tally backup files. Its folder structure is mirrored into the bucket.')
        $tips.SetToolTip($txtBucket, 'Cloud Storage bucket. Backup files are uploaded under the folder structure below the backup folder, e.g. gs://langhar-tally-backup/FY 26-27/...')
        $tips.SetToolTip($txtServiceAccount, 'Optional path to a service account key or gcloud ADC JSON file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server. The identity needs Storage Object Admin access to the bucket.')
        $tips.SetToolTip($numStable, 'The sync waits until no file in the backup folder has changed for this many minutes.')
        $tips.SetToolTip($numInterval, 'How often Tally Backup checks the backup folder for new completed backups.')
        $tips.SetToolTip($chkStartup, 'Start Tally Backup automatically when you sign in to Windows.')
        $tips.SetToolTip($chkNotify, 'Show a desktop notification when a backup fails. Clicking the notification opens the log.')
        $tips.SetToolTip($chkAutoUpdate, 'Download and install new GitHub releases automatically. The tray app restarts after updating.')
        $tips.SetToolTip($chkRunNow, 'Start a backup sync right after saving these settings.')
        $tips.SetToolTip($btnBrowse, 'Select the folder that contains the completed Tally backup files.')
        $tips.SetToolTip($btnBrowseServiceAccount, 'Select a Google Cloud service account key or gcloud ADC JSON file.')
        $tips.SetToolTip($chkCloudLogging, 'Write each sync run to Google Cloud Logging under the "tally-backup" log. Requires the Logs Writer role (roles/logging.logWriter).')
        $tips.SetToolTip($txtGcpProjectId, 'Google Cloud project ID used for Cloud Logging. Leave blank to read it from the service account key or ADC quota project.')
        $tips.SetToolTip($chkDeleteUploaded, 'Permanently delete each local backup file after it is confirmed in Cloud Storage (not moved to the Recycle Bin). Folders are kept, and files that cannot be deleted stay on this PC.')
        $tips.SetToolTip($chkVerifyRemote, 'List Cloud Storage on every sync so files removed from the bucket outside the app are uploaded again. When off, an unchanged backup verifies the bucket every 24 hours.')

        [void]$form.Controls.Add($bodyPanel)
        [void]$form.Controls.Add($headerPanel)
        [void]$form.Controls.Add($footerPanel)

        $ui.HeaderPanel = $headerPanel
        $ui.FooterPanel = $footerPanel
        $ui.BodyPanel = $bodyPanel
        $ui.BodyLayout = $bodyLayout
        $ui.BtnSave = $btnSave
        $script:SettingsUi = $ui

        # Start the metadata-server probe now (non-blocking) so the Save handler
        # does not have to block the UI thread waiting for it.
        try { [void](Get-ConfiguredCredentialStatus -IgnoreConfig) } catch { }

        $btnBrowse.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = 'Select the completed Tally backup folder'
            $dialog.ShowNewFolderButton = $false
            if ($currentUi.TxtSource.Text -and (Test-Path -LiteralPath $currentUi.TxtSource.Text -PathType Container)) {
                $dialog.SelectedPath = $currentUi.TxtSource.Text
            }
            try {
                if ($dialog.ShowDialog($currentUi.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $currentUi.TxtSource.Text = $dialog.SelectedPath
                }
            }
            finally {
                $dialog.Dispose()
            }
        })

        $btnBrowseServiceAccount.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialog = New-Object System.Windows.Forms.OpenFileDialog
            $dialog.Title = 'Select a Google Cloud credentials JSON file'
            $dialog.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
            $dialog.CheckFileExists = $true
            if ($currentUi.TxtServiceAccount.Text -and (Test-Path -LiteralPath $currentUi.TxtServiceAccount.Text -PathType Leaf)) {
                $dialog.InitialDirectory = Split-Path -Parent $currentUi.TxtServiceAccount.Text
                $dialog.FileName = Split-Path -Leaf $currentUi.TxtServiceAccount.Text
            }
            try {
                if ($dialog.ShowDialog($currentUi.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $currentUi.TxtServiceAccount.Text = $dialog.FileName
                }
            }
            finally {
                $dialog.Dispose()
            }
        })

        $btnSave.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialogForm = $currentUi.Form
            $sourceText = $currentUi.TxtSource.Text.Trim()
            $bucketText = $currentUi.TxtBucket.Text.Trim().TrimEnd('/')
            $serviceAccountText = $currentUi.TxtServiceAccount.Text.Trim()
            $projectIdText = $currentUi.TxtGcpProjectId.Text.Trim()

            if (-not $sourceText) {
                Show-SettingsWarning -Form $dialogForm -Message 'Enter the backup folder path.' -Focus $currentUi.TxtSource
                return
            }
            if (-not (Test-BucketUri -BucketUri $bucketText)) {
                Show-SettingsWarning -Form $dialogForm -Message 'Enter a Cloud Storage URI like gs://langhar-tally-backup.' -Focus $currentUi.TxtBucket
                return
            }
            if (-not (Test-GcpProjectId -GcpProjectId $projectIdText)) {
                Show-SettingsWarning -Form $dialogForm -Message 'Enter a Google Cloud project ID like my-project-123, or leave it blank to read it from the credentials.' -Focus $currentUi.TxtGcpProjectId
                return
            }
            $fullServiceAccount = ''
            if (-not $serviceAccountText) {
                $credentialReady = $false
                try {
                    $credentialReady = [bool](Get-ConfiguredCredentialStatus -IgnoreConfig).Ready
                    if (-not $credentialReady -and $null -ne $script:MetadataProbeContext) {
                        # The probe started when the dialog opened is still in flight.
                        # Pump UI messages while waiting briefly instead of blocking
                        # the UI thread; Save is disabled to prevent re-entry.
                        $waitUntil = (Get-Date).AddMilliseconds(1200)
                        if ($currentUi.BtnSave) { $currentUi.BtnSave.Enabled = $false }
                        try {
                            while ($null -ne $script:MetadataProbeContext -and (Get-Date) -lt $waitUntil -and -not $dialogForm.IsDisposed) {
                                [System.Windows.Forms.Application]::DoEvents()
                                Start-Sleep -Milliseconds 50
                                $probeCompleted = $null
                                try { $probeCompleted = Complete-MetadataServerProbe } catch { $probeCompleted = $null }
                                if ($null -ne $probeCompleted) { break }
                            }
                        }
                        finally {
                            if ($currentUi.BtnSave -and -not $currentUi.BtnSave.IsDisposed) { $currentUi.BtnSave.Enabled = $true }
                        }
                        if ($dialogForm.IsDisposed) { return }
                        $credentialReady = [bool](Get-ConfiguredCredentialStatus -IgnoreConfig).Ready
                    }
                }
                catch {
                    $credentialReady = $false
                }
                if (-not $credentialReady) {
                    $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "No Google Cloud credentials were found on this computer.`n`nRun 'gcloud auth application-default login' in a command prompt, or select a credentials JSON file instead.`n`nSave settings anyway?", $dialogForm.Text, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
                    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                        $currentUi.TxtServiceAccount.Focus()
                        return
                    }
                }
            }
            else {
                try {
                    $fullServiceAccount = Get-FullPath -Path $serviceAccountText
                }
                catch {
                    Show-SettingsWarning -Form $dialogForm -Message ("The credentials JSON path is not valid:`n`n" + $serviceAccountText) -Focus $currentUi.TxtServiceAccount
                    return
                }
                if (-not (Test-Path -LiteralPath $fullServiceAccount -PathType Leaf)) {
                    Show-SettingsWarning -Form $dialogForm -Message ("The credentials JSON file was not found:`n`n" + $fullServiceAccount) -Focus $currentUi.TxtServiceAccount
                    return
                }
                $serviceAccountValid = $false
                $serviceAccountError = ''
                try {
                    $null = Read-GoogleCredential -Path $fullServiceAccount
                    $serviceAccountValid = $true
                }
                catch {
                    $serviceAccountError = $_.Exception.Message
                }
                if (-not $serviceAccountValid) {
                    Show-SettingsWarning -Form $dialogForm -Message ("The selected file is not a supported Google Cloud credentials file.`n`n" + $serviceAccountError + "`n`nChoose a service account key (client_email and private_key) or a gcloud Application Default Credentials file (client_id, client_secret, and refresh_token).") -Focus $currentUi.TxtServiceAccount
                    return
                }
            }

            try {
                $fullSource = Get-FullPath -Path $sourceText
                $logIsInsideSource = Test-PathIsWithin -Path $script:LogPath -ParentPath $fullSource
                $stateIsInsideSource = Test-PathIsWithin -Path $script:StatePath -ParentPath $fullSource
            }
            catch {
                Show-SettingsWarning -Form $dialogForm -Message ("The backup folder path is not valid:`n`n" + $sourceText) -Focus $currentUi.TxtSource
                return
            }
            if (-not (Get-CompanySegmentFromSourcePath -Path $fullSource)) {
                Show-SettingsWarning -Form $dialogForm -Message 'The backup folder name is used as the company name for sync state and Cloud Logging, but it has no usable letters or digits. Use a folder whose name identifies the company (for example Acme & Co becomes acme-co).' -Focus $currentUi.TxtSource
                return
            }
            if ($logIsInsideSource) {
                Show-SettingsWarning -Form $dialogForm -Message 'The backup folder cannot contain the Tally Backup app folder because the log file is stored there. Choose a different folder.' -Focus $currentUi.TxtSource
                return
            }
            if ($stateIsInsideSource) {
                Show-SettingsWarning -Form $dialogForm -Message 'The backup folder cannot contain the Tally Backup app folder because the sync state file is stored there. Choose a different folder.' -Focus $currentUi.TxtSource
                return
            }
            if (-not (Test-Path -LiteralPath $fullSource -PathType Container)) {
                $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "The backup folder does not exist yet:`n`n$fullSource`n`nThe backup will fail until Tally creates it. Save anyway?", $dialogForm.Text, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
                if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                    $currentUi.TxtSource.Focus()
                    return
                }
            }

            $newConfig = [pscustomobject]@{
                SourcePath          = $fullSource
                BucketUri           = $bucketText
                ServiceAccountJson  = $fullServiceAccount
                GcpProjectId        = $projectIdText
                CloudLoggingEnabled = [bool]$currentUi.ChkCloudLogging.Checked
                StableMinutes       = [int]$currentUi.NumStable.Value
                SyncIntervalMinutes = [int]$currentUi.NumInterval.Value
                StartWithWindows    = [bool]$currentUi.ChkStartup.Checked
                ShowNotifications   = [bool]$currentUi.ChkNotify.Checked
                AutoUpdate          = [bool]$currentUi.ChkAutoUpdate.Checked
                DeleteUploadedFiles = [bool]$currentUi.ChkDeleteUploaded.Checked
                VerifyRemoteEverySync = [bool]$currentUi.ChkVerifyRemote.Checked
            }

            try {
                Save-Config -Config $newConfig
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Could not save settings:`n`n$($_.Exception.Message)", $dialogForm.Text, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
                return
            }
            try {
                Set-StartupRegistration -ScriptPath $script:ScriptPath -ConfigPath $script:ConfigPath -Enabled $newConfig.StartWithWindows
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Settings saved, but the Windows startup setting could not be updated:`n`n$($_.Exception.Message)", $dialogForm.Text, [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            }

            $dialogForm.Tag = [pscustomobject]@{
                Config = $newConfig
                RunNow = [bool]$currentUi.ChkRunNow.Checked
            }
            $dialogForm.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialogForm.Close()
        })

        $dialogResult = $form.ShowDialog()
        $result = $null
        if ($dialogResult -eq [System.Windows.Forms.DialogResult]::OK -and $null -ne $form.Tag) {
            $result = $form.Tag
        }
        return $result
    }
    finally {
        $script:SettingsUi = $null
        if ($tips) {
            try { $tips.Dispose() } catch { }
        }
        if ($form) {
            try { $form.Dispose() } catch { }
        }
        if ($script:SettingsPens) {
            foreach ($paintResource in @($script:SettingsPens.Values)) {
                if ($paintResource) {
                    try { $paintResource.Dispose() } catch { }
                }
            }
            $script:SettingsPens = $null
        }
        foreach ($icon in @($ownedIcons)) {
            try { $icon.Dispose() } catch { }
        }
        foreach ($image in @($ownedImages)) {
            try { $image.Dispose() } catch { }
        }
        foreach ($font in @($ownedFonts)) {
            try { $font.Dispose() } catch { }
        }
    }
}

function Open-LogFromTray {
    $logPath = [string]$script:LogPath
    if (-not $logPath -or -not (Test-Path -LiteralPath $logPath -PathType Leaf)) {
        [System.Windows.Forms.MessageBox]::Show(
            'No log file exists yet.',
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }
    try {
        Start-Process -FilePath $logPath
    }
    catch {
        $message = "Could not open the log file:`n`n$logPath`n`n" + $_.Exception.Message
        [System.Windows.Forms.MessageBox]::Show(
            $message,
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    }
}

function Show-FailureNotification {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message)

    if (-not $script:Config -or -not $script:Config.ShowNotifications) {
        return
    }
    if (-not $script:NotifyIcon) {
        return
    }
    $bodyText = ([string]$Message).Trim()
    if (-not $bodyText) {
        $bodyText = 'The backup failed. Open the log for details.'
    }
    if ($script:LastNotifiedFailure -eq $bodyText) {
        return
    }
    $script:LastNotifiedFailure = $bodyText
    if ($bodyText.Length -gt 255) {
        $bodyText = $bodyText.Substring(0, 252) + '...'
    }
    $script:NotifyIcon.ShowBalloonTip(6000, 'Tally Backup failed', $bodyText, [System.Windows.Forms.ToolTipIcon]::Error)
}

function Get-StatusText {
    if ($script:SyncProcess) {
        return 'Syncing...'
    }
    if ($script:Paused) {
        if ($script:LastRunAt) {
            return 'Paused (last run ' + $script:LastRunAt.ToString('HH:mm') + ')'
        }
        return 'Paused'
    }
    if ($script:LastRunAt) {
        $when = $script:LastRunAt.ToString('HH:mm')
        switch ($script:LastResultKind) {
            'ok' { return "Last sync OK at $when" }
            'cancelled' { return "Cancelled at $when" }
            'skipped' {
                $detail = [string]$script:LastResultDetail
                if ($detail -match 'already uploaded') { return "Up to date at $when" }
                if ($detail -match 'changed within') { return "Waiting for backup at $when" }
                return "Skipped at $when"
            }
            'error' {
                $detail = [string]$script:LastResultDetail
                if ($detail) {
                    if ($detail.Length -gt 36) {
                        $detail = $detail.Substring(0, 33) + '...'
                    }
                    return "Failed at $when - $detail"
                }
                return "Failed at $when"
            }
            default { return "Last run at $when" }
        }
    }
    if ($script:Config) {
        $credentialStatus = Get-ConfiguredCredentialStatus
        if (-not $credentialStatus.Ready) {
            if ($credentialStatus.Source -eq 'file') {
                return 'Credentials file not found'
            }
            return 'Google Cloud credentials not set'
        }
    }
    if ($script:Config -and $script:Config.SourcePath -and -not (Test-Path -LiteralPath $script:Config.SourcePath -PathType Container)) {
        return 'Backup folder not found'
    }
    return 'Ready'
}

function Update-TrayUi {
    if (-not $script:NotifyIcon) {
        return
    }

    $credentialReady = $true
    if ($script:Config -and -not $script:SyncProcess -and -not $script:LastRunAt) {
        try {
            $credentialReady = [bool](Get-ConfiguredCredentialStatus).Ready
        }
        catch {
            $credentialReady = $true
        }
    }

    $state = 'idle'
    if ($script:SyncProcess) {
        $state = 'running'
    }
    elseif ($script:Paused) {
        $state = 'paused'
    }
    elseif ($script:LastResultKind -eq 'error') {
        $state = 'error'
    }
    elseif ($script:LastResultKind -eq 'cancelled') {
        # A user-initiated cancel is neutral: no red error icon.
        $state = 'idle'
    }
    elseif ($script:LastRunAt) {
        $state = 'ok'
    }
    elseif (-not $credentialReady) {
        # Missing credentials on a configured installation show an error state
        # instead of blocking on first-run Setup.
        $state = 'error'
    }

    if ($script:IconCache -and $script:IconCache[$state]) {
        $script:NotifyIcon.Icon = $script:IconCache[$state].Icon
    }

    $status = Get-StatusText
    $tooltip = 'Tally Backup v{0} - {1}' -f $script:AppVersion, $status
    if (-not $script:SyncProcess -and -not $script:Paused -and $script:NextRunAt) {
        $tooltip += ' (next ' + $script:NextRunAt.ToString('HH:mm') + ')'
    }
    if ($tooltip.Length -gt 63) {
        $tooltip = $tooltip.Substring(0, 60) + '...'
    }
    $script:NotifyIcon.Text = $tooltip

    if ($script:MenuItemStatus) {
        $menuStatus = 'Status: ' + $status + ' (v' + $script:AppVersion + ')'
        if ($menuStatus.Length -gt 90) {
            $menuStatus = $menuStatus.Substring(0, 87) + '...'
        }
        $script:MenuItemStatus.Text = $menuStatus
    }
    if ($script:MenuItemRun) {
        $script:MenuItemRun.Enabled = ($null -eq $script:SyncProcess)
    }
    if ($script:MenuItemCancel) {
        $script:MenuItemCancel.Enabled = ($null -ne $script:SyncProcess)
    }
    if ($script:MenuItemPause) {
        $script:MenuItemPause.Checked = $script:Paused
        if ($script:Paused) {
            $script:MenuItemPause.Text = 'Resume scheduled sync'
        }
        else {
            $script:MenuItemPause.Text = 'Pause scheduled sync'
        }
    }
    if ($script:MenuItemUpdate) {
        $updateItem = $script:MenuItemUpdate
        if ($script:UpdateState -eq 'checking') {
            $updateItem.Text = 'Checking for updates...'
            $updateItem.Enabled = $false
        }
        elseif ($script:UpdateState -eq 'downloading') {
            $updateItem.Text = 'Downloading update v{0}...' -f $script:UpdatingVersion
            $updateItem.Enabled = $false
        }
        elseif ($script:UpdateState -eq 'applying') {
            $updateItem.Text = 'Installing update v{0}...' -f $script:UpdatingVersion
            $updateItem.Enabled = $false
        }
        elseif ($script:UpdateAvailable -and $script:UpdateAvailable.PSObject.Properties['Version']) {
            $updateItem.Text = 'Update to v{0}...' -f $script:UpdateAvailable.Version
            $updateItem.Enabled = $true
        }
        else {
            $updateItem.Text = 'Check for updates...'
            $updateItem.Enabled = $true
        }
    }
}

function Get-SyncIntervalMinutes {
    $intervalMinutes = 15
    if ($script:Config) {
        $intervalMinutes = [Math]::Max(1, [int]$script:Config.SyncIntervalMinutes)
    }
    return $intervalMinutes
}

function Stop-SyncRun {
    param(
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$LogMessage = '',
        # 'error' for a stop the user should act on (for example the sync
        # watchdog); 'cancelled' for a user-initiated cancel, which is a
        # neutral outcome rather than a failure.
        [ValidateSet('error', 'cancelled')][string]$Kind = 'error'
    )

    $process = $script:SyncProcess
    if (-not $process) {
        return
    }
    $script:SyncProcess = $null
    $script:SyncLaunchUtc = $null
    try {
        if (-not $process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(5000)
        }
    }
    catch { }
    try { $process.Dispose() } catch { }

    $script:LastRunAt = Get-Date
    $script:LastResultKind = $Kind
    $script:LastResultDetail = $Detail
    $script:NextRunAt = $script:LastRunAt.AddMinutes((Get-SyncIntervalMinutes))
    if ($LogMessage) {
        if ($Kind -eq 'error') {
            Write-LocalLogWarning $LogMessage
        }
        else {
            Write-Log $LogMessage
        }
    }
    Update-TrayUi
    if ($Kind -eq 'error') {
        Show-FailureNotification -Message $Detail
    }
}

function Cancel-SyncRun {
    if (-not $script:SyncProcess) {
        return
    }
    Stop-SyncRun -Detail 'Sync cancelled.' -LogMessage 'Running sync was cancelled from the tray menu.' -Kind 'cancelled'
}

function Start-SyncRun {
    param([switch]$ForceRemoteVerify)

    if ($script:SyncProcess) {
        return
    }

    if (-not (Test-Path -LiteralPath $script:ScriptPath -PathType Leaf)) {
        $script:LastRunAt = Get-Date
        $script:LastResultKind = 'error'
        $script:LastResultDetail = 'Tally-Backup.ps1 was not found.'
        $script:NextRunAt = $script:LastRunAt.AddMinutes((Get-SyncIntervalMinutes))
        Update-TrayUi
        Show-FailureNotification -Message $script:LastResultDetail
        return
    }

    $hostExe = Get-PowerShellExecutable -ForCurrentHost

    $arguments = @(
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy', 'Bypass',
        '-File', (ConvertTo-QuotedArgument $script:ScriptPath),
        '-Sync',
        '-SourcePath', (ConvertTo-QuotedArgument ([string]$script:Config.SourcePath)),
        '-BucketUri', (ConvertTo-QuotedArgument ([string]$script:Config.BucketUri))
    )
    $credentialFile = ([string]$script:Config.ServiceAccountJson).Trim()
    $projectId = ([string]$script:Config.GcpProjectId).Trim()
    if ($projectId) {
        $arguments += @('-GcpProjectId', (ConvertTo-QuotedArgument $projectId))
    }
    if (-not [bool]$script:Config.CloudLoggingEnabled) {
        $arguments += '-NoCloudLogging'
    }
    if ([bool]$script:Config.DeleteUploadedFiles) {
        $arguments += '-DeleteUploadedFiles'
    }
    if ($ForceRemoteVerify -or [bool]$script:Config.VerifyRemoteEverySync) {
        $arguments += '-ForceRemoteVerify'
    }
    $arguments += @(
        '-StableMinutes', [string][int]$script:Config.StableMinutes,
        '-LogPath', (ConvertTo-QuotedArgument $script:LogPath),
        '-StatePath', (ConvertTo-QuotedArgument $script:StatePath)
    )
    if ($script:ResultPath) {
        $arguments += @('-ResultPath', (ConvertTo-QuotedArgument $script:ResultPath))
        try {
            if (Test-Path -LiteralPath $script:ResultPath -PathType Leaf) {
                Remove-Item -LiteralPath $script:ResultPath -Force -ErrorAction Stop
            }
        }
        catch {
            Write-LocalLogWarning ("Could not remove stale sync result '{0}': {1}" -f $script:ResultPath, $_.Exception.Message)
        }
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $hostExe
    $startInfo.Arguments = ($arguments -join ' ')
    $startInfo.UseShellExecute = $false
    # Keep CreateNoWindow false so the child PowerShell inherits the tray app's
    # hidden console instead of flashing a new console window.
    $startInfo.CreateNoWindow = $false
    $startInfo.WorkingDirectory = $script:AppDir
    if ($credentialFile) {
        # Pass the credential path to the child through its environment instead
        # of the command line so it is not visible in the process list. Fall back
        # to the argument when the environment cannot be modified.
        try {
            $startInfo.EnvironmentVariables['GOOGLE_APPLICATION_CREDENTIALS'] = $credentialFile
        }
        catch {
            $arguments += @('-ServiceAccountJson', (ConvertTo-QuotedArgument $credentialFile))
            $startInfo.Arguments = ($arguments -join ' ')
        }
    }

    $script:LogOffset = Get-FileLength -Path $script:LogPath
    $script:SyncLaunchUtc = [DateTime]::UtcNow
    try {
        $script:SyncProcess = [System.Diagnostics.Process]::Start($startInfo)
        Update-TrayUi
    }
    catch {
        $script:SyncProcess = $null
        $script:LastRunAt = Get-Date
        $script:LastResultKind = 'error'
        $script:LastResultDetail = 'Could not start PowerShell: ' + $_.Exception.Message
        $script:NextRunAt = $script:LastRunAt.AddMinutes((Get-SyncIntervalMinutes))
        Update-TrayUi
        Show-FailureNotification -Message $script:LastResultDetail
    }
}

function Get-PendingRetryAt {
    param([Parameter(Mandatory = $true)][datetime]$From)

    $intervalMinutes = Get-SyncIntervalMinutes
    # Files were still changing: retry soon instead of waiting a full interval.
    $retryMinutes = [Math]::Min(2, $intervalMinutes)
    if ($retryMinutes -lt 1) { $retryMinutes = 1 }
    return $From.AddMinutes($retryMinutes)
}

function Complete-SyncRun {
    $process = $script:SyncProcess
    if (-not $process) {
        return
    }

    try {
        if (-not $process.HasExited) {
            return
        }
        $exitCode = $process.ExitCode
    }
    catch {
        $exitCode = 1
    }

    try { $process.Dispose() } catch { }
    $script:SyncProcess = $null
    $script:LastRunAt = Get-Date
    $script:NextRunAt = $script:LastRunAt.AddMinutes((Get-SyncIntervalMinutes))

    $lines = @(Get-NewLogLines -Path $script:LogPath -Offset $script:LogOffset)
    $cleanLines = @(
        foreach ($line in $lines) {
            $text = [string]$line -replace '^\d{4}-\d{2}-\d{2}T\S+\s+', ''
            if ($text -and $text.Trim()) {
                $text.Trim()
            }
        }
    )

    $result = $null
    if ($script:ResultPath -and (Test-Path -LiteralPath $script:ResultPath -PathType Leaf)) {
        try {
            $rawResult = Get-Content -LiteralPath $script:ResultPath -Raw -Encoding UTF8 -ErrorAction Stop
            if ($rawResult -and $rawResult.Trim()) {
                $result = $rawResult | ConvertFrom-Json -ErrorAction Stop
            }
        }
        catch {
            $result = $null
        }
    }

    # Ignore a stale result file left by an earlier run unless its timestamp is
    # at least as new as the child process launch time.
    if ($null -ne $result) {
        $resultFresh = $false
        if ($result.PSObject.Properties['TimestampUtc'] -and $result.TimestampUtc) {
            try {
                $resultTimestamp = [DateTime]::Parse([string]$result.TimestampUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
                $resultUtc = $resultTimestamp.ToUniversalTime()
                if ($null -ne $script:SyncLaunchUtc) {
                    $resultFresh = ($resultUtc -ge ([DateTime]$script:SyncLaunchUtc).AddSeconds(-1))
                }
                else {
                    $resultFresh = $true
                }
            }
            catch {
                $resultFresh = $false
            }
        }
        if (-not $resultFresh) {
            $result = $null
        }
    }

    if ($null -ne $result -and $result.PSObject.Properties['Status'] -and $result.Status) {
        $resultStatus = ([string]$result.Status).ToLowerInvariant()
        $resultMessage = ''
        if ($result.PSObject.Properties['Message'] -and $result.Message) {
            $resultMessage = ([string]$result.Message).Trim()
        }
        if ($resultStatus -eq 'error') {
            $detail = ([string]$resultMessage -replace '^ERROR:\s*', '').Trim()
            if (-not $detail) {
                $errorLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^ERROR:'
                if (-not $errorLine) {
                    $errorLine = $cleanLines | Select-Object -Last 1
                }
                if ($errorLine) {
                    $detail = ([string]$errorLine -replace '^ERROR:\s*', '').Trim()
                }
            }
            if (-not $detail) {
                $detail = "Sync failed with exit code $exitCode. See the log for details."
            }
            $script:LastResultKind = 'error'
            $script:LastResultDetail = $detail
            Update-TrayUi
            Show-FailureNotification -Message $detail
            return
        }
        if ($resultStatus -eq 'success' -or $resultStatus -eq 'dry_run') {
            $script:LastResultKind = 'ok'
            if ($resultMessage) {
                $script:LastResultDetail = $resultMessage
            }
            else {
                $completedLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^Sync completed:'
                if ($completedLine) {
                    $script:LastResultDetail = [string]$completedLine
                }
                else {
                    $script:LastResultDetail = 'Sync completed.'
                }
            }
            $script:LastNotifiedFailure = $null
            Update-TrayUi
            return
        }
        if ($resultStatus -eq 'unchanged' -or $resultStatus -eq 'pending' -or $resultStatus -eq 'already_running') {
            $script:LastResultKind = 'skipped'
            if ($resultMessage) {
                $script:LastResultDetail = $resultMessage
            }
            else {
                $skippedLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^Skipped:'
                if ($skippedLine) {
                    $script:LastResultDetail = [string]$skippedLine
                }
                else {
                    $script:LastResultDetail = 'Skipped.'
                }
            }
            if ($resultStatus -eq 'pending') {
                $script:NextRunAt = Get-PendingRetryAt -From $script:LastRunAt
            }
            $script:LastNotifiedFailure = $null
            Update-TrayUi
            return
        }
    }

    $isErrorExit = $false
    if ($exitCode -eq 1) {
        $isErrorExit = $true
    }
    elseif ($exitCode -ne 0 -and $exitCode -ne 2 -and $exitCode -ne 3 -and $exitCode -ne 4) {
        $isErrorExit = $true
    }

    if ($isErrorExit) {
        $errorLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^ERROR:'
        if (-not $errorLine) {
            $errorLine = $cleanLines | Select-Object -Last 1
        }
        $detail = ''
        if ($errorLine) {
            $detail = ([string]$errorLine -replace '^ERROR:\s*', '').Trim()
        }
        if (-not $detail) {
            $detail = "Sync failed with exit code $exitCode. See the log for details."
        }
        $script:LastResultKind = 'error'
        $script:LastResultDetail = $detail
        Update-TrayUi
        Show-FailureNotification -Message $detail
        return
    }

    if ($exitCode -eq 2 -or $exitCode -eq 3 -or $exitCode -eq 4) {
        $skippedLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^Skipped:'
        if (-not $skippedLine) {
            if ($exitCode -eq 2) {
                $skippedLine = 'Skipped: files are still changing; waiting for the backup to finish.'
            }
            elseif ($exitCode -eq 3) {
                $skippedLine = 'Skipped: this backup snapshot was already uploaded.'
            }
            else {
                $skippedLine = 'Skipped: another sync is already running.'
            }
        }
        $script:LastResultKind = 'skipped'
        $script:LastResultDetail = [string]$skippedLine
        if ($exitCode -eq 2) {
            $script:NextRunAt = Get-PendingRetryAt -From $script:LastRunAt
        }
        $script:LastNotifiedFailure = $null
        Update-TrayUi
        return
    }

    $completedLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^Sync completed:'
    if ($completedLine) {
        $script:LastResultKind = 'ok'
        $script:LastResultDetail = [string]$completedLine
        $script:LastNotifiedFailure = $null
        Update-TrayUi
        return
    }

    $skippedLine = Get-LastMatchingLine -Lines $cleanLines -Pattern '^Skipped:'
    if ($skippedLine) {
        $script:LastResultKind = 'skipped'
        $script:LastResultDetail = [string]$skippedLine
        $script:LastNotifiedFailure = $null
        Update-TrayUi
        return
    }

    $script:LastResultKind = 'ok'
    if ($cleanLines.Count -gt 0) {
        $script:LastResultDetail = [string]$cleanLines[$cleanLines.Count - 1]
    }
    else {
        $script:LastResultDetail = 'Sync completed.'
    }
    $script:LastNotifiedFailure = $null
    Update-TrayUi
}

function Open-SettingsFromTray {
    if ($script:SettingsOpen) {
        return
    }
    $script:SettingsOpen = $true
    try {
        $result = Show-SettingsDialog -Config $script:Config
    }
    finally {
        $script:SettingsOpen = $false
    }
    if ($null -eq $result) {
        return
    }

    $script:Config = $result.Config
    Clear-CredentialStatusCache
    $script:LastNotifiedFailure = $null
    $script:NextRunAt = (Get-Date).AddMinutes((Get-SyncIntervalMinutes))
    if ($result.RunNow) {
        Start-SyncRun -ForceRemoteVerify
    }
    Update-TrayUi
}

function Exit-TrayApp {
    if ($script:Exiting) {
        return
    }

    if ($script:SyncProcess) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "A backup sync is still running.`n`nExit anyway? The current upload may be incomplete.",
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
            return
        }
        try {
            if (-not $script:SyncProcess.HasExited) {
                $script:SyncProcess.Kill()
            }
        }
        catch { }
        try { $script:SyncProcess.Dispose() } catch { }
        $script:SyncProcess = $null
    }

    $script:Exiting = $true
    if ($script:Timer) {
        $script:Timer.Stop()
        $script:Timer.Dispose()
        $script:Timer = $null
    }
    if ($script:NotifyIcon) {
        $script:NotifyIcon.Visible = $false
        $script:NotifyIcon.Dispose()
        $script:NotifyIcon = $null
    }
    [System.Windows.Forms.Application]::Exit()
}

function Exit-TrayForUpdate {
    if ($script:SyncProcess) {
        try {
            if (-not $script:SyncProcess.HasExited) {
                $script:SyncProcess.Kill()
            }
        }
        catch { }
        try { $script:SyncProcess.Dispose() } catch { }
        $script:SyncProcess = $null
    }

    $script:Exiting = $true
    if ($script:Timer) {
        try { $script:Timer.Stop(); $script:Timer.Dispose() } catch { }
        $script:Timer = $null
    }
    if ($script:NotifyIcon) {
        try { $script:NotifyIcon.Visible = $false } catch { }
        try { $script:NotifyIcon.Dispose() } catch { }
        $script:NotifyIcon = $null
    }
    [System.Windows.Forms.Application]::Exit()
}

function Exit-TrayForRestart {
    if ($script:SyncProcess) {
        # Never terminate an in-progress upload just because the installer or
        # uninstaller asked the tray to close. Stop-tray waits for the tray
        # mutex and reports the still-running state back to the installer, so
        # the user can retry after the sync finishes or cancel it explicitly.
        try {
            Write-LocalLogWarning 'Restart requested while a backup sync is running; the tray will stay open until the sync finishes. Run the installer or uninstaller again afterwards.'
        }
        catch { }
        return
    }

    $script:Exiting = $true
    if ($script:Timer) {
        try { $script:Timer.Stop(); $script:Timer.Dispose() } catch { }
        $script:Timer = $null
    }
    Write-LocalLogWarning 'Restarting: exiting the tray so the application files can be replaced.'
    [System.Windows.Forms.Application]::Exit()
}
# ===== src/90-modes.ps1 =====

if ($isCloudLogFlushMode) {
    try {
        Invoke-CloudLogFlushWorkerJob -JobPath $CloudLogFlushFile
    }
    catch {
        Write-LocalLogWarning ('Cloud logging flush worker failed: {0}' -f $_.Exception.Message)
    }
    exit 0
}
elseif ($isSyncMode) {
    $ProgressPreference = 'SilentlyContinue'
    $pathsValidated = $false
    $localLogPathUnsafe = $false

    $script:CloudLogBuffer = New-Object System.Collections.ArrayList
    $script:CloudLogFlushed = $false
    $script:SyncRunId = [guid]::NewGuid().ToString('N')
    $script:SyncStartedAtUtc = [DateTime]::UtcNow
    $script:CloudLoggingProjectId = ''
    $script:CloudCompanySegment = ''
    $script:GcsUploadBase = 'https://storage.googleapis.com/upload/storage/v1'
    $script:GcsJsonBase = 'https://storage.googleapis.com/storage/v1'
    $script:GcsHttpClient = $null
    $script:MaxAttempts = 4
    $script:Credential = $null
    $script:AccessToken = ''
    $script:AccessTokenRefreshAt = [DateTime]::MinValue
    $script:CloudLoggingActive = -not [bool]$NoCloudLogging

    $syncResultStatus = 'error'
    $syncResultMessage = ''
    $syncResultSnapshotUri = ''
    $syncResultFileCount = $null
    $syncResultCompany = ''
    $syncResultPath = ''
    $syncResultPathValid = $true
    if ($ResultPath -and $ResultPath.Trim()) {
        try {
            $syncResultPath = Get-FullPath -Path $ResultPath.Trim()
        }
        catch {
            $syncResultPath = $ResultPath.Trim()
        }
    }
    $uploadStarted = $false
    $deleteUploadedLocalFiles = [bool]$DeleteUploadedFiles
    $forceRemoteVerify = [bool]$ForceRemoteVerify
    # Honor the same settings file the tray uses when sync runs directly (for
    # example from a scheduled task) and the switches were not passed.
    try {
        $syncConfigPath = if ($ConfigPath -and $ConfigPath.Trim()) { Get-FullPath -Path $ConfigPath.Trim() } else { Join-Path $script:AppDir 'sync-tally-backups.config.json' }
        if (Test-Path -LiteralPath $syncConfigPath -PathType Leaf) {
            $syncConfig = Read-ConfigFromPath -Path $syncConfigPath
            if (-not $PSBoundParameters.ContainsKey('DeleteUploadedFiles')) {
                $deleteUploadedLocalFiles = [bool]$syncConfig.DeleteUploadedFiles
            }
            if (-not $PSBoundParameters.ContainsKey('ForceRemoteVerify')) {
                $forceRemoteVerify = [bool]$syncConfig.VerifyRemoteEverySync
            }
        }
    }
    catch { }
    $bucketName = ''
    $companySegment = ''
    $targetUri = ''
    $files = @()

    # Cross-process mutex so tray-launched and manual syncs cannot overlap.
    $syncMutex = $null
    $syncMutexAcquired = $false
    $globalMutexUnavailable = $false
    try {
        $mutexCreatedNew = $false
        $candidateMutex = [System.Threading.Mutex]::new($false, 'Global\LangharTallyBackupSync', [ref]$mutexCreatedNew)
        try {
            $syncMutexAcquired = $candidateMutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $syncMutexAcquired = $true
        }
        if ($syncMutexAcquired) {
            $syncMutex = $candidateMutex
        }
        else {
            try { $candidateMutex.Dispose() } catch { }
        }
    }
    catch {
        $globalMutexUnavailable = $true
    }
    if ($globalMutexUnavailable) {
        try {
            $mutexCreatedNew = $false
            $candidateMutex = [System.Threading.Mutex]::new($false, 'Local\LangharTallyBackupSync', [ref]$mutexCreatedNew)
            try {
                $syncMutexAcquired = $candidateMutex.WaitOne(0)
            }
            catch [System.Threading.AbandonedMutexException] {
                $syncMutexAcquired = $true
            }
            if ($syncMutexAcquired) {
                $syncMutex = $candidateMutex
            }
            else {
                try { $candidateMutex.Dispose() } catch { }
            }
        }
        catch {
            # If named mutexes are entirely unavailable, continue without one.
            $syncMutexAcquired = $true
        }
    }
    if (-not $syncMutexAcquired) {
        $syncResultStatus = 'already_running'
        $syncResultMessage = 'Skipped: another sync is already running.'
        # Write the result file before any credential/cloud-logging work so a
        # slow metadata probe cannot delay the caller's exit code and result.
        Write-SyncResultFile -Path $syncResultPath -Status $syncResultStatus -Message $syncResultMessage -SnapshotUri '' -FileCount $null -CompanyName ''
        Write-Log -Message $syncResultMessage -Event 'sync_skipped_already_running' -Fields ([ordered]@{
            status      = 'already_running'
            exit_code   = 4
            duration_ms = (Get-SyncDurationMs)
        })
        try {
            if ($syncMutex) { $syncMutex.Dispose() }
        }
        catch { }
        if (-not $NoCloudLogging -and -not $script:CloudLoggingProjectId) {
            try {
                if (-not $script:Credential) {
                    Initialize-SyncCredential -ServiceAccountJson $ServiceAccountJson
                }
                $script:CloudLoggingProjectId = Resolve-GcpProjectId -Configured $GcpProjectId
            }
            catch { }
        }
        try {
            Complete-CloudLogging
        }
        catch { }
        exit 4
    }

    try {
        if (-not $SourcePath -or -not $SourcePath.Trim()) {
            throw 'Missing required parameter: SourcePath.'
        }

        # Resolve and validate the source/result paths first so no later
        # validation failure can leave syncResultPathValid true and write the
        # result file inside the backup source folder.
        $SourcePath = Get-FullPath -Path $SourcePath
        $sourcePathForCheck = Resolve-ComparablePath -Path $SourcePath
        $script:LogPath = Get-FullPath -Path $script:LogPath
        $logPathForCheck = Resolve-ComparablePath -Path $script:LogPath
        if (Test-PathIsWithin -Path $logPathForCheck -ParentPath $sourcePathForCheck) {
            # The detached cloud-log worker writes its local log lines to LogPath;
            # never let it run when that path is inside the backup source.
            $localLogPathUnsafe = $true
        }
        if ($syncResultPath) {
            $resultPathForCheck = Resolve-ComparablePath -Path $syncResultPath
            if (Test-PathIsWithin -Path $resultPathForCheck -ParentPath $sourcePathForCheck) {
                $syncResultPathValid = $false
                throw "ResultPath must be outside the backup source folder: $syncResultPath"
            }
        }
        if ($localLogPathUnsafe) {
            throw "LogPath must be outside the backup source folder: $script:LogPath"
        }

        if (-not (Test-BucketUri -BucketUri $BucketUri)) {
            throw "Invalid BucketUri '$BucketUri'. Use a Cloud Storage URI like gs://langhar-tally-backup or gs://langhar-tally-backup/folder."
        }
        if ($StableMinutes -lt 0 -or $StableMinutes -gt 1440) {
            throw "StableMinutes must be between 0 and 1440 (got $StableMinutes)."
        }
        if ($GcpProjectId -and $GcpProjectId.Trim() -and -not (Test-GcpProjectId -GcpProjectId $GcpProjectId)) {
            throw "Invalid GcpProjectId '$GcpProjectId'. Use a Google Cloud project ID like my-project-123."
        }

        $script:StatePath = Get-FullPath -Path $script:StatePath
        $hashCachePathCandidate = Resolve-HashCachePath -StatePath $script:StatePath -HashCachePath $HashCachePath
        if (-not $hashCachePathCandidate) {
            throw 'Could not determine a path for the local MD5 cache. Use -HashCachePath to set it explicitly.'
        }
        $script:HashCachePath = Get-FullPath -Path $hashCachePathCandidate

        $statePathForCheck = Resolve-ComparablePath -Path $script:StatePath
        $hashCachePathForCheck = Resolve-ComparablePath -Path $script:HashCachePath
        if (Test-PathIsWithin -Path $statePathForCheck -ParentPath $sourcePathForCheck) {
            throw "StatePath must be outside the backup source folder: $script:StatePath"
        }
        if (Test-PathIsWithin -Path $hashCachePathForCheck -ParentPath $sourcePathForCheck) {
            throw "HashCachePath must be outside the backup source folder: $script:HashCachePath"
        }
        if ($hashCachePathForCheck -eq $statePathForCheck -or $hashCachePathForCheck -eq $logPathForCheck) {
            throw "HashCachePath must be different from StatePath and LogPath: $script:HashCachePath"
        }
        $pathsValidated = $true

        if (-not (Test-Path -LiteralPath $SourcePath -PathType Container)) {
            throw "Backup source folder does not exist: $SourcePath"
        }
        $SourcePath = (Resolve-Path -LiteralPath $SourcePath).Path

        $companySegment = ConvertTo-CompanyPathSegment -Name $CompanyName
        if ($companySegment) {
            Write-Log ("Using company name '{0}' from -CompanyName." -f $companySegment)
        }
        if (-not $companySegment) {
            $leafName = Split-Path -Leaf ($SourcePath.TrimEnd([char[]]@('\', '/')))
            $companySegment = ConvertTo-CompanyPathSegment -Name $leafName
        }
        if (-not $companySegment) {
            throw "Could not determine a company name from -CompanyName or the backup folder name: $SourcePath. Use letters or digits in the folder name, or pass -CompanyName."
        }
        $script:CloudCompanySegment = $companySegment
        $syncResultCompany = $companySegment

        Initialize-SyncCredential -ServiceAccountJson $ServiceAccountJson

        if (-not $NoCloudLogging) {
            $script:CloudLoggingProjectId = Resolve-GcpProjectId -Configured $GcpProjectId
        }

        $BucketUri = $BucketUri.TrimEnd('/')
        $withoutScheme = $BucketUri.Substring(5)
        $firstSlash = $withoutScheme.IndexOf('/')
        if ($firstSlash -ge 0) {
            $bucketName = $withoutScheme.Substring(0, $firstSlash)
            $bucketFolderPrefix = $withoutScheme.Substring($firstSlash + 1).Trim('/')
        }
        else {
            $bucketName = $withoutScheme
            $bucketFolderPrefix = ''
        }
        if (-not $bucketName) {
            throw "Invalid bucket URI: $BucketUri"
        }
        if ($bucketFolderPrefix) {
            $companyPrefix = '{0}/{1}' -f $bucketFolderPrefix, $companySegment
        }
        else {
            $companyPrefix = $companySegment
        }
        $hashCacheScope = Get-LocalMd5CacheScope -SourcePath $SourcePath -BucketName $bucketName -BucketFolderPrefix $bucketFolderPrefix -CompanySegment $companySegment

        $files = @(Get-BackupSourceFiles -SourcePath $SourcePath)
        if ($files.Count -eq 0) {
            if ($deleteUploadedLocalFiles) {
                # Files were removed after a previous upload (or Tally has not
                # written a new backup yet); this is not an error.
                $syncResultStatus = 'unchanged'
                $syncResultMessage = 'Skipped: no local backup files were found.'
                $syncResultSnapshotUri = ''
                $syncResultFileCount = 0
                $syncResultCompany = $companySegment
                Write-Log -Message $syncResultMessage -Event 'sync_unchanged' -Fields ([ordered]@{
                    status      = 'unchanged'
                    files_total = 0
                    source      = $SourcePath
                    company     = $companySegment
                    duration_ms = (Get-SyncDurationMs)
                    exit_code   = 3
                })
                exit 3
            }
            throw "No files were found in the backup source folder: $SourcePath"
        }
        $syncResultFileCount = $files.Count

        # Mirror every folder below the source path directly into the bucket
        # instead of adding the source folder's own name in front of it. When
        # files sit directly in the source folder and no backup subfolders
        # exist, the source folder's name is used as the bucket folder.
        $sourceRoot = $SourcePath.TrimEnd([char[]]@('\', '/'))
        $sourceLeaf = Split-Path -Leaf $sourceRoot
        $relativePaths = New-Object 'System.Collections.Generic.Dictionary[string,string]' -ArgumentList ([System.StringComparer]::Ordinal)
        $filesInSubfolders = $false
        foreach ($file in $files) {
            $relativePath = $file.FullName.Substring($sourceRoot.Length).TrimStart([char[]]@('\', '/')).Replace('\', '/')
            $relativePaths[$file.FullName] = $relativePath
            if ($relativePath.IndexOf('/') -ge 0) {
                $filesInSubfolders = $true
            }
        }
        $backupEntries = New-Object System.Collections.Generic.List[object]
        $uploadFolders = New-Object System.Collections.Generic.List[string]
        $uploadFoldersSeen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($file in $files) {
            $relativePath = [string]$relativePaths[$file.FullName]
            $folderPath = Get-BackupMirrorFolderPath -RelativePath $relativePath -SourceLeaf $sourceLeaf -FilesInSubfolders $filesInSubfolders -BucketFolderPrefix $bucketFolderPrefix
            $lastSlash = $relativePath.LastIndexOf('/')
            if ($lastSlash -ge 0) {
                $fileName = $relativePath.Substring($lastSlash + 1)
            }
            else {
                $fileName = $relativePath
            }
            [void]$backupEntries.Add([pscustomobject]@{
                File         = $file
                FolderPath   = $folderPath
                FileName     = $fileName
                RelativePath = $relativePath
            })
            if ($uploadFoldersSeen.Add($folderPath)) {
                [void]$uploadFolders.Add($folderPath)
            }
        }

        $folderLabels = @($uploadFolders | ForEach-Object { if ($_) { $_ } else { '<bucket root>' } })
        $uploadRootPrefix = if ($uploadFoldersSeen.Contains('')) { '' } elseif ($uploadFolders.Count -eq 1) { $uploadFolders[0] } else { $companyPrefix }
        $backupUriBase = if ($uploadRootPrefix) { 'gs://{0}/{1}' -f $bucketName, $uploadRootPrefix } else { 'gs://{0}' -f $bucketName }
        $destinationKey = $backupUriBase
        $sortedUploadFolders = @($uploadFolders | Sort-Object)
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            $folderHashBytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($sortedUploadFolders -join "`n")))
        }
        finally {
            $sha256.Dispose()
        }
        $uploadFoldersHash = (($folderHashBytes | ForEach-Object { $_.ToString('x2') }) -join '')

        $fingerprint = Get-BackupFingerprint -Files $files -RootPath $SourcePath
        $cacheRelativePaths = @($backupEntries | ForEach-Object { [string]$_.RelativePath })
        $versionTimestamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)

        if ($DryRun) {
            $dryRunHashCache = Read-LocalMd5Cache -Path $script:HashCachePath -CacheScope $hashCacheScope
            try {
                $dryRunPlan = New-GcsMirrorUploadPlan -Bucket $bucketName -JsonBase $script:GcsJsonBase -Entries $backupEntries -UploadFolders @($uploadFolders) -HashCache $dryRunHashCache.Entries -HashCacheRevalidateDays $script:HashCacheRevalidateDays -VersionTimestamp $versionTimestamp
            }
            finally {
                Save-LocalMd5Cache -Path $script:HashCachePath -Cache $dryRunHashCache.Entries -CurrentRelativePaths $cacheRelativePaths -CacheScope $hashCacheScope
            }
            $dryRunUris = @($uploadFolders | ForEach-Object { if ($_) { 'gs://{0}/{1}' -f $bucketName, $_ } else { 'gs://{0}' -f $bucketName } })
            $dryRunUri = $dryRunUris[0]
            $dryRunMessage = ("DRY-RUN: would upload {0} file(s) from '{1}' to '{2}' ({3} already in Cloud Storage will be skipped)." -f $dryRunPlan.UploadEntries.Count, $SourcePath, ($dryRunUris -join ', '), $dryRunPlan.SkippedCount)
            Write-Log -Message $dryRunMessage -Event 'sync_dry_run' -Fields ([ordered]@{
                status          = 'dry_run'
                files_total     = $files.Count
                planned_uploads = $dryRunPlan.UploadEntries.Count
                files_skipped   = $dryRunPlan.SkippedCount
                new_versions    = $dryRunPlan.NewVersionCount
                folders         = $uploadFolders.Count
                folder_paths    = ($folderLabels -join ', ')
                source          = $SourcePath
                destination     = ($dryRunUris -join ', ')
                company         = $companySegment
                duration_ms     = (Get-SyncDurationMs)
                exit_code       = 0
            })
            Write-Log ("DRY-RUN: plan for company '{0}', {1} folder(s), {2} file(s), {3} new version(s)." -f $companySegment, $uploadFolders.Count, $files.Count, $dryRunPlan.NewVersionCount)
            foreach ($entry in $dryRunPlan.UploadEntries) {
                $dryObjectName = Join-GcsObjectName -FolderPath $entry.FolderPath -FileName $entry.FileName
                Write-Log ("DRY-RUN: upload '{0}' -> gs://{1}/{2}" -f $entry.File.FullName, $bucketName, $dryObjectName)
            }
            if ($deleteUploadedLocalFiles) {
                Write-Log ("DRY-RUN: would delete {0} uploaded local file(s) from '{1}' after upload." -f $files.Count, $SourcePath)
            }
            $syncResultStatus = 'dry_run'
            $syncResultMessage = $dryRunMessage
            $syncResultSnapshotUri = $dryRunUri
            $syncResultFileCount = $files.Count
            $syncResultCompany = $companySegment
            exit 0
        }

        $cutoff = (Get-Date).AddMinutes(-$StableMinutes)
        $recentFiles = @($files | Where-Object { $_.LastWriteTime -gt $cutoff })
        if ($recentFiles.Count -gt 0) {
            $pendingMessage = ("Skipped: {0} file(s) changed within the last {1} minute(s); waiting for the backup to finish." -f $recentFiles.Count, $StableMinutes)
            Write-Log -Message $pendingMessage -Event 'sync_pending' -Fields ([ordered]@{
                status         = 'pending'
                recent_files   = $recentFiles.Count
                stable_minutes = [int]$StableMinutes
                files_total    = $files.Count
                source         = $SourcePath
                company        = $companySegment
                duration_ms    = (Get-SyncDurationMs)
                exit_code      = 2
            })
            $syncResultStatus = 'pending'
            $syncResultMessage = $pendingMessage
            $syncResultSnapshotUri = ''
            $syncResultFileCount = $files.Count
            $syncResultCompany = $companySegment
            exit 2
        }

        if (Test-Path -LiteralPath $script:StatePath -PathType Leaf) {
            $state = $null
            $stateReadError = $null
            try {
                $rawState = Get-Content -LiteralPath $script:StatePath -Raw -Encoding UTF8 -ErrorAction Stop
                if ($rawState -and $rawState.Trim()) {
                    $state = $rawState | ConvertFrom-Json -ErrorAction Stop
                }
            }
            catch {
                $stateReadError = $_.Exception.Message
            }
            if ($stateReadError) {
                Write-LocalLogWarning ("Ignoring unreadable sync state '{0}': {1}" -f $script:StatePath, $stateReadError)
                $state = $null
            }
            $stateHasNewLayout = $false
            $stateDestination = ''
            $stateUploadFoldersHash = ''
            $stateVerifiedUtc = $null
            if ($null -ne $state) {
                $stateHasNewLayout = ($state.PSObject.Properties['Layout'] -and ([string]$state.Layout -eq 'mirror'))
                if ($state.PSObject.Properties['Destination'] -and $state.Destination) {
                    $stateDestination = [string]$state.Destination
                }
                if ($state.PSObject.Properties['UploadFoldersHash'] -and $state.UploadFoldersHash) {
                    $stateUploadFoldersHash = [string]$state.UploadFoldersHash
                }
                if ($state.PSObject.Properties['VerifiedUtc'] -and $state.VerifiedUtc) {
                    try {
                        $stateVerifiedUtc = [DateTime]::Parse([string]$state.VerifiedUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                    }
                    catch {
                        $stateVerifiedUtc = $null
                    }
                }
            }
            $stateMatchesDestination = ($stateDestination -and $stateUploadFoldersHash -and ($stateDestination -eq $destinationKey) -and ($stateUploadFoldersHash -eq $uploadFoldersHash))
            $stateSnapshotMatches = ($null -ne $state -and $state.Fingerprint -eq $fingerprint -and [string]$state.CompanyName -eq $companySegment -and $stateHasNewLayout -and $stateMatchesDestination)
            # Periodically confirm the remote objects still exist: an unchanged
            # local snapshot skips listing the bucket on the fast path, so
            # objects removed outside the app would otherwise never be restored.
            $stateNeedsRemoteVerify = $true
            if (-not $forceRemoteVerify -and $null -ne $stateVerifiedUtc) {
                $verifyAge = [DateTime]::UtcNow - $stateVerifiedUtc
                if ($verifyAge -ge [TimeSpan]::Zero -and $verifyAge -lt [TimeSpan]::FromHours([double]$script:RemoteVerifyIntervalHours)) {
                    $stateNeedsRemoteVerify = $false
                }
            }
            if ($stateSnapshotMatches -and $stateNeedsRemoteVerify) {
                $verifyReason = if ($forceRemoteVerify) { 'remote verification was requested' } else { 'the Cloud Storage listing is due for verification' }
                Write-Log -Message ("Local backup files match the last uploaded snapshot, but {0}; confirming remote objects." -f $verifyReason) -Event 'sync_log' -Fields ([ordered]@{
                    status      = 'verifying'
                    files_total = $files.Count
                    source      = $SourcePath
                    destination = $backupUriBase
                    company     = $companySegment
                })
            }
            if ($stateSnapshotMatches -and -not $stateNeedsRemoteVerify -and -not $deleteUploadedLocalFiles) {
                $unchangedMessage = 'Skipped: this backup snapshot was already uploaded.'
                Write-Log -Message $unchangedMessage -Event 'sync_unchanged' -Fields ([ordered]@{
                    status      = 'unchanged'
                    files_total = $files.Count
                    source      = $SourcePath
                    destination = $backupUriBase
                    company     = $companySegment
                    duration_ms = (Get-SyncDurationMs)
                    exit_code   = 3
                })
                $syncResultStatus = 'unchanged'
                $syncResultMessage = $unchangedMessage
                $syncResultSnapshotUri = ''
                if ($state.PSObject.Properties['SnapshotUri'] -and $state.SnapshotUri) {
                    $syncResultSnapshotUri = [string]$state.SnapshotUri
                }
                $syncResultFileCount = $files.Count
                $syncResultCompany = $companySegment

                # Warm a cold hash cache: when entries are missing (deleted cache,
                # corruption, upgrade) fill them now instead of leaving the whole
                # folder to be hashed synchronously during the next changed sync.
                try {
                    $warmHashCache = Read-LocalMd5Cache -Path $script:HashCachePath -CacheScope $hashCacheScope
                    $warmCandidates = @(Get-LocalMd5CacheHashCandidates -Entries $backupEntries -Cache $warmHashCache.Entries -RevalidateDays $script:HashCacheRevalidateDays)
                    if ($warmCandidates.Count -gt 0) {
                        $warmStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                        $warmJob = Start-LocalMd5HashJob -Items $warmCandidates
                        if ($null -ne $warmJob) {
                            $warmResults = $null
                            try {
                                $warmResults = (Complete-LocalMd5HashJob -Job $warmJob).Entries
                                $warmJob = $null
                                Merge-LocalMd5HashResults -Cache $warmHashCache.Entries -Results $warmResults
                                Save-LocalMd5Cache -Path $script:HashCachePath -Cache $warmHashCache.Entries -CurrentRelativePaths $cacheRelativePaths -CacheScope $hashCacheScope
                            }
                            finally {
                                if ($null -ne $warmJob) {
                                    Stop-LocalMd5HashJob -Job $warmJob
                                }
                            }
                            $warmedCount = 0
                            if ($null -ne $warmResults) {
                                $warmedCount = $warmResults.Count
                            }
                            $warmDurationMs = [int]$warmStopwatch.ElapsedMilliseconds
                            Write-Log -Message ("Warmed local MD5 cache: hashed {0} of {1} file(s) in {2} ms." -f $warmedCount, $warmCandidates.Count, $warmDurationMs) -Event 'sync_log' -Fields ([ordered]@{
                                status           = 'unchanged'
                                warmed_entries   = $warmedCount
                                warm_candidates  = $warmCandidates.Count
                                warm_duration_ms = $warmDurationMs
                                files_total      = $files.Count
                                source           = $SourcePath
                            })
                        }
                    }
                }
                catch {
                    Write-LocalLogWarning ("Could not warm the local MD5 cache: {0}" -f $_.Exception.Message)
                }
                exit 3
            }
        }

        Write-Log -Message ("Syncing backup folder(s) '{0}' to {1}." -f ($folderLabels -join "', '"), $backupUriBase) -Event 'sync_started' -Fields ([ordered]@{
            status      = 'running'
            source      = $SourcePath
            destination = $backupUriBase
            company     = $companySegment
            folders     = ($folderLabels -join ', ')
        })

        $targetUris = @($uploadFolders | ForEach-Object { if ($_) { 'gs://{0}/{1}' -f $bucketName, $_ } else { 'gs://{0}' -f $bucketName } })
        $targetUri = $targetUris[0]

        $hashCache = Read-LocalMd5Cache -Path $script:HashCachePath -CacheScope $hashCacheScope
        try {
            $mirrorPlan = New-GcsMirrorUploadPlan -Bucket $bucketName -JsonBase $script:GcsJsonBase -Entries $backupEntries -UploadFolders @($uploadFolders) -HashCache $hashCache.Entries -HashCacheRevalidateDays $script:HashCacheRevalidateDays -VersionTimestamp $versionTimestamp
        }
        finally {
            Save-LocalMd5Cache -Path $script:HashCachePath -Cache $hashCache.Entries -CurrentRelativePaths $cacheRelativePaths -CacheScope $hashCacheScope
        }
        $uploadEntries = $mirrorPlan.UploadEntries
        foreach ($entry in $uploadEntries) {
            if ($entry.IsNewVersion) {
                Write-Log ("Content changed for '{0}'; uploading new version '{1}'." -f $entry.SourceFileName, $entry.FileName)
            }
        }
        Write-Log -Message ("Uploading {0} new file(s) from '{1}' to '{2}' ({3} already in Cloud Storage skipped)." -f $uploadEntries.Count, $SourcePath, ($targetUris -join ', '), $mirrorPlan.SkippedCount) -Fields ([ordered]@{
            planned_uploads   = $uploadEntries.Count
            already_in_storage = $mirrorPlan.SkippedCount
            destination       = ($targetUris -join ', ')
        })
        $uploadStarted = ($uploadEntries.Count -gt 0)

        try {
            $uploadedFileCount = Send-GcsUploadBatch -Bucket $bucketName -Entries $uploadEntries -HashCache $hashCache.Entries
        }
        finally {
            Save-LocalMd5Cache -Path $script:HashCachePath -Cache $hashCache.Entries -CurrentRelativePaths $cacheRelativePaths -CacheScope $hashCacheScope
        }
        if ($uploadedFileCount -ne $uploadEntries.Count) {
            throw ('Uploaded file count mismatch: expected {0}, uploaded {1}.' -f $uploadEntries.Count, $uploadedFileCount)
        }

        $filesAfterUpload = @(Get-BackupSourceFiles -SourcePath $SourcePath)
        $fingerprintAfterUpload = Get-BackupFingerprint -Files $filesAfterUpload -RootPath $SourcePath
        $changeRetryCount = 0
        while ($fingerprintAfterUpload -ne $fingerprint -and $changeRetryCount -lt 2) {
            $changeRetryCount++
            Start-Sleep -Seconds 3
            $filesAfterUpload = @(Get-BackupSourceFiles -SourcePath $SourcePath)
            $fingerprintAfterUpload = Get-BackupFingerprint -Files $filesAfterUpload -RootPath $SourcePath
        }
        if ($fingerprintAfterUpload -ne $fingerprint) {
            throw 'The source backup changed during upload. The next run will retry.'
        }

        # Save state after a successful upload so a later failure does not
        # trigger a re-upload on the next run. State failures are warnings only.
        try {
            $stateTimestampUtc = [DateTime]::UtcNow.ToString('o')
            $newState = [ordered]@{
                Layout            = 'mirror'
                Fingerprint       = $fingerprint
                CompanyName       = $companySegment
                SnapshotUri       = $targetUri
                Destination       = $destinationKey
                UploadFoldersHash = $uploadFoldersHash
                CompletedUtc      = $stateTimestampUtc
                VerifiedUtc       = $stateTimestampUtc
            } | ConvertTo-Json
            Write-AtomicTextFile -Path $script:StatePath -Content $newState
        }
        catch {
            Write-Log ("WARNING: Could not save sync state '{0}': {1}" -f $script:StatePath, $_.Exception.Message)
        }

        # Delete local files only after the upload completed, the source was
        # verified unchanged, and the state was saved. Every file in the plan
        # was either uploaded in this run or matched an existing cloud object
        # by MD5 during the freshly listed remote index.
        $deleteResult = $null
        if ($deleteUploadedLocalFiles) {
            try {
                $deleteResult = Remove-UploadedLocalBackupFiles -Entries $backupEntries -SourcePath $SourcePath
                if ($deleteResult.DeletedCount -gt 0 -or $deleteResult.FailedCount -gt 0) {
                    Write-Log -Message ("Deleted {0} uploaded local file(s) ({1} byte(s)) from '{2}'." -f $deleteResult.DeletedCount, $deleteResult.DeletedBytes, $SourcePath) -Event 'sync_log' -Fields ([ordered]@{
                        status              = 'success'
                        files_deleted       = $deleteResult.DeletedCount
                        bytes_deleted       = $deleteResult.DeletedBytes
                        files_delete_failed = $deleteResult.FailedCount
                        source              = $SourcePath
                        company             = $companySegment
                    })
                }
                foreach ($deleteFailure in @($deleteResult.Failed)) {
                    if ($null -eq $deleteFailure) { continue }
                    Write-LocalLogWarning ("Could not delete uploaded local file '{0}': {1}" -f [string]$deleteFailure.Path, [string]$deleteFailure.Reason)
                }
                # Drop hash cache entries for files that are no longer on disk.
                $remainingRelativePaths = New-Object System.Collections.Generic.List[string]
                foreach ($entry in $backupEntries) {
                    if (Test-Path -LiteralPath $entry.File.FullName -PathType Leaf) {
                        [void]$remainingRelativePaths.Add([string]$entry.RelativePath)
                    }
                }
                Save-LocalMd5Cache -Path $script:HashCachePath -Cache $hashCache.Entries -CurrentRelativePaths @($remainingRelativePaths.ToArray()) -CacheScope $hashCacheScope
            }
            catch {
                Write-LocalLogWarning ("Could not delete uploaded local files: {0}" -f $_.Exception.Message)
            }
        }

        $localDeleteSummary = ''
        if ($null -ne $deleteResult) {
            $localDeleteSummary = ', deleted {0} local file(s)' -f $deleteResult.DeletedCount
        }
        $completedMessage = ("Sync completed: {0} (uploaded {1} file(s), skipped {2} unchanged{3})" -f $targetUri, $uploadEntries.Count, $mirrorPlan.SkippedCount, $localDeleteSummary)
        $completedFields = [ordered]@{
            status         = 'success'
            files_total    = $files.Count
            files_uploaded = $uploadEntries.Count
            files_skipped  = $mirrorPlan.SkippedCount
            source         = $SourcePath
            destination    = $targetUri
            company        = $companySegment
            duration_ms    = (Get-SyncDurationMs)
            exit_code      = 0
        }
        if ($null -ne $deleteResult) {
            $completedFields['files_deleted'] = $deleteResult.DeletedCount
            $completedFields['bytes_deleted'] = $deleteResult.DeletedBytes
            $completedFields['files_delete_failed'] = $deleteResult.FailedCount
        }
        Write-Log -Message $completedMessage -Event 'sync_completed' -Fields $completedFields
        $syncResultStatus = 'success'
        $syncResultMessage = $completedMessage
        $syncResultSnapshotUri = $targetUri
        $syncResultFileCount = $files.Count
        $syncResultCompany = $companySegment
        exit 0
    }
    catch {
        $message = $_.Exception.Message
        $syncResultStatus = 'error'
        $syncResultMessage = $message
        $syncResultSnapshotUri = ''
        if (-not $localLogPathUnsafe -and -not $NoCloudLogging -and -not $script:CloudLoggingProjectId) {
            try {
                if (-not $script:Credential) {
                    Initialize-SyncCredential -ServiceAccountJson $ServiceAccountJson
                }
                $script:CloudLoggingProjectId = Resolve-GcpProjectId -Configured $GcpProjectId
            }
            catch { }
        }

        # Existing objects are never overwritten or deleted; any new objects
        # already uploaded are reused or retried on the next sync.
        if ($uploadStarted -and $bucketName) {
            Write-LocalLogWarning 'Upload did not complete; objects already written remain and will be reused on the next sync.'
        }

        $errorFields = [ordered]@{
            status      = 'error'
            exit_code   = 1
            duration_ms = (Get-SyncDurationMs)
            error_type  = (Get-SyncErrorType -Message $message -PathsValidated ([bool]$pathsValidated) -UploadStarted ([bool]$uploadStarted))
            error       = [string]$message
        }
        if ($companySegment) {
            $errorFields['company'] = [string]$companySegment
        }
        if ($SourcePath) {
            $errorFields['source'] = [string]$SourcePath
        }
        if ($targetUri) {
            $errorFields['destination'] = [string]$targetUri
        }

        $canLogFailure = $pathsValidated
        if (-not $canLogFailure) {
            # Validation failed before pathsValidated: still log the reason when
            # it is safe to write to the log path (never inside the source).
            try {
                if ($SourcePath -and $SourcePath.Trim()) {
                    $candidateSource = Resolve-ComparablePath -Path (Get-FullPath -Path $SourcePath)
                    $candidateLog = Resolve-ComparablePath -Path (Get-FullPath -Path $script:LogPath)
                    if (-not (Test-PathIsWithin -Path $candidateLog -ParentPath $candidateSource)) {
                        $canLogFailure = $true
                    }
                }
                else {
                    $canLogFailure = $true
                }
            }
            catch {
                $canLogFailure = $false
            }
        }
        $failureLogged = $false
        if ($canLogFailure) {
            try {
                Write-Log -Message "ERROR: $message" -Event 'sync_failed' -Severity 'ERROR' -Fields $errorFields
                $failureLogged = $true
            }
            catch {
                # Preserve the original failure if logging is unavailable.
            }
        }
        if (-not $localLogPathUnsafe -and -not $failureLogged -and $script:CloudLoggingProjectId -and $null -ne $script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
            try {
                Add-CloudLogBufferEntry -Message "ERROR: $message" -Severity 'ERROR' -Event 'sync_failed' -Fields $errorFields
            }
            catch { }
        }
        [Console]::Error.WriteLine("Tally backup sync failed: $message")
        exit 1
    }
    finally {
        $resultWriteSafe = $syncResultPathValid
        if ($resultWriteSafe -and $syncResultPath -and $SourcePath -and $SourcePath.Trim()) {
            try {
                $finalSourcePathForCheck = Resolve-ComparablePath -Path (Get-FullPath -Path $SourcePath)
                $finalResultPathForCheck = Resolve-ComparablePath -Path $syncResultPath
                if (Test-PathIsWithin -Path $finalResultPathForCheck -ParentPath $finalSourcePathForCheck) {
                    $resultWriteSafe = $false
                }
            }
            catch {
                $resultWriteSafe = $false
            }
        }
        if ($syncResultPath -and $resultWriteSafe) {
            Write-SyncResultFile -Path $syncResultPath -Status $syncResultStatus -Message $syncResultMessage -SnapshotUri $syncResultSnapshotUri -FileCount $syncResultFileCount -CompanyName $syncResultCompany
        }
        # Optional cloud logging runs only after the sync result is durable, in a
        # detached worker with a total flush budget, so a slow logging endpoint
        # cannot delay sync completion or tray feedback. Skip it entirely when
        # LogPath is inside the backup source.
        if (-not $localLogPathUnsafe) {
            try {
                Complete-CloudLogging
            }
            catch { }
        }
        if ($syncMutex) {
            try { $syncMutex.ReleaseMutex() } catch { }
            try { $syncMutex.Dispose() } catch { }
            $syncMutex = $null
        }
        if ($script:GcsHttpClient) {
            try { $script:GcsHttpClient.Dispose() } catch { }
            $script:GcsHttpClient = $null
        }
    }
}
elseif ($isTrayMode) {
    $script:ConfigPath = Join-Path $script:AppDir 'sync-tally-backups.config.json'
    if ($ConfigPath) {
        $script:ConfigPath = Get-FullPath -Path $ConfigPath
    }
    $script:ResultPath = Join-Path $script:AppDir 'sync-tally-backups.result.json'

    if ($env:OS -eq 'Windows_NT' -and [System.Threading.Thread]::CurrentThread.ApartmentState -ne [System.Threading.ApartmentState]::STA) {
        $defaultConfigPath = Join-Path $script:AppDir 'sync-tally-backups.config.json'
        $relaunchArgs = '-NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File {0} -Tray' -f (ConvertTo-QuotedArgument $script:ScriptPath)
        if ($script:ConfigPath -ne $defaultConfigPath) {
            $relaunchArgs += ' -ConfigPath {0}' -f (ConvertTo-QuotedArgument $script:ConfigPath)
        }
        Start-Process -FilePath (Get-PowerShellExecutable -ForCurrentHost) -ArgumentList $relaunchArgs -WindowStyle Hidden
        exit 0
    }

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [void](Enable-ProcessDpiAwareness)
    [System.Windows.Forms.Application]::EnableVisualStyles()
    try {
        [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
    }
    catch { }
    Initialize-BrandFontCollection

    $script:Config = $null
    $script:Paused = $false
    $script:SyncProcess = $null
    $script:LogOffset = [long]0
    $script:SyncLaunchUtc = $null
    $script:LastRunAt = $null
    $script:LastResultKind = 'idle'
    $script:LastResultDetail = ''
    $script:LastNotifiedFailure = $null
    $script:NextRunAt = Get-Date
    $script:Timer = $null
    $script:NotifyIcon = $null
    $script:Menu = $null
    $script:MenuFont = $null
    $script:MenuStatusFont = $null
    $script:MenuItemStatus = $null
    $script:MenuItemRun = $null
    $script:MenuItemPause = $null
    $script:MenuItemCancel = $null
    $script:MenuItemUpdate = $null
    $script:RestartEvent = $null
    $script:IconCache = $null
    $script:SettingsUi = $null
    $script:SettingsOpen = $false
    $script:Exiting = $false
    $script:MetadataAvailable = $false
    $script:MetadataAvailableChecked = $null
    $script:CredentialStatusCache = $null

    $createdNew = $false
    $mutex = [System.Threading.Mutex]::new($true, $script:TrayMutexName, [ref]$createdNew)
    if (-not $createdNew) {
        [System.Windows.Forms.MessageBox]::Show(
            'Tally Backup is already running. Look for its icon in the system tray (notification area).',
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        try { $mutex.Dispose() } catch { }
        exit 0
    }

    try {
        try {
            $restartCreatedNew = $false
            $script:RestartEvent = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, $script:TrayRestartEventName, [ref]$restartCreatedNew)
        }
        catch {
            $script:RestartEvent = $null
        }

        $script:Config = Read-Config
        $runAfterSetup = $false
        $firstRun = $false

        # First-run Setup is only for an unconfigured installation. Missing
        # credentials on a configured install keep the tray running in an error
        # state instead of blocking on the Setup dialog.
        $configReady = $script:Config.SourcePath -and (Test-BucketUri -BucketUri $script:Config.BucketUri) -and [bool](Get-CompanySegmentFromSourcePath -Path ([string]$script:Config.SourcePath))
        if (-not $configReady) {
            $firstRun = $true
            $setupResult = Show-SettingsDialog -Config $script:Config -FirstRun
            if ($null -eq $setupResult) {
                try { $mutex.ReleaseMutex() } catch { }
                try { $mutex.Dispose() } catch { }
                exit 0
            }
            $script:Config = $setupResult.Config
            Clear-CredentialStatusCache
            $runAfterSetup = [bool]$setupResult.RunNow
        }

        $script:IconCache = @{
            idle    = New-TrayIcon -State 'idle' -Color ([System.Drawing.ColorTranslator]::FromHtml($script:TrayStateColors.idle))
            running = New-TrayIcon -State 'running' -Color ([System.Drawing.ColorTranslator]::FromHtml($script:TrayStateColors.running))
            ok      = New-TrayIcon -State 'ok' -Color ([System.Drawing.ColorTranslator]::FromHtml($script:TrayStateColors.ok))
            error   = New-TrayIcon -State 'error' -Color ([System.Drawing.ColorTranslator]::FromHtml($script:TrayStateColors.error))
            paused  = New-TrayIcon -State 'paused' -Color ([System.Drawing.ColorTranslator]::FromHtml($script:TrayStateColors.paused))
        }

        $script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
        $script:MenuFont = New-BrandFont -Size ([single]9.5)
        $script:MenuStatusFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Bold)
        $script:Menu.Font = $script:MenuFont
        $script:Menu.ShowImageMargin = $false

        $script:MenuItemStatus = New-Object System.Windows.Forms.ToolStripMenuItem
        $script:MenuItemStatus.Enabled = $false
        $script:MenuItemStatus.Font = $script:MenuStatusFont
        [void]$script:Menu.Items.Add($script:MenuItemStatus)
        [void]$script:Menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        $script:MenuItemRun = New-Object System.Windows.Forms.ToolStripMenuItem
        $script:MenuItemRun.Text = 'Run backup now'
        $script:MenuItemRun.Add_Click({ Start-SyncRun -ForceRemoteVerify })
        [void]$script:Menu.Items.Add($script:MenuItemRun)

        $script:MenuItemCancel = New-Object System.Windows.Forms.ToolStripMenuItem
        $script:MenuItemCancel.Text = 'Cancel running sync'
        $script:MenuItemCancel.Enabled = $false
        $script:MenuItemCancel.Add_Click({ Cancel-SyncRun })
        [void]$script:Menu.Items.Add($script:MenuItemCancel)

        $script:MenuItemPause = New-Object System.Windows.Forms.ToolStripMenuItem
        $script:MenuItemPause.Text = 'Pause scheduled sync'
        $script:MenuItemPause.Add_Click({
            $script:Paused = -not $script:Paused
            if (-not $script:Paused) {
                $script:NextRunAt = Get-Date
            }
            Update-TrayUi
        })
        [void]$script:Menu.Items.Add($script:MenuItemPause)

        $settingsItem = New-Object System.Windows.Forms.ToolStripMenuItem
        $settingsItem.Text = 'Settings...'
        $settingsItem.Add_Click({ Open-SettingsFromTray })
        [void]$script:Menu.Items.Add($settingsItem)

        $logItem = New-Object System.Windows.Forms.ToolStripMenuItem
        $logItem.Text = 'Open log'
        $logItem.Add_Click({ Open-LogFromTray })
        [void]$script:Menu.Items.Add($logItem)

        $script:MenuItemUpdate = New-Object System.Windows.Forms.ToolStripMenuItem
        $script:MenuItemUpdate.Text = 'Check for updates...'
        $script:MenuItemUpdate.Add_Click({ Invoke-UpdateMenuAction })
        [void]$script:Menu.Items.Add($script:MenuItemUpdate)

        [void]$script:Menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        $exitItem = New-Object System.Windows.Forms.ToolStripMenuItem
        $exitItem.Text = 'Exit'
        $exitItem.Add_Click({ Exit-TrayApp })
        [void]$script:Menu.Items.Add($exitItem)

        $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
        $script:NotifyIcon.Icon = $script:IconCache['idle'].Icon
        $script:NotifyIcon.Text = 'Tally Backup'
        $script:NotifyIcon.ContextMenuStrip = $script:Menu
        $script:NotifyIcon.Add_DoubleClick({ Open-SettingsFromTray })
        $script:NotifyIcon.Add_BalloonTipClicked({ Open-LogFromTray })
        $script:NotifyIcon.Visible = $true

        $script:Timer = New-Object System.Windows.Forms.Timer
        $script:Timer.Interval = 1000
        $script:Timer.Add_Tick({
            if ($script:Exiting) {
                return
            }
            if ($script:RestartEvent) {
                $restartRequested = $false
                try {
                    $restartRequested = $script:RestartEvent.WaitOne(0)
                }
                catch {
                    $restartRequested = $false
                }
                if ($restartRequested) {
                    Exit-TrayForRestart
                    return
                }
            }
            if ($script:SyncProcess) {
                Complete-SyncRun
                if ($script:SyncProcess -and $script:SyncLaunchUtc) {
                    $elapsedMinutes = ([DateTime]::UtcNow - [DateTime]$script:SyncLaunchUtc).TotalMinutes
                    if ($elapsedMinutes -ge $script:SyncWatchdogMinutes) {
                        Stop-SyncRun -Detail ('Sync timed out after {0} minute(s) and was stopped.' -f [int]$script:SyncWatchdogMinutes) -LogMessage ('Sync child process exceeded the {0}-minute watchdog and was terminated.' -f [int]$script:SyncWatchdogMinutes)
                    }
                }
                return
            }
            if ($script:MetadataProbeContext) {
                $probeCompleted = $null
                try {
                    $probeCompleted = Complete-MetadataServerProbe
                }
                catch {
                    $probeCompleted = $null
                }
                if ($null -ne $probeCompleted) {
                    Update-TrayUi
                }
            }
            try {
                Update-TrayUpdateState
            }
            catch { }
            if ($script:Exiting) {
                return
            }
            if (-not $script:Paused -and (Get-Date) -ge $script:NextRunAt) {
                Start-SyncRun
            }
        })

        $interval = Get-SyncIntervalMinutes
        if ($firstRun -and -not $runAfterSetup) {
            $script:NextRunAt = (Get-Date).AddMinutes($interval)
        }
        else {
            $script:NextRunAt = (Get-Date).AddSeconds(2)
        }

        try {
            Set-StartupRegistration -ScriptPath $script:ScriptPath -ConfigPath $script:ConfigPath -Enabled ([bool]$script:Config.StartWithWindows)
        }
        catch { }

        $script:NextUpdateCheckAt = (Get-Date).AddSeconds([int]$script:UpdateFirstCheckDelaySeconds)
        try { Remove-StaleUpdateTempFiles } catch { }
        Complete-UpdateMarkerNotification
        Update-TrayUi
        $script:Timer.Start()

        if ($runAfterSetup) {
            Start-SyncRun
        }

        $context = New-Object System.Windows.Forms.ApplicationContext
        [System.Windows.Forms.Application]::Run($context)
    }
    finally {
        try { Stop-UpdateActivity } catch { }
        if ($script:Timer) {
            try { $script:Timer.Stop(); $script:Timer.Dispose() } catch { }
            $script:Timer = $null
        }
        if ($script:Menu) {
            try { $script:Menu.Dispose() } catch { }
            $script:Menu = $null
        }
        if ($script:MenuFont) {
            try { $script:MenuFont.Dispose() } catch { }
            $script:MenuFont = $null
        }
        if ($script:MenuStatusFont) {
            try { $script:MenuStatusFont.Dispose() } catch { }
            $script:MenuStatusFont = $null
        }
        if ($script:NotifyIcon) {
            try { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } catch { }
            $script:NotifyIcon = $null
        }
        if ($script:IconCache) {
            foreach ($entry in @($script:IconCache.Values)) {
                if ($entry) {
                    if ($entry.Icon) {
                        try { $entry.Icon.Dispose() } catch { }
                    }
                    if ($entry.Bitmap) {
                        try { $entry.Bitmap.Dispose() } catch { }
                    }
                }
            }
            $script:IconCache = $null
        }
        if ($script:MetadataProbeContext) {
            $probeContext = $script:MetadataProbeContext
            $script:MetadataProbeContext = $null
            try { if ($probeContext.Cts) { $probeContext.Cts.Cancel() } } catch { }
            if ($null -ne $probeContext.Task) {
                try { [void]$probeContext.Task.Wait(1000) } catch { }
            }
            if ($null -ne $probeContext.Task -and -not $probeContext.Task.IsCompleted) {
                $resources = New-Object System.Collections.Generic.List[System.IDisposable]
                if ($probeContext.Request) { [void]$resources.Add($probeContext.Request) }
                if ($probeContext.Cts) { [void]$resources.Add($probeContext.Cts) }
                $registered = $false
                try { $registered = Register-TaskCleanup -Task $probeContext.Task -Resources $resources.ToArray() } catch { $registered = $false }
                if (-not $registered) {
                    Write-LocalLogWarning ('Could not register deferred metadata probe cleanup; resources will be left for GC.')
                }
            }
            else {
                if ($null -ne $probeContext.Task) {
                    try {
                        if ($probeContext.Task.IsFaulted) { $null = $probeContext.Task.Exception }
                    }
                    catch { }
                    try {
                        if ($probeContext.Task.IsCompleted -and -not $probeContext.Task.IsFaulted -and -not $probeContext.Task.IsCanceled) {
                            $response = $probeContext.Task.Result
                            if ($response) { $response.Dispose() }
                        }
                    }
                    catch { }
                }
                try { if ($probeContext.Request) { $probeContext.Request.Dispose() } } catch { }
                try { if ($probeContext.Cts) { $probeContext.Cts.Dispose() } } catch { }
            }
        }
        if ($script:MetadataHttpClient) {
            try { $script:MetadataHttpClient.Dispose() } catch { }
            $script:MetadataHttpClient = $null
        }
        if ($script:RestartEvent) {
            try { $script:RestartEvent.Dispose() } catch { }
            $script:RestartEvent = $null
        }
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
}
