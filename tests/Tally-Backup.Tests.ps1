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

    $functionsToLoad = @(
        'ConvertTo-CompanyPathSegment',
        'ConvertTo-QuotedArgument',
        'ConvertTo-ClampedInt',
        'Test-IsVolatileFilePath',
        'Get-VersionedFileName',
        'Get-VersionNameParts',
        'Get-VersionedObjectNames',
        'Get-Md5HexFromBase64',
        'Get-BackupFingerprint',
        'Resolve-HashCachePath',
        'Get-RetryDelaySeconds',
        'Test-TransientStatusCode',
        'Get-SyncErrorType',
        'Resolve-ComparablePath',
        'Test-PathIsWithin',
        'Get-CloudLogEventName',
        'ConvertTo-CloudLogLabelValue',
        'Add-CloudLogBufferEntry',
        'Write-Log'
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
