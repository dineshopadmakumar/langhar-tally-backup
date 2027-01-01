# Writes or removes the per-user Windows startup entry for an installed Tally
# Backup, using the same command format as the tray app's own
# Set-StartupRegistration. Run by the installer after files are copied so an
# upgrade migrates any old Run value (including a legacy path or the old
# launcher's command without -STA/-Tray) and silent installs are registered
# even when the tray is not started.

param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [string]$ConfigPath = ''
)

$ErrorActionPreference = 'Stop'

function ConvertTo-QuotedArgument {
    param([string]$Value)

    if ($null -eq $Value) {
        $Value = ''
    }
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

$runKeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$valueName = 'LangharTallyBackup'

# Keep a custom -ConfigPath from the existing registration instead of
# silently pointing the app back at the default config file.
$existingValue = ''
try {
    $runItem = Get-ItemProperty -Path $runKeyPath -Name $valueName -ErrorAction Stop
    if ($null -ne $runItem) {
        $property = $runItem.PSObject.Properties[$valueName]
        if ($null -ne $property) {
            $existingValue = [string]$property.Value
        }
    }
}
catch {
    $existingValue = ''
}

$resolvedConfigPath = ''
if ($ConfigPath -and $ConfigPath.Trim()) {
    $resolvedConfigPath = $ConfigPath.Trim()
}
elseif ($existingValue -match '-ConfigPath\s+(?:"([^"]+)"|(\S+))') {
    if ($Matches[1]) {
        $resolvedConfigPath = [string]$Matches[1]
    }
    else {
        $resolvedConfigPath = [string]$Matches[2]
    }
}
if (-not $resolvedConfigPath) {
    $resolvedConfigPath = Join-Path $InstallDir 'sync-tally-backups.config.json'
}

$startWithWindows = $true
if (Test-Path -LiteralPath $resolvedConfigPath -PathType Leaf) {
    try {
        $parsed = Get-Content -LiteralPath $resolvedConfigPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -ne $parsed -and ($parsed.PSObject.Properties.Name -contains 'StartWithWindows') -and $null -ne $parsed.StartWithWindows) {
            $startWithWindows = [bool]$parsed.StartWithWindows
        }
    }
    catch {
        # Match the app's default when the config cannot be parsed.
        $startWithWindows = $true
    }
}

if (-not (Test-Path -Path $runKeyPath)) {
    New-Item -Path $runKeyPath -Force | Out-Null
}

if ($startWithWindows) {
    $scriptPath = Join-Path $InstallDir 'Tally-Backup.ps1'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $command = '"{0}" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{1}" -Tray -ConfigPath {2}' -f $psExe, $scriptPath, (ConvertTo-QuotedArgument $resolvedConfigPath)
    Set-ItemProperty -Path $runKeyPath -Name $valueName -Value $command
}
else {
    Remove-ItemProperty -Path $runKeyPath -Name $valueName -ErrorAction SilentlyContinue
}
