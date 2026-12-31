<#
.SYNOPSIS
Installs and runs the Tally Backup tray app that backs up Tally folders to Google Cloud Storage.

.DESCRIPTION
This single script contains the launcher/installer, the notification-area tray app and
settings UI, and the Google Cloud Storage sync engine.

Modes:
  Launcher (default)
    Running this script from any folder other than the install folder copies it to
    %LOCALAPPDATA%\Programs\Tally Backup as Tally-Backup.ps1, copies assets\, writes
    sync-tally-backups.config.json when missing, creates the Start Menu shortcut
    "Tally Backup", updates the HKCU Run value "LangharTallyBackup", and starts the
    installed script hidden in tray mode (-Tray). To update, run this script again from
    the folder containing the new version; settings, logs, and sync state in the install
    folder are preserved. There is no separate installer.

  Tray (-Tray)
    Shows the notification-area icon and settings dialog, runs scheduled syncs, shows
    failure notifications, tails the log, and manages startup registration. Internal switch used
    by the launcher.

  Sync (-Sync)
    Uploads a completed backup folder to GCS as a daily snapshot and writes a
    _SUCCESS.json marker. Sync mode is also selected automatically when sync parameters
    are supplied without -Tray. When -ResultPath is supplied, a JSON result
    (Status, Message, SnapshotUri, FileCount, CompanyName, TimestampUtc) is written
    atomically. Exit codes: 0 = success or dry run, 1 = error, 2 = pending (files
    still changing), 3 = unchanged (already uploaded), 4 = another sync is running.

Launcher examples:
  .\Tally-Backup.ps1
  powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File .\Tally-Backup.ps1

Sync CLI examples:
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json'
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json' -DryRun
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Latest' -CompanyName 'Acme' -ServiceAccountJson 'C:\TallyBackup\service-account.json'
  .\Tally-Backup.ps1 -Sync -SourcePath 'D:\TallyBackups\Acme'

Company name resolution (Sync mode)
  The company folder in the bucket comes from -CompanyName and then the backup folder name.
  The resolved name is normalised to a lowercased, hyphenated segment (Acme & Co becomes
  acme-co).

.NOTES
Requires Windows PowerShell 5.1 (or PowerShell 7) on Windows. Authenticates with Google
Cloud Application Default Credentials (ADC): pass -ServiceAccountJson (alias
-CredentialFile), set GOOGLE_APPLICATION_CREDENTIALS, run
'gcloud auth application-default login', or run on a Compute Engine instance with a
service account. The identity needs Storage Object Admin access to the bucket, plus
Logs Writer (roles/logging.logWriter) for Cloud Logging. A separate -LogBucketUri also
needs Storage Object Admin. The bucket must already exist.

Settings are stored in sync-tally-backups.config.json next to this script (override with
-ConfigPath in launcher/tray mode). Logs use sync-tally-backups.log (rotated to
sync-tally-backups.log.old when it reaches 5 MB) and state uses
sync-tally-backups.state.json. New configs default StartWithWindows to true, matching the
launcher's fresh-install setup; clear the option in Settings to disable Windows startup.
The sync never deletes local backup files.

Bucket layout inside the bucket (default gs://langhar-tally-backup):
  <backup-folder>/daily/<yyyy-MM-dd>/<yyyyMMdd-HHmmss>-<fingerprint>/
  <backup-folder>/_logs/<yyyy-MM-dd>/<yyyyMMdd-HHmmss>-<pid>.log
  <backup-folder> is the folder structure below the source path (for example
  FY 26-27), or the source folder's own name when files sit directly in it.

Complete snapshots are never deleted automatically; manage their lifecycle on the
bucket or company folder separately. Partial objects from a failed upload are cleaned
up best-effort; if cleanup is not possible a _FAILED.json marker is written into the
incomplete snapshot prefix so consumers can ignore it. Only _SUCCESS.json marks a
complete snapshot.

Cloud logging
  Each sync archives its run log to Cloud Storage under <company-name>/_logs. Use
  -LogBucketUri gs://<logs-bucket> for a separate archive bucket, or -NoLogArchive to
  skip the archive. When a project ID is available from the service account key, ADC
  quota_project_id, metadata server, or -GcpProjectId, the run log is also written to
  Cloud Logging log "tally-backup" as structured entries (jsonPayload.event values:
  sync_started, sync_completed, sync_skipped, sync_log, sync_failed). Failed syncs use
  severity ERROR. Create a log-based alert on:
    logName="projects/<PROJECT_ID>/logs/tally-backup" AND jsonPayload.event="sync_failed"
  or on severity>=ERROR. A log-based metric on jsonPayload.event="sync_completed"
  can drive an absence alert when no backup has succeeded recently. Configure
  -NoCloudLogging to disable Cloud Logging.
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

    [string]$LogBucketUri = '',

    [switch]$NoCloudLogging,

    [switch]$NoLogArchive,

    [int]$StableMinutes = 5,

    [switch]$DryRun,

    [string]$LogPath = '',

    [string]$StatePath = '',

    [string]$ResultPath = ''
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
$script:LogMaxBytes = [long](5 * 1024 * 1024)
$script:LogInitializedPath = ''
$script:CloudLoggingActive = $true
$script:UploadConcurrency = 4
$script:LargeFileUploadConcurrency = 3
$script:SnapshotDeleteConcurrency = 4
$script:SmallFileUploadThreshold = [long](8 * 1024 * 1024)
$script:LargeFileChunkSize = [long](8 * 1024 * 1024)
$script:LargeFileChunkTimeoutSec = 300
$script:MetadataHttpClient = $null
$script:MetadataProbeContext = $null

$isSyncMode = [bool]$Sync
$isTrayMode = [bool]$Tray
if (-not $isSyncMode -and -not $isTrayMode) {
    $syncParameterNames = @(
        'SourcePath', 'BucketUri', 'ServiceAccountJson', 'CredentialFile', 'CompanyName',
        'GcpProjectId', 'LogBucketUri', 'NoCloudLogging', 'NoLogArchive',
        'StableMinutes', 'DryRun', 'LogPath', 'StatePath', 'ResultPath'
    )
    foreach ($parameterName in $syncParameterNames) {
        if ($PSBoundParameters.ContainsKey($parameterName)) {
            $isSyncMode = $true
            break
        }
    }
}
if ($isSyncMode -and $isTrayMode) {
    try {
        [Console]::Error.WriteLine('Use either -Tray or -Sync, not both.')
    }
    catch { }
    exit 1
}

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

function Show-LauncherError {
    param([Parameter(Mandatory = $true)][string]$Message)

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show(
            $Message,
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    }
    catch {
        try {
            [Console]::Error.WriteLine($Message)
        }
        catch { }
    }
}

function Write-LauncherLog {
    param(
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$Message
    )

    try {
        $directory = Split-Path -Parent $LogPath
        if ($directory -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($LogPath, ('{0} {1}{2}' -f $timestamp, $Message, [System.Environment]::NewLine), $utf8NoBom)
    }
    catch { }
}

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
        $directory = Split-Path -Parent $targetPath
        if ($directory -and -not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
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
        $tempPath = '{0}.{1}.tmp' -f $targetPath, [guid]::NewGuid().ToString('N')
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($tempPath, $payload, $utf8NoBom)
            Move-Item -LiteralPath $tempPath -Destination $targetPath -Force
        }
        finally {
            if (Test-Path -LiteralPath $tempPath) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch { }
}

function Get-DefaultConfig {
    return [pscustomobject]@{
        SourcePath          = ''
        BucketUri           = 'gs://langhar-tally-backup'
        ServiceAccountJson  = ''
        GcpProjectId        = ''
        LogBucketUri        = ''
        CloudLoggingEnabled = $true
        LogArchiveEnabled   = $true
        StableMinutes       = 5
        SyncIntervalMinutes = 15
        StartWithWindows    = $true
        ShowNotifications   = $true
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
        if ($null -ne $loaded.LogBucketUri) {
            $config.LogBucketUri = [string]$loaded.LogBucketUri
        }
        if ($null -ne $loaded.CloudLoggingEnabled) {
            $config.CloudLoggingEnabled = [bool]$loaded.CloudLoggingEnabled
        }
        if ($null -ne $loaded.LogArchiveEnabled) {
            $config.LogArchiveEnabled = [bool]$loaded.LogArchiveEnabled
        }
        $config.StableMinutes = ConvertTo-ClampedInt -Value $loaded.StableMinutes -Minimum 0 -Maximum 1440 -Default $config.StableMinutes
        $config.SyncIntervalMinutes = ConvertTo-ClampedInt -Value $loaded.SyncIntervalMinutes -Minimum 1 -Maximum 1440 -Default $config.SyncIntervalMinutes
        if ($null -ne $loaded.StartWithWindows) {
            $config.StartWithWindows = [bool]$loaded.StartWithWindows
        }
        if ($null -ne $loaded.ShowNotifications) {
            $config.ShowNotifications = [bool]$loaded.ShowNotifications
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

    $targetPath = $Path
    if (-not $targetPath) {
        $targetPath = $script:ConfigPath
    }
    $directory = Split-Path -Parent $targetPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = $Config | ConvertTo-Json -Depth 4
    $tempPath = '{0}.{1}.tmp' -f $targetPath, [guid]::NewGuid().ToString('N')
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tempPath, $json, $utf8NoBom)
        Move-Item -LiteralPath $tempPath -Destination $targetPath -Force
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Write-DefaultConfig {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        return
    }
    Save-Config -Config (Get-DefaultConfig) -Path $Path
}

function Get-ConfigStartWithWindows {
    param([Parameter(Mandatory = $true)][string]$Path)

    $config = Read-ConfigFromPath -Path $Path
    return [bool]$config.StartWithWindows
}

function Get-StartupCommand {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string]$ConfigPath = ''
    )

    $command = '"{0}" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}"' -f (Get-PowerShellExecutable), $ScriptPath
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

function New-Shortcut {
    param(
        [Parameter(Mandatory = $true)][string]$ShortcutPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][string]$Arguments,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][string]$Description,
        [string]$IconLocation = ''
    )

    $directory = Split-Path -Parent $ShortcutPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($ShortcutPath)
    $shortcut.TargetPath = $TargetPath
    $shortcut.Arguments = $Arguments
    $shortcut.WorkingDirectory = $WorkingDirectory
    $shortcut.Description = $Description
    if ($IconLocation) {
        $shortcut.IconLocation = $IconLocation
    }
    $shortcut.Save()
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

function Update-DestinationLabel {
    param([hashtable]$Ui)

    if (-not $Ui -or -not $Ui.LblDestination) {
        return
    }
    $bucketText = ([string]$Ui.TxtBucket.Text).Trim().TrimEnd('/')
    $companySegment = Get-CompanySegmentFromSourcePath -Path ([string]$Ui.TxtSource.Text)
    if ($companySegment -and $bucketText) {
        $Ui.LblDestination.Text = 'Uploads to: {0}/{1}' -f $bucketText, $companySegment
    }
    elseif ($companySegment) {
        $Ui.LblDestination.Text = 'Uploads to: <bucket>/{0}' -f $companySegment
    }
    elseif ($bucketText) {
        $Ui.LblDestination.Text = 'Uploads to: {0}/<company folder name>' -f $bucketText
    }
    else {
        $Ui.LblDestination.Text = 'Uploads to: <bucket>/<company folder name>'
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

function Get-MetadataHttpClient {
    if ($null -ne $script:MetadataHttpClient) {
        return $script:MetadataHttpClient
    }
    try {
        if (-not ('System.Net.Http.HttpClient' -as [type])) {
            Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        }
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
        $script:MetadataHttpClient = $client
        return $client
    }
    catch {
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
    return $false
}

function Get-ConfiguredCredentialStatus {
    param(
        [switch]$IgnoreConfig,
        [switch]$Synchronous
    )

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
            return [pscustomobject]@{ Ready = $true; Source = 'file'; Path = $resolvedPath }
        }
        return [pscustomobject]@{ Ready = $false; Source = 'file'; Path = $resolvedPath }
    }

    $adcPath = Get-GcloudAdcPath
    if ($adcPath) {
        return [pscustomobject]@{ Ready = $true; Source = 'adc'; Path = $adcPath }
    }
    if (Test-MetadataServerAvailable -Synchronous:$Synchronous) {
        return [pscustomobject]@{ Ready = $true; Source = 'metadata'; Path = '' }
    }
    return [pscustomobject]@{ Ready = $false; Source = 'none'; Path = '' }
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
        }
        catch { }
    }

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

function Get-CloudLogEventName {
    param([Parameter(Mandatory = $true)][string]$Message)

    if ($Message.StartsWith('ERROR:', [System.StringComparison]::Ordinal)) { return 'sync_failed' }
    if ($Message.StartsWith('Sync completed:', [System.StringComparison]::Ordinal)) { return 'sync_completed' }
    if ($Message.StartsWith('Skipped:', [System.StringComparison]::Ordinal)) { return 'sync_skipped' }
    if ($Message.StartsWith('Syncing backup folder', [System.StringComparison]::Ordinal)) { return 'sync_started' }
    return 'sync_log'
}

function Write-LocalLogWarning {
    param([Parameter(Mandatory = $true)][string]$Message)

    try {
        $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
        Add-LocalLogLine -Line ('{0} WARN: {1}' -f $timestamp, $Message)
    }
    catch { }
}

function Write-Log {
    param([Parameter(Mandatory = $true)][string]$Message)

    $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
    Add-LocalLogLine -Line ('{0} {1}' -f $timestamp, $Message)

    if ($script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
        $severity = 'INFO'
        if ($Message.StartsWith('ERROR:', [System.StringComparison]::Ordinal)) {
            $severity = 'ERROR'
        }
        [void]$script:CloudLogBuffer.Add([pscustomobject]@{
            Timestamp = $timestamp
            Severity  = $severity
            Event     = (Get-CloudLogEventName -Message $Message)
            Message   = $Message
        })
    }
}

function Get-LogArchiveTarget {
    param(
        [Parameter(Mandatory = $true)][string]$CompanySegment,
        [Parameter(Mandatory = $true)][string]$BackupBucket,
        [Parameter(Mandatory = $true)][string]$BackupCompanyPrefix,
        [AllowEmptyString()][string]$LogBucketUri = ''
    )

    $uri = ([string]$LogBucketUri).Trim().TrimEnd('/')
    if ($uri) {
        if (-not ($uri -match '^gs://([^/]+)(?:/(.*))?$')) {
            return $null
        }
        $folder = ([string]$Matches[2]).Trim('/')
        $prefix = '{0}/_logs' -f $CompanySegment
        if ($folder) {
            $prefix = '{0}/{1}/_logs' -f $folder, $CompanySegment
        }
        return [pscustomobject]@{ Bucket = [string]$Matches[1]; BasePrefix = $prefix }
    }
    return [pscustomobject]@{
        Bucket     = $BackupBucket
        BasePrefix = ('{0}/_logs' -f $BackupCompanyPrefix.TrimEnd('/'))
    }
}

function Send-LogArchive {
    param([Parameter(Mandatory = $true)][object[]]$Entries)

    if (-not $script:LogArchiveBucket -or -not $script:LogArchiveBasePrefix) {
        return
    }
    $lines = New-Object System.Collections.ArrayList
    foreach ($entry in $Entries) {
        [void]$lines.Add(('{0} {1}' -f $entry.Timestamp, $entry.Message))
    }
    $content = ($lines.ToArray() -join [System.Environment]::NewLine) + [System.Environment]::NewLine
    $tempPath = Join-Path ([System.IO.Path]::GetTempPath()) ('tally-backup-log-{0}.log' -f [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tempPath, $content, [System.Text.UTF8Encoding]::new($false))
        $now = $script:CloudRunStartedAt
        if ($null -eq $now) {
            $now = Get-Date
        }
        $objectName = '{0}/{1}/{2}-{3}.log' -f $script:LogArchiveBasePrefix, $now.ToString('yyyy-MM-dd'), $now.ToString('yyyyMMdd-HHmmss'), $PID
        $encodedBucket = [Uri]::EscapeDataString($script:LogArchiveBucket)
        $encodedName = [Uri]::EscapeDataString($objectName)
        $uri = '{0}/b/{1}/o?uploadType=media&name={2}' -f $script:GcsUploadBase, $encodedBucket, $encodedName
        $client = Get-GcsHttpClient
        $attempt = 0
        $forceRefresh = $false
        while ($true) {
            $attempt++
            $token = Get-AuthToken -ForceRefresh:$forceRefresh
            $forceRefresh = $false
            $request = $null
            $content = $null
            $fileStream = $null
            $response = $null
            $errorInfo = $null
            try {
                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$uri)
                [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
                $fileStream = [System.IO.File]::Open($tempPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                $content = [System.Net.Http.StreamContent]::new($fileStream)
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('text/plain; charset=utf-8')
                $content.Headers.ContentLength = [long]$fileStream.Length
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 15
                $statusCode = [int]$response.StatusCode
                if ($statusCode -ge 200 -and $statusCode -lt 300) {
                    return
                }
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
            catch {
                $errorInfo = [pscustomobject]@{
                    StatusCode = 0
                    Message    = $_.Exception.Message
                    RetryAfter = ''
                }
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
                if ($content) { try { $content.Dispose() } catch { } }
                if ($fileStream) { try { $fileStream.Dispose() } catch { } }
                if ($request) { try { $request.Dispose() } catch { } }
            }
            if ($null -eq $errorInfo) {
                $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Log archive upload failed.'; RetryAfter = '' }
            }
            if ($errorInfo.StatusCode -eq 401 -and $attempt -lt 2) {
                $forceRefresh = $true
                continue
            }
            throw ('Log archive upload failed (HTTP {0}): {1}' -f $errorInfo.StatusCode, $errorInfo.Message)
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Send-CloudLogEntries {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectId,
        [Parameter(Mandatory = $true)][object[]]$Entries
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
        if ($machineName) {
            $payload['host'] = $machineName
        }
        if ($script:CloudCompanySegment) {
            $payload['company'] = [string]$script:CloudCompanySegment
        }
        [void]$logEntries.Add([ordered]@{
            severity    = [string]$entry.Severity
            timestamp   = [string]$entry.Timestamp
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
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 10
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                return
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Cloud Logging request failed.'; RetryAfter = '' }
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt 2) {
            $forceRefresh = $true
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt 2) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
            continue
        }
        throw ('Cloud Logging request failed (HTTP {0}): {1}' -f $errorInfo.StatusCode, $errorInfo.Message)
    }
}

function Complete-CloudLogging {
    if ($script:CloudLogFlushed) {
        return
    }
    $script:CloudLogFlushed = $true
    if ($DryRun) {
        return
    }
    $entries = @()
    if ($script:CloudLogBuffer -and $script:CloudLogBuffer.Count -gt 0) {
        $entries = @($script:CloudLogBuffer.ToArray())
    }
    if ($entries.Count -eq 0) {
        return
    }

    if ($script:LogArchiveBucket -and $script:LogArchiveBasePrefix) {
        try {
            Send-LogArchive -Entries $entries
        }
        catch {
            Write-Log ('WARNING: GCS log archive upload failed: {0}' -f $_.Exception.Message)
        }
    }

    if ($script:CloudLoggingProjectId) {
        try {
            $batchSize = 500
            for ($start = 0; $start -lt $entries.Count; $start += $batchSize) {
                $end = [Math]::Min($start + $batchSize - 1, $entries.Count - 1)
                $batch = @($entries[$start..$end])
                Send-CloudLogEntries -ProjectId $script:CloudLoggingProjectId -Entries $batch
            }
        }
        catch {
            Write-Log ('WARNING: Cloud Logging write failed: {0}' -f $_.Exception.Message)
        }
    }
}

function Test-IsVolatileFilePath {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path)

    if (-not $Path) {
        return $false
    }
    $leaf = Split-Path -Leaf $Path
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
            if (Test-IsVolatileFilePath -Path $filePath) {
                continue
            }
            try {
                $fileInfo = [System.IO.FileInfo]::new($filePath)
                $null = $fileInfo.Length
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
                continue
            }
            $stack.Push($dirPath)
        }
    }
    return @($results | Sort-Object FullName)
}

function Get-BackupFingerprint {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.IO.FileInfo[]]$Files,
        [Parameter(Mandatory = $true)][string]$RootPath,
        [switch]$Presorted
    )

    $root = $RootPath.TrimEnd([char[]]@('\', '/'))
    $manifest = New-Object System.Text.StringBuilder
    $orderedFiles = @()
    if ($null -ne $Files) {
        $orderedFiles = $Files
        if (-not $Presorted) {
            $orderedFiles = @($Files | Sort-Object FullName)
        }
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

    if ($RetryAfter -and $RetryAfter.Trim()) {
        $retryAfterText = $RetryAfter.Trim()
        $retryAfterSeconds = 0
        if ([int]::TryParse($retryAfterText, [ref]$retryAfterSeconds) -and $retryAfterSeconds -ge 0) {
            return [int][Math]::Min(60, $retryAfterSeconds)
        }
        $retryAfterDate = [DateTimeOffset]::MinValue
        try {
            if ([DateTimeOffset]::TryParse($retryAfterText, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$retryAfterDate)) {
                $retryAfterDelta = [int][Math]::Ceiling(($retryAfterDate - [DateTimeOffset]::UtcNow).TotalSeconds)
                if ($retryAfterDelta -lt 0) {
                    $retryAfterDelta = 0
                }
                return [int][Math]::Min(60, $retryAfterDelta)
            }
        }
        catch { }
    }
    return [int][Math]::Min(30, [Math]::Pow(2, [Math]::Max(0, $Attempt - 1)))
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
    try {
        if ([System.Net.ServicePointManager]::DefaultConnectionLimit -lt 8) {
            [System.Net.ServicePointManager]::DefaultConnectionLimit = 8
        }
    }
    catch { }
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $script:GcsHttpClient = $client
    return $client
}

function Invoke-HttpClientRequest {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][System.Net.Http.HttpRequestMessage]$Request,
        [int]$TimeoutSec = 120
    )

    $cts = New-Object System.Threading.CancellationTokenSource
    try {
        $cts.CancelAfter([TimeSpan]::FromSeconds([Math]::Max(1, $TimeoutSec)))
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

    $response = Invoke-RestMethod -Method Get -Uri (Get-MetadataServerTokenUri) -Headers @{ 'Metadata-Flavor' = 'Google' } -TimeoutSec $TimeoutSec -ErrorAction Stop
    if ($null -eq $response -or -not $response.PSObject.Properties['access_token'] -or -not $response.access_token) {
        throw 'The metadata server response did not include an access token.'
    }
    return $response
}

function Get-MetadataServerProjectId {
    $metadataHost = Get-MetadataServerHost
    try {
        $value = Invoke-RestMethod -Method Get -Uri ('http://{0}/computeMetadata/v1/project/project-id' -f $metadataHost) -Headers @{ 'Metadata-Flavor' = 'Google' } -TimeoutSec 3 -ErrorAction Stop
        return ([string]$value).Trim()
    }
    catch {
        return ''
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
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Google authentication request failed.'; RetryAfter = '' }
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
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
                    $response = Get-MetadataServerToken -TimeoutSec 30
                    break
                }
                catch {
                    $errorInfo = Get-ApiErrorInfo -ErrorRecord $_
                    if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
                        Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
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
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$JsonBody = '',
        [switch]$AllowNotFound
    )

    $client = Get-GcsHttpClient
    $attempt = 0
    while ($true) {
        $attempt++
        $token = Get-AuthToken
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), [Uri]$Uri)
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            if ($JsonBody) {
                $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
                $content = [System.Net.Http.ByteArrayContent]::new($bodyBytes)
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
                $request.Content = $content
            }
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
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Cloud Storage request failed.'; RetryAfter = '' }
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
            [void](Get-AuthToken -ForceRefresh)
            continue
        }
        if ($AllowNotFound -and $errorInfo.StatusCode -eq 404) {
            return $null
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
                    $errorInfo = [pscustomobject]@{
                        StatusCode = 0
                        Message    = 'The resumable upload session did not return a Location header.'
                        RetryAfter = ''
                    }
                }
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
        catch {
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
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
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Upload session creation failed.'; RetryAfter = '' }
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

function Send-GcsFile {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$ObjectName,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][long]$Length
    )

    $encodedBucket = [Uri]::EscapeDataString($Bucket)
    $encodedName = [Uri]::EscapeDataString($ObjectName)
    $client = Get-GcsHttpClient
    $smallFileThreshold = [long]$script:SmallFileUploadThreshold

    if ($Length -le $smallFileThreshold) {
        # Small files (including empty ones) use a single streamed media upload.
        $mediaUri = '{0}/b/{1}/o?uploadType=media&name={2}' -f $script:GcsUploadBase, $encodedBucket, $encodedName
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
                    $fileStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                    $content = [System.Net.Http.StreamContent]::new($fileStream)
                    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                    $content.Headers.ContentLength = [long]$actualLength
                }
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
                $statusCode = [int]$response.StatusCode
                if ($statusCode -ge 200 -and $statusCode -lt 300) {
                    return
                }
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
            catch {
                $errorInfo = [pscustomobject]@{
                    StatusCode = 0
                    Message    = $_.Exception.Message
                    RetryAfter = ''
                }
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
                if ($content) { try { $content.Dispose() } catch { } }
                if ($fileStream) { try { $fileStream.Dispose() } catch { } }
                if ($request) { try { $request.Dispose() } catch { } }
            }
            if ($null -eq $errorInfo) {
                $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Upload failed with no response.'; RetryAfter = '' }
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
    }

    # Larger files use a resumable session created once and resumed by offset.
    $chunkSize = [long]$script:LargeFileChunkSize
    if ($chunkSize -le 0) {
        $chunkSize = [long](8 * 1024 * 1024)
    }
    $chunkTimeoutSec = [Math]::Max(1, [int]$script:LargeFileChunkTimeoutSec)
    $initUri = '{0}/b/{1}/o?uploadType=resumable' -f $script:GcsUploadBase, $encodedBucket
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
                    return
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
                            $fatalError = [pscustomobject]@{
                                StatusCode = 0
                                Message    = 'The resumable upload did not complete.'
                                RetryAfter = ''
                            }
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
                $errorInfo = [pscustomobject]@{
                    StatusCode = 0
                    Message    = $_.Exception.Message
                    RetryAfter = ''
                }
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
                $fileStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                [void]$fileStream.Seek($rangeStart, [System.IO.SeekOrigin]::Begin)
                $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Put, [Uri]$sessionUri)
                [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
                $content = [System.Net.Http.StreamContent]::new($fileStream)
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
                $content.Headers.ContentLength = [long]$chunkLength
                [void]$content.Headers.TryAddWithoutValidation('Content-Range', ('bytes {0}-{1}/{2}' -f $rangeStart, $rangeEnd, $Length))
                $request.Content = $content
                $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec $chunkTimeoutSec
                $statusCode = [int]$response.StatusCode
                if ($statusCode -ge 200 -and $statusCode -lt 300) {
                    return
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
                                $fatalError = [pscustomobject]@{
                                    StatusCode = 0
                                    Message    = 'The resumable upload did not complete.'
                                    RetryAfter = ''
                                }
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
                $errorInfo = [pscustomobject]@{
                    StatusCode = 0
                    Message    = $_.Exception.Message
                    RetryAfter = ''
                }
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
        $mediaUri = '{0}/b/{1}/o?uploadType=media&name={2}' -f $script:GcsUploadBase, $encodedBucket, $encodedName
        $fileStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $actualLength = [long]$fileStream.Length
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$mediaUri)
        [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token")
        if ($actualLength -le 0) {
            $fileStream.Dispose()
            $fileStream = $null
            $emptyBytes = [byte[]]@()
            $content = [System.Net.Http.ByteArrayContent]::new($emptyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/octet-stream')
            $content.Headers.ContentLength = [long]0
        }
        else {
            $content = [System.Net.Http.StreamContent]::new($fileStream)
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
        if ($request) { try { $request.Dispose() } catch { } }
        if ($content) { try { $content.Dispose() } catch { } }
        if ($fileStream) { try { $fileStream.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $exception.Message; RetryAfter = '' }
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
    try {
        if ($null -eq $Context.Task) {
            if ($null -ne $Context.ErrorInfo) {
                $errorInfo = $Context.ErrorInfo
            }
            else {
                $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Upload failed with no response.'; RetryAfter = '' }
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
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $message; RetryAfter = '' }
        }
        elseif ($Context.Task.IsCanceled) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'The upload request timed out or was canceled.'; RetryAfter = '' }
        }
        else {
            $response = $Context.Task.GetAwaiter().GetResult()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $success = $true
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
    }
    catch {
        $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $_.Exception.Message; RetryAfter = '' }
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
    }
}

function Remove-GcsSmallUploadContext {
    param($Context)

    if ($null -eq $Context) {
        return
    }
    if ($Context.Content) { try { $Context.Content.Dispose() } catch { } }
    if ($Context.FileStream) { try { $Context.FileStream.Dispose() } catch { } }
    if ($Context.Request) { try { $Context.Request.Dispose() } catch { } }
    if ($Context.Cts) { try { $Context.Cts.Dispose() } catch { } }
}

function ConvertTo-PowerShellSingleQuotedLiteral {
    param([AllowEmptyString()][string]$Value)

    if ($null -eq $Value) {
        $Value = ''
    }
    return ("'{0}'" -f $Value.Replace("'", "''"))
}

function New-GcsLargeUploadEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)]$Item
    )

    $client = Get-GcsHttpClient
    $functionNames = @(
        'Get-GcsHttpClient',
        'Invoke-HttpClientRequest',
        'Get-HttpResponseErrorInfo',
        'Read-HttpResponseText',
        'Get-ResponseHeaderValue',
        'Get-ApiErrorInfo',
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
        'Initialize-LogFile',
        'Add-LocalLogLine',
        'Write-LocalLogWarning',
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
            [void]$builder.AppendLine($definitionText)
        }
        else {
            [void]$builder.AppendLine(('function {0} {{' -f $name))
            [void]$builder.AppendLine($definitionText)
            [void]$builder.AppendLine('}')
        }
        [void]$builder.AppendLine()
    }
    $lengthText = ([long]$Item.Length).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    $callStatement = 'Send-GcsFile -Bucket {0} -ObjectName {1} -FilePath {2} -Length {3}' -f `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Bucket), `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Item.ObjectName), `
        (ConvertTo-PowerShellSingleQuotedLiteral -Value $Item.FilePath), `
        $lengthText
    [void]$builder.AppendLine($callStatement)

    $runspace = $null
    $powerShell = $null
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
        $state.SetVariable('Credential', $script:Credential)
        $state.SetVariable('GcsHttpClient', $client)
        $state.SetVariable('AccessToken', [string]$script:AccessToken)
        $state.SetVariable('AccessTokenRefreshAt', $script:AccessTokenRefreshAt)
        $state.SetVariable('LogPath', $script:LogPath)
        $state.SetVariable('LogInitializedPath', $script:LogInitializedPath)
        $state.SetVariable('LogMaxBytes', [long]$script:LogMaxBytes)
        $powerShell = [System.Management.Automation.PowerShell]::Create()
        $powerShell.Runspace = $runspace
        [void]$powerShell.AddScript($builder.ToString())
        $asyncResult = $powerShell.BeginInvoke()
        return [pscustomobject]@{
            Item        = $Item
            PowerShell  = $powerShell
            Runspace    = $runspace
            AsyncResult = $asyncResult
        }
    }
    catch {
        if ($powerShell) { try { $powerShell.Dispose() } catch { } }
        if ($runspace) {
            try { $runspace.Close() } catch { }
            try { $runspace.Dispose() } catch { }
        }
        throw
    }
}

function Close-GcsLargeUploadEntry {
    param($Entry)

    if ($null -eq $Entry) {
        return
    }
    if ($Entry.PowerShell) { try { $Entry.PowerShell.Dispose() } catch { } }
    if ($Entry.Runspace) {
        try { $Entry.Runspace.Close() } catch { }
        try { $Entry.Runspace.Dispose() } catch { }
    }
}

function Send-GcsUploadBatch {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)]$Entries,
        [Parameter(Mandatory = $true)][string]$SnapshotLeaf
    )

    $client = Get-GcsHttpClient
    $smallThreshold = [long]$script:SmallFileUploadThreshold
    $concurrency = [Math]::Max(1, [int]$script:UploadConcurrency)
    $smallItems = New-Object System.Collections.Generic.List[object]
    $largeItems = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $Entries) {
        $objectName = '{0}/{1}/{2}' -f $entry.FolderPath, $SnapshotLeaf, $entry.FileName
        $item = [pscustomobject]@{
            ObjectName = $objectName
            FilePath   = $entry.File.FullName
            Length     = [long]$entry.File.Length
        }
        if ($item.Length -le $smallThreshold) {
            [void]$smallItems.Add($item)
        }
        else {
            [void]$largeItems.Add($item)
        }
    }

    $uploadedCount = 0
    if ($smallItems.Count -gt 0) {
        $pending = New-Object System.Collections.Generic.List[object]
        foreach ($item in $smallItems) {
            [void]$pending.Add([pscustomobject]@{ Item = $item; Attempt = 0; ReadyAt = [DateTime]::UtcNow })
        }
        $inFlight = New-Object System.Collections.Generic.List[object]
        $currentToken = Get-AuthToken
        $tokenRefreshNeeded = $false
        $fatalMessage = ''

        try {
            while ($pending.Count -gt 0 -or $inFlight.Count -gt 0) {
                for ($index = $inFlight.Count - 1; $index -ge 0; $index--) {
                    $context = $inFlight[$index]
                    if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                        continue
                    }
                    $inFlight.RemoveAt($index)
                    $outcome = Complete-GcsSmallUploadContext -Context $context
                    if ($outcome.Success) {
                        $uploadedCount++
                        continue
                    }
                    $errorInfo = $outcome.ErrorInfo
                    if ($null -eq $errorInfo) {
                        $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Upload failed with no response.'; RetryAfter = '' }
                    }
                    if ($errorInfo.PSObject.Properties['FatalMessage'] -and $errorInfo.FatalMessage) {
                        $fatalMessage = [string]$errorInfo.FatalMessage
                        break
                    }
                    if ($errorInfo.StatusCode -eq 401) {
                        if ($context.Item.Attempt -lt $script:MaxAttempts) {
                            $context.Item.ReadyAt = [DateTime]::UtcNow
                            [void]$pending.Add($context.Item)
                            $tokenRefreshNeeded = $true
                            continue
                        }
                        $fatalMessage = ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $context.Item.Item.ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
                        break
                    }
                    if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $context.Item.Attempt -lt $script:MaxAttempts) {
                        $delaySeconds = Get-RetryDelaySeconds -Attempt $context.Item.Attempt -RetryAfter $errorInfo.RetryAfter
                        $context.Item.ReadyAt = [DateTime]::UtcNow.AddSeconds($delaySeconds)
                        [void]$pending.Add($context.Item)
                        continue
                    }
                    $fatalMessage = ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $context.Item.Item.ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
                    break
                }
                if ($fatalMessage) {
                    break
                }

                if ($tokenRefreshNeeded -and $inFlight.Count -eq 0) {
                    try {
                        [void](Get-AuthToken -ForceRefresh)
                        $currentToken = Get-AuthToken
                        $tokenRefreshNeeded = $false
                    }
                    catch {
                        $fatalMessage = 'Google authentication failed: ' + $_.Exception.Message
                        break
                    }
                }

                if (-not $tokenRefreshNeeded) {
                    while ($inFlight.Count -lt $concurrency) {
                        $now = [DateTime]::UtcNow
                        $readyIndex = -1
                        for ($pendingIndex = 0; $pendingIndex -lt $pending.Count; $pendingIndex++) {
                            if ($pending[$pendingIndex].ReadyAt -le $now) {
                                $readyIndex = $pendingIndex
                                break
                            }
                        }
                        if ($readyIndex -lt 0) {
                            break
                        }
                        $workItem = $pending[$readyIndex]
                        $pending.RemoveAt($readyIndex)
                        $workItem.Attempt++
                        $context = New-GcsSmallUploadContext -Client $client -Bucket $Bucket -ObjectName $workItem.Item.ObjectName -FilePath $workItem.Item.FilePath -Token $currentToken -TimeoutSec 120
                        $context | Add-Member -NotePropertyName Item -NotePropertyValue $workItem
                        [void]$inFlight.Add($context)
                    }
                    if ($fatalMessage) {
                        break
                    }
                }

                if ($inFlight.Count -eq 0 -and $pending.Count -gt 0) {
                    $earliest = [DateTime]::MaxValue
                    foreach ($pendingItem in $pending) {
                        if ($pendingItem.ReadyAt -lt $earliest) {
                            $earliest = $pendingItem.ReadyAt
                        }
                    }
                    $waitMs = [int][Math]::Ceiling(($earliest - [DateTime]::UtcNow).TotalMilliseconds)
                    if ($waitMs -lt 10) {
                        $waitMs = 10
                    }
                    if ($waitMs -gt 1000) {
                        $waitMs = 1000
                    }
                    Start-Sleep -Milliseconds $waitMs
                    continue
                }
                if ($inFlight.Count -gt 0) {
                    $pendingTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
                    foreach ($context in $inFlight) {
                        if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                            [void]$pendingTasks.Add($context.Task)
                        }
                    }
                    if ($pendingTasks.Count -gt 0) {
                        $waitMs = 250
                        if (-not $tokenRefreshNeeded -and $inFlight.Count -lt $concurrency -and $pending.Count -gt 0) {
                            $now = [DateTime]::UtcNow
                            foreach ($pendingItem in $pending) {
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
                        try {
                            [void][System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$pendingTasks.ToArray(), [int]$waitMs)
                        }
                        catch {
                            Start-Sleep -Milliseconds $waitMs
                        }
                    }
                    else {
                        Start-Sleep -Milliseconds 10
                    }
                    continue
                }
            }

            if ($fatalMessage) {
                throw $fatalMessage
            }
        }
        finally {
            if ($inFlight.Count -gt 0) {
                foreach ($context in $inFlight) {
                    try {
                        if ($context.Cts) { $context.Cts.Cancel() }
                    }
                    catch { }
                }
                $deadline = [DateTime]::UtcNow.AddSeconds(10)
                while ([DateTime]::UtcNow -lt $deadline) {
                    $cleanupTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
                    foreach ($context in $inFlight) {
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
                foreach ($context in $inFlight) {
                    if ($null -eq $context.Task -or $context.Task.IsCompleted) {
                        try {
                            [void](Complete-GcsSmallUploadContext -Context $context)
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
                $inFlight.Clear()
            }
        }
    }

    if ($largeItems.Count -gt 0) {
        $largeConcurrency = [Math]::Max(1, [int]$script:LargeFileUploadConcurrency)
        # Ensure the shared token cache is populated before parallel uploads start.
        [void](Get-AuthToken)
        $nextLargeIndex = 0
        $activeLarge = New-Object System.Collections.Generic.List[object]
        $fatalLargeMessage = ''
        try {
            while ($nextLargeIndex -lt $largeItems.Count -or $activeLarge.Count -gt 0) {
                while (-not $fatalLargeMessage -and $activeLarge.Count -lt $largeConcurrency -and $nextLargeIndex -lt $largeItems.Count) {
                    $item = $largeItems[$nextLargeIndex]
                    $nextLargeIndex++
                    try {
                        $entry = New-GcsLargeUploadEntry -Bucket $Bucket -Item $item
                        [void]$activeLarge.Add($entry)
                    }
                    catch {
                        $fatalLargeMessage = ('Upload of ''{0}'' failed: {1}' -f $item.ObjectName, $_.Exception.Message)
                        break
                    }
                }
                if ($fatalLargeMessage) {
                    break
                }
                if ($activeLarge.Count -eq 0) {
                    break
                }
                $waitHandles = New-Object System.Collections.Generic.List[System.Threading.WaitHandle]
                foreach ($entry in $activeLarge) {
                    if ($null -ne $entry.AsyncResult) {
                        [void]$waitHandles.Add($entry.AsyncResult.AsyncWaitHandle)
                    }
                }
                if ($waitHandles.Count -eq 0) {
                    break
                }
                [void][System.Threading.WaitHandle]::WaitAny($waitHandles.ToArray(), 250)
                for ($index = $activeLarge.Count - 1; $index -ge 0; $index--) {
                    $entry = $activeLarge[$index]
                    if ($null -ne $entry.AsyncResult -and -not $entry.AsyncResult.IsCompleted) {
                        continue
                    }
                    $activeLarge.RemoveAt($index)
                    $entryFailure = ''
                    try {
                        [void]$entry.PowerShell.EndInvoke($entry.AsyncResult)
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
                        if (-not $fatalLargeMessage) {
                            $fatalLargeMessage = $entryFailure
                        }
                    }
                    else {
                        $uploadedCount++
                    }
                }
                if ($fatalLargeMessage) {
                    break
                }
            }
            if ($fatalLargeMessage) {
                throw $fatalLargeMessage
            }
        }
        finally {
            foreach ($entry in $activeLarge) {
                try { if ($entry.PowerShell) { $entry.PowerShell.Stop() } } catch { }
                Close-GcsLargeUploadEntry -Entry $entry
            }
            $activeLarge.Clear()
        }
    }
    return $uploadedCount
}

function New-GcsDeleteContext {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$Token,
        [int]$TimeoutSec = 120
    )

    $request = $null
    $cts = $null
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Delete, [Uri]$Uri)
        [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token")
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([TimeSpan]::FromSeconds([Math]::Max(1, $TimeoutSec)))
        $task = $Client.SendAsync($request, $cts.Token)
        return [pscustomobject]@{
            Task      = $task
            Request   = $request
            Cts       = $cts
            ErrorInfo = $null
        }
    }
    catch {
        if ($request) { try { $request.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $_.Exception.Message; RetryAfter = '' }
        return [pscustomobject]@{
            Task      = $null
            Request   = $null
            Cts       = $null
            ErrorInfo = $errorInfo
        }
    }
}

function Complete-GcsDeleteContext {
    param([Parameter(Mandatory = $true)]$Context)

    $statusCode = 0
    $errorInfo = $null
    $response = $null
    try {
        if ($null -eq $Context.Task) {
            if ($null -ne $Context.ErrorInfo) {
                $errorInfo = $Context.ErrorInfo
            }
            else {
                $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Delete request failed.'; RetryAfter = '' }
            }
        }
        elseif ($Context.Task.IsFaulted) {
            $message = 'Delete request failed.'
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
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $message; RetryAfter = '' }
        }
        elseif ($Context.Task.IsCanceled) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'The delete request timed out or was canceled.'; RetryAfter = '' }
        }
        else {
            $response = $Context.Task.GetAwaiter().GetResult()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $errorInfo = $null
            }
            elseif ($statusCode -eq 404) {
                $errorInfo = $null
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
    }
    catch {
        $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = $_.Exception.Message; RetryAfter = '' }
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($Context.Request) { try { $Context.Request.Dispose() } catch { } }
        if ($Context.Cts) { try { $Context.Cts.Dispose() } catch { } }
    }
    return $errorInfo
}

function Remove-GcsSnapshotPageObjects {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$JsonBase,
        [AllowEmptyCollection()][string[]]$ObjectNames = @()
    )

    if ($null -eq $ObjectNames -or $ObjectNames.Count -eq 0) {
        return $true
    }
    $encodedBucket = [Uri]::EscapeDataString($Bucket)
    $concurrency = [Math]::Max(1, [int]$script:SnapshotDeleteConcurrency)
    $pending = New-Object System.Collections.Generic.List[object]
    foreach ($objectName in $ObjectNames) {
        $deleteUri = '{0}/b/{1}/o/{2}' -f $JsonBase, $encodedBucket, [Uri]::EscapeDataString($objectName)
        [void]$pending.Add([pscustomobject]@{
            ObjectName = $objectName
            Uri        = $deleteUri
            Attempt    = 0
            ReadyAt    = [DateTime]::UtcNow
        })
    }
    $inFlight = New-Object System.Collections.Generic.List[object]
    $allRemoved = $true
    $currentToken = Get-AuthToken
    $tokenRefreshNeeded = $false
    try {
        while ($pending.Count -gt 0 -or $inFlight.Count -gt 0) {
            for ($index = $inFlight.Count - 1; $index -ge 0; $index--) {
                $context = $inFlight[$index]
                if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                    continue
                }
                $inFlight.RemoveAt($index)
                $errorInfo = Complete-GcsDeleteContext -Context $context
                if ($null -eq $errorInfo) {
                    continue
                }
                $item = $context.Item
                if ($errorInfo.StatusCode -eq 401 -and $item.Attempt -lt $script:MaxAttempts) {
                    $item.ReadyAt = [DateTime]::UtcNow
                    [void]$pending.Add($item)
                    $tokenRefreshNeeded = $true
                    continue
                }
                if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $item.Attempt -lt $script:MaxAttempts) {
                    $delaySeconds = Get-RetryDelaySeconds -Attempt $item.Attempt -RetryAfter $errorInfo.RetryAfter
                    $item.ReadyAt = [DateTime]::UtcNow.AddSeconds($delaySeconds)
                    [void]$pending.Add($item)
                    continue
                }
                # Missing delete permission or any other error leaves cleanup incomplete.
                $allRemoved = $false
            }

            if ($tokenRefreshNeeded -and $inFlight.Count -eq 0) {
                try {
                    [void](Get-AuthToken -ForceRefresh)
                    $currentToken = Get-AuthToken
                    $tokenRefreshNeeded = $false
                }
                catch {
                    $allRemoved = $false
                    break
                }
            }

            if (-not $tokenRefreshNeeded) {
                while ($inFlight.Count -lt $concurrency) {
                    $now = [DateTime]::UtcNow
                    $readyIndex = -1
                    for ($pendingIndex = 0; $pendingIndex -lt $pending.Count; $pendingIndex++) {
                        if ($pending[$pendingIndex].ReadyAt -le $now) {
                            $readyIndex = $pendingIndex
                            break
                        }
                    }
                    if ($readyIndex -lt 0) {
                        break
                    }
                    $workItem = $pending[$readyIndex]
                    $pending.RemoveAt($readyIndex)
                    $workItem.Attempt++
                    $context = New-GcsDeleteContext -Client $Client -Uri $workItem.Uri -Token $currentToken
                    $context | Add-Member -NotePropertyName Item -NotePropertyValue $workItem
                    [void]$inFlight.Add($context)
                }
            }

            if ($inFlight.Count -eq 0) {
                if ($pending.Count -eq 0) {
                    break
                }
                if ($tokenRefreshNeeded) {
                    break
                }
                $earliest = [DateTime]::MaxValue
                foreach ($pendingItem in $pending) {
                    if ($pendingItem.ReadyAt -lt $earliest) {
                        $earliest = $pendingItem.ReadyAt
                    }
                }
                $waitMs = [int][Math]::Ceiling(($earliest - [DateTime]::UtcNow).TotalMilliseconds)
                if ($waitMs -lt 10) {
                    $waitMs = 10
                }
                if ($waitMs -gt 1000) {
                    $waitMs = 1000
                }
                Start-Sleep -Milliseconds $waitMs
                continue
            }

            $deleteTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
            foreach ($context in $inFlight) {
                if ($null -ne $context.Task -and -not $context.Task.IsCompleted) {
                    [void]$deleteTasks.Add($context.Task)
                }
            }
            if ($deleteTasks.Count -gt 0) {
                try {
                    [void][System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$deleteTasks.ToArray(), [int]250)
                }
                catch {
                    Start-Sleep -Milliseconds 50
                }
            }
        }
    }
    finally {
        if ($inFlight.Count -gt 0) {
            foreach ($context in $inFlight) {
                try {
                    if ($context.Cts) { $context.Cts.Cancel() }
                }
                catch { }
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while ([DateTime]::UtcNow -lt $deadline) {
                $cleanupTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
                foreach ($context in $inFlight) {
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
            foreach ($context in $inFlight) {
                if ($null -eq $context.Task -or $context.Task.IsCompleted) {
                    try { [void](Complete-GcsDeleteContext -Context $context) } catch { }
                }
                else {
                    $resources = New-Object System.Collections.Generic.List[System.IDisposable]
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
                        Write-LocalLogWarning 'Could not register deferred snapshot delete cleanup; resources will be left for GC.'
                    }
                }
            }
            $inFlight.Clear()
        }
    }
    return $allRemoved
}

function Remove-GcsSnapshotObjects {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$SnapshotPrefix,
        [Parameter(Mandatory = $true)][string]$JsonBase
    )

    $prefix = $SnapshotPrefix.TrimEnd('/')
    if (-not $prefix) {
        return $false
    }
    $client = Get-GcsHttpClient
    $prefixWithSlash = $prefix + '/'
    $encodedBucket = [Uri]::EscapeDataString($Bucket)
    $allRemoved = $true
    $pageToken = ''
    $pageCount = 0
    do {
        $pageCount++
        if ($pageCount -gt 1000) {
            return $false
        }
        $query = 'prefix={0}' -f [Uri]::EscapeDataString($prefixWithSlash)
        if ($pageToken) {
            $query += '&pageToken={0}' -f [Uri]::EscapeDataString($pageToken)
        }
        $listUri = '{0}/b/{1}/o?{2}' -f $JsonBase, $encodedBucket, $query
        $listing = Invoke-GcsJsonRequest -Method Get -Uri $listUri -AllowNotFound
        if ($null -eq $listing) {
            return $allRemoved
        }
        $pageObjectNames = New-Object System.Collections.Generic.List[string]
        if ($listing.PSObject.Properties['items'] -and $null -ne $listing.items) {
            foreach ($item in @($listing.items)) {
                $objectName = ''
                if ($item.PSObject.Properties['name'] -and $item.name) {
                    $objectName = [string]$item.name
                }
                if (-not $objectName) {
                    continue
                }
                if (-not $objectName.StartsWith($prefixWithSlash, [System.StringComparison]::Ordinal)) {
                    continue
                }
                [void]$pageObjectNames.Add($objectName)
            }
        }
        if ($pageObjectNames.Count -gt 0) {
            $pageRemoved = Remove-GcsSnapshotPageObjects -Client $client -Bucket $Bucket -JsonBase $JsonBase -ObjectNames $pageObjectNames.ToArray()
            if (-not $pageRemoved) {
                $allRemoved = $false
            }
        }
        $pageToken = ''
        if ($listing.PSObject.Properties['nextPageToken'] -and $listing.nextPageToken) {
            $pageToken = [string]$listing.nextPageToken
        }
    } while ($pageToken)
    return $allRemoved
}

function Send-GcsFailureMarker {
    param(
        [Parameter(Mandatory = $true)][string]$Bucket,
        [Parameter(Mandatory = $true)][string]$SnapshotPrefix,
        [Parameter(Mandatory = $true)][string]$ErrorMessage,
        [int]$ExpectedFileCount = 0
    )

    $prefix = $SnapshotPrefix.TrimEnd('/')
    if (-not $prefix) {
        return
    }
    $payload = [ordered]@{
        TimestampUtc      = [DateTime]::UtcNow.ToString('o')
        Error             = [string]$ErrorMessage
        ExpectedFileCount = [int]$ExpectedFileCount
        SnapshotPrefix    = $prefix
    } | ConvertTo-Json
    $tempPath = Join-Path ([System.IO.Path]::GetTempPath()) ("tally-backup-failed-{0}.json" -f [guid]::NewGuid().ToString('N'))
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tempPath, $payload, $utf8NoBom)
        $markerLength = [long](Get-Item -LiteralPath $tempPath).Length
        Send-GcsFile -Bucket $Bucket -ObjectName ("{0}/_FAILED.json" -f $prefix) -FilePath $tempPath -Length $markerLength
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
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

function Add-SettingsRow {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Forms.TableLayoutPanel]$Layout,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control,
        [string]$LabelText = ''
    )

    $row = $Layout.RowCount
    $Layout.RowCount = $row + 1
    [void]$Layout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    if ($LabelText) {
        $label = New-Object System.Windows.Forms.Label
        $label.Text = $LabelText
        $label.AutoSize = $true
        $label.Margin = [System.Windows.Forms.Padding]::new(0, 6, 10, 3)
        [void]$Layout.Controls.Add($label, 0, $row)
        [void]$Layout.Controls.Add($Control, 1, $row)
    }
    else {
        [void]$Layout.Controls.Add($Control, 0, $row)
        $Layout.SetColumnSpan($Control, 2)
    }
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
        $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
        if ($isHc) {
            $borderColor = [System.Drawing.SystemColors]::ControlDark
        }
        else {
            $borderColor = [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0')
        }
        $pen = [System.Drawing.Pen]::new($borderColor)
        try {
            $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width - 1, $sender.Height - 1)
        }
        finally {
            $pen.Dispose()
        }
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

function New-CompactField {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$LabelText,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control
    )

    $field = New-Object System.Windows.Forms.TableLayoutPanel
    $field.Dock = [System.Windows.Forms.DockStyle]::Fill
    $field.AutoSize = $true
    $field.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $field.ColumnCount = 1
    $field.RowCount = 2
    $field.BackColor = $Palette.Card
    $field.TabStop = $false
    [void]$field.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$field.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$field.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $LabelText
    $label.AutoSize = $true
    $label.ForeColor = $Palette.Text
    $label.BackColor = $Palette.Card
    $label.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 4)
    $label.UseMnemonic = $false

    $Control.Anchor = [System.Windows.Forms.AnchorStyles]::Left
    $Control.Margin = [System.Windows.Forms.Padding]::new(0)
    [void]$field.Controls.Add($label, 0, 0)
    [void]$field.Controls.Add($Control, 0, 1)
    return $field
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
        }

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
        $form.ClientSize = [System.Drawing.Size]::new(680, 820)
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
                $targetWidth = [Math]::Min($sender.Width, $maxWidth)
                $targetHeight = [Math]::Min($sender.Height, $maxHeight)
                if ($targetWidth -ne $sender.Width -or $targetHeight -ne $sender.Height) {
                    $sender.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                    $sender.Width = $targetWidth
                    $sender.Height = $targetHeight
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
                    $fallbackEntry = New-TrayIcon -State 'idle' -Color ([System.Drawing.ColorTranslator]::FromHtml('#2563EB'))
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
            $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
            if ($isHc) {
                $lineColor = [System.Drawing.SystemColors]::ControlDark
            }
            else {
                $lineColor = [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0')
            }
            $pen = [System.Drawing.Pen]::new($lineColor)
            try {
                $e.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
            }
            finally {
                $pen.Dispose()
            }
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
        $lblFooterHint.Text = 'Settings are saved on this PC.'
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

        $saveText = 'Save settings'
        if ($FirstRun) {
            $saveText = 'Finish setup'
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

        $sourcePanel = New-Object System.Windows.Forms.TableLayoutPanel
        $sourcePanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $sourcePanel.AutoSize = $true
        $sourcePanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $sourcePanel.ColumnCount = 2
        $sourcePanel.RowCount = 1
        $sourcePanel.BackColor = $palette.Card
        $sourcePanel.Margin = [System.Windows.Forms.Padding]::new(0)
        $sourcePanel.TabStop = $false
        [void]$sourcePanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$sourcePanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$sourcePanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$sourcePanel.Controls.Add($txtSource, 0, 0)
        [void]$sourcePanel.Controls.Add($btnBrowse, 1, 0)

        $rowSource = New-FieldRow -Palette $palette -LabelText 'Backup folder' -Control $sourcePanel
        $rowSource.TabIndex = 1
        Add-CardRow -Card $cardBackup -Control $rowSource

        $txtBucket = New-SettingsTextBox -Palette $palette -Text ([string]$Config.BucketUri) -Font $inputFont
        $txtBucket.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtBucket.AccessibleName = 'Cloud Storage bucket URI'
        $txtBucket.TabIndex = 0
        $ui.TxtBucket = $txtBucket

        $lblBucketHint = New-Object System.Windows.Forms.Label
        $lblBucketHint.Text = 'The backup folder name is used as the company folder in the bucket.'
        $lblBucketHint.AutoSize = $true
        $lblBucketHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblBucketHint.Font = $hintFont
        $lblBucketHint.ForeColor = $palette.Muted
        $lblBucketHint.BackColor = $palette.Card
        $lblBucketHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblBucketHint.UseMnemonic = $false

        $bucketStack = New-Object System.Windows.Forms.TableLayoutPanel
        $bucketStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $bucketStack.AutoSize = $true
        $bucketStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $bucketStack.ColumnCount = 1
        $bucketStack.RowCount = 2
        $bucketStack.BackColor = $palette.Card
        $bucketStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $bucketStack.TabStop = $false
        [void]$bucketStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$bucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$bucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$bucketStack.Controls.Add($txtBucket, 0, 0)
        [void]$bucketStack.Controls.Add($lblBucketHint, 0, 1)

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
            $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
            if ($isHc) {
                $barColor = [System.Drawing.SystemColors]::Highlight
            }
            else {
                $barColor = [System.Drawing.ColorTranslator]::FromHtml('#2563EB')
            }
            $brush = [System.Drawing.SolidBrush]::new($barColor)
            try {
                $e.Graphics.FillRectangle($brush, 0, 0, 4, $sender.Height)
            }
            finally {
                $brush.Dispose()
            }
        })

        $lblDestination = New-Object System.Windows.Forms.Label
        $lblDestination.AutoSize = $true
        $lblDestination.MaximumSize = [System.Drawing.Size]::new(520, 0)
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

        $serviceAccountPanel = New-Object System.Windows.Forms.TableLayoutPanel
        $serviceAccountPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $serviceAccountPanel.AutoSize = $true
        $serviceAccountPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $serviceAccountPanel.ColumnCount = 2
        $serviceAccountPanel.RowCount = 1
        $serviceAccountPanel.BackColor = $palette.Card
        $serviceAccountPanel.Margin = [System.Windows.Forms.Padding]::new(0)
        $serviceAccountPanel.TabStop = $false
        [void]$serviceAccountPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$serviceAccountPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$serviceAccountPanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$serviceAccountPanel.Controls.Add($txtServiceAccount, 0, 0)
        [void]$serviceAccountPanel.Controls.Add($btnBrowseServiceAccount, 1, 0)

        $lblServiceAccountHint = New-Object System.Windows.Forms.Label
        $lblServiceAccountHint.Text = 'Optional. Service account key or gcloud ADC file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server.'
        $lblServiceAccountHint.AutoSize = $true
        $lblServiceAccountHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblServiceAccountHint.Font = $hintFont
        $lblServiceAccountHint.ForeColor = $palette.Muted
        $lblServiceAccountHint.BackColor = $palette.Card
        $lblServiceAccountHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblServiceAccountHint.UseMnemonic = $false

        $credentialsStack = New-Object System.Windows.Forms.TableLayoutPanel
        $credentialsStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $credentialsStack.AutoSize = $true
        $credentialsStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $credentialsStack.ColumnCount = 1
        $credentialsStack.RowCount = 2
        $credentialsStack.BackColor = $palette.Card
        $credentialsStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $credentialsStack.TabStop = $false
        [void]$credentialsStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$credentialsStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$credentialsStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$credentialsStack.Controls.Add($serviceAccountPanel, 0, 0)
        [void]$credentialsStack.Controls.Add($lblServiceAccountHint, 0, 1)

        $rowCredentials = New-FieldRow -Palette $palette -LabelText 'Google Cloud credentials JSON' -Control $credentialsStack
        $rowCredentials.Margin = [System.Windows.Forms.Padding]::new(0)
        $rowCredentials.TabIndex = 4
        Add-CardRow -Card $cardBackup -Control $rowCredentials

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

        $chkStartup = New-Object System.Windows.Forms.CheckBox
        $chkStartup.Text = 'Start Tally Backup automatically when I sign in to Windows'
        $chkStartup.AutoSize = $true
        $chkStartup.Checked = [bool]$Config.StartWithWindows
        $chkStartup.ForeColor = $palette.Text
        $chkStartup.BackColor = $palette.Card
        $chkStartup.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 6)
        $chkStartup.UseMnemonic = $false
        $chkStartup.AccessibleName = 'Start Tally Backup automatically when signing in to Windows'
        $chkStartup.TabIndex = 3
        $ui.ChkStartup = $chkStartup
        Add-CardRow -Card $cardSchedule -Control $chkStartup

        $chkRunNow = New-Object System.Windows.Forms.CheckBox
        $chkRunNow.Text = 'Run a backup immediately after saving'
        $chkRunNow.AutoSize = $true
        $chkRunNow.Checked = [bool]$FirstRun
        $chkRunNow.ForeColor = $palette.Text
        $chkRunNow.BackColor = $palette.Card
        $chkRunNow.Margin = [System.Windows.Forms.Padding]::new(0, 4, 0, 0)
        $chkRunNow.UseMnemonic = $false
        $chkRunNow.AccessibleName = 'Run a backup immediately after saving'
        $chkRunNow.TabIndex = 4
        $ui.ChkRunNow = $chkRunNow
        Add-CardRow -Card $cardSchedule -Control $chkRunNow

        Add-CardRow -Card $bodyLayout -Control $cardSchedule

        # Notifications section card.
        $cardNotifications = New-SettingsCard -Palette $palette -Title 'Notifications' -TitleFont $sectionFont
        $cardNotifications.TabIndex = 2

        $chkNotify = New-Object System.Windows.Forms.CheckBox
        $chkNotify.Text = 'Show a desktop notification when a backup fails'
        $chkNotify.AutoSize = $true
        $chkNotify.Checked = [bool]$Config.ShowNotifications
        $chkNotify.ForeColor = $palette.Text
        $chkNotify.BackColor = $palette.Card
        $chkNotify.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 0)
        $chkNotify.UseMnemonic = $false
        $chkNotify.AccessibleName = 'Show a desktop notification when a backup fails'
        $chkNotify.TabIndex = 0
        $ui.ChkNotify = $chkNotify

        $lblNotifyHint = New-Object System.Windows.Forms.Label
        $lblNotifyHint.Text = 'Alerts are shown only for failures. Successful backups update the tray icon silently, and clicking an alert opens the log.'
        $lblNotifyHint.AutoSize = $true
        $lblNotifyHint.MaximumSize = [System.Drawing.Size]::new(520, 0)
        $lblNotifyHint.Font = $hintFont
        $lblNotifyHint.ForeColor = $palette.Muted
        $lblNotifyHint.BackColor = $palette.Card
        $lblNotifyHint.Margin = [System.Windows.Forms.Padding]::new(0, 6, 0, 0)
        $lblNotifyHint.UseMnemonic = $false

        $notifyStack = New-Object System.Windows.Forms.TableLayoutPanel
        $notifyStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $notifyStack.AutoSize = $true
        $notifyStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $notifyStack.ColumnCount = 1
        $notifyStack.RowCount = 2
        $notifyStack.BackColor = $palette.Card
        $notifyStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $notifyStack.TabStop = $false
        [void]$notifyStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$notifyStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$notifyStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$notifyStack.Controls.Add($chkNotify, 0, 0)
        [void]$notifyStack.Controls.Add($lblNotifyHint, 0, 1)

        Add-CardRow -Card $cardNotifications -Control $notifyStack
        Add-CardRow -Card $bodyLayout -Control $cardNotifications

        # Cloud logging section card.
        $cardCloudLogging = New-SettingsCard -Palette $palette -Title 'Cloud logging' -TitleFont $sectionFont
        $cardCloudLogging.TabIndex = 3

        $chkCloudLogging = New-Object System.Windows.Forms.CheckBox
        $chkCloudLogging.Text = 'Send sync logs to Google Cloud Logging'
        $chkCloudLogging.AutoSize = $true
        $chkCloudLogging.Checked = [bool]$Config.CloudLoggingEnabled
        $chkCloudLogging.ForeColor = $palette.Text
        $chkCloudLogging.BackColor = $palette.Card
        $chkCloudLogging.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 6)
        $chkCloudLogging.UseMnemonic = $false
        $chkCloudLogging.AccessibleName = 'Send sync logs to Google Cloud Logging'
        $chkCloudLogging.TabIndex = 1
        $ui.ChkCloudLogging = $chkCloudLogging
        Add-CardRow -Card $cardCloudLogging -Control $chkCloudLogging

        $txtGcpProjectId = New-SettingsTextBox -Palette $palette -Text ([string]$Config.GcpProjectId) -Font $inputFont
        $txtGcpProjectId.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtGcpProjectId.AccessibleName = 'Google Cloud project ID for Cloud Logging'
        $txtGcpProjectId.TabIndex = 0
        $ui.TxtGcpProjectId = $txtGcpProjectId

        $lblGcpProjectIdHint = New-Object System.Windows.Forms.Label
        $lblGcpProjectIdHint.Text = 'Optional. Read from the service account key when blank. Required for Cloud Logging with ADC unless quota_project_id is set.'
        $lblGcpProjectIdHint.AutoSize = $true
        $lblGcpProjectIdHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblGcpProjectIdHint.Font = $hintFont
        $lblGcpProjectIdHint.ForeColor = $palette.Muted
        $lblGcpProjectIdHint.BackColor = $palette.Card
        $lblGcpProjectIdHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblGcpProjectIdHint.UseMnemonic = $false

        $projectIdStack = New-Object System.Windows.Forms.TableLayoutPanel
        $projectIdStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $projectIdStack.AutoSize = $true
        $projectIdStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $projectIdStack.ColumnCount = 1
        $projectIdStack.RowCount = 2
        $projectIdStack.BackColor = $palette.Card
        $projectIdStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $projectIdStack.TabStop = $false
        [void]$projectIdStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$projectIdStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$projectIdStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$projectIdStack.Controls.Add($txtGcpProjectId, 0, 0)
        [void]$projectIdStack.Controls.Add($lblGcpProjectIdHint, 0, 1)

        $rowGcpProjectId = New-FieldRow -Palette $palette -LabelText 'GCP project ID' -Control $projectIdStack
        $rowGcpProjectId.TabIndex = 2
        Add-CardRow -Card $cardCloudLogging -Control $rowGcpProjectId

        $chkLogArchive = New-Object System.Windows.Forms.CheckBox
        $chkLogArchive.Text = 'Archive sync logs to Cloud Storage'
        $chkLogArchive.AutoSize = $true
        $chkLogArchive.Checked = [bool]$Config.LogArchiveEnabled
        $chkLogArchive.ForeColor = $palette.Text
        $chkLogArchive.BackColor = $palette.Card
        $chkLogArchive.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 6)
        $chkLogArchive.UseMnemonic = $false
        $chkLogArchive.AccessibleName = 'Archive sync logs to Cloud Storage'
        $chkLogArchive.TabIndex = 3
        $ui.ChkLogArchive = $chkLogArchive
        Add-CardRow -Card $cardCloudLogging -Control $chkLogArchive

        $txtLogBucketUri = New-SettingsTextBox -Palette $palette -Text ([string]$Config.LogBucketUri) -Font $inputFont
        $txtLogBucketUri.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtLogBucketUri.AccessibleName = 'Cloud Storage log archive bucket URI'
        $txtLogBucketUri.TabIndex = 0
        $ui.TxtLogBucketUri = $txtLogBucketUri

        $lblLogBucketUriHint = New-Object System.Windows.Forms.Label
        $lblLogBucketUriHint.Text = 'Optional. Leave blank to store under <backup bucket>/<company>/_logs. Use gs://bucket for a separate archive bucket.'
        $lblLogBucketUriHint.AutoSize = $true
        $lblLogBucketUriHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblLogBucketUriHint.Font = $hintFont
        $lblLogBucketUriHint.ForeColor = $palette.Muted
        $lblLogBucketUriHint.BackColor = $palette.Card
        $lblLogBucketUriHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblLogBucketUriHint.UseMnemonic = $false

        $logBucketStack = New-Object System.Windows.Forms.TableLayoutPanel
        $logBucketStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $logBucketStack.AutoSize = $true
        $logBucketStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $logBucketStack.ColumnCount = 1
        $logBucketStack.RowCount = 2
        $logBucketStack.BackColor = $palette.Card
        $logBucketStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $logBucketStack.TabStop = $false
        [void]$logBucketStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$logBucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$logBucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$logBucketStack.Controls.Add($txtLogBucketUri, 0, 0)
        [void]$logBucketStack.Controls.Add($lblLogBucketUriHint, 0, 1)

        $rowLogBucketUri = New-FieldRow -Palette $palette -LabelText 'Log archive bucket URI' -Control $logBucketStack
        $rowLogBucketUri.TabIndex = 4
        Add-CardRow -Card $cardCloudLogging -Control $rowLogBucketUri

        Add-CardRow -Card $bodyLayout -Control $cardCloudLogging

        $tips = New-Object System.Windows.Forms.ToolTip
        $tips.SetToolTip($txtSource, 'Folder containing the completed Tally backup files. Its name is used as the company folder.')
        $tips.SetToolTip($txtBucket, 'Cloud Storage bucket. The backup folder name is normalised and appended automatically, e.g. gs://langhar-tally-backup/acme-co.')
        $tips.SetToolTip($txtServiceAccount, 'Optional path to a service account key or gcloud ADC JSON file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server. The identity needs Storage Object Admin access to the bucket.')
        $tips.SetToolTip($numStable, 'The sync waits until no file in the backup folder has changed for this many minutes.')
        $tips.SetToolTip($numInterval, 'How often Tally Backup checks the backup folder for new completed backups.')
        $tips.SetToolTip($chkStartup, 'Start Tally Backup automatically when you sign in to Windows.')
        $tips.SetToolTip($chkNotify, 'Show a desktop notification when a backup fails. Clicking the notification opens the log.')
        $tips.SetToolTip($chkRunNow, 'Start a backup sync right after saving these settings.')
        $tips.SetToolTip($btnBrowse, 'Select the folder that contains the completed Tally backup files.')
        $tips.SetToolTip($btnBrowseServiceAccount, 'Select a Google Cloud service account key or gcloud ADC JSON file.')
        $tips.SetToolTip($chkCloudLogging, 'Write each sync run to Google Cloud Logging under the "tally-backup" log. Requires the Logs Writer role (roles/logging.logWriter).')
        $tips.SetToolTip($txtGcpProjectId, 'Google Cloud project ID used for Cloud Logging. Leave blank to read it from the service account key or ADC quota project.')
        $tips.SetToolTip($chkLogArchive, 'Upload the run log to Cloud Storage under the company log prefix.')
        $tips.SetToolTip($txtLogBucketUri, 'Optional separate bucket for log archives, e.g. gs://langhar-tally-backup-logs. Leave blank to use the backup bucket under <company>/_logs.')

        [void]$form.Controls.Add($bodyPanel)
        [void]$form.Controls.Add($headerPanel)
        [void]$form.Controls.Add($footerPanel)

        $script:SettingsUi = $ui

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
            $logBucketText = $currentUi.TxtLogBucketUri.Text.Trim().TrimEnd('/')

            if (-not $sourceText) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter the backup folder path.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($bucketText -notmatch '^gs://[^/]+(/.*)?$') {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter a Cloud Storage URI like gs://langhar-tally-backup. The backup folder name is added as the company folder automatically.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtBucket.Focus()
                return
            }
            if ($projectIdText -and $projectIdText -notmatch '^[A-Za-z0-9][A-Za-z0-9.:-]*$') {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter a Google Cloud project ID like my-project-123, or leave it blank to read it from the credentials.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtGcpProjectId.Focus()
                return
            }
            if ($logBucketText -and $logBucketText -notmatch '^gs://[^/]+(/.*)?$') {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter a Cloud Storage URI for the log archive bucket like gs://langhar-tally-backup-logs, or leave it blank to use the backup bucket.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtLogBucketUri.Focus()
                return
            }
            $fullServiceAccount = ''
            if (-not $serviceAccountText) {
                if (-not ((Get-ConfiguredCredentialStatus -IgnoreConfig -Synchronous).Ready)) {
                    $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "No Google Cloud credentials were found on this computer.`n`nRun 'gcloud auth application-default login' in a command prompt, or select a credentials JSON file instead.`n`nSave settings anyway?", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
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
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The credentials JSON path is not valid:`n`n$serviceAccountText", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
                    return
                }
                if (-not (Test-Path -LiteralPath $fullServiceAccount -PathType Leaf)) {
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The credentials JSON file was not found:`n`n$fullServiceAccount", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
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
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The selected file is not a supported Google Cloud credentials file.`n`n$serviceAccountError`n`nChoose a service account key (client_email and private_key) or a gcloud Application Default Credentials file (client_id, client_secret, and refresh_token).", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
                    return
                }
            }

            try {
                $fullSource = Get-FullPath -Path $sourceText
                $logIsInsideSource = Test-PathIsWithin -Path $script:LogPath -ParentPath $fullSource
                $stateIsInsideSource = Test-PathIsWithin -Path $script:StatePath -ParentPath $fullSource
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "The backup folder path is not valid:`n`n$sourceText", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if (-not (Get-CompanySegmentFromSourcePath -Path $fullSource)) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder name is used as the company name in the GCS path, but it has no usable letters or digits. Use a folder whose name identifies the company (for example Acme & Co becomes acme-co).', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($logIsInsideSource) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder cannot contain the Tally Backup app folder because the log file is stored there. Choose a different folder.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($stateIsInsideSource) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder cannot contain the Tally Backup app folder because the sync state file is stored there. Choose a different folder.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if (-not (Test-Path -LiteralPath $fullSource -PathType Container)) {
                $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "The backup folder does not exist yet:`n`n$fullSource`n`nThe backup will fail until Tally creates it. Save anyway?", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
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
                LogBucketUri        = $logBucketText
                CloudLoggingEnabled = [bool]$currentUi.ChkCloudLogging.Checked
                LogArchiveEnabled   = [bool]$currentUi.ChkLogArchive.Checked
                StableMinutes       = [int]$currentUi.NumStable.Value
                SyncIntervalMinutes = [int]$currentUi.NumInterval.Value
                StartWithWindows    = [bool]$currentUi.ChkStartup.Checked
                ShowNotifications   = [bool]$currentUi.ChkNotify.Checked
            }

            try {
                Save-Config -Config $newConfig
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Could not save settings:`n`n$($_.Exception.Message)", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
                return
            }
            try {
                Set-StartupRegistration -ScriptPath $script:ScriptPath -ConfigPath $script:ConfigPath -Enabled $newConfig.StartWithWindows
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Settings saved, but the Windows startup setting could not be updated:`n`n$($_.Exception.Message)", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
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

function Open-LogFromTray {
    if ($script:LogPath -and (Test-Path -LiteralPath $script:LogPath -PathType Leaf)) {
        try {
            Start-Process -FilePath $script:LogPath
            return
        }
        catch { }
    }
    [System.Windows.Forms.MessageBox]::Show(
        'No log file exists yet.',
        'Tally Backup',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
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
    elseif ($script:LastRunAt) {
        $state = 'ok'
    }

    if ($script:IconCache -and $script:IconCache[$state]) {
        $script:NotifyIcon.Icon = $script:IconCache[$state].Icon
    }

    $status = Get-StatusText
    $tooltip = 'Tally Backup - ' + $status
    if (-not $script:SyncProcess -and -not $script:Paused -and $script:NextRunAt) {
        $tooltip += ' (next ' + $script:NextRunAt.ToString('HH:mm') + ')'
    }
    if ($tooltip.Length -gt 63) {
        $tooltip = $tooltip.Substring(0, 60) + '...'
    }
    $script:NotifyIcon.Text = $tooltip

    if ($script:MenuItemStatus) {
        $menuStatus = 'Status: ' + $status
        if ($menuStatus.Length -gt 90) {
            $menuStatus = $menuStatus.Substring(0, 87) + '...'
        }
        $script:MenuItemStatus.Text = $menuStatus
    }
    if ($script:MenuItemRun) {
        $script:MenuItemRun.Enabled = ($null -eq $script:SyncProcess)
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
}

function Start-SyncRun {
    if ($script:SyncProcess) {
        return
    }

    if (-not (Test-Path -LiteralPath $script:ScriptPath -PathType Leaf)) {
        $script:LastRunAt = Get-Date
        $script:LastResultKind = 'error'
        $script:LastResultDetail = 'Tally-Backup.ps1 was not found.'
        $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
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
    if ($credentialFile) {
        $arguments += @('-ServiceAccountJson', (ConvertTo-QuotedArgument $credentialFile))
    }
    $projectId = ([string]$script:Config.GcpProjectId).Trim()
    if ($projectId) {
        $arguments += @('-GcpProjectId', (ConvertTo-QuotedArgument $projectId))
    }
    $logBucketUri = ([string]$script:Config.LogBucketUri).Trim()
    if ($logBucketUri) {
        $arguments += @('-LogBucketUri', (ConvertTo-QuotedArgument $logBucketUri))
    }
    if (-not [bool]$script:Config.CloudLoggingEnabled) {
        $arguments += '-NoCloudLogging'
    }
    if (-not [bool]$script:Config.LogArchiveEnabled) {
        $arguments += '-NoLogArchive'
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
        $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
        Update-TrayUi
        Show-FailureNotification -Message $script:LastResultDetail
    }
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
    $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))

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
                $errorLine = $cleanLines | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1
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
                $completedLine = $cleanLines | Where-Object { $_ -match '^Sync completed:' } | Select-Object -Last 1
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
                $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
                if ($skippedLine) {
                    $script:LastResultDetail = [string]$skippedLine
                }
                else {
                    $script:LastResultDetail = 'Skipped.'
                }
            }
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
        $errorLine = $cleanLines | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1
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
        $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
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
        Update-TrayUi
        return
    }

    $completedLine = $cleanLines | Where-Object { $_ -match '^Sync completed:' } | Select-Object -Last 1
    if ($completedLine) {
        $script:LastResultKind = 'ok'
        $script:LastResultDetail = [string]$completedLine
        $script:LastNotifiedFailure = $null
        Update-TrayUi
        return
    }

    $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
    if ($skippedLine) {
        $script:LastResultKind = 'skipped'
        $script:LastResultDetail = [string]$skippedLine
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
    $script:LastNotifiedFailure = $null
    $script:NextRunAt = (Get-Date).AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
    if ($result.RunNow) {
        Start-SyncRun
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

if ($isSyncMode) {
    $ProgressPreference = 'SilentlyContinue'
    $pathsValidated = $false

    $script:CloudLogBuffer = New-Object System.Collections.ArrayList
    $script:CloudLogFlushed = $false
    $script:CloudLoggingProjectId = ''
    $script:CloudCompanySegment = ''
    $script:LogArchiveBucket = ''
    $script:LogArchiveBasePrefix = ''
    $script:CloudRunStartedAt = Get-Date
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
    $uploadCompleted = $false
    $snapshotPrefixes = New-Object System.Collections.Generic.List[string]
    $bucketName = ''
    $files = @()
    $dailyUri = ''
    $markerPath = ''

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
        Write-Log $syncResultMessage
        try {
            if ($syncMutex) { $syncMutex.Dispose() }
        }
        catch { }
        Write-SyncResultFile -Path $syncResultPath -Status $syncResultStatus -Message $syncResultMessage -SnapshotUri '' -FileCount $null -CompanyName ''
        exit 4
    }

    try {
        if (-not $SourcePath -or -not $SourcePath.Trim()) {
            throw 'Missing required parameter: SourcePath.'
        }
        if ($BucketUri -notmatch '^gs://[^/]+(/.*)?$') {
            throw "Invalid BucketUri '$BucketUri'. Use a Cloud Storage URI like gs://langhar-tally-backup or gs://langhar-tally-backup/folder."
        }
        if ($StableMinutes -lt 0 -or $StableMinutes -gt 1440) {
            throw "StableMinutes must be between 0 and 1440 (got $StableMinutes)."
        }
        if ($GcpProjectId -and $GcpProjectId.Trim() -and $GcpProjectId.Trim() -notmatch '^[A-Za-z0-9][A-Za-z0-9.:-]*$') {
            throw "Invalid GcpProjectId '$GcpProjectId'. Use a Google Cloud project ID like my-project-123."
        }
        if ($LogBucketUri -and $LogBucketUri.Trim() -and $LogBucketUri.Trim() -notmatch '^gs://[^/]+(/.*)?$') {
            throw "Invalid LogBucketUri '$LogBucketUri'. Use a Cloud Storage URI like gs://langhar-tally-backup-logs."
        }

        $SourcePath = Get-FullPath -Path $SourcePath
        $script:LogPath = Get-FullPath -Path $script:LogPath
        $script:StatePath = Get-FullPath -Path $script:StatePath

        $sourcePathForCheck = Resolve-ComparablePath -Path $SourcePath
        $logPathForCheck = Resolve-ComparablePath -Path $script:LogPath
        $statePathForCheck = Resolve-ComparablePath -Path $script:StatePath
        if (Test-PathIsWithin -Path $logPathForCheck -ParentPath $sourcePathForCheck) {
            throw "LogPath must be outside the backup source folder: $script:LogPath"
        }
        if (Test-PathIsWithin -Path $statePathForCheck -ParentPath $sourcePathForCheck) {
            throw "StatePath must be outside the backup source folder: $script:StatePath"
        }
        if ($syncResultPath) {
            $resultPathForCheck = Resolve-ComparablePath -Path $syncResultPath
            if (Test-PathIsWithin -Path $resultPathForCheck -ParentPath $sourcePathForCheck) {
                $syncResultPathValid = $false
                throw "ResultPath must be outside the backup source folder: $syncResultPath"
            }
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

        if (-not $DryRun) {
            $credentialPath = [string]$ServiceAccountJson
            if (-not $credentialPath -or -not $credentialPath.Trim()) {
                $credentialPath = [string]$env:GOOGLE_APPLICATION_CREDENTIALS
            }
            if ($credentialPath -and $credentialPath.Trim()) {
                $credentialPath = Get-FullPath -Path $credentialPath.Trim()
                if (-not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) {
                    throw "Google Cloud credentials file was not found: $credentialPath"
                }
                $script:Credential = Read-GoogleCredential -Path $credentialPath
            }
            else {
                $adcPath = Get-GcloudAdcPath
                if ($adcPath) {
                    $script:Credential = Read-GoogleCredential -Path $adcPath
                }
                else {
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
            }

            if (-not $NoCloudLogging) {
                $script:CloudLoggingProjectId = Resolve-GcpProjectId -Configured $GcpProjectId
            }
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

        $files = @(Get-BackupSourceFiles -SourcePath $SourcePath)
        if ($files.Count -eq 0) {
            throw "No files were found in the backup source folder: $SourcePath"
        }
        $syncResultFileCount = $files.Count

        # Preserve the folder structure below the source path (for example
        # "FY 26-27") ahead of the daily/date/snapshot path instead of adding a
        # separate company segment in front of it.
        $sourceRoot = $SourcePath.TrimEnd([char[]]@('\', '/'))
        $sourceLeaf = Split-Path -Leaf $sourceRoot
        $backupEntries = New-Object System.Collections.Generic.List[object]
        $uploadFolders = New-Object System.Collections.Generic.List[string]
        $uploadFoldersSeen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($file in $files) {
            $relativePath = $file.FullName.Substring($sourceRoot.Length).TrimStart([char[]]@('\', '/')).Replace('\', '/')
            $lastSlash = $relativePath.LastIndexOf('/')
            if ($lastSlash -ge 0) {
                $folderPath = $relativePath.Substring(0, $lastSlash).Trim('/')
                $fileName = $relativePath.Substring($lastSlash + 1)
            }
            else {
                $folderPath = $sourceLeaf
                $fileName = $relativePath
            }
            if ($bucketFolderPrefix) {
                $folderPath = '{0}/{1}' -f $bucketFolderPrefix, $folderPath
            }
            [void]$backupEntries.Add([pscustomobject]@{
                File       = $file
                FolderPath = $folderPath
                FileName   = $fileName
            })
            if ($uploadFoldersSeen.Add($folderPath)) {
                [void]$uploadFolders.Add($folderPath)
            }
        }

        $uploadRootPrefix = if ($uploadFolders.Count -eq 1) { $uploadFolders[0] } else { $companyPrefix }
        $backupUriBase = 'gs://{0}/{1}' -f $bucketName, $uploadRootPrefix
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

        if (-not $NoLogArchive) {
            $logSegment = $uploadRootPrefix
            if ($bucketFolderPrefix -and $logSegment.StartsWith($bucketFolderPrefix + '/')) {
                $logSegment = $logSegment.Substring($bucketFolderPrefix.Length + 1)
            }
            $logArchiveTarget = Get-LogArchiveTarget -CompanySegment $logSegment -BackupBucket $bucketName -BackupCompanyPrefix $uploadRootPrefix -LogBucketUri $LogBucketUri
            if ($logArchiveTarget) {
                $script:LogArchiveBucket = $logArchiveTarget.Bucket
                $script:LogArchiveBasePrefix = $logArchiveTarget.BasePrefix
            }
        }

        $fingerprint = Get-BackupFingerprint -Files $files -RootPath $SourcePath -Presorted

        if ($DryRun) {
            $dryRunNow = Get-Date
            $dryRunSnapshotName = '{0}-{1}' -f $dryRunNow.ToString('yyyyMMdd-HHmmss'), $fingerprint.Substring(0, 12)
            $dryRunSnapshotLeaf = 'daily/{0}/{1}' -f $dryRunNow.ToString('yyyy-MM-dd'), $dryRunSnapshotName
            $dryRunUris = @($uploadFolders | ForEach-Object { 'gs://{0}/{1}/{2}' -f $bucketName, $_, $dryRunSnapshotLeaf })
            $dryRunUri = $dryRunUris[0]
            $dryRunMessage = ("DRY-RUN: would upload {0} file(s) from '{1}' to '{2}' and write _SUCCESS.json." -f $files.Count, $SourcePath, ($dryRunUris -join ', '))
            Write-Log $dryRunMessage
            Write-Log ("DRY-RUN: plan for company '{0}', {1} folder(s), {2} file(s)." -f $companySegment, $uploadFolders.Count, $files.Count)
            foreach ($entry in $backupEntries) {
                $dryObjectName = '{0}/{1}/{2}' -f $entry.FolderPath, $dryRunSnapshotLeaf, $entry.FileName
                Write-Log ("DRY-RUN: upload '{0}' -> gs://{1}/{2}" -f $entry.File.FullName, $bucketName, $dryObjectName)
            }
            $syncResultStatus = 'dry_run'
            $syncResultMessage = $dryRunMessage
            $syncResultSnapshotUri = $dryRunUri
            $syncResultFileCount = $files.Count
            $syncResultCompany = $companySegment
            try { Complete-CloudLogging } catch { }
            exit 0
        }

        $cutoff = (Get-Date).AddMinutes(-$StableMinutes)
        $recentFiles = @($files | Where-Object { $_.LastWriteTime -gt $cutoff })
        if ($recentFiles.Count -gt 0) {
            $pendingMessage = ("Skipped: {0} file(s) changed within the last {1} minute(s); waiting for the backup to finish." -f $recentFiles.Count, $StableMinutes)
            Write-Log $pendingMessage
            $syncResultStatus = 'pending'
            $syncResultMessage = $pendingMessage
            $syncResultSnapshotUri = ''
            $syncResultFileCount = $files.Count
            $syncResultCompany = $companySegment
            try { Complete-CloudLogging } catch { }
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
            if ($null -ne $state) {
                $stateHasNewLayout = ([string]$state.SnapshotUri) -match '/daily/\d{4}-\d{2}-\d{2}/[^/]+$'
                if ($state.PSObject.Properties['Destination'] -and $state.Destination) {
                    $stateDestination = [string]$state.Destination
                }
                if ($state.PSObject.Properties['UploadFoldersHash'] -and $state.UploadFoldersHash) {
                    $stateUploadFoldersHash = [string]$state.UploadFoldersHash
                }
            }
            $stateMatchesDestination = ($stateDestination -and $stateUploadFoldersHash -and ($stateDestination -eq $destinationKey) -and ($stateUploadFoldersHash -eq $uploadFoldersHash))
            if ($null -ne $state -and $state.Fingerprint -eq $fingerprint -and [string]$state.CompanyName -eq $companySegment -and $stateHasNewLayout -and $stateMatchesDestination) {
                $unchangedMessage = 'Skipped: this backup snapshot was already uploaded.'
                Write-Log $unchangedMessage
                $syncResultStatus = 'unchanged'
                $syncResultMessage = $unchangedMessage
                $syncResultSnapshotUri = ''
                if ($state.PSObject.Properties['SnapshotUri'] -and $state.SnapshotUri) {
                    $syncResultSnapshotUri = [string]$state.SnapshotUri
                }
                $syncResultFileCount = $files.Count
                $syncResultCompany = $companySegment
                try { Complete-CloudLogging } catch { }
                exit 3
            }
        }

        Write-Log ("Syncing backup folder(s) '{0}' to {1}." -f (@($uploadFolders) -join "', '"), $backupUriBase)

        $now = Get-Date
        $snapshotName = '{0}-{1}' -f $now.ToString('yyyyMMdd-HHmmss'), $fingerprint.Substring(0, 12)
        $snapshotLeaf = 'daily/{0}/{1}' -f $now.ToString('yyyy-MM-dd'), $snapshotName
        $dailyUris = @($uploadFolders | ForEach-Object { 'gs://{0}/{1}/{2}' -f $bucketName, $_, $snapshotLeaf })
        $dailyUri = $dailyUris[0]
        $snapshotPrefixes.Clear()
        foreach ($folder in $uploadFolders) {
            [void]$snapshotPrefixes.Add(('{0}/{1}' -f $folder, $snapshotLeaf))
        }

        Write-Log ("Uploading {0} file(s) from '{1}' to '{2}'." -f $files.Count, $SourcePath, ($dailyUris -join ', '))
        $uploadStarted = $true

        $uploadedFileCount = Send-GcsUploadBatch -Bucket $bucketName -Entries $backupEntries -SnapshotLeaf $snapshotLeaf
        if ($uploadedFileCount -ne $backupEntries.Count) {
            throw ('Uploaded file count mismatch: expected {0}, uploaded {1}.' -f $backupEntries.Count, $uploadedFileCount)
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
            throw 'The source backup changed during upload. No completion marker was written; the next run will retry.'
        }

        $markerPath = Join-Path ([System.IO.Path]::GetTempPath()) ("tally-backup-ready-{0}.json" -f [guid]::NewGuid().ToString('N'))
        $marker = [ordered]@{
            CompletedUtc = [DateTime]::UtcNow.ToString('o')
            Fingerprint  = $fingerprint
            FileCount    = $files.Count
        } | ConvertTo-Json
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($markerPath, $marker, $utf8NoBom)

        try {
            $markerLength = [long](Get-Item -LiteralPath $markerPath).Length
            foreach ($folder in $uploadFolders) {
                Send-GcsFile -Bucket $bucketName -ObjectName ("{0}/{1}/_SUCCESS.json" -f $folder, $snapshotLeaf) -FilePath $markerPath -Length $markerLength
            }
            $uploadCompleted = $true
        }
        catch {
            throw "Backup data uploaded, but the completion marker upload failed: $($_.Exception.Message)"
        }

        try {
            Remove-Item -LiteralPath $markerPath -Force -ErrorAction Stop
        }
        catch {
            Write-Log ("WARNING: Could not remove temporary marker file '{0}': {1}" -f $markerPath, $_.Exception.Message)
        }

        # Save state after a successful upload so a later failure does not
        # trigger a re-upload on the next run. State failures are warnings only.
        try {
            $stateDirectory = Split-Path -Parent $script:StatePath
            if ($stateDirectory -and -not (Test-Path -LiteralPath $stateDirectory)) {
                New-Item -ItemType Directory -Path $stateDirectory -Force | Out-Null
            }
            $newState = [ordered]@{
                Fingerprint       = $fingerprint
                CompanyName       = $companySegment
                SnapshotUri       = $dailyUri
                Destination       = $destinationKey
                UploadFoldersHash = $uploadFoldersHash
                CompletedUtc      = [DateTime]::UtcNow.ToString('o')
            } | ConvertTo-Json
            $stateTempPath = '{0}.tmp' -f $script:StatePath
            try {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($stateTempPath, $newState, $utf8NoBom)
                Move-Item -LiteralPath $stateTempPath -Destination $script:StatePath -Force
            }
            finally {
                if (Test-Path -LiteralPath $stateTempPath) {
                    Remove-Item -LiteralPath $stateTempPath -Force -ErrorAction SilentlyContinue
                }
            }
        }
        catch {
            Write-Log ("WARNING: Could not save sync state '{0}': {1}" -f $script:StatePath, $_.Exception.Message)
        }

        $completedMessage = ("Sync completed: {0}" -f $dailyUri)
        Write-Log $completedMessage
        $syncResultStatus = 'success'
        $syncResultMessage = $completedMessage
        $syncResultSnapshotUri = $dailyUri
        $syncResultFileCount = $files.Count
        $syncResultCompany = $companySegment
        try {
            Complete-CloudLogging
        }
        catch {
            Write-Log ("WARNING: Cloud logging finalization failed: {0}" -f $_.Exception.Message)
        }
        exit 0
    }
    catch {
        $message = $_.Exception.Message
        $syncResultStatus = 'error'
        $syncResultMessage = $message
        $syncResultSnapshotUri = ''

        # Best-effort cleanup of a partially uploaded snapshot.
        if ($uploadStarted -and -not $uploadCompleted -and $bucketName -and $snapshotPrefixes.Count -gt 0) {
            foreach ($prefix in $snapshotPrefixes) {
                $cleanupSucceeded = $false
                try {
                    $cleanupSucceeded = Remove-GcsSnapshotObjects -Bucket $bucketName -SnapshotPrefix $prefix -JsonBase $script:GcsJsonBase
                }
                catch {
                    $cleanupSucceeded = $false
                }
                if ($cleanupSucceeded) {
                    Write-LocalLogWarning ("Cleaned up partial snapshot objects under '{0}' after failure." -f $prefix)
                }
                else {
                    try {
                        Send-GcsFailureMarker -Bucket $bucketName -SnapshotPrefix $prefix -ErrorMessage $message -ExpectedFileCount ([int]$files.Count)
                        Write-LocalLogWarning ("Could not clean up partial snapshot '{0}'; wrote _FAILED.json marker." -f $prefix)
                    }
                    catch {
                        Write-LocalLogWarning ("Could not clean up partial snapshot '{0}' or write _FAILED.json marker: {1}" -f $prefix, $_.Exception.Message)
                    }
                }
            }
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
        if ($canLogFailure) {
            try {
                Write-Log "ERROR: $message"
            }
            catch {
                # Preserve the original failure if logging is unavailable.
            }
        }
        try {
            Complete-CloudLogging
        }
        catch { }
        [Console]::Error.WriteLine("Tally backup sync failed: $message")
        exit 1
    }
    finally {
        try {
            Complete-CloudLogging
        }
        catch { }
        if ($markerPath -and (Test-Path -LiteralPath $markerPath)) {
            try {
                Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
            }
            catch { }
        }
        if ($syncResultPath -and $syncResultPathValid) {
            Write-SyncResultFile -Path $syncResultPath -Status $syncResultStatus -Message $syncResultMessage -SnapshotUri $syncResultSnapshotUri -FileCount $syncResultFileCount -CompanyName $syncResultCompany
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
        $relaunchArgs = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File {0} -Tray' -f (ConvertTo-QuotedArgument $script:ScriptPath)
        if ($script:ConfigPath -ne $defaultConfigPath) {
            $relaunchArgs += ' -ConfigPath {0}' -f (ConvertTo-QuotedArgument $script:ConfigPath)
        }
        Start-Process -FilePath (Get-PowerShellExecutable -ForCurrentHost) -ArgumentList $relaunchArgs -WindowStyle Hidden
        exit 0
    }

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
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
    $script:IconCache = $null
    $script:SettingsUi = $null
    $script:SettingsOpen = $false
    $script:Exiting = $false
    $script:MetadataAvailable = $false
    $script:MetadataAvailableChecked = $null

    $createdNew = $false
    $mutex = [System.Threading.Mutex]::new($true, 'Local\LangharTallyBackupTray', [ref]$createdNew)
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
        $script:Config = Read-Config
        $runAfterSetup = $false
        $firstRun = $false

        $credentialStatus = Get-ConfiguredCredentialStatus -Synchronous
        $credentialsReady = [bool]$credentialStatus.Ready
        $configReady = $script:Config.SourcePath -and ($script:Config.BucketUri -match '^gs://[^/]+(/.*)?$') -and [bool](Get-CompanySegmentFromSourcePath -Path ([string]$script:Config.SourcePath)) -and $credentialsReady
        if (-not $configReady) {
            $firstRun = $true
            $setupResult = Show-SettingsDialog -Config $script:Config -FirstRun
            if ($null -eq $setupResult) {
                try { $mutex.ReleaseMutex() } catch { }
                try { $mutex.Dispose() } catch { }
                exit 0
            }
            $script:Config = $setupResult.Config
            $runAfterSetup = [bool]$setupResult.RunNow
        }

        $script:IconCache = @{
            idle    = New-TrayIcon -State 'idle' -Color ([System.Drawing.ColorTranslator]::FromHtml('#2563EB'))
            running = New-TrayIcon -State 'running' -Color ([System.Drawing.ColorTranslator]::FromHtml('#D97706'))
            ok      = New-TrayIcon -State 'ok' -Color ([System.Drawing.ColorTranslator]::FromHtml('#16A34A'))
            error   = New-TrayIcon -State 'error' -Color ([System.Drawing.ColorTranslator]::FromHtml('#DC2626'))
            paused  = New-TrayIcon -State 'paused' -Color ([System.Drawing.ColorTranslator]::FromHtml('#6B7280'))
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
        $script:MenuItemRun.Add_Click({ Start-SyncRun })
        [void]$script:Menu.Items.Add($script:MenuItemRun)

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
            if ($script:SyncProcess) {
                Complete-SyncRun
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
            if (-not $script:Paused -and (Get-Date) -ge $script:NextRunAt) {
                Start-SyncRun
            }
        })

        $interval = [Math]::Max(1, [int]$script:Config.SyncIntervalMinutes)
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

        Update-TrayUi
        $script:Timer.Start()

        if ($runAfterSetup) {
            Start-SyncRun
        }

        $context = New-Object System.Windows.Forms.ApplicationContext
        [System.Windows.Forms.Application]::Run($context)
    }
    finally {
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
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
}
else {
    $sourceDir = $script:AppDir
    $fullConfigPath = ''
    if ($ConfigPath) {
        $fullConfigPath = Get-FullPath -Path $ConfigPath
    }

    $installDir = ''
    if ($env:LOCALAPPDATA -and $env:LOCALAPPDATA.Trim()) {
        $installDir = Join-Path (Join-Path $env:LOCALAPPDATA.Trim() 'Programs') 'Tally Backup'
    }

    $isInstalledLocation = $false
    if ($installDir) {
        $normalizedSource = $sourceDir.TrimEnd([char[]]@('\', '/'))
        $normalizedInstall = $installDir.TrimEnd([char[]]@('\', '/'))
        $isInstalledLocation = [string]::Equals($normalizedSource, $normalizedInstall, [System.StringComparison]::OrdinalIgnoreCase)
    }

    $launcherPath = $script:ScriptPath
    $trayScript = $script:ScriptPath
    $installedConfig = ''
    if ($installDir) {
        try {
            if (-not $isInstalledLocation) {
                if (-not (Test-Path -LiteralPath $installDir)) {
                    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
                }
                $installedScriptPath = Join-Path $installDir 'Tally-Backup.ps1'
                Copy-Item -LiteralPath $script:ScriptPath -Destination $installedScriptPath -Force
                $installedResultPath = Join-Path $installDir 'sync-tally-backups.result.json'
                try {
                    if (Test-Path -LiteralPath $installedResultPath -PathType Leaf) {
                        Remove-Item -LiteralPath $installedResultPath -Force -ErrorAction Stop
                    }
                }
                catch {
                    $warningMessage = 'Could not remove stale sync result: ' + $_.Exception.Message
                    Write-Warning $warningMessage
                    Write-LauncherLog -LogPath (Join-Path $installDir 'sync-tally-backups.log') -Message ('WARN: ' + $warningMessage)
                }

                $sourceAssets = Join-Path $sourceDir 'assets'
                $targetAssets = Join-Path $installDir 'assets'
                $launcherLogPath = Join-Path $installDir 'sync-tally-backups.log'
                # Runtime-only asset allowlist (do not ship docs or previews).
                $assetAllowlist = @(
                    'tally-backup.ico',
                    'brand-mark.png',
                    'tray\tray-error.ico',
                    'tray\tray-idle.ico',
                    'tray\tray-ok.ico',
                    'tray\tray-paused.ico',
                    'tray\tray-running.ico',
                    'fonts\NexaTextPro-Regular.ttf',
                    'fonts\NexaTextPro-Bold.ttf',
                    'fonts\NexaTextPro-VF.ttf'
                )
                if (Test-Path -LiteralPath $sourceAssets -PathType Container) {
                    try {
                        if (-not (Test-Path -LiteralPath $targetAssets)) {
                            New-Item -ItemType Directory -Path $targetAssets -Force | Out-Null
                        }
                        $assetsRoot = (Get-Item -LiteralPath $sourceAssets).FullName.TrimEnd([char[]]@('\', '/'))
                        foreach ($relativeAsset in $assetAllowlist) {
                            $sourceAssetPath = Join-Path $assetsRoot $relativeAsset
                            if (-not (Test-Path -LiteralPath $sourceAssetPath -PathType Leaf)) {
                                continue
                            }
                            try {
                                $destinationPath = Join-Path $targetAssets $relativeAsset
                                $destinationDir = Split-Path -Parent $destinationPath
                                if ($destinationDir -and -not (Test-Path -LiteralPath $destinationDir)) {
                                    New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
                                }
                                Copy-Item -LiteralPath $sourceAssetPath -Destination $destinationPath -Force
                            }
                            catch {
                                $warningMessage = ('Could not copy asset ''{0}'': {1}' -f $relativeAsset, $_.Exception.Message)
                                Write-Warning $warningMessage
                                Write-LauncherLog -LogPath $launcherLogPath -Message ('WARN: ' + $warningMessage)
                            }
                        }
                        # Prune stale runtime asset files that are no longer shipped.
                        $allowSet = @{}
                        foreach ($allowedAsset in $assetAllowlist) {
                            $allowSet[$allowedAsset.ToLowerInvariant()] = $true
                        }
                        Get-ChildItem -LiteralPath $targetAssets -Recurse -File -Force | ForEach-Object {
                            $relativeInstalled = $_.FullName.Substring((Get-Item -LiteralPath $targetAssets).FullName.TrimEnd([char[]]@('\', '/')).Length).TrimStart([char[]]@('\', '/')).Replace('/', '\')
                            if (-not $allowSet.ContainsKey($relativeInstalled.ToLowerInvariant())) {
                                try {
                                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                                }
                                catch {
                                    $warningMessage = ('Could not remove stale asset ''{0}'': {1}' -f $relativeInstalled, $_.Exception.Message)
                                    Write-Warning $warningMessage
                                    Write-LauncherLog -LogPath $launcherLogPath -Message ('WARN: ' + $warningMessage)
                                }
                            }
                        }
                    }
                    catch {
                        $warningMessage = 'Could not copy image assets: ' + $_.Exception.Message
                        Write-Warning $warningMessage
                        Write-LauncherLog -LogPath $launcherLogPath -Message ('WARN: ' + $warningMessage)
                    }
                }

                $script:AppDir = $installDir
                $script:AssetDir = Join-Path $script:AppDir 'assets'
                $script:TrayAssetDir = Join-Path $script:AssetDir 'tray'
                $script:AppIconPath = Join-Path $script:AssetDir 'tally-backup.ico'
                $script:BrandMarkPath = Join-Path $script:AssetDir 'brand-mark.png'
                $script:BrandFontRegularPath = Join-Path (Join-Path $script:AssetDir 'fonts') 'NexaTextPro-Regular.ttf'
                $script:BrandFontBoldPath = Join-Path (Join-Path $script:AssetDir 'fonts') 'NexaTextPro-Bold.ttf'
                $script:LogPath = Join-Path $script:AppDir 'sync-tally-backups.log'
                $script:StatePath = Join-Path $script:AppDir 'sync-tally-backups.state.json'
                $launcherPath = $installedScriptPath
                $trayScript = $installedScriptPath
            }

            $installedConfig = Join-Path $installDir 'sync-tally-backups.config.json'
            Write-DefaultConfig -Path $installedConfig

            if (-not $isInstalledLocation) {
                try {
                    $startMenuDir = [Environment]::GetFolderPath('Programs')
                    if ($startMenuDir) {
                        $shortcutArguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $launcherPath
                        $iconLocation = ''
                        $iconPath = Join-Path $installDir 'assets\tally-backup.ico'
                        if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
                            $iconLocation = $iconPath + ',0'
                        }
                        New-Shortcut -ShortcutPath (Join-Path $startMenuDir 'Tally Backup.lnk') -TargetPath (Get-PowerShellExecutable) -Arguments $shortcutArguments -WorkingDirectory $installDir -Description 'Start Tally Backup in the notification area' -IconLocation $iconLocation
                    }
                }
                catch { }
            }

            $activeConfigPath = $installedConfig
            if ($fullConfigPath) {
                $activeConfigPath = $fullConfigPath
            }
            $startupConfig = $installedConfig
            if ($fullConfigPath -and (Test-Path -LiteralPath $fullConfigPath -PathType Leaf)) {
                $startupConfig = $fullConfigPath
            }
            try {
                Set-StartupRegistration -ScriptPath $launcherPath -ConfigPath $activeConfigPath -Enabled (Get-ConfigStartWithWindows -Path $startupConfig)
            }
            catch { }
        }
        catch {
            Show-LauncherError ('Could not set up Tally Backup: ' + $_.Exception.Message)
            exit 1
        }
    }

    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-STA',
        '-WindowStyle', 'Hidden',
        '-File', (ConvertTo-QuotedArgument $trayScript),
        '-Tray'
    )

    if ($fullConfigPath) {
        $arguments += @('-ConfigPath', (ConvertTo-QuotedArgument $fullConfigPath))
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Get-PowerShellExecutable
    $startInfo.Arguments = ($arguments -join ' ')
    $startInfo.WorkingDirectory = $script:AppDir
    $startInfo.UseShellExecute = $false
    # CREATE_NO_WINDOW gives the tray app a hidden console; child sync processes
    # inherit it, so no console window flashes later.
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    try {
        [void][System.Diagnostics.Process]::Start($startInfo)
    }
    catch {
        Show-LauncherError ('Could not start Tally Backup: ' + $_.Exception.Message)
        exit 1
    }
    exit 0
}
