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

function Test-ConfigConfigured {
    param([Parameter(Mandatory = $true)][string]$Path)

    $config = Read-ConfigFromPath -Path $Path
    if (-not $config.SourcePath -or -not ([string]$config.SourcePath).Trim()) {
        return $false
    }
    if (-not ([string]$config.BucketUri -match '^gs://[^/]+(/.*)?$')) {
        return $false
    }
    if (-not (Get-CompanySegmentFromSourcePath -Path ([string]$config.SourcePath))) {
        return $false
    }
    return $true
}

function Copy-FileAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    $directory = Split-Path -Parent $DestinationPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $tempPath = '{0}.{1}.tmp' -f $DestinationPath, [guid]::NewGuid().ToString('N')
    try {
        Copy-Item -LiteralPath $SourcePath -Destination $tempPath -Force -ErrorAction Stop
        Move-Item -LiteralPath $tempPath -Destination $DestinationPath -Force -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-TrayProcessRunning {
    $mutex = $null
    try {
        $mutex = [System.Threading.Mutex]::OpenExisting($script:TrayMutexName)
        return $true
    }
    catch [System.Threading.WaitHandleCannotBeOpenedException] {
        return $false
    }
    catch {
        # The mutex exists but could not be opened; assume a tray is running.
        return $true
    }
    finally {
        if ($mutex) {
            try { $mutex.Dispose() } catch { }
        }
    }
}

function Request-TrayRestart {
    param([int]$WaitSeconds = 15)

    # Ask a running tray to exit so the installed script can be swapped and the
    # new version started. Returns $true when no tray is running afterwards.
    $signal = $null
    try {
        $createdNew = $false
        try {
            $signal = [System.Threading.EventWaitHandle]::OpenExisting($script:TrayRestartEventName)
        }
        catch {
            $signal = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, $script:TrayRestartEventName, [ref]$createdNew)
        }
        [void]$signal.Set()
    }
    catch {
        return (-not (Test-TrayProcessRunning))
    }
    finally {
        if ($signal) {
            try { $signal.Dispose() } catch { }
        }
    }

    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $WaitSeconds))
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-TrayProcessRunning)) {
            return $true
        }
        Start-Sleep -Milliseconds 200
    }
    return (-not (Test-TrayProcessRunning))
}

function Test-SyncLockHeld {
    foreach ($mutexName in @($script:SyncMutexNames)) {
        $candidate = $null
        try {
            $candidate = [System.Threading.Mutex]::OpenExisting($mutexName)
        }
        catch [System.Threading.WaitHandleCannotBeOpenedException] {
            continue
        }
        catch {
            # The mutex exists but this account cannot open it (for example a
            # Global mutex created by an elevated process). That says nothing
            # about the other names: a standard user's sync locks the Local
            # mutex because creating the Global one already failed, so keep
            # probing instead of reporting the lock as held.
            continue
        }
        try {
            $acquired = $false
            try {
                $acquired = $candidate.WaitOne(0)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
            }
            if (-not $acquired) {
                return $true
            }
            try { $candidate.ReleaseMutex() } catch { }
        }
        finally {
            try { $candidate.Dispose() } catch { }
        }
    }
    return $false
}

function Remove-StaleSyncResult {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$LogPath = ''
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return
    }
    if (Test-SyncLockHeld) {
        $warningMessage = 'Skipped removing the previous sync result because a sync is still running.'
        Write-Warning $warningMessage
        if ($LogPath) {
            Write-LauncherLog -LogPath $LogPath -Message ('WARN: ' + $warningMessage)
        }
        return
    }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    }
    catch {
        $warningMessage = 'Could not remove stale sync result: ' + $_.Exception.Message
        Write-Warning $warningMessage
        if ($LogPath) {
            Write-LauncherLog -LogPath $LogPath -Message ('WARN: ' + $warningMessage)
        }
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

function Write-LocalLogWarning {
    param([Parameter(Mandatory = $true)][string]$Message)

    try {
        $timestamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture)
        Add-LocalLogLine -Line ('{0} WARN: {1}' -f $timestamp, $Message)
    }
    catch { }
    if ($script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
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

    if ($script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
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
                if (($fileInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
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
