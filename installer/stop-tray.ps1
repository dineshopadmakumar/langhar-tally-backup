# Stops a running Tally Backup tray app so the installer or uninstaller can
# replace or remove files. Signals the tray's restart event (the same event the
# tray watches) and waits for its single-instance mutex to disappear.
#
# Exit codes:
#   0  = no tray was running
#   10 = a running tray was asked to exit and stopped
#   1  = a tray is still running (it could not be stopped in time)

$ErrorActionPreference = 'Stop'

$eventName = 'Local\LangharTallyBackupTrayRestart'
$mutexName = 'Local\LangharTallyBackupTray'

function Test-TrayMutexOpen {
    $mutex = $null
    try {
        $mutex = [System.Threading.Mutex]::OpenExisting($mutexName)
        return $true
    }
    catch [System.Threading.WaitHandleCannotBeOpenedException] {
        return $false
    }
    catch {
        # The mutex exists but cannot be opened from this process; treat the
        # tray as running so the caller waits or reports it.
        return $true
    }
    finally {
        if ($mutex) {
            try { $mutex.Dispose() } catch { }
        }
    }
}

if (-not (Test-TrayMutexOpen)) {
    exit 0
}

$signal = $null
try {
    $createdNew = $false
    try {
        $signal = [System.Threading.EventWaitHandle]::OpenExisting($eventName)
    }
    catch {
        $signal = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::AutoReset, $eventName, [ref]$createdNew)
    }
    [void]$signal.Set()
}
catch {
    try { Write-Error ('Could not signal Tally Backup to exit: ' + $_.Exception.Message) } catch { }
}
finally {
    if ($signal) {
        try { $signal.Dispose() } catch { }
    }
}

$stopped = $false
$deadline = (Get-Date).AddSeconds(15)
while ((Get-Date) -lt $deadline) {
    if (-not (Test-TrayMutexOpen)) {
        $stopped = $true
        break
    }
    Start-Sleep -Milliseconds 200
}
if (-not $stopped -and -not (Test-TrayMutexOpen)) {
    $stopped = $true
}

if ($stopped) {
    exit 10
}
exit 1
