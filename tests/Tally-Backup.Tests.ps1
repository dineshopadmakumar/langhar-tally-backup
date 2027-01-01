# Pester tests for the pure helper functions in Tally-Backup.ps1.
# Functions are loaded from the script's AST so the script's top-level
# launcher/tray/sync dispatch never runs during tests.
# Run with: Invoke-Pester -Path .\tests

BeforeAll {
    $script:AppScriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Tally-Backup.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:AppScriptPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw ("Tally-Backup.ps1 has parse errors: {0}" -f $parseErrors[0].Message)
    }
    $script:AppAst = $ast

    $functionsToLoad = @(
        'ConvertTo-CompanyPathSegment',
        'ConvertTo-QuotedArgument',
        'ConvertTo-ClampedInt',
        'Test-IsVolatileFilePath',
        'Write-AtomicTextFile',
        'Test-BucketUri',
        'Test-GcpProjectId',
        'Test-HasProperty',
        'Get-LastMatchingLine',
        'Get-DefaultConfig',
        'Read-ConfigFromPath',
        'Save-Config',
        'Clear-CredentialStatusCache',
        'Write-LocalLogWarning',
        'Get-StartupCommand',
        'Get-PowerShellExecutable',
        'Get-FullPath',
        'Get-BackupSourceFiles',
        'Get-BackupFileIdentity',
        'Test-BackupFileIdentityEqual',
        'Remove-UploadedLocalBackupFiles',
        'Get-LocalFileMd5Info',
        'Get-LocalFileMd5InfoCached',
        'Read-LocalMd5Cache',
        'Save-LocalMd5Cache',
        'Set-LocalMd5CacheEntry',
        'Get-LocalMd5CacheEntry',
        'Get-LocalHashForPlanEntry',
        'Get-VersionedFileName',
        'Join-GcsObjectName',
        'Get-VersionNameParts',
        'Get-VersionedLeafObjectName',
        'Get-VersionedObjectNames',
        'Get-VersionedObjectNamesFromSortedLeaves',
        'Add-GcsExistingObjects',
        'New-GcsMirrorUploadPlan',
        'Send-GcsUploadBatch',
        'New-HttpErrorInfo',
        'Get-Md5HexFromBase64',
        'Get-BackupFingerprint',
        'Resolve-HashCachePath',
        'Get-LocalMd5CacheScope',
        'Get-RetryDelaySeconds',
        'Test-TransientStatusCode',
        'Get-SyncErrorType',
        'Resolve-ComparablePath',
        'Test-PathIsWithin',
        'Get-CloudLogEventName',
        'ConvertTo-CloudLogLabelValue',
        'Add-CloudLogBufferEntry',
        'Write-Log',
        'Test-AppVersionString',
        'ConvertTo-AppVersionParts',
        'Compare-AppVersion',
        'Test-AppUpdateAvailable',
        'ConvertTo-UpdateInfoFromRelease',
        'Get-BytesSha256Hex',
        'Test-UpdateDigestMatch'
    )
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    foreach ($definition in $definitions) {
        if ($functionsToLoad -contains $definition.Name) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
    }
}

Describe 'ConvertTo-CompanyPathSegment' {
    It 'normalises spaces and punctuation to a hyphenated lowercase segment' {
        ConvertTo-CompanyPathSegment -Name 'Acme & Co' | Should -Be 'acme-co'
    }

    It 'strips combining marks from accented names' {
        ConvertTo-CompanyPathSegment -Name '  Café Pvt. Ltd.  ' | Should -Be 'cafe-pvt-ltd'
    }

    It 'returns empty for empty or symbol-only names' {
        ConvertTo-CompanyPathSegment -Name '' | Should -Be ''
        ConvertTo-CompanyPathSegment -Name '   ' | Should -Be ''
        ConvertTo-CompanyPathSegment -Name '___' | Should -Be ''
    }

    It 'truncates to 63 characters without a trailing hyphen' {
        $segment = ConvertTo-CompanyPathSegment -Name ('a' * 80)
        ($segment.Length -le 63) | Should -Be $true
        $segment | Should -Not -Match '-$'
    }
}

Describe 'Get-VersionedFileName' {
    It 'inserts the version suffix before the extension' {
        Get-VersionedFileName -FileName 'TDBK1800_100000.001' -VersionSuffix '20261231-223500' |
            Should -Be 'TDBK1800_100000-20261231-223500.001'
    }

    It 'appends the version suffix when there is no extension' {
        Get-VersionedFileName -FileName 'ledger' -VersionSuffix '20261231-223500' | Should -Be 'ledger-20261231-223500'
    }
}

Describe 'Get-VersionNameParts' {
    It 'returns the version prefix and extension for a file name' {
        $parts = Get-VersionNameParts -FileName 'TDBK1800_100000.001'
        $parts.Prefix | Should -Be 'TDBK1800_100000-'
        $parts.Extension | Should -Be '.001'
    }

    It 'handles a file name without an extension' {
        $parts = Get-VersionNameParts -FileName 'ledger'
        $parts.Prefix | Should -Be 'ledger-'
        $parts.Extension | Should -Be ''
    }
}

Describe 'Get-VersionedObjectNames' {
    It 'returns only timestamped and legacy hashed version names for the file' {
        $leaves = New-Object System.Collections.Generic.List[string]
        foreach ($leaf in @(
            'TDBK1800_100000.001',
            'TDBK1800_100000-20261231-223500.001',
            'TDBK1800_100000-20261231-223500-2.001',
            'TDBK1800_100000-abcdef123456.001',
            'TDBK1800_100000-other.001'
        )) {
            [void]$leaves.Add($leaf)
        }
        $names = @(Get-VersionedObjectNames -FolderPath 'FY 26-27' -FileName 'TDBK1800_100000.001' -FolderLeaves $leaves)
        $names.Count | Should -Be 3
        $names[0] | Should -Be 'FY 26-27/TDBK1800_100000-20261231-223500.001'
        $names[1] | Should -Be 'FY 26-27/TDBK1800_100000-20261231-223500-2.001'
        $names[2] | Should -Be 'FY 26-27/TDBK1800_100000-abcdef123456.001'
    }

    It 'returns no names when the folder has no objects' {
        @(Get-VersionedObjectNames -FolderPath 'FY 26-27' -FileName 'TDBK1800_100000.001' -FolderLeaves $null).Count | Should -Be 0
    }
}

Describe 'Get-Md5HexFromBase64' {
    It 'converts a valid MD5 base64 string to lowercase hex' {
        Get-Md5HexFromBase64 -Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' | Should -Be 'd41d8cd98f00b204e9800998ecf8427e'
    }

    It 'returns empty for empty, invalid or wrong-length input' {
        Get-Md5HexFromBase64 -Base64 '' | Should -Be ''
        Get-Md5HexFromBase64 -Base64 'not-base64!' | Should -Be ''
        Get-Md5HexFromBase64 -Base64 'AAAA' | Should -Be ''
    }
}

Describe 'Test-IsVolatileFilePath' {
    It 'flags OS noise, Office lock files and partial downloads' {
        Test-IsVolatileFilePath -Path 'C:\backup\Thumbs.db' | Should -Be $true
        Test-IsVolatileFilePath -Path '/backup/.DS_Store' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\~$ledger.xlsx' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.tmp' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.TEMP' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.lck' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.lock' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.crdownload' | Should -Be $true
        Test-IsVolatileFilePath -Path 'C:\backup\data.part' | Should -Be $true
    }

    It 'keeps normal Tally data files' {
        Test-IsVolatileFilePath -Path 'C:\backup\TDBK1800_100000.001' | Should -Be $false
        Test-IsVolatileFilePath -Path '' | Should -Be $false
    }
}

Describe 'ConvertTo-QuotedArgument' {
    It 'leaves arguments without whitespace or quotes bare' {
        ConvertTo-QuotedArgument -Value 'simple' | Should -Be 'simple'
    }

    It 'quotes empty strings' {
        ConvertTo-QuotedArgument -Value '' | Should -Be '""'
    }

    It 'quotes and escapes embedded quotes and trailing backslashes' {
        ConvertTo-QuotedArgument -Value 'has space' | Should -Be '"has space"'
        ConvertTo-QuotedArgument -Value 'a"b' | Should -Be '"a\"b"'
        ConvertTo-QuotedArgument -Value 'C:\my dir\' | Should -Be '"C:\my dir\\"'
    }
}

Describe 'ConvertTo-ClampedInt' {
    It 'clamps valid integers and falls back to the default' {
        ConvertTo-ClampedInt -Value '5' -Minimum 1 -Maximum 10 -Default 3 | Should -Be 5
        ConvertTo-ClampedInt -Value '0' -Minimum 1 -Maximum 10 -Default 3 | Should -Be 1
        ConvertTo-ClampedInt -Value '99' -Minimum 1 -Maximum 10 -Default 3 | Should -Be 10
        ConvertTo-ClampedInt -Value 'abc' -Minimum 1 -Maximum 10 -Default 3 | Should -Be 3
        ConvertTo-ClampedInt -Value $null -Minimum 1 -Maximum 10 -Default 3 | Should -Be 3
    }
}

Describe 'Get-RetryDelaySeconds' {
    It 'returns 1 second for the first attempt (base 1, full jitter)' {
        Get-RetryDelaySeconds -Attempt 1 | Should -Be 1
    }

    It 'stays within the jittered exponential bounds' {
        for ($i = 0; $i -lt 40; $i++) {
            $delay = Get-RetryDelaySeconds -Attempt 5
            ($delay -ge 1 -and $delay -le 16) | Should -Be $true
        }
        for ($i = 0; $i -lt 40; $i++) {
            $delay = Get-RetryDelaySeconds -Attempt 12
            ($delay -ge 1 -and $delay -le 30) | Should -Be $true
        }
    }

    It 'honours Retry-After with small jitter and a 60 second cap' {
        for ($i = 0; $i -lt 20; $i++) {
            $delay = Get-RetryDelaySeconds -Attempt 1 -RetryAfter '10'
            ($delay -ge 10 -and $delay -le 11) | Should -Be $true
        }
        ((Get-RetryDelaySeconds -Attempt 1 -RetryAfter '600') -le 60) | Should -Be $true
        ((Get-RetryDelaySeconds -Attempt 1 -RetryAfter '120') -le 60) | Should -Be $true
    }
}

Describe 'Test-TransientStatusCode' {
    It 'treats transport errors and 408/429/5xx as transient' {
        foreach ($code in @(0, 408, 429, 500, 502, 503, 504)) {
            Test-TransientStatusCode -StatusCode $code | Should -Be $true
        }
    }

    It 'does not treat other codes as transient' {
        foreach ($code in @(200, 301, 400, 401, 403, 404, 412)) {
            Test-TransientStatusCode -StatusCode $code | Should -Be $false
        }
    }
}

Describe 'Get-SyncErrorType' {
    It 'classifies auth failures' {
        Get-SyncErrorType -Message 'Cloud Storage request failed (HTTP 403): forbidden' -PathsValidated $true | Should -Be 'auth'
        Get-SyncErrorType -Message 'No Google Cloud credentials were found.' -PathsValidated $false | Should -Be 'auth'
    }

    It 'classifies validation failures before paths are validated' {
        Get-SyncErrorType -Message 'Missing required parameter: SourcePath.' -PathsValidated $false | Should -Be 'validation'
    }

    It 'classifies a source change during upload' {
        Get-SyncErrorType -Message 'The source backup changed during upload. The next run will retry.' -PathsValidated $true | Should -Be 'source_changed'
    }

    It 'classifies network failures' {
        Get-SyncErrorType -Message 'The request timed out.' -PathsValidated $true | Should -Be 'network'
        Get-SyncErrorType -Message 'HTTP 503 Service Unavailable' -PathsValidated $true | Should -Be 'network'
    }

    It 'classifies upload failures and falls back to sync' {
        Get-SyncErrorType -Message 'Uploaded file count mismatch: expected 2, uploaded 1.' -PathsValidated $true -UploadStarted $true | Should -Be 'upload'
        Get-SyncErrorType -Message 'No files were found in the backup source folder.' -PathsValidated $true -UploadStarted $false | Should -Be 'sync'
    }
}

Describe 'Resolve-HashCachePath' {
    It 'derives the cache name from a *.state.json path' {
        $statePath = Join-Path (Join-Path '/tmp' 'tally') 'sync-tally-backups.state.json'
        $expected = Join-Path (Join-Path '/tmp' 'tally') 'sync-tally-backups.hashcache.json'
        Resolve-HashCachePath -StatePath $statePath | Should -Be $expected
    }

    It 'appends .hashcache.json for other state names' {
        $statePath = Join-Path '/tmp' 'custom.json'
        $expected = Join-Path '/tmp' 'custom.json.hashcache.json'
        Resolve-HashCachePath -StatePath $statePath | Should -Be $expected
    }

    It 'prefers an explicit cache path' {
        Resolve-HashCachePath -StatePath (Join-Path '/tmp' 'a.state.json') -HashCachePath ' C:\cache\hashes.json ' |
            Should -Be 'C:\cache\hashes.json'
    }
}

Describe 'Test-PathIsWithin' {
    It 'accepts the folder itself and paths below it' {
        $parent = Join-Path $TestDrive 'backup'
        $child = Join-Path $parent 'FY 26-27'
        New-Item -ItemType Directory -Path $child -Force | Out-Null
        $file = Join-Path $child 'TDBK1800_100000.001'
        Set-Content -LiteralPath $file -Value 'x'

        Test-PathIsWithin -Path $parent -ParentPath $parent | Should -Be $true
        Test-PathIsWithin -Path $file -ParentPath $parent | Should -Be $true
        Test-PathIsWithin -Path (Join-Path $child 'missing.txt') -ParentPath $parent | Should -Be $true
    }

    It 'rejects sibling folders sharing a prefix' {
        $parent = Join-Path $TestDrive 'backup'
        $sibling = Join-Path $TestDrive 'backup-old'
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
        New-Item -ItemType Directory -Path $sibling -Force | Out-Null

        Test-PathIsWithin -Path $sibling -ParentPath $parent | Should -Be $false
    }
}

Describe 'Get-BackupFingerprint' {
    It 'returns the same hash for unchanged files and changes when metadata changes' {
        $root = Join-Path $TestDrive 'source'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $first = Join-Path $root 'a.001'
        $second = Join-Path $root 'b.001'
        Set-Content -LiteralPath $first -Value 'alpha'
        Set-Content -LiteralPath $second -Value 'bravo'

        $files = @([System.IO.FileInfo[]](Get-ChildItem -LiteralPath $root -File | Sort-Object FullName))
        $hash1 = Get-BackupFingerprint -Files $files -RootPath $root
        $hash2 = Get-BackupFingerprint -Files $files -RootPath $root

        $hash1 | Should -Match '^[0-9a-f]{64}$'
        $hash2 | Should -Be $hash1

        (Get-Item -LiteralPath $first).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-5)
        $changedFiles = @([System.IO.FileInfo[]](Get-ChildItem -LiteralPath $root -File | Sort-Object FullName))
        $hash3 = Get-BackupFingerprint -Files $changedFiles -RootPath $root
        $hash3 | Should -Not -Be $hash1
    }
}

Describe 'ConvertTo-CloudLogLabelValue' {
    It 'lowercases machine names so Cloud Logging labels stay valid' {
        ConvertTo-CloudLogLabelValue -Value 'DESKTOP-4F2K9LQ' | Should -Be 'desktop-4f2k9lq'
    }

    It 'replaces invalid characters and trims separators' {
        ConvertTo-CloudLogLabelValue -Value '  My.Laptop/01  ' | Should -Be 'my-laptop-01'
    }

    It 'returns empty for empty input' {
        ConvertTo-CloudLogLabelValue -Value '' | Should -Be ''
        ConvertTo-CloudLogLabelValue -Value '   ' | Should -Be ''
    }

    It 'truncates to 63 characters' {
        $label = ConvertTo-CloudLogLabelValue -Value ('A' * 80)
        $label.Length | Should -Be 63
        $label | Should -Match '^[a-z0-9_-]+$'
    }
}

Describe 'Get-CloudLogEventName' {
    It 'maps log line prefixes to structured event names' {
        Get-CloudLogEventName -Message 'ERROR: failed' | Should -Be 'sync_failed'
        Get-CloudLogEventName -Message 'Sync completed: gs://b/x' | Should -Be 'sync_completed'
        Get-CloudLogEventName -Message 'Skipped: this backup snapshot was already uploaded.' | Should -Be 'sync_skipped'
        Get-CloudLogEventName -Message "Syncing backup folder(s) 'FY' to gs://b/FY." | Should -Be 'sync_started'
        Get-CloudLogEventName -Message 'DRY-RUN: would upload 0 file(s)' | Should -Be 'sync_dry_run'
        Get-CloudLogEventName -Message 'Uploading 2 new file(s)' | Should -Be 'sync_log'
    }
}

Describe 'Cloud log buffering' {
    It 'buffers the first entry into a new empty buffer' {
        $script:CloudLogBuffer = New-Object System.Collections.ArrayList
        $script:CloudLogFlushed = $false
        Add-CloudLogBufferEntry -Message 'Sync completed: gs://b/x' -Event 'sync_completed' -Fields ([ordered]@{ status = 'success'; exit_code = 0 })
        $script:CloudLogBuffer.Count | Should -Be 1
        $script:CloudLogBuffer[0].Event | Should -Be 'sync_completed'
        $script:CloudLogBuffer[0].Severity | Should -Be 'INFO'
        $script:CloudLogBuffer[0].Fields['status'] | Should -Be 'success'
    }

    It 'buffers log lines written through Write-Log' {
        function Add-LocalLogLine { param([Parameter(Mandatory = $true)][string]$Line) }
        $script:CloudLogBuffer = New-Object System.Collections.ArrayList
        $script:CloudLogFlushed = $false
        Write-Log -Message 'ERROR: upload failed' -Event 'sync_failed' -Severity 'ERROR' -Fields ([ordered]@{ error_type = 'upload' })
        $script:CloudLogBuffer.Count | Should -Be 1
        $script:CloudLogBuffer[0].Event | Should -Be 'sync_failed'
        $script:CloudLogBuffer[0].Severity | Should -Be 'ERROR'
    }

    It 'ignores entries after the buffer has been flushed' {
        $script:CloudLogBuffer = New-Object System.Collections.ArrayList
        $script:CloudLogFlushed = $true
        Add-CloudLogBufferEntry -Message 'late' -Event 'sync_log' -Fields $null
        $script:CloudLogBuffer.Count | Should -Be 0
    }
}

Describe 'Config read and write' {
    It 'clamps out-of-range values and round-trips settings' {
        $path = Join-Path $TestDrive 'sync-tally-backups.config.json'
        $config = Get-DefaultConfig
        $config.SourcePath = 'C:\TallyBackups\Acme'
        $config.BucketUri = 'gs://bucket/folder'
        $config.SyncIntervalMinutes = 9999
        $config.StableMinutes = -5
        $config.DeleteUploadedFiles = $true
        $config.VerifyRemoteEverySync = $true
        Save-Config -Config $config -Path $path

        $loaded = Read-ConfigFromPath -Path $path
        $loaded.SourcePath | Should -Be 'C:\TallyBackups\Acme'
        $loaded.BucketUri | Should -Be 'gs://bucket/folder'
        $loaded.SyncIntervalMinutes | Should -Be 1440
        $loaded.StableMinutes | Should -Be 0
        $loaded.DeleteUploadedFiles | Should -Be $true
        $loaded.VerifyRemoteEverySync | Should -Be $true
        (Get-DefaultConfig).DeleteUploadedFiles | Should -Be $false
        (Get-DefaultConfig).VerifyRemoteEverySync | Should -Be $false
    }

    It 'preserves a corrupt config and falls back to defaults' {
        function Add-LocalLogLine { param([Parameter(Mandatory = $true)][string]$Line) }
        $script:CloudLogBuffer = $null
        $path = Join-Path $TestDrive 'corrupt.config.json'
        Set-Content -LiteralPath $path -Value '{not valid json'

        $loaded = Read-ConfigFromPath -Path $path
        $loaded.SourcePath | Should -Be ''
        (Test-Path -LiteralPath ($path + '.corrupt')) | Should -Be $true
        (Test-Path -LiteralPath $path) | Should -Be $false
    }

    It 'keeps the installer config template in sync with Get-DefaultConfig' {
        $repoRoot = Split-Path -Parent $script:AppScriptPath
        $templatePath = Join-Path (Join-Path $repoRoot 'installer') 'sync-tally-backups.config.json'
        $template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json
        $defaults = Get-DefaultConfig
        $templateNames = @($template.PSObject.Properties.Name | Sort-Object)
        $defaultNames = @($defaults.PSObject.Properties.Name | Sort-Object)
        @(Compare-Object -ReferenceObject $defaultNames -DifferenceObject $templateNames).Count | Should -Be 0
    }
}

Describe 'Validation helpers' {
    It 'accepts only gs:// bucket URIs' {
        Test-BucketUri -BucketUri 'gs://langhar-tally-backup' | Should -Be $true
        Test-BucketUri -BucketUri 'gs://langhar-tally-backup/folder' | Should -Be $true
        Test-BucketUri -BucketUri 's3://bucket' | Should -Be $false
        Test-BucketUri -BucketUri '' | Should -Be $false
    }

    It 'allows an empty project ID and rejects invalid ones' {
        Test-GcpProjectId -GcpProjectId '' | Should -Be $true
        Test-GcpProjectId -GcpProjectId '  ' | Should -Be $true
        Test-GcpProjectId -GcpProjectId 'my-project-123' | Should -Be $true
        Test-GcpProjectId -GcpProjectId 'my project' | Should -Be $false
    }

    It 'returns the last matching log line' {
        $lines = @('first', 'ERROR: one', 'middle', 'ERROR: two')
        Get-LastMatchingLine -Lines $lines -Pattern '^ERROR:' | Should -Be 'ERROR: two'
        Get-LastMatchingLine -Lines $lines -Pattern '^Skipped:' | Should -BeNullOrEmpty
        Get-LastMatchingLine -Lines $null -Pattern '^ERROR:' | Should -BeNullOrEmpty
    }

    It 'creates error info objects from records and messages' {
        $info = New-HttpErrorInfo -Message 'failed'
        $info.StatusCode | Should -Be 0
        $info.Message | Should -Be 'failed'
        $info.RetryAfter | Should -Be ''
        Test-HasProperty -InputObject $info -Name 'Message' | Should -Be $true
        Test-HasProperty -InputObject $info -Name 'Missing' | Should -Be $false
    }
}

Describe 'Get-StartupCommand' {
    It 'builds a tray startup command with a quoted config path' {
        $command = Get-StartupCommand -ScriptPath 'C:\Apps\Tally Backup\Tally-Backup.ps1' -ConfigPath 'C:\My Config\cfg.json'
        $command | Should -Match '-Tray'
        $command | Should -Match 'Tally Backup\\Tally-Backup\.ps1'
        $command | Should -Match '"C:\\My Config\\cfg\.json"'
    }
}

Describe 'Get-BackupSourceFiles' {
    It 'lists normal files recursively and skips volatile files' {
        $root = Join-Path $TestDrive 'source'
        $sub = Join-Path $root 'FY 26-27'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'a.001') -Value 'a'
        Set-Content -LiteralPath (Join-Path $root 'Thumbs.db') -Value 'x'
        Set-Content -LiteralPath (Join-Path $root 'data.tmp') -Value 'x'
        Set-Content -LiteralPath (Join-Path $sub 'b.001') -Value 'b'

        $files = @(Get-BackupSourceFiles -SourcePath $root)
        $names = @($files | ForEach-Object { $_.Name } | Sort-Object)
        $names.Count | Should -Be 2
        $names[0] | Should -Be 'a.001'
        $names[1] | Should -Be 'b.001'
    }
}

Describe 'Remove-UploadedLocalBackupFiles' {
    It 'deletes a verified local file and reports the freed bytes' {
        $source = Join-Path $TestDrive 'cleanup-source'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $filePath = Join-Path $source 'TDBK1800_100000.001'
        Set-Content -LiteralPath $filePath -Value 'tally backup data'
        $fileInfo = [System.IO.FileInfo]::new($filePath)
        $null = $fileInfo.Length
        $entries = @([pscustomobject]@{ File = $fileInfo; RelativePath = 'TDBK1800_100000.001' })

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 1
        $result.FailedCount | Should -Be 0
        $result.DeletedBytes | Should -Be $fileInfo.Length
        (Test-Path -LiteralPath $filePath) | Should -Be $false
    }

    It 'permanently deletes a read-only file without using the Recycle Bin' {
        $source = Join-Path $TestDrive 'cleanup-readonly'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $filePath = Join-Path $source 'readonly.001'
        Set-Content -LiteralPath $filePath -Value 'read only backup'
        [System.IO.File]::SetAttributes($filePath, [System.IO.FileAttributes]::ReadOnly)
        $fileInfo = [System.IO.FileInfo]::new($filePath)
        $null = $fileInfo.Length
        $entries = @([pscustomobject]@{ File = $fileInfo; RelativePath = 'readonly.001' })

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 1
        $result.FailedCount | Should -Be 0
        (Test-Path -LiteralPath $filePath) | Should -Be $false
    }

    It 'keeps a file that changed after it was listed for upload' {
        $source = Join-Path $TestDrive 'cleanup-changed'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $filePath = Join-Path $source 'changed.001'
        Set-Content -LiteralPath $filePath -Value 'first'
        $fileInfo = [System.IO.FileInfo]::new($filePath)
        $null = $fileInfo.Length
        $null = $fileInfo.LastWriteTimeUtc
        [System.IO.File]::AppendAllText($filePath, ' second')
        $entries = @([pscustomobject]@{ File = $fileInfo; RelativePath = 'changed.001' })

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 0
        $result.FailedCount | Should -Be 1
        $result.Failed[0].Reason | Should -Match 'changed'
        (Test-Path -LiteralPath $filePath) | Should -Be $true
    }

    It 'refuses to delete a file outside the backup source folder' {
        $source = Join-Path $TestDrive 'cleanup-inside'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $outsidePath = Join-Path $TestDrive 'outside.001'
        Set-Content -LiteralPath $outsidePath -Value 'do not delete'
        $fileInfo = [System.IO.FileInfo]::new($outsidePath)
        $null = $fileInfo.Length
        $entries = @([pscustomobject]@{ File = $fileInfo; RelativePath = '../outside.001' })

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 0
        $result.FailedCount | Should -Be 1
        $result.Failed[0].Reason | Should -Match 'outside'
        (Test-Path -LiteralPath $outsidePath) | Should -Be $true
    }

    It 'skips files that are already gone' {
        $source = Join-Path $TestDrive 'cleanup-missing'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $missingPath = Join-Path $source 'missing.001'
        $fileInfo = [System.IO.FileInfo]::new($missingPath)
        $entries = @([pscustomobject]@{ File = $fileInfo; RelativePath = 'missing.001' })

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 0
        $result.SkippedCount | Should -Be 1
        $result.FailedCount | Should -Be 0
    }

    It 'deletes every file from a generic list built by the sync engine' {
        $source = Join-Path $TestDrive 'cleanup-list'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        $fileA = Join-Path $source 'a.001'
        $fileB = Join-Path $source 'b.001'
        Set-Content -LiteralPath $fileA -Value 'first backup'
        Set-Content -LiteralPath $fileB -Value 'second backup'
        $files = @(Get-BackupSourceFiles -SourcePath $source)
        $entries = New-Object System.Collections.Generic.List[object]
        foreach ($file in $files) {
            [void]$entries.Add([pscustomobject]@{ File = $file; RelativePath = $file.Name })
        }

        $result = Remove-UploadedLocalBackupFiles -Entries $entries -SourcePath $source

        $result.DeletedCount | Should -Be 2
        $result.FailedCount | Should -Be 0
        (Test-Path -LiteralPath $fileA) | Should -Be $false
        (Test-Path -LiteralPath $fileB) | Should -Be $false
    }
}

Describe 'Send-GcsUploadBatch' {
    It 'returns zero for an empty upload plan so already-uploaded files can still be cleaned up' {
        $empty = New-Object System.Collections.Generic.List[object]
        (Send-GcsUploadBatch -Bucket 'test-bucket' -Entries $empty) | Should -Be 0
    }
}

Describe 'MD5 hash cache' {
    It 'saves, reloads and prunes entries' {
        $script:HashCacheDirty = $false
        $cache = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
        $nowTicks = [DateTime]::UtcNow.Ticks
        Set-LocalMd5CacheEntry -Cache $cache -RelativePath 'FY/a.001' -Length 5 -LastWriteUtcTicks 100 -CreationUtcTicks 50 -Md5Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' -ValidatedUtcTicks $nowTicks
        $script:HashCacheDirty | Should -Be $true

        $path = Join-Path $TestDrive 'sync-tally-backups.hashcache.json'
        Save-LocalMd5Cache -Path $path -Cache $cache -CurrentRelativePaths @('FY/a.001')
        (Test-Path -LiteralPath $path) | Should -Be $true
        $script:HashCacheDirty | Should -Be $false

        $loaded = Read-LocalMd5Cache -Path $path
        $loaded.Loaded | Should -Be $true
        $loaded.Entries.ContainsKey('FY/a.001') | Should -Be $true
        $loaded.Entries['FY/a.001'].Md5Hex | Should -Be 'd41d8cd98f00b204e9800998ecf8427e'

        Set-LocalMd5CacheEntry -Cache $cache -RelativePath 'stale.001' -Length 1 -LastWriteUtcTicks 1 -CreationUtcTicks 1 -Md5Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' -ValidatedUtcTicks $nowTicks
        Save-LocalMd5Cache -Path $path -Cache $cache -CurrentRelativePaths @('FY/a.001')
        $reloaded = Read-LocalMd5Cache -Path $path
        $reloaded.Entries.ContainsKey('stale.001') | Should -Be $false
    }

    It 'discards entries when the cache scope changes' {
        $script:HashCacheDirty = $false
        $cache = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
        $nowTicks = [DateTime]::UtcNow.Ticks
        Set-LocalMd5CacheEntry -Cache $cache -RelativePath 'FY/a.001' -Length 5 -LastWriteUtcTicks 100 -CreationUtcTicks 50 -Md5Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' -ValidatedUtcTicks $nowTicks
        $path = Join-Path $TestDrive 'scoped.hashcache.json'
        Save-LocalMd5Cache -Path $path -Cache $cache -CurrentRelativePaths @('FY/a.001') -CacheScope 'scope-a'

        $script:HashCacheDirty = $false
        $same = Read-LocalMd5Cache -Path $path -CacheScope 'scope-a'
        $same.Loaded | Should -Be $true
        $same.Entries.ContainsKey('FY/a.001') | Should -Be $true

        $script:HashCacheDirty = $false
        $other = Read-LocalMd5Cache -Path $path -CacheScope 'scope-b'
        $other.Entries.Count | Should -Be 0
        $script:HashCacheDirty | Should -Be $true

        $script:HashCacheDirty = $false
        $unscoped = Read-LocalMd5Cache -Path $path
        $unscoped.Entries.ContainsKey('FY/a.001') | Should -Be $true
    }

    It 'rejects cache entries that changed identity or are too old' {
        $nowTicks = [DateTime]::UtcNow.Ticks
        $cache = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList ([System.StringComparer]::Ordinal)
        Set-LocalMd5CacheEntry -Cache $cache -RelativePath 'FY/a.001' -Length 5 -LastWriteUtcTicks 100 -CreationUtcTicks 50 -Md5Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' -ValidatedUtcTicks $nowTicks
        $identity = [pscustomobject]@{ Length = 5; LastWriteUtcTicks = 100; CreationUtcTicks = 50 }
        $valid = Get-LocalMd5CacheEntry -Cache $cache -RelativePath 'FY/a.001' -Identity $identity -RevalidateDays 30
        ($null -ne $valid) | Should -Be $true

        $changed = [pscustomobject]@{ Length = 6; LastWriteUtcTicks = 100; CreationUtcTicks = 50 }
        ($null -eq (Get-LocalMd5CacheEntry -Cache $cache -RelativePath 'FY/a.001' -Identity $changed -RevalidateDays 30)) | Should -Be $true

        $oldTicks = [DateTime]::UtcNow.AddDays(-31).Ticks
        Set-LocalMd5CacheEntry -Cache $cache -RelativePath 'old.001' -Length 5 -LastWriteUtcTicks 100 -CreationUtcTicks 50 -Md5Base64 '1B2M2Y8AsgTpgAmY7PhCfg==' -ValidatedUtcTicks $oldTicks
        ($null -eq (Get-LocalMd5CacheEntry -Cache $cache -RelativePath 'old.001' -Identity $identity -RevalidateDays 30)) | Should -Be $true
    }
}

Describe 'Get-LocalMd5CacheScope' {
    It 'changes when the source or destination changes' {
        $sourceA = Join-Path $TestDrive 'acme'
        $sourceB = Join-Path $TestDrive 'beta'
        $base = Get-LocalMd5CacheScope -SourcePath $sourceA -BucketName 'bucket-a' -BucketFolderPrefix 'root' -CompanySegment 'acme'
        $otherSource = Get-LocalMd5CacheScope -SourcePath $sourceB -BucketName 'bucket-a' -BucketFolderPrefix 'root' -CompanySegment 'acme'
        $otherBucket = Get-LocalMd5CacheScope -SourcePath $sourceA -BucketName 'bucket-b' -BucketFolderPrefix 'root' -CompanySegment 'acme'
        $otherPrefix = Get-LocalMd5CacheScope -SourcePath $sourceA -BucketName 'bucket-a' -BucketFolderPrefix 'other' -CompanySegment 'acme'
        $otherCompany = Get-LocalMd5CacheScope -SourcePath $sourceA -BucketName 'bucket-a' -BucketFolderPrefix 'root' -CompanySegment 'beta'
        $base | Should -Not -Be $otherSource
        $base | Should -Not -Be $otherBucket
        $base | Should -Not -Be $otherPrefix
        $base | Should -Not -Be $otherCompany
    }
}

Describe 'Versioned object index' {
    It 'matches Get-VersionedObjectNames using a sorted leaf index' {
        $leaves = @(
            'TDBK1800_100000.001',
            'TDBK1800_100000-20261231-223500.001',
            'TDBK1800_100000-20261231-223500-2.001',
            'TDBK1800_100000-abcdef123456.001',
            'TDBK1800_100000-other.001',
            'other-20261231-223500.001'
        )
        $leafList = New-Object System.Collections.Generic.List[string]
        foreach ($leaf in $leaves) { [void]$leafList.Add($leaf) }
        $sortedLeaves = [string[]]@($leaves | Sort-Object)
        [System.Array]::Sort($sortedLeaves, [System.Collections.IComparer][System.StringComparer]::Ordinal)

        $expected = @(Get-VersionedObjectNames -FolderPath 'FY 26-27' -FileName 'TDBK1800_100000.001' -FolderLeaves $leafList | Sort-Object)
        $actual = @(Get-VersionedObjectNamesFromSortedLeaves -FolderPath 'FY 26-27' -FileName 'TDBK1800_100000.001' -SortedLeaves $sortedLeaves | Sort-Object)
        $actual.Count | Should -Be $expected.Count
        for ($i = 0; $i -lt $expected.Count; $i++) {
            $actual[$i] | Should -Be $expected[$i]
        }
    }
}

Describe 'New-GcsMirrorUploadPlan' {
    BeforeEach {
        $script:planFolder = Join-Path $TestDrive ('plan-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:planFolder -Force | Out-Null
        $script:planFile = Join-Path $script:planFolder 'TDBK1800_100000.001'
        Set-Content -LiteralPath $script:planFile -Value 'new-data' -NoNewline
        $fileInfo = [System.IO.FileInfo]::new($script:planFile)
        $script:planEntry = [pscustomobject]@{
            File         = $fileInfo
            FolderPath   = 'FY 26-27'
            FileName     = 'TDBK1800_100000.001'
            RelativePath = 'FY 26-27/TDBK1800_100000.001'
        }
        $script:localMd5 = (Get-LocalFileMd5Info -Path $script:planFile).Base64
        $script:localSize = [string]$fileInfo.Length
        $script:emptyMd5 = '1B2M2Y8AsgTpgAmY7PhCfg=='
        $script:emptySize = '0'
    }

    It 'skips a file whose content already exists under its base name' {
        $items = @([pscustomobject]@{ name = 'FY 26-27/TDBK1800_100000.001'; md5Hash = $script:localMd5; size = $script:localSize })
        function Invoke-GcsJsonRequest { param($Method, $Uri) return [pscustomobject]@{ items = $items } }
        $plan = New-GcsMirrorUploadPlan -Bucket 'test-bucket' -JsonBase 'https://example.invalid/storage/v1' -Entries @($script:planEntry) -UploadFolders @('FY 26-27') -HashCache $null -VersionTimestamp '20261231-223500'
        $plan.SkippedCount | Should -Be 1
        $plan.UploadEntries.Count | Should -Be 0
    }

    It 'skips a file whose content exists under a timestamped version name' {
        $items = @([pscustomobject]@{ name = 'FY 26-27/TDBK1800_100000-20260101-010101.001'; md5Hash = $script:localMd5; size = $script:localSize })
        function Invoke-GcsJsonRequest { param($Method, $Uri) return [pscustomobject]@{ items = $items } }
        $plan = New-GcsMirrorUploadPlan -Bucket 'test-bucket' -JsonBase 'https://example.invalid/storage/v1' -Entries @($script:planEntry) -UploadFolders @('FY 26-27') -HashCache $null -VersionTimestamp '20261231-223500'
        $plan.SkippedCount | Should -Be 1
        $plan.UploadEntries.Count | Should -Be 0
    }

    It 'uploads new content under a timestamped version name' {
        $items = @([pscustomobject]@{ name = 'FY 26-27/TDBK1800_100000.001'; md5Hash = $script:emptyMd5; size = $script:emptySize })
        function Invoke-GcsJsonRequest { param($Method, $Uri) return [pscustomobject]@{ items = $items } }
        $plan = New-GcsMirrorUploadPlan -Bucket 'test-bucket' -JsonBase 'https://example.invalid/storage/v1' -Entries @($script:planEntry) -UploadFolders @('FY 26-27') -HashCache $null -VersionTimestamp '20261231-223500'
        $plan.SkippedCount | Should -Be 0
        $plan.UploadEntries.Count | Should -Be 1
        $plan.UploadEntries[0].FileName | Should -Be 'TDBK1800_100000-20261231-223500.001'
        $plan.UploadEntries[0].IsNewVersion | Should -Be $true
        $plan.NewVersionCount | Should -Be 1
    }

    It 'adds a collision counter when the timestamped name is already taken' {
        $items = @(
            [pscustomobject]@{ name = 'FY 26-27/TDBK1800_100000.001'; md5Hash = $script:emptyMd5; size = $script:emptySize },
            [pscustomobject]@{ name = 'FY 26-27/TDBK1800_100000-20261231-223500.001'; md5Hash = $script:emptyMd5; size = $script:emptySize }
        )
        function Invoke-GcsJsonRequest { param($Method, $Uri) return [pscustomobject]@{ items = $items } }
        $plan = New-GcsMirrorUploadPlan -Bucket 'test-bucket' -JsonBase 'https://example.invalid/storage/v1' -Entries @($script:planEntry) -UploadFolders @('FY 26-27') -HashCache $null -VersionTimestamp '20261231-223500'
        $plan.UploadEntries.Count | Should -Be 1
        $plan.UploadEntries[0].FileName | Should -Be 'TDBK1800_100000-20261231-223500-2.001'
    }
}

Describe 'Update version helpers' {
    It 'compares versions with optional leading v and prerelease suffixes' {
        Compare-AppVersion -Left '1.2.0' -Right '1.1.9' | Should -BeGreaterThan 0
        Compare-AppVersion -Left 'v1.2.0' -Right '1.2.0' | Should -Be 0
        Compare-AppVersion -Left '1.2.0' -Right '1.2.1' | Should -BeLessThan 0
        Compare-AppVersion -Left '1.2.0' -Right '1.2.0-beta.1' | Should -BeGreaterThan 0
    }

    It 'detects only newer valid versions as updates' {
        Test-AppUpdateAvailable -CurrentVersion '1.0.0' -LatestVersion 'v1.0.1' | Should -Be $true
        Test-AppUpdateAvailable -CurrentVersion '1.0.0' -LatestVersion '1.0.0' | Should -Be $false
        Test-AppUpdateAvailable -CurrentVersion '1.0.0' -LatestVersion '0.9.9' | Should -Be $false
        Test-AppUpdateAvailable -CurrentVersion '1.0.0' -LatestVersion 'not-a-version' | Should -Be $false
    }

    It 'selects the matching installer asset from a GitHub release payload' {
        $payload = '{"tag_name":"v1.2.3","html_url":"https://github.com/dineshopadmakumar/langhar-tally-backup/releases/tag/v1.2.3","assets":[{"name":"notes.txt","browser_download_url":"https://github.com/dineshopadmakumar/langhar-tally-backup/releases/download/v1.2.3/notes.txt"},{"name":"Tally-Backup-Setup-1.2.3.exe","browser_download_url":"https://github.com/dineshopadmakumar/langhar-tally-backup/releases/download/v1.2.3/Tally-Backup-Setup-1.2.3.exe","size":1234,"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}'
        $info = ConvertTo-UpdateInfoFromRelease -Release ($payload | ConvertFrom-Json)
        $info | Should -Not -BeNullOrEmpty
        $info.Version | Should -Be '1.2.3'
        $info.AssetName | Should -Be 'Tally-Backup-Setup-1.2.3.exe'
        $info.DownloadUrl | Should -Be 'https://github.com/dineshopadmakumar/langhar-tally-backup/releases/download/v1.2.3/Tally-Backup-Setup-1.2.3.exe'
        $info.Digest | Should -Be 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    }

    It 'ignores releases without a matching installer asset or GitHub download URL' {
        $noAsset = '{"tag_name":"v1.2.3","assets":[{"name":"Tally-Backup-Setup-9.9.9.exe","browser_download_url":"https://github.com/a/b/releases/download/v1.2.3/Tally-Backup-Setup-9.9.9.exe"}]}' | ConvertFrom-Json
        ConvertTo-UpdateInfoFromRelease -Release $noAsset | Should -BeNullOrEmpty

        $badUrl = '{"tag_name":"v1.2.3","assets":[{"name":"Tally-Backup-Setup-1.2.3.exe","browser_download_url":"https://example.com/Tally-Backup-Setup-1.2.3.exe"}]}' | ConvertFrom-Json
        ConvertTo-UpdateInfoFromRelease -Release $badUrl | Should -BeNullOrEmpty
    }

    It 'verifies the optional SHA-256 installer digest' {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes('tally')
        $hex = Get-BytesSha256Hex -Bytes $bytes
        Test-UpdateDigestMatch -Bytes $bytes -Digest ('sha256:' + $hex) | Should -Be $true
        Test-UpdateDigestMatch -Bytes $bytes -Digest ('sha256:' + ('0' * 64)) | Should -Be $false
        Test-UpdateDigestMatch -Bytes $bytes -Digest '' | Should -Be $true
        Test-UpdateDigestMatch -Bytes $bytes -Digest 'md5:abc' | Should -Be $false
    }
}

Describe 'Derived worker scripts' {
    It 'emits every app function the worker functions call' {
        $defs = @{}
        foreach ($definition in @($script:AppAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
            $defs[$definition.Name] = $definition
        }

        foreach ($builderName in @('Get-GcsLargeUploadBootstrapScript')) {
            $builderDefinition = $defs[$builderName]
            ($null -ne $builderDefinition) | Should -Be $true
            $assignment = $builderDefinition.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$functionNames' }, $true) | Select-Object -First 1
            ($null -ne $assignment) | Should -Be $true
            $listed = @($assignment.Right.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
            $listed.Count | Should -BeGreaterThan 20

            $missing = New-Object System.Collections.Generic.List[string]
            foreach ($name in $listed) {
                if (-not $defs.ContainsKey($name)) { continue }
                $commands = @($defs[$name].Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
                foreach ($commandName in $commands) {
                    if ($defs.ContainsKey($commandName) -and ($listed -notcontains $commandName)) {
                        [void]$missing.Add(('{0}: {1} -> {2}' -f $builderName, $name, $commandName))
                    }
                }
            }
            ($missing -join ', ') | Should -Be ''
        }
    }
}
