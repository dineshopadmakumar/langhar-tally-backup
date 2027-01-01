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
  powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -STA -WindowStyle Hidden -File .\Tally-Backup.ps1 -Tray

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
$script:AppVersion = '0.1.3'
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
