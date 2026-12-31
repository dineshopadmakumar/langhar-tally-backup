function Get-CredentialSharedReaders {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Returns the accounts that can read the credential file besides the current
    # user, NT AUTHORITY\SYSTEM and BUILTIN\Administrators. Returns nothing when
    # the permissions cannot be read (for example a non-NTFS volume).
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    }
    catch {
        return @()
    }
    if ($null -eq $acl) {
        return @()
    }

    $allowedSids = New-Object 'System.Collections.Generic.HashSet[string]'
    try {
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($currentUser -and $currentUser.User) {
            [void]$allowedSids.Add($currentUser.User.Value)
        }
    }
    catch { }
    [void]$allowedSids.Add('S-1-5-18')      # NT AUTHORITY\SYSTEM
    [void]$allowedSids.Add('S-1-5-32-544')  # BUILTIN\Administrators

    $sharedReaders = New-Object 'System.Collections.Generic.List[string]'
    $seenSids = New-Object 'System.Collections.Generic.HashSet[string]'
    $readDataMask = [int][System.Security.AccessControl.FileSystemRights]::ReadData
    foreach ($rule in @($acl.Access)) {
        if ($null -eq $rule) {
            continue
        }
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            continue
        }
        if (([int]$rule.FileSystemRights -band $readDataMask) -eq 0) {
            continue
        }
        $sid = ''
        $displayName = ''
        try {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            $displayName = [string]$rule.IdentityReference.Value
        }
        catch {
            $sid = [string]$rule.IdentityReference.Value
            $displayName = $sid
        }
        if ($allowedSids.Contains($sid)) {
            continue
        }
        if ($seenSids.Add($sid)) {
            $sharedReaders.Add($displayName)
        }
    }
    return @($sharedReaders.ToArray())
}

function Write-CredentialFilePermissionWarning {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $sharedReaders = @(Get-CredentialSharedReaders -Path $Path)
        if ($sharedReaders.Count -eq 0) {
            return
        }
        Write-LocalLogWarning ("Google Cloud credentials file '{0}' can be read by other accounts: {1}. Restrict its permissions to the current user and Administrators." -f $Path, ($sharedReaders -join ', '))
    }
    catch { }
}

function Initialize-SyncCredential {
    param([AllowEmptyString()][string]$ServiceAccountJson = '')

    $credentialPath = [string]$ServiceAccountJson
    if (-not $credentialPath -or -not $credentialPath.Trim()) {
        $credentialPath = [string]$env:GOOGLE_APPLICATION_CREDENTIALS
    }
    if ($credentialPath -and $credentialPath.Trim()) {
        $credentialPath = Get-FullPath -Path $credentialPath.Trim()
        if (-not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) {
            throw "Google Cloud credentials file was not found: $credentialPath"
        }
        $script:ResolvedCredentialPath = $credentialPath
        Write-CredentialFilePermissionWarning -Path $credentialPath
        $script:Credential = Read-GoogleCredential -Path $credentialPath
        return
    }
    $adcPath = Get-GcloudAdcPath
    if ($adcPath) {
        $script:ResolvedCredentialPath = $adcPath
        Write-CredentialFilePermissionWarning -Path $adcPath
        $script:Credential = Read-GoogleCredential -Path $adcPath
        return
    }
    if (-not (Test-MetadataServerAvailable -Synchronous)) {
        throw "No Google Cloud credentials were found. Pass -ServiceAccountJson, set GOOGLE_APPLICATION_CREDENTIALS, run 'gcloud auth application-default login' for Application Default Credentials, or run on a Compute Engine instance with a service account."
    }
    $script:Credential = [pscustomobject]@{
        Kind      = 'MetadataServer'
        TokenUri  = (Get-MetadataServerTokenUri)
        ProjectId = ''
        Source    = 'Compute metadata server'
    }
}

function Get-GcloudAdcPath {
    $cloudsdkConfig = [string]$env:CLOUDSDK_CONFIG
    if ($cloudsdkConfig -and $cloudsdkConfig.Trim()) {
        $configuredPath = Join-Path $cloudsdkConfig.Trim() 'application_default_credentials.json'
        if (Test-Path -LiteralPath $configuredPath -PathType Leaf) {
            return $configuredPath
        }
        return ''
    }

    $appData = [string]$env:APPDATA
    if ($appData -and $appData.Trim()) {
        $roamingPath = Join-Path (Join-Path $appData.Trim() 'gcloud') 'application_default_credentials.json'
        if (Test-Path -LiteralPath $roamingPath -PathType Leaf) {
            return $roamingPath
        }
    }

    $configRoot = [string]$env:XDG_CONFIG_HOME
    if (-not $configRoot -or -not $configRoot.Trim()) {
        $homeDir = [string]$env:USERPROFILE
        if (-not $homeDir -or -not $homeDir.Trim()) {
            $homeDir = [string]$env:HOME
        }
        if ($homeDir -and $homeDir.Trim()) {
            $configRoot = Join-Path $homeDir.Trim() '.config'
        }
    }
    if ($configRoot -and $configRoot.Trim()) {
        $unixPath = Join-Path (Join-Path $configRoot.Trim() 'gcloud') 'application_default_credentials.json'
        if (Test-Path -LiteralPath $unixPath -PathType Leaf) {
            return $unixPath
        }
    }
    return ''
}

function Get-MetadataHttpClient {
    if ($null -ne $script:MetadataHttpClient) {
        return $script:MetadataHttpClient
    }
    $handler = $null
    try {
        if (-not ('System.Net.Http.HttpClient' -as [type])) {
            Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        }
        # The metadata server is link-local (metadata.google.internal / 169.254.169.254)
        # and must never be reached through a system or environment proxy.
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.UseProxy = $false
        $handler.Proxy = $null
        $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
        $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
        $handler = $null
        $script:MetadataHttpClient = $client
        return $client
    }
    catch {
        if ($null -ne $handler) {
            try { $handler.Dispose() } catch { }
        }
        return $null
    }
}

function Start-MetadataServerProbe {
    if ($null -ne $script:MetadataProbeContext) {
        return
    }
    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        return
    }
    $request = $null
    $cts = $null
    try {
        $uri = Get-MetadataServerTokenUri
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri]$uri)
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $cts = New-Object System.Threading.CancellationTokenSource
        $cts.CancelAfter([TimeSpan]::FromSeconds(3))
        $task = $client.SendAsync($request, $cts.Token)
        $script:MetadataProbeContext = [pscustomobject]@{
            Task      = $task
            Request   = $request
            Cts       = $cts
            StartedAt = Get-Date
        }
    }
    catch {
        if ($request) { try { $request.Dispose() } catch { } }
        if ($cts) { try { $cts.Dispose() } catch { } }
        $script:MetadataProbeContext = $null
    }
}

function Complete-MetadataServerProbe {
    $context = $script:MetadataProbeContext
    if ($null -eq $context) {
        return $null
    }
    $task = $context.Task
    if ($null -eq $task -or -not $task.IsCompleted) {
        return $null
    }
    $available = $false
    try {
        if ($task.IsFaulted) {
            try { $null = $task.Exception } catch { }
            $available = $false
        }
        elseif ($task.IsCanceled) {
            $available = $false
        }
        else {
            $response = $task.Result
            try {
                if ($null -ne $response -and $response.IsSuccessStatusCode) {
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
                    if ($bodyText -and $bodyText.Trim()) {
                        try {
                            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
                            if ($null -ne $parsed -and $parsed.PSObject.Properties['access_token'] -and $parsed.access_token) {
                                $available = $true
                            }
                        }
                        catch {
                            $available = $false
                        }
                    }
                }
            }
            finally {
                if ($response) { try { $response.Dispose() } catch { } }
            }
        }
    }
    catch {
        $available = $false
    }
    finally {
        if ($context.Request) { try { $context.Request.Dispose() } catch { } }
        if ($context.Cts) { try { $context.Cts.Dispose() } catch { } }
        $script:MetadataProbeContext = $null
    }
    $script:MetadataAvailable = $available
    $script:MetadataAvailableChecked = Get-Date
    Clear-CredentialStatusCache
    return $available
}

function Test-MetadataServerAvailable {
    param([switch]$Synchronous)

    if ($Synchronous) {
        $checkedAt = $script:MetadataAvailableChecked
        if ($checkedAt -and ((Get-Date) - $checkedAt).TotalSeconds -lt 60) {
            return [bool]$script:MetadataAvailable
        }
        $available = $false
        try {
            $null = Get-MetadataServerToken -TimeoutSec 3
            $available = $true
        }
        catch {
            $available = $false
        }
        $script:MetadataAvailable = $available
        $script:MetadataAvailableChecked = Get-Date
        Clear-CredentialStatusCache
        return $available
    }

    if ($null -ne $script:MetadataProbeContext) {
        $context = $script:MetadataProbeContext
        if ($context.StartedAt -and ((Get-Date) - $context.StartedAt).TotalSeconds -gt 10) {
            try { if ($context.Cts) { $context.Cts.Cancel() } } catch { }
            $resources = New-Object System.Collections.Generic.List[System.IDisposable]
            if ($context.Request) { [void]$resources.Add($context.Request) }
            if ($context.Cts) { [void]$resources.Add($context.Cts) }
            $registered = $false
            if ($null -ne $context.Task) {
                try { $registered = Register-TaskCleanup -Task $context.Task -Resources $resources.ToArray() } catch { $registered = $false }
            }
            if (-not $registered -and ($null -eq $context.Task -or $context.Task.IsCompleted)) {
                try { if ($context.Request) { $context.Request.Dispose() } } catch { }
                try { if ($context.Cts) { $context.Cts.Dispose() } } catch { }
            }
            $script:MetadataProbeContext = $null
            $context = $null
        }
        else {
            $completed = Complete-MetadataServerProbe
            if ($null -ne $completed) {
                return [bool]$completed
            }
            return [bool]$script:MetadataAvailable
        }
    }

    $checkedAt = $script:MetadataAvailableChecked
    if ($checkedAt -and ((Get-Date) - $checkedAt).TotalSeconds -lt 60) {
        return [bool]$script:MetadataAvailable
    }

    Start-MetadataServerProbe
    if ($null -ne $script:MetadataProbeContext) {
        return [bool]$script:MetadataAvailable
    }
    $script:MetadataAvailable = $false
    $script:MetadataAvailableChecked = Get-Date
    Clear-CredentialStatusCache
    return $false
}

function Clear-CredentialStatusCache {
    $script:CredentialStatusCache = $null
}

function Get-ConfiguredCredentialStatus {
    param(
        [switch]$IgnoreConfig,
        [switch]$Synchronous
    )

    if (-not $IgnoreConfig -and $null -ne $script:CredentialStatusCache) {
        $cached = $script:CredentialStatusCache
        $cachedAt = $cached.CheckedAt
        if ($cachedAt -and ((Get-Date) - $cachedAt).TotalSeconds -lt $script:CredentialStatusCacheSeconds) {
            return $cached.Status
        }
        $script:CredentialStatusCache = $null
    }

    $status = $null
    $explicitPath = ''
    if (-not $IgnoreConfig -and $script:Config) {
        $explicitPath = [string]$script:Config.ServiceAccountJson
    }
    if (-not $explicitPath -or -not $explicitPath.Trim()) {
        $explicitPath = [string]$env:GOOGLE_APPLICATION_CREDENTIALS
    }
    if ($explicitPath -and $explicitPath.Trim()) {
        $resolvedPath = $explicitPath.Trim()
        if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'file'; Path = $resolvedPath }
        }
        else {
            $status = [pscustomobject]@{ Ready = $false; Source = 'file'; Path = $resolvedPath }
        }
    }
    else {
        $adcPath = Get-GcloudAdcPath
        if ($adcPath) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'adc'; Path = $adcPath }
        }
        elseif (Test-MetadataServerAvailable -Synchronous:$Synchronous) {
            $status = [pscustomobject]@{ Ready = $true; Source = 'metadata'; Path = '' }
        }
        else {
            $status = [pscustomobject]@{ Ready = $false; Source = 'none'; Path = '' }
        }
    }

    if (-not $IgnoreConfig) {
        $script:CredentialStatusCache = [pscustomobject]@{
            Status    = $status
            CheckedAt = Get-Date
        }
    }
    return $status
}

function ConvertTo-Base64Url {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    return [Convert]::ToBase64String($Bytes).TrimEnd([char[]]@('=')).Replace('+', '-').Replace('/', '_')
}

function Read-DerElement {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Data,
        [Parameter(Mandatory = $true)][int]$Offset
    )

    if ($Offset -lt 0 -or $Offset -ge $Data.Length) {
        throw 'Invalid RSA private key: unexpected end of data.'
    }
    $tag = [int]$Data[$Offset]
    $position = $Offset + 1
    if ($position -ge $Data.Length) {
        throw 'Invalid RSA private key: unexpected end of data.'
    }
    $lengthByte = [int]$Data[$position]
    $position++
    if (($lengthByte -band 0x80) -eq 0) {
        $length = $lengthByte
    }
    else {
        $lengthByteCount = $lengthByte -band 0x7F
        if ($lengthByteCount -lt 1 -or $lengthByteCount -gt 4) {
            throw 'Invalid RSA private key: unsupported DER length.'
        }
        $length = 0
        for ($index = 0; $index -lt $lengthByteCount; $index++) {
            if ($position -ge $Data.Length) {
                throw 'Invalid RSA private key: unexpected end of data.'
            }
            $length = ($length * 256) + [int]$Data[$position]
            $position++
        }
    }
    if ($length -lt 0 -or ($position + $length) -gt $Data.Length) {
        throw 'Invalid RSA private key: DER element exceeds the data length.'
    }
    $content = New-Object byte[] $length
    [Array]::Copy($Data, $position, $content, 0, $length)
    return [pscustomobject]@{
        Tag        = $tag
        Content    = $content
        NextOffset = $position + $length
    }
}

function ConvertFrom-DerIntegerBytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    if ($Bytes.Length -eq 0) {
        return ,(New-Object byte[] 0)
    }
    $start = 0
    while ($start -lt ($Bytes.Length - 1) -and [int]$Bytes[$start] -eq 0) {
        $start++
    }
    $length = $Bytes.Length - $start
    $result = New-Object byte[] $length
    [Array]::Copy($Bytes, $start, $result, 0, $length)
    return ,$result
}

function Get-PaddedBytes {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [Parameter(Mandatory = $true)][int]$Length
    )

    if ($Bytes.Length -gt $Length) {
        throw 'Invalid RSA private key: a key parameter has an unexpected length.'
    }
    if ($Bytes.Length -eq $Length) {
        return ,$Bytes
    }
    $padded = New-Object byte[] $Length
    [Array]::Copy($Bytes, 0, $padded, ($Length - $Bytes.Length), $Bytes.Length)
    return ,$padded
}

function ConvertFrom-Pkcs1PrivateKey {
    param([Parameter(Mandatory = $true)][byte[]]$Der)

    $sequence = Read-DerElement -Data $Der -Offset 0
    if ($sequence.Tag -ne 0x30) {
        throw 'Invalid RSA private key: expected a SEQUENCE.'
    }
    $data = $sequence.Content
    $position = 0
    $values = New-Object System.Collections.ArrayList
    while ($position -lt $data.Length -and $values.Count -lt 9) {
        $element = Read-DerElement -Data $data -Offset $position
        if ($element.Tag -ne 0x02) {
            throw 'Invalid RSA private key: expected an INTEGER.'
        }
        [void]$values.Add((ConvertFrom-DerIntegerBytes -Bytes $element.Content))
        $position = $element.NextOffset
    }
    if ($values.Count -lt 9) {
        throw 'Invalid RSA private key: the key data is incomplete.'
    }

    $modulus = $values[1]
    $halfLength = [int][Math]::Ceiling($modulus.Length / 2.0)
    $parameters = New-Object System.Security.Cryptography.RSAParameters
    $parameters.Modulus = $modulus
    $parameters.Exponent = $values[2]
    $parameters.D = Get-PaddedBytes -Bytes $values[3] -Length $modulus.Length
    $parameters.P = Get-PaddedBytes -Bytes $values[4] -Length $halfLength
    $parameters.Q = Get-PaddedBytes -Bytes $values[5] -Length $halfLength
    $parameters.DP = Get-PaddedBytes -Bytes $values[6] -Length $halfLength
    $parameters.DQ = Get-PaddedBytes -Bytes $values[7] -Length $halfLength
    $parameters.InverseQ = Get-PaddedBytes -Bytes $values[8] -Length $halfLength
    return $parameters
}

function ConvertFrom-Pkcs8PrivateKey {
    param([Parameter(Mandatory = $true)][byte[]]$Der)

    $outer = Read-DerElement -Data $Der -Offset 0
    if ($outer.Tag -ne 0x30) {
        throw 'Invalid RSA private key: expected a SEQUENCE.'
    }
    $data = $outer.Content
    $version = Read-DerElement -Data $data -Offset 0
    $algorithm = Read-DerElement -Data $data -Offset $version.NextOffset
    $privateKey = Read-DerElement -Data $data -Offset $algorithm.NextOffset
    if ($privateKey.Tag -ne 0x04) {
        throw 'Invalid RSA private key: expected an OCTET STRING.'
    }
    return (ConvertFrom-Pkcs1PrivateKey -Der $privateKey.Content)
}

function ConvertFrom-PemPrivateKey {
    param([Parameter(Mandatory = $true)][string]$PemText)

    $match = [regex]::Match($PemText, '-----BEGIN (?<kind>RSA )?PRIVATE KEY-----(?<body>[\s\S]*?)-----END (?:RSA )?PRIVATE KEY-----')
    if (-not $match.Success) {
        throw 'The private_key is not a PEM encoded RSA private key.'
    }
    $base64 = [regex]::Replace($match.Groups['body'].Value, '\s+', '')
    $der = [Convert]::FromBase64String($base64)
    if ($match.Groups['kind'].Success) {
        return (ConvertFrom-Pkcs1PrivateKey -Der $der)
    }
    return (ConvertFrom-Pkcs8PrivateKey -Der $der)
}

function Read-ServiceAccount {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Json
    )

    $clientEmail = ''
    if ($Json.PSObject.Properties['client_email'] -and $Json.client_email) {
        $clientEmail = [string]$Json.client_email
    }
    $privateKey = ''
    if ($Json.PSObject.Properties['private_key'] -and $Json.private_key) {
        $privateKey = [string]$Json.private_key
    }
    if (-not $clientEmail -or -not $privateKey) {
        throw "Service account JSON is missing client_email or private_key: $Path"
    }
    $defaultTokenUri = 'https://oauth2.googleapis.com/token'
    $tokenUri = $defaultTokenUri
    if ($Json.PSObject.Properties['token_uri'] -and $Json.token_uri) {
        $candidateTokenUri = ([string]$Json.token_uri).Trim()
        $tokenUriTrusted = $false
        try {
            $parsedTokenUri = [Uri]$candidateTokenUri
            if ($parsedTokenUri.IsAbsoluteUri -and $parsedTokenUri.Scheme -eq 'https') {
                $tokenHost = $parsedTokenUri.Host.ToLowerInvariant()
                if ($tokenHost -eq 'oauth2.googleapis.com' -or $tokenHost.EndsWith('.googleapis.com', [System.StringComparison]::Ordinal)) {
                    $tokenUriTrusted = $true
                }
            }
        }
        catch {
            $tokenUriTrusted = $false
        }
        if ($tokenUriTrusted) {
            $tokenUri = $candidateTokenUri
        }
        else {
            Write-LocalLogWarning ("Ignoring untrusted token_uri '{0}' in service account JSON; using {1}." -f $candidateTokenUri, $defaultTokenUri)
        }
    }
    $projectId = ''
    if ($Json.PSObject.Properties['project_id'] -and $Json.project_id) {
        $projectId = [string]$Json.project_id
    }

    return [pscustomobject]@{
        Kind          = 'ServiceAccount'
        ClientEmail   = $clientEmail
        TokenUri      = $tokenUri
        ProjectId     = $projectId
        KeyParameters = (ConvertFrom-PemPrivateKey -PemText $privateKey)
        Source        = $Path
    }
}

function Read-AuthorizedUserCredential {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Json
    )

    $clientId = ''
    if ($Json.PSObject.Properties['client_id'] -and $Json.client_id) {
        $clientId = [string]$Json.client_id
    }
    $clientSecret = ''
    if ($Json.PSObject.Properties['client_secret'] -and $Json.client_secret) {
        $clientSecret = [string]$Json.client_secret
    }
    $refreshToken = ''
    if ($Json.PSObject.Properties['refresh_token'] -and $Json.refresh_token) {
        $refreshToken = [string]$Json.refresh_token
    }
    if (-not $clientId -or -not $clientSecret -or -not $refreshToken) {
        throw "Authorized user credentials are missing client_id, client_secret, or refresh_token: $Path"
    }
    $projectId = ''
    if ($Json.PSObject.Properties['quota_project_id'] -and $Json.quota_project_id) {
        $projectId = [string]$Json.quota_project_id
    }

    return [pscustomobject]@{
        Kind         = 'AuthorizedUser'
        ClientId     = $clientId
        ClientSecret = $clientSecret
        RefreshToken = $refreshToken
        TokenUri     = 'https://oauth2.googleapis.com/token'
        ProjectId    = $projectId
        Source       = $Path
    }
}

function Read-GoogleCredential {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        $json = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Google Cloud credentials could not be read: $Path ($($_.Exception.Message))"
    }
    if ($null -eq $json) {
        throw "Google Cloud credentials file is empty: $Path"
    }

    $credentialType = ''
    if ($json.PSObject.Properties['type'] -and $json.type) {
        $credentialType = [string]$json.type
    }
    if (-not $credentialType) {
        if ($json.PSObject.Properties['client_email'] -and $json.client_email) {
            $credentialType = 'service_account'
        }
        elseif ($json.PSObject.Properties['refresh_token'] -and $json.refresh_token) {
            $credentialType = 'authorized_user'
        }
    }

    if ($credentialType -eq 'service_account') {
        return (Read-ServiceAccount -Path $Path -Json $json)
    }
    if ($credentialType -eq 'authorized_user') {
        return (Read-AuthorizedUserCredential -Path $Path -Json $json)
    }
    throw "Unsupported Google Cloud credential type '$credentialType' in $Path. Use a service account key file or a gcloud Application Default Credentials file."
}

function Get-JwtSignatureBytes {
    param(
        [Parameter(Mandatory = $true)][string]$SigningInput,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.RSAParameters]$KeyParameters
    )

    $signingBytes = [System.Text.Encoding]::UTF8.GetBytes($SigningInput)
    $rsa = $null
    try {
        if ($PSVersionTable.PSEdition -ne 'Core') {
            # Windows PowerShell 5.1: use the AES provider so SHA-256 signing works.
            $cspParameters = [System.Security.Cryptography.CspParameters]::new()
            $cspParameters.ProviderType = 24
            $rsa = [System.Security.Cryptography.RSACryptoServiceProvider]::new(2048, $cspParameters)
            $rsa.PersistKeyInCsp = $false
            $rsa.ImportParameters($KeyParameters)
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha256.ComputeHash($signingBytes)
            }
            finally {
                $sha256.Dispose()
            }
            $signature = $rsa.SignHash($hash, [System.Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256'))
            return ,$signature
        }

        $rsa = [System.Security.Cryptography.RSA]::Create()
        $rsa.ImportParameters($KeyParameters)
        $signature = $rsa.SignData($signingBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        return ,$signature
    }
    finally {
        if ($rsa) {
            $rsa.Dispose()
        }
    }
}

function Get-ApiErrorInfo {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    $statusCode = 0
    $message = ''
    $exception = $null
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        $exception = $ErrorRecord.Exception
    }
    else {
        $exception = $ErrorRecord
    }

    $response = $null
    if ($null -ne $exception -and $exception.PSObject.Properties['Response']) {
        $response = $exception.Response
    }
    if ($null -ne $response) {
        try {
            if ($response.PSObject.Properties['StatusCode'] -and $null -ne $response.StatusCode) {
                $statusCode = [int]$response.StatusCode
            }
        }
        catch { }
    }

    $bodyText = ''
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord] -and $null -ne $ErrorRecord.ErrorDetails) {
        $details = [string]$ErrorRecord.ErrorDetails.Message
        if ($details.TrimStart().StartsWith('{')) {
            $bodyText = $details
        }
    }
    if (-not $bodyText -and $null -ne $response) {
        try {
            if ($response.PSObject.Methods['GetResponseStream']) {
                $stream = $response.GetResponseStream()
                if ($null -ne $stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    try {
                        $bodyText = $reader.ReadToEnd()
                    }
                    finally {
                        $reader.Dispose()
                    }
                }
            }
        }
        catch { }
    }

    if ($bodyText) {
        try {
            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed) {
                if ($parsed.PSObject.Properties['error'] -and $null -ne $parsed.error) {
                    if ($parsed.error -is [string]) {
                        $message = [string]$parsed.error
                        if ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                            $message = [string]$parsed.error_description
                        }
                    }
                    elseif ($parsed.error.PSObject.Properties['message'] -and $parsed.error.message) {
                        $message = [string]$parsed.error.message
                    }
                }
                elseif ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                    $message = [string]$parsed.error_description
                }
            }
        }
        catch { }
        if (-not $message) {
            $message = $bodyText.Trim()
            if ($message.Length -gt 500) {
                $message = $message.Substring(0, 500)
            }
        }
    }
    if (-not $message -and $null -ne $exception) {
        $message = $exception.Message
    }
    if (-not $message) {
        $message = 'Unknown error.'
    }
    $retryAfter = ''
    if ($null -ne $response) {
        try {
            if ($response.PSObject.Properties['Headers'] -and $null -ne $response.Headers) {
                $retryAfter = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Retry-After'
            }
        }
        catch { }
        if (-not $retryAfter) {
            try {
                if ($response.PSObject.Properties['Content'] -and $null -ne $response.Content -and $response.Content.PSObject.Properties['Headers'] -and $null -ne $response.Content.Headers) {
                    $retryAfter = Get-ResponseHeaderValue -Headers $response.Content.Headers -Name 'Retry-After'
                }
            }
            catch { }
        }
    }
    return [pscustomobject]@{
        StatusCode = $statusCode
        Message    = $message
        RetryAfter = $retryAfter
    }
}

function Test-TransientStatusCode {
    param([Parameter(Mandatory = $true)][int]$StatusCode)

    return ($StatusCode -eq 0 -or $StatusCode -eq 408 -or $StatusCode -eq 429 -or $StatusCode -eq 500 -or $StatusCode -eq 502 -or $StatusCode -eq 503 -or $StatusCode -eq 504)
}

function Get-RetryDelaySeconds {
    param(
        [Parameter(Mandatory = $true)][int]$Attempt,
        [AllowEmptyString()][string]$RetryAfter = ''
    )

    # Seed per call from a GUID: the default System.Random seed is the tick
    # count, so parallel uploads failing in the same tick could otherwise draw
    # identical jitter and keep retrying in lock-step.
    $seedBytes = ([System.Guid]::NewGuid()).ToByteArray()
    $seed = [System.BitConverter]::ToInt32($seedBytes, 0) -band 0x7FFFFFFF
    $random = New-Object System.Random -ArgumentList $seed

    if ($RetryAfter -and $RetryAfter.Trim()) {
        $retryAfterText = $RetryAfter.Trim()
        $retryAfterSeconds = 0
        if ([int]::TryParse($retryAfterText, [ref]$retryAfterSeconds) -and $retryAfterSeconds -ge 0) {
            $retryAfterSeconds = [int][Math]::Min(60, $retryAfterSeconds)
            $jitterMax = [int][Math]::Min(5, [Math]::Max(1, [Math]::Ceiling($retryAfterSeconds / 10.0)))
            return [int][Math]::Min(60, $retryAfterSeconds + $random.Next(0, $jitterMax + 1))
        }
        $retryAfterDate = [DateTimeOffset]::MinValue
        try {
            if ([DateTimeOffset]::TryParse($retryAfterText, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$retryAfterDate)) {
                $retryAfterDelta = [int][Math]::Ceiling(($retryAfterDate - [DateTimeOffset]::UtcNow).TotalSeconds)
                if ($retryAfterDelta -lt 0) {
                    $retryAfterDelta = 0
                }
                $retryAfterDelta = [int][Math]::Min(60, $retryAfterDelta)
                $jitterMax = [int][Math]::Min(5, [Math]::Max(1, [Math]::Ceiling($retryAfterDelta / 10.0)))
                return [int][Math]::Min(60, $retryAfterDelta + $random.Next(0, $jitterMax + 1))
            }
        }
        catch { }
    }
    $baseSeconds = [int][Math]::Min(30, [Math]::Pow(2, [Math]::Max(0, $Attempt - 1)))
    # Full jitter over [1, base] so concurrent uploads spread out instead of
    # sleeping identically and retrying in synchronized waves.
    return [int][Math]::Max(1, $random.Next(0, $baseSeconds + 1))
}

function Get-ResponseHeaderValue {
    param(
        $Headers,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $Headers) {
        return ''
    }
    $value = $null
    try {
        $value = $Headers[$Name]
    }
    catch {
        $value = $null
    }
    if ($null -eq $value) {
        try {
            foreach ($entry in $Headers.GetEnumerator()) {
                if ([string]$entry.Key -eq $Name) {
                    $value = $entry.Value
                    break
                }
            }
        }
        catch { }
    }
    if ($null -eq $value) {
        return ''
    }
    if ($value -is [string]) {
        return $value
    }
    foreach ($item in @($value)) {
        if ($null -ne $item) {
            return [string]$item
        }
    }
    return ''
}

function Get-GcsHttpClient {
    if ($null -ne $script:GcsHttpClient) {
        return $script:GcsHttpClient
    }
    try {
        if (-not ('System.Net.Http.HttpClient' -as [type])) {
            Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        }
    }
    catch { }
    # Headroom above the concurrent upload slots (small + large workers) so
    # listing and retry requests do not queue behind uploads on WinPS 5.1.
    $connectionLimit = 16
    try {
        if ([System.Net.ServicePointManager]::DefaultConnectionLimit -lt $connectionLimit) {
            [System.Net.ServicePointManager]::DefaultConnectionLimit = $connectionLimit
        }
    }
    catch { }
    $handler = $null
    try {
        $handler = New-Object System.Net.Http.HttpClientHandler
        try {
            $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        }
        catch { }
        try {
            $handler.MaxConnectionsPerServer = $connectionLimit
        }
        catch { }
        $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
        $handler = $null
    }
    catch {
        if ($null -ne $handler) {
            try { $handler.Dispose() } catch { }
        }
        $client = New-Object System.Net.Http.HttpClient
    }
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $script:GcsHttpClient = $client
    return $client
}

function Invoke-HttpClientRequest {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][System.Net.Http.HttpRequestMessage]$Request,
        [double]$TimeoutSec = 120
    )

    $cts = New-Object System.Threading.CancellationTokenSource
    try {
        $effectiveTimeoutSec = [Math]::Max(0.05, [double]$TimeoutSec)
        $flushRemainingSec = Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc
        if ($flushRemainingSec -le 0) {
            throw 'Cloud logging flush budget exhausted.'
        }
        if ($flushRemainingSec -lt $effectiveTimeoutSec) {
            $effectiveTimeoutSec = [Math]::Max(0.05, $flushRemainingSec)
        }
        $cts.CancelAfter([TimeSpan]::FromSeconds($effectiveTimeoutSec))
        $task = $Client.SendAsync($Request, $cts.Token)
        return $task.GetAwaiter().GetResult()
    }
    finally {
        $cts.Dispose()
    }
}

function Get-HttpResponseErrorInfo {
    param([Parameter(Mandatory = $true)][System.Net.Http.HttpResponseMessage]$Response)

    $statusCode = 0
    $message = ''
    $retryAfter = ''
    try { $statusCode = [int]$Response.StatusCode } catch { }
    try {
        if ($null -ne $Response.Headers) {
            $retryAfter = Get-ResponseHeaderValue -Headers $Response.Headers -Name 'Retry-After'
        }
    }
    catch { }
    $bodyText = ''
    try {
        if ($null -ne $Response.Content) {
            $readTask = $Response.Content.ReadAsStringAsync()
            $bodyText = [string]$readTask.GetAwaiter().GetResult()
        }
    }
    catch { }
    if ($bodyText -and $bodyText.Trim()) {
        try {
            $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed) {
                if ($parsed.PSObject.Properties['error'] -and $null -ne $parsed.error) {
                    if ($parsed.error -is [string]) {
                        $message = [string]$parsed.error
                        if ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                            $message = [string]$parsed.error_description
                        }
                    }
                    elseif ($parsed.error.PSObject.Properties['message'] -and $parsed.error.message) {
                        $message = [string]$parsed.error.message
                    }
                }
                elseif ($parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                    $message = [string]$parsed.error_description
                }
            }
        }
        catch { }
        if (-not $message) {
            $message = $bodyText.Trim()
            if ($message.Length -gt 500) {
                $message = $message.Substring(0, 500)
            }
        }
    }
    if (-not $message) {
        try {
            $message = ('HTTP {0} {1}' -f $statusCode, $Response.ReasonPhrase).Trim()
        }
        catch {
            $message = 'Unknown error.'
        }
    }
    return [pscustomobject]@{
        StatusCode = $statusCode
        Message    = $message
        RetryAfter = $retryAfter
    }
}

function Read-HttpResponseText {
    param([Parameter(Mandatory = $true)][System.Net.Http.HttpResponseMessage]$Response)

    $bodyText = ''
    try {
        if ($null -ne $Response.Content) {
            $readTask = $Response.Content.ReadAsStringAsync()
            $bodyText = [string]$readTask.GetAwaiter().GetResult()
        }
    }
    catch { }
    return $bodyText
}

function Get-GcsResponseMd5Hash {
    param([AllowNull()][System.Net.Http.HttpResponseMessage]$Response)

    if ($null -eq $Response) {
        return ''
    }
    $bodyText = Read-HttpResponseText -Response $Response
    if (-not $bodyText -or -not $bodyText.Trim()) {
        return ''
    }
    try {
        $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
        if ($null -ne $parsed -and $parsed.PSObject.Properties['md5Hash'] -and $parsed.md5Hash) {
            return [string]$parsed.md5Hash
        }
    }
    catch { }
    return ''
}

function Get-MetadataServerHost {
    $metadataHost = 'metadata.google.internal'
    $configured = [string]$env:GCE_METADATA_HOST
    if (-not $configured -or -not $configured.Trim()) {
        return $metadataHost
    }
    $candidate = $configured.Trim()
    # Only accept a bare host (optionally host:port) without scheme, path,
    # userinfo or whitespace so the override cannot inject another URL.
    if ($candidate -match '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:\d{1,5})?$') {
        $hostOnly = $candidate
        $portValid = $true
        $colonIndex = $hostOnly.LastIndexOf(':')
        if ($colonIndex -gt 0) {
            $hostOnly = $hostOnly.Substring(0, $colonIndex)
            $portText = $candidate.Substring($colonIndex + 1)
            $portNumber = 0
            if (-not [int]::TryParse($portText, [ref]$portNumber)) {
                $portValid = $false
            }
            elseif ($portNumber -lt 1 -or $portNumber -gt 65535) {
                $portValid = $false
            }
        }
        if ($portValid) {
            $normalizedHost = $hostOnly.ToLowerInvariant()
            if ($normalizedHost -eq 'metadata.google.internal' -or $normalizedHost -eq 'localhost' -or $normalizedHost -match '^\d{1,3}(\.\d{1,3}){3}$') {
                return $candidate
            }
        }
    }
    Write-LocalLogWarning ("Ignoring invalid GCE_METADATA_HOST '{0}'; using metadata.google.internal." -f $candidate)
    return $metadataHost
}

function Get-MetadataServerTokenUri {
    $metadataHost = Get-MetadataServerHost
    return ('http://{0}/computeMetadata/v1/instance/service-accounts/default/token' -f $metadataHost)
}

function Get-MetadataServerToken {
    param([int]$TimeoutSec = 30)

    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        throw 'Could not create the metadata server HTTP client.'
    }
    $request = $null
    $response = $null
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri](Get-MetadataServerTokenUri))
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec $TimeoutSec
        if (-not $response.IsSuccessStatusCode) {
            throw ('The metadata server returned HTTP {0}.' -f [int]$response.StatusCode)
        }
        $bodyText = Read-HttpResponseText -Response $response
        if (-not $bodyText -or -not $bodyText.Trim()) {
            throw 'The metadata server response did not include an access token.'
        }
        $parsed = $bodyText | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed -or -not $parsed.PSObject.Properties['access_token'] -or -not $parsed.access_token) {
            throw 'The metadata server response did not include an access token.'
        }
        return $parsed
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($request) { try { $request.Dispose() } catch { } }
    }
}

function Get-MetadataServerProjectId {
    $metadataHost = Get-MetadataServerHost
    $client = Get-MetadataHttpClient
    if ($null -eq $client) {
        return ''
    }
    $request = $null
    $response = $null
    try {
        $uri = 'http://{0}/computeMetadata/v1/project/project-id' -f $metadataHost
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [Uri]$uri)
        [void]$request.Headers.TryAddWithoutValidation('Metadata-Flavor', 'Google')
        $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 3
        if (-not $response.IsSuccessStatusCode) {
            return ''
        }
        $bodyText = Read-HttpResponseText -Response $response
        return ([string]$bodyText).Trim()
    }
    catch {
        return ''
    }
    finally {
        if ($response) { try { $response.Dispose() } catch { } }
        if ($request) { try { $request.Dispose() } catch { } }
    }
}

function Resolve-GcpProjectId {
    param([AllowEmptyString()][string]$Configured = '')

    if ($Configured -and $Configured.Trim()) {
        return $Configured.Trim()
    }
    if ($script:Credential) {
        $projectId = ''
        if ($script:Credential.PSObject.Properties['ProjectId'] -and $script:Credential.ProjectId) {
            $projectId = ([string]$script:Credential.ProjectId).Trim()
        }
        if ($projectId) {
            return $projectId
        }
        if ([string]$script:Credential.Kind -eq 'MetadataServer') {
            return (Get-MetadataServerProjectId)
        }
    }
    return ''
}

function Invoke-OAuthTokenRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$FormBody
    )

    $client = Get-GcsHttpClient
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($FormBody)
    $attempt = 0
    while ($true) {
        $attempt++
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$Uri)
            $content = [System.Net.Http.ByteArrayContent]::new($bodyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/x-www-form-urlencoded')
            $request.Content = $content
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $bodyText = Read-HttpResponseText -Response $response
                if ($bodyText -and $bodyText.Trim()) {
                    return ($bodyText | ConvertFrom-Json)
                }
                return $null
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Google authentication request failed.'; RetryAfter = '' }
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            $retryDelaySec = Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter
            if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc) -le $retryDelaySec) {
                throw "Google authentication failed: $($errorInfo.Message) (cloud logging flush budget exhausted)"
            }
            Start-Sleep -Seconds $retryDelaySec
            continue
        }
        throw "Google authentication failed: $($errorInfo.Message)"
    }
}

function Get-AuthToken {
    param([switch]$ForceRefresh)

    if (-not $script:Credential) {
        throw 'Google Cloud credentials were not loaded.'
    }
    if (-not $ForceRefresh -and $script:AccessToken -and [DateTime]::UtcNow -lt $script:AccessTokenRefreshAt) {
        return $script:AccessToken
    }

    $response = $null
    switch ($script:Credential.Kind) {
        'ServiceAccount' {
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $headerJson = [ordered]@{ alg = 'RS256'; typ = 'JWT' } | ConvertTo-Json -Compress
            # Request Cloud Logging scope only when cloud logging is enabled for this run.
            $oauthScope = 'https://www.googleapis.com/auth/devstorage.read_write'
            if ($script:CloudLoggingActive -ne $false) {
                $oauthScope += ' https://www.googleapis.com/auth/logging.write'
            }
            $claimsJson = [ordered]@{
                iss   = $script:Credential.ClientEmail
                scope = $oauthScope
                aud   = $script:Credential.TokenUri
                iat   = [long]$now
                exp   = [long]($now + 3600)
            } | ConvertTo-Json -Compress
            $headerPart = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($headerJson))
            $claimsPart = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes($claimsJson))
            $signingInput = '{0}.{1}' -f $headerPart, $claimsPart
            $signature = Get-JwtSignatureBytes -SigningInput $signingInput -KeyParameters $script:Credential.KeyParameters
            $assertion = '{0}.{1}' -f $signingInput, (ConvertTo-Base64Url -Bytes $signature)
            $formBody = 'grant_type={0}&assertion={1}' -f [Uri]::EscapeDataString('urn:ietf:params:oauth:grant-type:jwt-bearer'), [Uri]::EscapeDataString($assertion)
            $response = Invoke-OAuthTokenRequest -Uri $script:Credential.TokenUri -FormBody $formBody
        }
        'AuthorizedUser' {
            $encodedClientId = [Uri]::EscapeDataString($script:Credential.ClientId)
            $encodedClientSecret = [Uri]::EscapeDataString($script:Credential.ClientSecret)
            $encodedRefreshToken = [Uri]::EscapeDataString($script:Credential.RefreshToken)
            $formBody = 'grant_type=refresh_token&client_id={0}&client_secret={1}&refresh_token={2}' -f $encodedClientId, $encodedClientSecret, $encodedRefreshToken
            $response = Invoke-OAuthTokenRequest -Uri $script:Credential.TokenUri -FormBody $formBody
        }
        'MetadataServer' {
            $attempt = 0
            while ($true) {
                $attempt++
                try {
                    $remainingSec = Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc
                    if ($remainingSec -le 0) {
                        throw 'Cloud logging flush budget exhausted.'
                    }
                    $metadataTimeoutSec = 30
                    if ($remainingSec -lt $metadataTimeoutSec) {
                        $metadataTimeoutSec = [Math]::Max(1, [int][Math]::Ceiling($remainingSec))
                    }
                    $response = Get-MetadataServerToken -TimeoutSec $metadataTimeoutSec
                    break
                }
                catch {
                    $errorInfo = Get-ApiErrorInfo -ErrorRecord $_
                    if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
                        $retryDelaySec = Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter
                        if ((Get-CloudLogFlushRemainingSeconds -DeadlineUtc $script:CloudLogFlushDeadlineUtc) -le $retryDelaySec) {
                            throw "Google metadata server authentication failed: $($errorInfo.Message) (cloud logging flush budget exhausted)"
                        }
                        Start-Sleep -Seconds $retryDelaySec
                        continue
                    }
                    throw "Google metadata server authentication failed: $($errorInfo.Message)"
                }
            }
        }
        default {
            throw "Unsupported Google Cloud credential type '$($script:Credential.Kind)'."
        }
    }

    if ($null -eq $response -or -not $response.PSObject.Properties['access_token'] -or -not $response.access_token) {
        throw 'Google authentication response did not include an access token.'
    }
    $script:AccessToken = [string]$response.access_token
    $expiresIn = 3600
    if ($response.PSObject.Properties['expires_in'] -and $response.expires_in) {
        $expiresIn = [int]$response.expires_in
    }
    $script:AccessTokenRefreshAt = [DateTime]::UtcNow.AddSeconds([Math]::Max(60, $expiresIn - 300))
    return $script:AccessToken
}

function Invoke-GcsJsonRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Uri
    )

    $client = Get-GcsHttpClient
    $attempt = 0
    while ($true) {
        $attempt++
        $token = Get-AuthToken
        $request = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), [Uri]$Uri)
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            $response = Invoke-HttpClientRequest -Client $client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $contentText = Read-HttpResponseText -Response $response
                if ($contentText -and $contentText.Trim()) {
                    return ($contentText | ConvertFrom-Json)
                }
                return $null
            }
            $errorInfo = Get-HttpResponseErrorInfo -Response $response
        }
        catch {
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Cloud Storage request failed.'; RetryAfter = '' }
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
            [void](Get-AuthToken -ForceRefresh)
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
            continue
        }
        throw ('Cloud Storage request {0} {1} failed (HTTP {2}): {3}' -f $Method, $Uri, $errorInfo.StatusCode, $errorInfo.Message)
    }
}

function New-GcsResumableSession {
    param(
        [Parameter(Mandatory = $true)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][string]$InitUri,
        [Parameter(Mandatory = $true)][string]$Metadata,
        [Parameter(Mandatory = $true)][string]$ObjectName
    )

    $attempt = 0
    $forceRefresh = $false
    $sessionUri = ''
    while (-not $sessionUri) {
        $attempt++
        $token = Get-AuthToken -ForceRefresh:$forceRefresh
        $forceRefresh = $false
        $request = $null
        $content = $null
        $response = $null
        $errorInfo = $null
        try {
            $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, [Uri]$InitUri)
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $token")
            [void]$request.Headers.TryAddWithoutValidation('X-Upload-Content-Type', 'application/octet-stream')
            $metadataBytes = [System.Text.Encoding]::UTF8.GetBytes($Metadata)
            $content = [System.Net.Http.ByteArrayContent]::new($metadataBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
            $request.Content = $content
            $response = Invoke-HttpClientRequest -Client $Client -Request $request -TimeoutSec 120
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -lt 300) {
                $location = Get-ResponseHeaderValue -Headers $response.Headers -Name 'Location'
                if ($location) {
                    $sessionUri = $location
                }
                else {
                    $errorInfo = [pscustomobject]@{
                        StatusCode = 0
                        Message    = 'The resumable upload session did not return a Location header.'
                        RetryAfter = ''
                    }
                }
            }
            else {
                $errorInfo = Get-HttpResponseErrorInfo -Response $response
            }
        }
        catch {
            $errorInfo = [pscustomobject]@{
                StatusCode = 0
                Message    = $_.Exception.Message
                RetryAfter = ''
            }
        }
        finally {
            if ($response) { try { $response.Dispose() } catch { } }
            if ($content) { try { $content.Dispose() } catch { } }
            if ($request) { try { $request.Dispose() } catch { } }
        }
        if ($sessionUri) {
            break
        }
        if ($null -eq $errorInfo) {
            $errorInfo = [pscustomobject]@{ StatusCode = 0; Message = 'Upload session creation failed.'; RetryAfter = '' }
        }
        if ($errorInfo.StatusCode -eq 401 -and $attempt -lt $script:MaxAttempts) {
            $forceRefresh = $true
            continue
        }
        if ((Test-TransientStatusCode -StatusCode $errorInfo.StatusCode) -and $attempt -lt $script:MaxAttempts) {
            Start-Sleep -Seconds (Get-RetryDelaySeconds -Attempt $attempt -RetryAfter $errorInfo.RetryAfter)
            continue
        }
        throw ('Upload of ''{0}'' failed (HTTP {1}): {2}' -f $ObjectName, $errorInfo.StatusCode, $errorInfo.Message)
    }
    return $sessionUri
}
