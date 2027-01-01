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
