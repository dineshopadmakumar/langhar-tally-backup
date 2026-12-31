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
        if ($BucketUri -notmatch '^gs://[^/]+(/.*)?$') {
            throw "Invalid BucketUri '$BucketUri'. Use a Cloud Storage URI like gs://langhar-tally-backup or gs://langhar-tally-backup/folder."
        }
        if ($StableMinutes -lt 0 -or $StableMinutes -gt 1440) {
            throw "StableMinutes must be between 0 and 1440 (got $StableMinutes)."
        }
        if ($GcpProjectId -and $GcpProjectId.Trim() -and $GcpProjectId.Trim() -notmatch '^[A-Za-z0-9][A-Za-z0-9.:-]*$') {
            throw "Invalid GcpProjectId '$GcpProjectId'. Use a Google Cloud project ID like my-project-123."
        }

        $SourcePath = Get-FullPath -Path $SourcePath
        $script:LogPath = Get-FullPath -Path $script:LogPath
        $script:StatePath = Get-FullPath -Path $script:StatePath
        $hashCachePathCandidate = Resolve-HashCachePath -StatePath $script:StatePath -HashCachePath $HashCachePath
        if (-not $hashCachePathCandidate) {
            throw 'Could not determine a path for the local MD5 cache. Use -HashCachePath to set it explicitly.'
        }
        $script:HashCachePath = Get-FullPath -Path $hashCachePathCandidate

        $sourcePathForCheck = Resolve-ComparablePath -Path $SourcePath
        $logPathForCheck = Resolve-ComparablePath -Path $script:LogPath
        $statePathForCheck = Resolve-ComparablePath -Path $script:StatePath
        $hashCachePathForCheck = Resolve-ComparablePath -Path $script:HashCachePath
        if (Test-PathIsWithin -Path $logPathForCheck -ParentPath $sourcePathForCheck) {
            throw "LogPath must be outside the backup source folder: $script:LogPath"
        }
        if (Test-PathIsWithin -Path $statePathForCheck -ParentPath $sourcePathForCheck) {
            throw "StatePath must be outside the backup source folder: $script:StatePath"
        }
        if (Test-PathIsWithin -Path $hashCachePathForCheck -ParentPath $sourcePathForCheck) {
            throw "HashCachePath must be outside the backup source folder: $script:HashCachePath"
        }
        if ($hashCachePathForCheck -eq $statePathForCheck -or $hashCachePathForCheck -eq $logPathForCheck) {
            throw "HashCachePath must be different from StatePath and LogPath: $script:HashCachePath"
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

        $files = @(Get-BackupSourceFiles -SourcePath $SourcePath)
        if ($files.Count -eq 0) {
            throw "No files were found in the backup source folder: $SourcePath"
        }
        $syncResultFileCount = $files.Count

        # Mirror the folder structure below the source path (for example
        # "FY 26-27") directly into the bucket instead of adding a separate
        # company or snapshot segment in front of it.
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
                File         = $file
                FolderPath   = $folderPath
                FileName     = $fileName
                RelativePath = $relativePath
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

        $fingerprint = Get-BackupFingerprint -Files $files -RootPath $SourcePath
        $cacheRelativePaths = @($backupEntries | ForEach-Object { [string]$_.RelativePath })

        if ($DryRun) {
            $dryRunHashCache = Read-LocalMd5Cache -Path $script:HashCachePath
            try {
                $dryRunPlan = New-GcsMirrorUploadPlan -Bucket $bucketName -JsonBase $script:GcsJsonBase -Entries $backupEntries -UploadFolders @($uploadFolders) -HashCache $dryRunHashCache.Entries -HashCacheRevalidateDays $script:HashCacheRevalidateDays
            }
            finally {
                Save-LocalMd5Cache -Path $script:HashCachePath -Cache $dryRunHashCache.Entries -CurrentRelativePaths $cacheRelativePaths
            }
            $dryRunUris = @($uploadFolders | ForEach-Object { 'gs://{0}/{1}' -f $bucketName, $_ })
            $dryRunUri = $dryRunUris[0]
            $dryRunMessage = ("DRY-RUN: would upload {0} file(s) from '{1}' to '{2}' ({3} already in Cloud Storage will be skipped)." -f $dryRunPlan.UploadEntries.Count, $SourcePath, ($dryRunUris -join ', '), $dryRunPlan.SkippedCount)
            Write-Log -Message $dryRunMessage -Event 'sync_dry_run' -Fields ([ordered]@{
                status          = 'dry_run'
                files_total     = $files.Count
                planned_uploads = $dryRunPlan.UploadEntries.Count
                files_skipped   = $dryRunPlan.SkippedCount
                new_versions    = $dryRunPlan.NewVersionCount
                folders         = $uploadFolders.Count
                source          = $SourcePath
                destination     = ($dryRunUris -join ', ')
                company         = $companySegment
                duration_ms     = (Get-SyncDurationMs)
                exit_code       = 0
            })
            Write-Log ("DRY-RUN: plan for company '{0}', {1} folder(s), {2} file(s), {3} new version(s)." -f $companySegment, $uploadFolders.Count, $files.Count, $dryRunPlan.NewVersionCount)
            foreach ($entry in $dryRunPlan.UploadEntries) {
                $dryObjectName = '{0}/{1}' -f $entry.FolderPath, $entry.FileName
                Write-Log ("DRY-RUN: upload '{0}' -> gs://{1}/{2}" -f $entry.File.FullName, $bucketName, $dryObjectName)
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
            if ($null -ne $stateVerifiedUtc) {
                $verifyAge = [DateTime]::UtcNow - $stateVerifiedUtc
                if ($verifyAge -ge [TimeSpan]::Zero -and $verifyAge -lt [TimeSpan]::FromHours([double]$script:RemoteVerifyIntervalHours)) {
                    $stateNeedsRemoteVerify = $false
                }
            }
            if ($stateSnapshotMatches -and $stateNeedsRemoteVerify) {
                Write-Log -Message ("Local backup files match the last uploaded snapshot, but the Cloud Storage listing is due for verification; confirming remote objects.") -Event 'sync_log' -Fields ([ordered]@{
                    status      = 'verifying'
                    files_total = $files.Count
                    source      = $SourcePath
                    destination = $backupUriBase
                    company     = $companySegment
                })
            }
            if ($stateSnapshotMatches -and -not $stateNeedsRemoteVerify) {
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
                    $warmHashCache = Read-LocalMd5Cache -Path $script:HashCachePath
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
                                Save-LocalMd5Cache -Path $script:HashCachePath -Cache $warmHashCache.Entries -CurrentRelativePaths $cacheRelativePaths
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

        Write-Log -Message ("Syncing backup folder(s) '{0}' to {1}." -f (@($uploadFolders) -join "', '"), $backupUriBase) -Event 'sync_started' -Fields ([ordered]@{
            status      = 'running'
            source      = $SourcePath
            destination = $backupUriBase
            company     = $companySegment
            folders     = (@($uploadFolders) -join ', ')
        })

        $targetUris = @($uploadFolders | ForEach-Object { 'gs://{0}/{1}' -f $bucketName, $_ })
        $targetUri = $targetUris[0]

        $hashCache = Read-LocalMd5Cache -Path $script:HashCachePath
        try {
            $mirrorPlan = New-GcsMirrorUploadPlan -Bucket $bucketName -JsonBase $script:GcsJsonBase -Entries $backupEntries -UploadFolders @($uploadFolders) -HashCache $hashCache.Entries -HashCacheRevalidateDays $script:HashCacheRevalidateDays
        }
        finally {
            Save-LocalMd5Cache -Path $script:HashCachePath -Cache $hashCache.Entries -CurrentRelativePaths $cacheRelativePaths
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
            Save-LocalMd5Cache -Path $script:HashCachePath -Cache $hashCache.Entries -CurrentRelativePaths $cacheRelativePaths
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
            $stateDirectory = Split-Path -Parent $script:StatePath
            if ($stateDirectory -and -not (Test-Path -LiteralPath $stateDirectory)) {
                New-Item -ItemType Directory -Path $stateDirectory -Force | Out-Null
            }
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

        $completedMessage = ("Sync completed: {0} (uploaded {1} file(s), skipped {2} unchanged)" -f $targetUri, $uploadEntries.Count, $mirrorPlan.SkippedCount)
        Write-Log -Message $completedMessage -Event 'sync_completed' -Fields ([ordered]@{
            status         = 'success'
            files_total    = $files.Count
            files_uploaded = $uploadEntries.Count
            files_skipped  = $mirrorPlan.SkippedCount
            source         = $SourcePath
            destination    = $targetUri
            company        = $companySegment
            duration_ms    = (Get-SyncDurationMs)
            exit_code      = 0
        })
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
        if (-not $NoCloudLogging -and -not $script:CloudLoggingProjectId) {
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
        if (-not $failureLogged -and $script:CloudLoggingProjectId -and $script:CloudLogBuffer -and -not $script:CloudLogFlushed) {
            try {
                Add-CloudLogBufferEntry -Message "ERROR: $message" -Severity 'ERROR' -Event 'sync_failed' -Fields $errorFields
            }
            catch { }
        }
        [Console]::Error.WriteLine("Tally backup sync failed: $message")
        exit 1
    }
    finally {
        if ($syncResultPath -and $syncResultPathValid) {
            Write-SyncResultFile -Path $syncResultPath -Status $syncResultStatus -Message $syncResultMessage -SnapshotUri $syncResultSnapshotUri -FileCount $syncResultFileCount -CompanyName $syncResultCompany
        }
        # Optional cloud logging runs only after the sync result is durable, in a
        # detached worker with a total flush budget, so a slow logging endpoint
        # cannot delay sync completion or tray feedback.
        try {
            Complete-CloudLogging
        }
        catch { }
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
        $configReady = $script:Config.SourcePath -and ($script:Config.BucketUri -match '^gs://[^/]+(/.*)?$') -and [bool](Get-CompanySegmentFromSourcePath -Path ([string]$script:Config.SourcePath))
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
        $script:MenuItemRun.Add_Click({ Start-SyncRun })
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
        if ($script:RestartEvent) {
            try { $script:RestartEvent.Dispose() } catch { }
            $script:RestartEvent = $null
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
                $launcherLogPath = Join-Path $installDir 'sync-tally-backups.log'
                # Stop a running tray before swapping the installed script so the
                # old process never keeps running old code and no second tray is
                # started just to exit on the single-instance mutex.
                if (Test-TrayProcessRunning) {
                    $trayStopped = Request-TrayRestart -WaitSeconds 15
                    if (-not $trayStopped) {
                        Show-LauncherError ('Tally Backup is already running. Right-click its tray icon, choose Exit, then run this script again to update.')
                        exit 1
                    }
                }
                $installedScriptPath = Join-Path $installDir 'Tally-Backup.ps1'
                Copy-FileAtomic -SourcePath $script:ScriptPath -DestinationPath $installedScriptPath
                Write-LauncherLog -LogPath $launcherLogPath -Message ('Installed Tally Backup v{0}.' -f $script:AppVersion)
                # Only clear a leftover sync result when no sync process holds the
                # single-sync lock; otherwise the tray may still be about to read it.
                Remove-StaleSyncResult -Path (Join-Path $installDir 'sync-tally-backups.result.json') -LogPath $launcherLogPath

                $sourceAssets = Join-Path $sourceDir 'assets'
                $targetAssets = Join-Path $installDir 'assets'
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
                    'fonts\NexaTextPro-Bold.ttf'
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
                                Copy-FileAtomic -SourcePath $sourceAssetPath -DestinationPath $destinationPath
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
                # Only register logon startup once Tally Backup is configured, so
                # cancelling first-run Setup does not leave an HKCU Run entry behind.
                if (Test-ConfigConfigured -Path $startupConfig) {
                    Set-StartupRegistration -ScriptPath $launcherPath -ConfigPath $activeConfigPath -Enabled (Get-ConfigStartWithWindows -Path $startupConfig)
                }
                else {
                    Set-StartupRegistration -ScriptPath $launcherPath -ConfigPath $activeConfigPath -Enabled $false
                }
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
