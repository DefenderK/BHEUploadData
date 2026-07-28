Set-StrictMode -Version Latest

Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:BHELogPath = $null
$script:BHEHttpClient = $null

function Write-BHELog {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )

    $line = '{0} [{1}] {2}' -f ([DateTime]::UtcNow.ToString('o')), $Level, $Message
    Write-Host $line

    if (-not [string]::IsNullOrWhiteSpace($script:BHELogPath)) {
        [System.IO.File]::AppendAllText(
            $script:BHELogPath,
            $line + [Environment]::NewLine,
            [System.Text.UTF8Encoding]::new($false)
        )
    }
}

function Initialize-BHELog {
    param([AllowNull()][string]$LogPath)

    $script:BHELogPath = $null
    if ([string]::IsNullOrWhiteSpace($LogPath)) {
        return
    }

    if (-not [System.IO.Path]::IsPathRooted($LogPath)) {
        throw "LogPath must be an absolute path: $LogPath"
    }

    $directory = [System.IO.Path]::GetDirectoryName($LogPath)
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        [System.IO.Directory]::CreateDirectory($directory) | Out-Null
    }

    if ([System.IO.File]::Exists($LogPath) -and
        ([System.IO.FileInfo]::new($LogPath).Length -ge 5MB)) {
        $archivePath = "$LogPath.previous"
        if ([System.IO.File]::Exists($archivePath)) {
            [System.IO.File]::Delete($archivePath)
        }
        [System.IO.File]::Move($LogPath, $archivePath)
    }

    $script:BHELogPath = $LogPath
}

function Invoke-BHEHmacSha256 {
    param(
        [Parameter(Mandatory)][byte[]]$Key,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Data
    )

    $hmac = [System.Security.Cryptography.HMACSHA256]::new($Key)
    try {
        return $hmac.ComputeHash($Data)
    }
    finally {
        $hmac.Dispose()
    }
}

function New-BHESignedHeaders {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$PathAndQuery,
        [Parameter(Mandatory)][string]$TokenId,
        [Parameter(Mandatory)][string]$TokenKey,
        [Parameter(Mandatory)][DateTime]$RequestDate,
        [AllowNull()][System.IO.Stream]$BodyStream
    )

    if (-not $PathAndQuery.StartsWith('/')) {
        throw "The signed API path must begin with '/'."
    }

    $timestamp = $RequestDate.ToUniversalTime().ToString('o')
    $dateComponent = $timestamp.Substring(0, 13)
    $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($TokenKey)
    $operationBytes = [System.Text.Encoding]::UTF8.GetBytes(
        ('{0}{1}' -f $Method.ToUpperInvariant(), $PathAndQuery)
    )
    $dateBytes = [System.Text.Encoding]::UTF8.GetBytes($dateComponent)

    $operationDigest = Invoke-BHEHmacSha256 -Key $keyBytes -Data $operationBytes
    $dateDigest = Invoke-BHEHmacSha256 -Key $operationDigest -Data $dateBytes

    if ($null -eq $BodyStream) {
        $bodyDigest = Invoke-BHEHmacSha256 -Key $dateDigest -Data ([byte[]]@())
    }
    else {
        if (-not $BodyStream.CanSeek) {
            throw 'The request body stream must support seeking.'
        }

        $originalPosition = $BodyStream.Position
        $bodyHmac = [System.Security.Cryptography.HMACSHA256]::new($dateDigest)
        try {
            $BodyStream.Position = 0
            $bodyDigest = $bodyHmac.ComputeHash($BodyStream)
        }
        finally {
            $BodyStream.Position = $originalPosition
            $bodyHmac.Dispose()
        }
    }

    return @{
        Authorization = "bhesignature $TokenId"
        RequestDate   = $timestamp
        Signature     = [Convert]::ToBase64String($bodyDigest)
    }
}

function Get-BHEHttpClient {
    if ($null -eq $script:BHEHttpClient) {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $script:BHEHttpClient = [System.Net.Http.HttpClient]::new($handler)
        $script:BHEHttpClient.Timeout = [TimeSpan]::FromMinutes(30)
    }
    return $script:BHEHttpClient
}

function Get-BHERetryDelaySeconds {
    param(
        [AllowNull()][System.Net.Http.HttpResponseMessage]$Response,
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter(Mandatory)][int]$RetryBaseSeconds
    )

    if ($null -ne $Response -and $null -ne $Response.Headers.RetryAfter) {
        if ($null -ne $Response.Headers.RetryAfter.Delta) {
            return [Math]::Min(60, [Math]::Max(0, [int][Math]::Ceiling(
                $Response.Headers.RetryAfter.Delta.TotalSeconds
            )))
        }
        if ($null -ne $Response.Headers.RetryAfter.Date) {
            $seconds = ($Response.Headers.RetryAfter.Date.UtcDateTime - [DateTime]::UtcNow).TotalSeconds
            return [Math]::Min(60, [Math]::Max(0, [int][Math]::Ceiling($seconds)))
        }
    }

    return [Math]::Min(60, [int]($RetryBaseSeconds * [Math]::Pow(2, $Attempt - 1)))
}

function Get-BHEValidatedZipSha256 {
    param([Parameter(Mandatory)][string]$Path)

    $stream = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    try {
        $archive = [System.IO.Compression.ZipArchive]::new(
            $stream,
            [System.IO.Compression.ZipArchiveMode]::Read,
            $true
        )
        try {
            $jsonEntries = @($archive.Entries | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_.Name) -and
                $_.Name.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase)
            })
            if ($jsonEntries.Count -eq 0) {
                throw [System.IO.InvalidDataException]::new(
                    "ZIP does not contain any JSON collection files: $Path"
                )
            }
        }
        finally {
            $archive.Dispose()
        }

        $stream.Position = 0
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            $hashBytes = $sha256.ComputeHash($stream)
        }
        finally {
            $sha256.Dispose()
        }

        return ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $stream.Dispose()
    }
}

function Invoke-BHEApiRequest {
    param(
        [Parameter(Mandatory)][Uri]$BaseUri,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$PathAndQuery,
        [Parameter(Mandatory)][string]$TokenId,
        [Parameter(Mandatory)][string]$TokenKey,
        [Parameter(Mandatory)][int[]]$ExpectedStatusCodes,
        [AllowNull()][string]$FilePath,
        [AllowNull()][string]$ExpectedFileSha256,
        [ValidateRange(0, 10)][int]$MaxRetries = 3,
        [ValidateRange(1, 60)][int]$RetryBaseSeconds = 2
    )

    $retryableStatusCodes = @(408, 429, 500, 502, 503, 504)
    $uri = [Uri]::new($BaseUri, $PathAndQuery)
    $client = Get-BHEHttpClient

    for ($attempt = 1; $attempt -le ($MaxRetries + 1); $attempt++) {
        $fileStream = $null
        $request = $null
        $response = $null
        $result = $null
        $failure = $null
        $retryDelay = $null
        $responseReceived = $false

        try {
            $actualFileSha256 = $null
            if (-not [string]::IsNullOrWhiteSpace($FilePath)) {
                $fileStream = [System.IO.File]::Open(
                    $FilePath,
                    [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Read,
                    [System.IO.FileShare]::Read
                )

                $sha256 = [System.Security.Cryptography.SHA256]::Create()
                try {
                    $actualHashBytes = $sha256.ComputeHash($fileStream)
                }
                finally {
                    $sha256.Dispose()
                }
                $actualFileSha256 = ([BitConverter]::ToString($actualHashBytes)).Replace('-', '').ToLowerInvariant()

                if (-not [string]::IsNullOrWhiteSpace($ExpectedFileSha256) -and
                    $actualFileSha256 -ne $ExpectedFileSha256) {
                    throw [System.IO.InvalidDataException]::new(
                        "File changed after discovery and will be retried next run: $FilePath"
                    )
                }
                $fileStream.Position = 0
            }

            $headers = New-BHESignedHeaders `
                -Method $Method `
                -PathAndQuery $PathAndQuery `
                -TokenId $TokenId `
                -TokenKey $TokenKey `
                -RequestDate ([DateTime]::UtcNow) `
                -BodyStream $fileStream

            if ($null -ne $fileStream) {
                $fileStream.Position = 0
            }

            $request = [System.Net.Http.HttpRequestMessage]::new(
                [System.Net.Http.HttpMethod]::new($Method),
                $uri
            )
            foreach ($headerName in $headers.Keys) {
                $request.Headers.TryAddWithoutValidation($headerName, [string]$headers[$headerName]) | Out-Null
            }

            if ($null -ne $fileStream) {
                $request.Content = [System.Net.Http.StreamContent]::new($fileStream)
                $request.Content.Headers.ContentType =
                    [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/zip')
                $request.Headers.TryAddWithoutValidation(
                    'X-File-Upload-Name',
                    [System.IO.Path]::GetFileName($FilePath)
                ) | Out-Null
            }

            $response = $client.SendAsync(
                $request,
                [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
            ).GetAwaiter().GetResult()
            $responseReceived = $true
            $statusCode = [int]$response.StatusCode
            $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()

            if ($ExpectedStatusCodes -contains $statusCode) {
                $result = [pscustomobject]@{
                    StatusCode = $statusCode
                    Body       = $responseText
                    FileSha256 = $actualFileSha256
                }
            }
            elseif (($retryableStatusCodes -contains $statusCode) -and $attempt -le $MaxRetries) {
                $retryDelay = Get-BHERetryDelaySeconds `
                    -Response $response `
                    -Attempt $attempt `
                    -RetryBaseSeconds $RetryBaseSeconds
                $failure = [System.InvalidOperationException]::new(
                    "BloodHound API returned retryable HTTP $statusCode for $PathAndQuery."
                )
            }
            else {
                $safeResponse = if ([string]::IsNullOrWhiteSpace($responseText)) {
                    '<empty response>'
                }
                elseif ($responseText.Length -gt 1000) {
                    $responseText.Substring(0, 1000) + '...'
                }
                else {
                    $responseText
                }
                $failure = [System.InvalidOperationException]::new(
                    "BloodHound API request to $PathAndQuery failed with HTTP $statusCode. Response: $safeResponse"
                )
            }
        }
        catch {
            $failure = $_.Exception
            if (-not $responseReceived -and
                $attempt -le $MaxRetries -and
                ($failure -is [System.Net.Http.HttpRequestException] -or
                 $failure -is [System.Threading.Tasks.TaskCanceledException] -or
                 ($failure -is [System.IO.IOException] -and
                  $failure -isnot [System.IO.InvalidDataException]))) {
                $retryDelay = Get-BHERetryDelaySeconds `
                    -Response $null `
                    -Attempt $attempt `
                    -RetryBaseSeconds $RetryBaseSeconds
            }
        }
        finally {
            if ($null -ne $response) {
                $response.Dispose()
            }
            if ($null -ne $request) {
                $request.Dispose()
            }
            if ($null -ne $fileStream) {
                $fileStream.Dispose()
            }
        }

        if ($null -ne $result) {
            return $result
        }

        if ($null -ne $retryDelay) {
            Write-BHELog -Level WARN -Message (
                'Transient request failure on attempt {0}/{1}; retrying in {2} second(s). {3}' -f
                $attempt, ($MaxRetries + 1), $retryDelay, $failure.Message
            )
            Start-Sleep -Seconds $retryDelay
            continue
        }

        throw $failure
    }
}

function Test-BHEZipFile {
    param([Parameter(Mandatory)][string]$Path)

    Get-BHEValidatedZipSha256 -Path $Path | Out-Null
}

function Read-BHEState {
    param([Parameter(Mandatory)][string]$StatePath)

    if (-not [System.IO.File]::Exists($StatePath)) {
        return [pscustomobject]@{
            schema_version = 1
            files          = @()
        }
    }

    try {
        $state = [System.IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
    }
    catch {
        throw "State file is invalid; refusing to continue to prevent duplicate uploads: $StatePath. $($_.Exception.Message)"
    }

    if ($null -eq $state -or $state.schema_version -ne 1 -or $null -eq $state.files) {
        throw "State file has an unsupported structure: $StatePath"
    }
    $state.files = @($state.files)
    return $state
}

function Write-BHEState {
    param(
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)]$State
    )

    $directory = [System.IO.Path]::GetDirectoryName($StatePath)
    [System.IO.Directory]::CreateDirectory($directory) | Out-Null
    $temporaryPath = '{0}.{1}.tmp' -f $StatePath, ([Guid]::NewGuid().ToString('N'))
    $backupPath = "$StatePath.bak"
    $json = $State | ConvertTo-Json -Depth 6

    try {
        [System.IO.File]::WriteAllText(
            $temporaryPath,
            $json + [Environment]::NewLine,
            [System.Text.UTF8Encoding]::new($false)
        )
        if ([System.IO.File]::Exists($StatePath)) {
            [System.IO.File]::Replace($temporaryPath, $StatePath, $backupPath, $true)
        }
        else {
            [System.IO.File]::Move($temporaryPath, $StatePath)
        }
    }
    finally {
        if ([System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

function Test-BHEBaseUri {
    param([Parameter(Mandatory)][string]$BloodHoundUrl)

    $uri = $null
    if (-not [Uri]::TryCreate($BloodHoundUrl, [UriKind]::Absolute, [ref]$uri)) {
        throw "BloodHoundUrl is not a valid absolute URL: $BloodHoundUrl"
    }
    if ($uri.Scheme -ne 'https') {
        throw 'BloodHoundUrl must use HTTPS.'
    }
    if (-not [string]::IsNullOrWhiteSpace($uri.Query) -or
        -not [string]::IsNullOrWhiteSpace($uri.Fragment) -or
        $uri.AbsolutePath -ne '/') {
        throw 'BloodHoundUrl must contain only the tenant base URL, with no API path, query, or fragment.'
    }
    return $uri
}

function Test-BHEPathWithinRoot {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $rootPrefix = $fullRoot + [System.IO.Path]::DirectorySeparatorChar
    return $fullPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Set-BHEStateEntryProperty {
    param(
        [Parameter(Mandatory)]$Entry,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()]$Value
    )

    $property = $Entry.PSObject.Properties[$Name]
    if ($null -eq $property) {
        $Entry | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $property.Value = $Value
    }
}

function Get-BHECompletedDestination {
    param(
        [Parameter(Mandatory)][string]$CompletedFolder,
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)][long]$JobId,
        [AllowNull()][hashtable]$ReservedPaths
    )

    $candidate = Join-Path -Path $CompletedFolder -ChildPath $FileName
    if (-not [System.IO.File]::Exists($candidate) -and
        ($null -eq $ReservedPaths -or -not $ReservedPaths.ContainsKey($candidate))) {
        if ($null -ne $ReservedPaths) {
            $ReservedPaths[$candidate] = $true
        }
        return $candidate
    }

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    $extension = [System.IO.Path]::GetExtension($FileName)
    for ($counter = 0; $counter -lt 1000; $counter++) {
        $suffix = if ($counter -eq 0) { "job-$JobId" } else { "job-$JobId-$counter" }
        $candidateName = '{0}.{1}{2}' -f $baseName, $suffix, $extension
        $candidate = Join-Path -Path $CompletedFolder -ChildPath $candidateName
        if (-not [System.IO.File]::Exists($candidate) -and
            ($null -eq $ReservedPaths -or -not $ReservedPaths.ContainsKey($candidate))) {
            if ($null -ne $ReservedPaths) {
                $ReservedPaths[$candidate] = $true
            }
            return $candidate
        }
    }

    throw "Could not allocate a unique completed filename for '$FileName'."
}

function Move-BHEUploadedFile {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath,
        [Parameter(Mandatory)][string]$ExpectedSha256
    )

    $destinationDirectory = [System.IO.Path]::GetDirectoryName($DestinationPath)
    [System.IO.Directory]::CreateDirectory($destinationDirectory) | Out-Null

    if ([System.IO.File]::Exists($DestinationPath)) {
        $destinationHash = Get-BHEValidatedZipSha256 -Path $DestinationPath
        if ($destinationHash -ne $ExpectedSha256) {
            throw "Completed destination exists with different content: $DestinationPath"
        }

        if ([System.IO.File]::Exists($SourcePath)) {
            $sourceHash = Get-BHEValidatedZipSha256 -Path $SourcePath
            if ($sourceHash -ne $ExpectedSha256) {
                throw "Source changed after upload; refusing to delete it: $SourcePath"
            }
            [System.IO.File]::Delete($SourcePath)
        }
        return
    }

    if (-not [System.IO.File]::Exists($SourcePath)) {
        throw "Neither the pending source nor completed destination exists: $SourcePath"
    }

    $sourceHash = Get-BHEValidatedZipSha256 -Path $SourcePath
    if ($sourceHash -ne $ExpectedSha256) {
        throw "Source changed after upload; refusing to move it: $SourcePath"
    }

    $temporaryPath = '{0}.{1}.partial' -f $DestinationPath, ([Guid]::NewGuid().ToString('N'))
    $sourceStream = $null
    $destinationStream = $null
    try {
        $sourceStream = [System.IO.File]::Open(
            $SourcePath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )
        $destinationStream = [System.IO.File]::Open(
            $temporaryPath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        $sourceStream.CopyTo($destinationStream)
        $destinationStream.Flush($true)
    }
    finally {
        if ($null -ne $destinationStream) {
            $destinationStream.Dispose()
        }
        if ($null -ne $sourceStream) {
            $sourceStream.Dispose()
        }
    }

    try {
        $temporaryHash = Get-BHEValidatedZipSha256 -Path $temporaryPath
        if ($temporaryHash -ne $ExpectedSha256) {
            throw "Completed-folder copy verification failed for '$SourcePath'."
        }

        [System.IO.File]::Move($temporaryPath, $DestinationPath)
        [System.IO.File]::Delete($SourcePath)
    }
    finally {
        if ([System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

function New-BHEUploadStateEntry {
    param(
        [Parameter(Mandatory)][System.IO.FileInfo]$File,
        [Parameter(Mandatory)][string]$Sha256,
        [Parameter(Mandatory)][long]$JobId,
        [AllowNull()][string]$CompletedFolder,
        [AllowNull()][hashtable]$ReservedCompletedPaths
    )

    $entry = [pscustomobject][ordered]@{
        sha256          = $Sha256
        file_name       = $File.Name
        source_path     = $File.FullName
        size_bytes      = [long]$File.Length
        last_write_utc  = $File.LastWriteTimeUtc.ToString('o')
        upload_job_id   = $JobId
        uploaded_at_utc = [DateTime]::UtcNow.ToString('o')
    }

    if (-not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
        $completedPath = Get-BHECompletedDestination `
            -CompletedFolder $CompletedFolder `
            -FileName $File.Name `
            -JobId $JobId `
            -ReservedPaths $ReservedCompletedPaths
        Set-BHEStateEntryProperty `
            -Entry $entry `
            -Name 'completed_path' `
            -Value $completedPath
        Set-BHEStateEntryProperty `
            -Entry $entry `
            -Name 'move_status' `
            -Value 'pending'
        Set-BHEStateEntryProperty `
            -Entry $entry `
            -Name 'moved_at_utc' `
            -Value $null
    }

    return $entry
}

function Complete-BHEStateEntryMove {
    param(
        [Parameter(Mandatory)]$Entry,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)]$Summary
    )

    Move-BHEUploadedFile `
        -SourcePath ([string]$Entry.source_path) `
        -DestinationPath ([string]$Entry.completed_path) `
        -ExpectedSha256 ([string]$Entry.sha256)
    Set-BHEStateEntryProperty `
        -Entry $Entry `
        -Name 'move_status' `
        -Value 'completed'
    Set-BHEStateEntryProperty `
        -Entry $Entry `
        -Name 'moved_at_utc' `
        -Value ([DateTime]::UtcNow.ToString('o'))
    Write-BHEState -StatePath $StatePath -State $State
    $Summary.Moved++
    $Summary.MovePending--
}

function Invoke-BHEFolderUpload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BloodHoundUrl,
        [Parameter(Mandatory)][string]$InputFolder,
        [Parameter(Mandatory)][string]$StatePath,
        [AllowNull()][string]$CompletedFolder,
        [AllowNull()][System.Management.Automation.PSCredential]$Credential,
        [AllowNull()][string]$LogPath,
        [ValidateRange(0, 1440)][int]$MinFileAgeMinutes = 2,
        [ValidateRange(1, 10000)][int]$MaxFilesPerRun = 100,
        [ValidateRange(0, 10)][int]$MaxRetries = 3,
        [ValidateRange(1, 60)][int]$RetryBaseSeconds = 2,
        [switch]$BatchUploadEnabled,
        [switch]$Recurse,
        [switch]$DryRun
    )

    foreach ($pathValue in @($InputFolder, $StatePath, $CompletedFolder)) {
        if ([string]::IsNullOrWhiteSpace($pathValue)) {
            continue
        }
        if (-not [System.IO.Path]::IsPathRooted($pathValue)) {
            throw "Scheduled-task paths must be absolute: $pathValue"
        }
    }
    if (-not [System.IO.Directory]::Exists($InputFolder)) {
        throw "Input folder does not exist: $InputFolder"
    }
    if (-not $DryRun -and $null -eq $Credential) {
        throw 'Credential is required unless DryRun is used.'
    }
    if (-not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
        $fullInputFolder = [System.IO.Path]::GetFullPath($InputFolder).TrimEnd('\', '/')
        $fullCompletedFolder = [System.IO.Path]::GetFullPath($CompletedFolder).TrimEnd('\', '/')
        if ($fullCompletedFolder.Equals(
                $fullInputFolder,
                [System.StringComparison]::OrdinalIgnoreCase
            ) -or
            (Test-BHEPathWithinRoot -Path $fullCompletedFolder -Root $fullInputFolder)) {
            throw 'CompletedFolder must be outside InputFolder to prevent completed ZIPs from being scanned again.'
        }
    }

    $baseUri = Test-BHEBaseUri -BloodHoundUrl $BloodHoundUrl
    Initialize-BHELog -LogPath $LogPath

    $stateDirectory = [System.IO.Path]::GetDirectoryName($StatePath)
    [System.IO.Directory]::CreateDirectory($stateDirectory) | Out-Null
    $lockPath = "$StatePath.lock"
    try {
        $lockStream = [System.IO.File]::Open(
            $lockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
    }
    catch [System.IO.IOException] {
        throw "Another uploader instance is already using this state file: $StatePath"
    }

    try {
        $state = Read-BHEState -StatePath $StatePath
        $pendingEntries = @($state.files | Where-Object {
            $moveStatusProperty = $_.PSObject.Properties['move_status']
            $null -ne $moveStatusProperty -and $moveStatusProperty.Value -eq 'pending'
        })

        $summary = [ordered]@{
            Found       = 0
            Uploaded    = 0
            WouldUpload = 0
            Moved       = 0
            MovePending = $pendingEntries.Count
            Skipped     = 0
            Failed      = 0
            DryRun      = [bool]$DryRun
        }

        if ($pendingEntries.Count -gt 0 -and
            [string]::IsNullOrWhiteSpace($CompletedFolder) -and
            -not $DryRun) {
            throw 'The state file contains pending completed-folder moves, but CompletedFolder is not configured.'
        }

        if (-not $DryRun -and $pendingEntries.Count -gt 0) {
            foreach ($pendingEntry in $pendingEntries) {
                $sourcePath = [string]$pendingEntry.source_path
                $destinationPath = [string]$pendingEntry.completed_path
                $expectedHash = [string]$pendingEntry.sha256

                try {
                    if (-not (Test-BHEPathWithinRoot -Path $sourcePath -Root $InputFolder)) {
                        throw "Pending source path is outside InputFolder: $sourcePath"
                    }
                    if (-not (Test-BHEPathWithinRoot -Path $destinationPath -Root $CompletedFolder)) {
                        throw "Pending destination path is outside CompletedFolder: $destinationPath"
                    }

                    Move-BHEUploadedFile `
                        -SourcePath $sourcePath `
                        -DestinationPath $destinationPath `
                        -ExpectedSha256 $expectedHash
                    Set-BHEStateEntryProperty `
                        -Entry $pendingEntry `
                        -Name 'move_status' `
                        -Value 'completed'
                    Set-BHEStateEntryProperty `
                        -Entry $pendingEntry `
                        -Name 'moved_at_utc' `
                        -Value ([DateTime]::UtcNow.ToString('o'))
                    Write-BHEState -StatePath $StatePath -State $state
                    $summary.Moved++
                    $summary.MovePending--
                    Write-BHELog -Level INFO -Message (
                        "Completed pending move to '$destinationPath'."
                    )
                }
                catch {
                    $summary.Failed++
                    Write-BHELog -Level ERROR -Message (
                        "Pending completed-folder move failed for '$sourcePath': $($_.Exception.Message)"
                    )
                }
            }

            if ($summary.Failed -gt 0) {
                Write-BHELog -Level ERROR -Message (
                    'New uploads are deferred until pending completed-folder moves succeed.'
                )
                return [pscustomobject]$summary
            }
        }

        $knownHashes = @{}
        $knownPaths = @{}
        foreach ($entry in @($state.files)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$entry.sha256)) {
                $knownHashes[[string]$entry.sha256] = $true
            }
            $sourcePathProperty = $entry.PSObject.Properties['source_path']
            if ($null -ne $sourcePathProperty -and
                -not [string]::IsNullOrWhiteSpace([string]$sourcePathProperty.Value)) {
                $knownPaths[[string]$sourcePathProperty.Value] = $entry
            }
        }

        $getChildItemArguments = @{
            LiteralPath = $InputFolder
            Filter      = '*.zip'
            File        = $true
        }
        if ($Recurse) {
            $getChildItemArguments['Recurse'] = $true
        }

        $cutoff = [DateTime]::UtcNow.AddMinutes(-$MinFileAgeMinutes)
        $candidates = @(Get-ChildItem @getChildItemArguments |
            Where-Object {
                $_.LastWriteTimeUtc -le $cutoff -and
                -not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
            } |
            Sort-Object LastWriteTimeUtc, FullName)

        $summary.Found = $candidates.Count

        if ($candidates.Count -eq 0) {
            Write-BHELog -Level INFO -Message 'No eligible ZIP files found.'
            return [pscustomobject]$summary
        }

        $uploadItems = [System.Collections.Generic.List[object]]::new()
        $selectedHashes = @{}
        foreach ($file in $candidates) {
            if ($knownPaths.ContainsKey($file.FullName)) {
                $knownEntry = $knownPaths[$file.FullName]
                $sizeProperty = $knownEntry.PSObject.Properties['size_bytes']
                $lastWriteProperty = $knownEntry.PSObject.Properties['last_write_utc']
                if ($null -ne $sizeProperty -and
                    $null -ne $lastWriteProperty -and
                    [long]$sizeProperty.Value -eq [long]$file.Length -and
                    [string]$lastWriteProperty.Value -eq $file.LastWriteTimeUtc.ToString('o')) {
                    $summary.Skipped++
                    continue
                }
            }

            try {
                $sha256 = Get-BHEValidatedZipSha256 -Path $file.FullName
            }
            catch {
                $summary.Failed++
                Write-BHELog -Level ERROR -Message (
                    "Skipping unreadable or invalid ZIP '$($file.FullName)': $($_.Exception.Message)"
                )
                continue
            }

            if ($knownHashes.ContainsKey($sha256) -or $selectedHashes.ContainsKey($sha256)) {
                $summary.Skipped++
                Write-BHELog -Level INFO -Message (
                    "Already uploaded (SHA-256 match), skipping '$($file.FullName)'."
                )
                continue
            }

            if ($uploadItems.Count -ge $MaxFilesPerRun) {
                Write-BHELog -Level INFO -Message (
                    "Reached MaxFilesPerRun=$MaxFilesPerRun; remaining new ZIPs will be considered next run."
                )
                break
            }

            $uploadItems.Add([pscustomobject]@{
                File   = $file
                Sha256 = $sha256
            })
            $selectedHashes[$sha256] = $true

            if ($DryRun) {
                $summary.WouldUpload++
                Write-BHELog -Level INFO -Message (
                    "Dry run: would upload '$($file.FullName)' ($($file.Length) bytes, SHA-256 $sha256)."
                )
            }
        }

        if (-not $DryRun -and $uploadItems.Count -gt 0) {
            $tokenId = $Credential.UserName
            $tokenKey = $Credential.GetNetworkCredential().Password
            if ([string]::IsNullOrWhiteSpace($tokenId) -or [string]::IsNullOrWhiteSpace($tokenKey)) {
                throw 'The credential must contain the API token ID as the username and token key as the password.'
            }
        }

        if (-not $DryRun -and $uploadItems.Count -gt 0 -and $BatchUploadEnabled) {
            $batchJobId = $null
            $batchEntries = [System.Collections.Generic.List[object]]::new()
            $batchAccepted = $false
            try {
                $startResponse = Invoke-BHEApiRequest `
                    -BaseUri $baseUri `
                    -Method POST `
                    -PathAndQuery '/api/v2/file-upload/start' `
                    -TokenId $tokenId `
                    -TokenKey $tokenKey `
                    -ExpectedStatusCodes @(201) `
                    -MaxRetries $MaxRetries `
                    -RetryBaseSeconds $RetryBaseSeconds

                try {
                    $startPayload = $startResponse.Body | ConvertFrom-Json
                    $batchJobId = [long]$startPayload.data.id
                    if ($batchJobId -le 0) {
                        throw 'The response did not contain a positive job ID.'
                    }
                }
                catch {
                    throw "Could not read the file-upload job ID from the API response. $($_.Exception.Message)"
                }

                Write-BHELog -Level INFO -Message (
                    "Created batch upload job $batchJobId for $($uploadItems.Count) ZIP file(s)."
                )

                foreach ($uploadItem in $uploadItems) {
                    Invoke-BHEApiRequest `
                        -BaseUri $baseUri `
                        -Method POST `
                        -PathAndQuery "/api/v2/file-upload/$batchJobId" `
                        -TokenId $tokenId `
                        -TokenKey $tokenKey `
                        -ExpectedStatusCodes @(202) `
                        -FilePath $uploadItem.File.FullName `
                        -ExpectedFileSha256 $uploadItem.Sha256 `
                        -MaxRetries $MaxRetries `
                        -RetryBaseSeconds $RetryBaseSeconds | Out-Null
                }

                Invoke-BHEApiRequest `
                    -BaseUri $baseUri `
                    -Method POST `
                    -PathAndQuery "/api/v2/file-upload/$batchJobId/end" `
                    -TokenId $tokenId `
                    -TokenKey $tokenKey `
                    -ExpectedStatusCodes @(200) `
                    -MaxRetries $MaxRetries `
                    -RetryBaseSeconds $RetryBaseSeconds | Out-Null

                $reservedCompletedPaths = @{}
                foreach ($uploadItem in $uploadItems) {
                    $batchEntries.Add((New-BHEUploadStateEntry `
                        -File $uploadItem.File `
                        -Sha256 $uploadItem.Sha256 `
                        -JobId $batchJobId `
                        -CompletedFolder $CompletedFolder `
                        -ReservedCompletedPaths $reservedCompletedPaths))
                }

                $state.files = @($state.files) + @($batchEntries.ToArray())
                Write-BHEState -StatePath $StatePath -State $state
                $summary.Uploaded += $batchEntries.Count

                foreach ($entry in $batchEntries) {
                    $knownHashes[[string]$entry.sha256] = $true
                    $knownPaths[[string]$entry.source_path] = $entry
                }

                if (-not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
                    $summary.MovePending += $batchEntries.Count
                }
                $batchAccepted = $true
                Write-BHELog -Level INFO -Message (
                    "Uploaded $($batchEntries.Count) ZIP file(s) and closed batch job $batchJobId."
                )
            }
            catch {
                $summary.Failed++
                $jobText = if ($null -eq $batchJobId) {
                    'before a batch job was created'
                }
                else {
                    "in batch job $batchJobId"
                }
                Write-BHELog -Level ERROR -Message (
                    "Batch upload failed ${jobText}: $($_.Exception.Message)"
                )
            }

            if ($batchAccepted -and -not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
                foreach ($entry in $batchEntries) {
                    try {
                        Complete-BHEStateEntryMove `
                            -Entry $entry `
                            -State $state `
                            -StatePath $StatePath `
                            -Summary $summary
                        Write-BHELog -Level INFO -Message (
                            "Moved '$($entry.source_path)' to '$($entry.completed_path)'."
                        )
                    }
                    catch {
                        $summary.Failed++
                        Write-BHELog -Level ERROR -Message (
                            "Completed-folder move failed for '$($entry.source_path)': $($_.Exception.Message)"
                        )
                    }
                }
            }
        }
        elseif (-not $DryRun -and $uploadItems.Count -gt 0) {
            foreach ($uploadItem in $uploadItems) {
                $file = $uploadItem.File
                $sha256 = $uploadItem.Sha256
                $jobId = $null
                $stateEntry = $null
                try {
                    $startResponse = Invoke-BHEApiRequest `
                        -BaseUri $baseUri `
                        -Method POST `
                        -PathAndQuery '/api/v2/file-upload/start' `
                        -TokenId $tokenId `
                        -TokenKey $tokenKey `
                        -ExpectedStatusCodes @(201) `
                        -MaxRetries $MaxRetries `
                        -RetryBaseSeconds $RetryBaseSeconds

                    try {
                        $startPayload = $startResponse.Body | ConvertFrom-Json
                        $jobId = [long]$startPayload.data.id
                        if ($jobId -le 0) {
                            throw 'The response did not contain a positive job ID.'
                        }
                    }
                    catch {
                        throw "Could not read the file-upload job ID from the API response. $($_.Exception.Message)"
                    }

                    Write-BHELog -Level INFO -Message (
                        "Created upload job $jobId for '$($file.Name)'."
                    )

                    Invoke-BHEApiRequest `
                        -BaseUri $baseUri `
                        -Method POST `
                        -PathAndQuery "/api/v2/file-upload/$jobId" `
                        -TokenId $tokenId `
                        -TokenKey $tokenKey `
                        -ExpectedStatusCodes @(202) `
                        -FilePath $file.FullName `
                        -ExpectedFileSha256 $sha256 `
                        -MaxRetries $MaxRetries `
                        -RetryBaseSeconds $RetryBaseSeconds | Out-Null

                    Invoke-BHEApiRequest `
                        -BaseUri $baseUri `
                        -Method POST `
                        -PathAndQuery "/api/v2/file-upload/$jobId/end" `
                        -TokenId $tokenId `
                        -TokenKey $tokenKey `
                        -ExpectedStatusCodes @(200) `
                        -MaxRetries $MaxRetries `
                        -RetryBaseSeconds $RetryBaseSeconds | Out-Null

                    $stateEntry = New-BHEUploadStateEntry `
                        -File $file `
                        -Sha256 $sha256 `
                        -JobId $jobId `
                        -CompletedFolder $CompletedFolder `
                        -ReservedCompletedPaths $null
                    $state.files = @($state.files) + $stateEntry
                    Write-BHEState -StatePath $StatePath -State $state
                    $knownHashes[$sha256] = $true
                    $knownPaths[$file.FullName] = $stateEntry
                    $summary.Uploaded++
                    if (-not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
                        $summary.MovePending++
                    }
                }
                catch {
                    $summary.Failed++
                    $jobText = if ($null -eq $jobId) {
                        'before a job was created'
                    }
                    else {
                        "in job $jobId"
                    }
                    Write-BHELog -Level ERROR -Message (
                        "Upload failed $jobText for '$($file.FullName)': $($_.Exception.Message)"
                    )
                    break
                }

                if (-not [string]::IsNullOrWhiteSpace($CompletedFolder)) {
                    try {
                        Complete-BHEStateEntryMove `
                            -Entry $stateEntry `
                            -State $state `
                            -StatePath $StatePath `
                            -Summary $summary
                    }
                    catch {
                        $summary.Failed++
                        Write-BHELog -Level ERROR -Message (
                            "Completed-folder move failed for '$($file.FullName)': $($_.Exception.Message)"
                        )
                        break
                    }
                }

                Write-BHELog -Level INFO -Message (
                    "Uploaded '$($file.FullName)' and closed job $jobId."
                )
            }
        }

        Write-BHELog -Level INFO -Message (
            'Run complete. Found={0}; Uploaded={1}; WouldUpload={2}; Moved={3}; MovePending={4}; Skipped={5}; Failed={6}; DryRun={7}.' -f
            $summary.Found, $summary.Uploaded, $summary.WouldUpload,
            $summary.Moved, $summary.MovePending, $summary.Skipped,
            $summary.Failed, $summary.DryRun
        )
        return [pscustomobject]$summary
    }
    finally {
        $lockStream.Dispose()
    }
}

Export-ModuleMember -Function Invoke-BHEFolderUpload
