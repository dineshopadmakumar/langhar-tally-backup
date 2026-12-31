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
    $workerScriptPath = ''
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

        # Run the flush from a tiny generated script that only carries the
        # helper functions it needs instead of re-parsing the full app script.
        $workerScriptPath = Join-Path $tempRoot ('tally-backup-cloudflush-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        Write-AtomicTextFile -Path $workerScriptPath -Content (Get-CloudLogFlushWorkerScript)

        $workerArguments = @(
            '-NoProfile',
            '-NonInteractive',
            '-ExecutionPolicy', 'Bypass'
        )
        if ($env:OS -eq 'Windows_NT') {
            $workerArguments += @('-WindowStyle', 'Hidden')
        }
        $workerArguments += @(
            '-File', (ConvertTo-QuotedArgument $workerScriptPath),
            '-JobPath', (ConvertTo-QuotedArgument $jobPath)
        )
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = Get-PowerShellExecutable -ForCurrentHost
        $startInfo.Arguments = ($workerArguments -join ' ')
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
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
        if ($workerScriptPath -and (Test-Path -LiteralPath $workerScriptPath)) {
            try { Remove-Item -LiteralPath $workerScriptPath -Force -ErrorAction SilentlyContinue } catch { }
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

function Get-CloudLogFlushWorkerScript {
    # Emit only the helper functions the flush worker calls (and their
    # dependencies) so it does not parse the whole Tally-Backup.ps1.
    $functionNames = @(
        'Invoke-CloudLogFlushWorkerJob',
        'Add-CloudLogBufferEntry',
        'Add-LocalLogLine',
        'ConvertFrom-DerIntegerBytes',
        'ConvertFrom-PemPrivateKey',
        'ConvertFrom-Pkcs1PrivateKey',
        'ConvertFrom-Pkcs8PrivateKey',
        'ConvertTo-Base64Url',
        'ConvertTo-CloudLogLabelValue',
        'Get-ApiErrorInfo',
        'Get-AuthToken',
        'Get-CloudLogEventName',
        'Get-CloudLogFlushRemainingSeconds',
        'Get-FullPath',
        'Get-GcsHttpClient',
        'Get-HttpResponseErrorInfo',
        'Get-JwtSignatureBytes',
        'Get-MetadataHttpClient',
        'Get-MetadataServerHost',
        'Get-MetadataServerToken',
        'Get-MetadataServerTokenUri',
        'Get-PaddedBytes',
        'Get-ResponseHeaderValue',
        'Get-RetryDelaySeconds',
        'Initialize-LogFile',
        'Invoke-CloudLoggingFlush',
        'Invoke-HttpClientRequest',
        'Invoke-OAuthTokenRequest',
        'New-HttpErrorInfo',
        'Read-AuthorizedUserCredential',
        'Read-DerElement',
        'Read-GoogleCredential',
        'Read-HttpResponseText',
        'Read-ServiceAccount',
        'Send-CloudLogEntries',
        'Test-TransientStatusCode',
        'Write-LocalLogWarning',
        'Write-Log'
    )
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.AppendLine('param([Parameter(Mandatory = $true)][string]$JobPath)')
    [void]$builder.AppendLine('$ProgressPreference = ''SilentlyContinue''')
    foreach ($name in $functionNames) {
        $command = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
        if ($null -eq $command) {
            continue
        }
        $definitionText = ([string]$command.Definition).Replace('$script:', '$global:')
        if ($definitionText -match '^\s*function\s+') {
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
    [void]$builder.AppendLine('$workerScriptPath = $PSCommandPath')
    [void]$builder.AppendLine('try {')
    [void]$builder.AppendLine('    Invoke-CloudLogFlushWorkerJob -JobPath $JobPath')
    [void]$builder.AppendLine('}')
    [void]$builder.AppendLine('finally {')
    [void]$builder.AppendLine('    if ($workerScriptPath -and (Test-Path -LiteralPath $workerScriptPath)) {')
    [void]$builder.AppendLine('        try { Remove-Item -LiteralPath $workerScriptPath -Force -ErrorAction SilentlyContinue } catch { }')
    [void]$builder.AppendLine('    }')
    [void]$builder.AppendLine('}')
    return $builder.ToString()
}
