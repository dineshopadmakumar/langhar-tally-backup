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
    foreach ($entry in $Entries) {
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

    if (-not $Entries -or $Entries.Count -eq 0) {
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
