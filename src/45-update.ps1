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
        $installerPath = Join-Path ([System.IO.Path]::GetTempPath()) ('Tally-Backup-Setup-{0}.exe' -f $info.Version)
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

function Get-UpdateInstallHelperScript {
    return @'
param(
    [Parameter(Mandatory = $true)][string]$InstallerPath,
    [Parameter(Mandatory = $true)][string]$TrayScriptPath,
    [Parameter(Mandatory = $true)][string]$PowerShellPath,
    [Parameter(Mandatory = $true)][int]$TrayPid,
    [Parameter(Mandatory = $true)][string]$MarkerPath,
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$PreviousVersion = '',
    [string]$ConfigPath = ''
)

$ErrorActionPreference = 'Continue'

# Wait for the tray process to exit so the installer can replace its files.
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
    $stillRunning = $false
    try {
        $trayProcess = [System.Diagnostics.Process]::GetProcessById($TrayPid)
        if ($trayProcess -and -not $trayProcess.HasExited) {
            $stillRunning = $true
        }
    }
    catch {
        $stillRunning = $false
    }
    if (-not $stillRunning) {
        break
    }
    Start-Sleep -Milliseconds 250
}

$exitCode = -1
$errorMessage = ''
try {
    $installerArgs = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    $installProcess = Start-Process -FilePath $InstallerPath -ArgumentList $installerArgs -Wait -PassThru
    if ($installProcess) {
        $exitCode = [int]$installProcess.ExitCode
    }
}
catch {
    $errorMessage = $_.Exception.Message
    $exitCode = -1
}
$installed = ($exitCode -eq 0 -or $exitCode -eq 3010)
if (-not $installed -and -not $errorMessage) {
    $errorMessage = ('The installer exited with code {0}.' -f $exitCode)
}
if ($installed) {
    $installedScriptText = ''
    try {
        $installedScriptText = Get-Content -LiteralPath $TrayScriptPath -Raw -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        $installedScriptText = ''
    }
    $versionMarker = "`$script:AppVersion = '$Version'"
    if (-not $installedScriptText -or $installedScriptText.IndexOf($versionMarker, [System.StringComparison]::Ordinal) -lt 0) {
        $installed = $false
        if (-not $errorMessage) {
            $errorMessage = ('The installed script does not report version {0}.' -f $Version)
        }
    }
}

try {
    $marker = [ordered]@{
        Version         = $Version
        PreviousVersion = $PreviousVersion
        Installed       = [bool]$installed
        ExitCode        = [int]$exitCode
        Error           = [string]$errorMessage
        TimestampUtc    = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $json = $marker | ConvertTo-Json -Depth 3
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($MarkerPath, $json, $utf8NoBom)
}
catch { }

if ($installed) {
    try {
        if (Test-Path -LiteralPath $InstallerPath -PathType Leaf) {
            Remove-Item -LiteralPath $InstallerPath -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

if (Test-Path -LiteralPath $TrayScriptPath -PathType Leaf) {
    $escapedScript = $TrayScriptPath.Replace('"', '\"')
    $trayArgs = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $escapedScript + '" -Tray'
    if ($ConfigPath -and $ConfigPath.Trim()) {
        $escapedConfig = $ConfigPath.Replace('"', '\"')
        $trayArgs += ' -ConfigPath "' + $escapedConfig + '"'
    }
    try {
        Start-Process -FilePath $PowerShellPath -ArgumentList $trayArgs -WindowStyle Hidden
    }
    catch { }
}

try {
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
}
catch { }
'@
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

    $helperPath = ''
    try {
        $helperPath = Join-Path ([System.IO.Path]::GetTempPath()) ('TallyBackupUpdate-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        Write-AtomicTextFile -Path $helperPath -Content (Get-UpdateInstallHelperScript)
        $markerPath = Join-Path $script:AppDir $script:UpdateMarkerFileName
        $psExe = Get-PowerShellExecutable
        $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File {0} -InstallerPath {1} -TrayScriptPath {2} -PowerShellPath {3} -TrayPid {4} -MarkerPath {5} -Version {6} -PreviousVersion {7}' -f (ConvertTo-QuotedArgument $helperPath), (ConvertTo-QuotedArgument ([string]$Pending.InstallerPath)), (ConvertTo-QuotedArgument ([string]$script:ScriptPath)), (ConvertTo-QuotedArgument ([string]$psExe)), $PID, (ConvertTo-QuotedArgument $markerPath), (ConvertTo-QuotedArgument $version), (ConvertTo-QuotedArgument ([string]$script:AppVersion))
        if ($script:ConfigPath -and $script:ConfigPath.Trim()) {
            $arguments += (' -ConfigPath {0}' -f (ConvertTo-QuotedArgument ([string]$script:ConfigPath)))
        }
        $helperProcess = Start-Process -FilePath $psExe -ArgumentList $arguments -WindowStyle Hidden -PassThru
        if ($null -eq $helperProcess) {
            throw 'The update helper could not be started.'
        }
    }
    catch {
        if ($helperPath) {
            try { Remove-Item -LiteralPath $helperPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        # Do not leave the ready pending installer in place: Update-TrayUpdateState
        # retries a ready pending install on every timer tick, which would turn
        # a persistent helper-launch failure into a once-per-second retry loop.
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

    $tempDir = ''
    try { $tempDir = [System.IO.Path]::GetTempPath() } catch { return }
    if (-not $tempDir) {
        return
    }
    $cutoff = [DateTime]::UtcNow.AddHours(-1 * [Math]::Max(1, $MinimumAgeHours))
    $pendingPath = ''
    if ($script:PendingUpdateInstall -and (Test-HasProperty -InputObject $script:PendingUpdateInstall -Name 'InstallerPath')) {
        $pendingPath = [string]$script:PendingUpdateInstall.InstallerPath
    }
    foreach ($pattern in @('Tally-Backup-Setup-*.exe', 'TallyBackupUpdate-*.ps1')) {
        $files = @()
        try {
            $files = @(Get-ChildItem -LiteralPath $tempDir -Filter $pattern -File -ErrorAction SilentlyContinue)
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
