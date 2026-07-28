$ErrorActionPreference = 'Stop'

$modulePath = Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'BHEUploadData.psm1'
Import-Module -Name $modulePath -Force
$module = Get-Module -Name BHEUploadData

Describe 'BHEUploadData signing' {
    It 'creates the HTTP client on Windows PowerShell 5.1' {
        $typeName = & $module { (Get-BHEHttpClient).GetType().FullName }
        $typeName | Should Be 'System.Net.Http.HttpClient'
    }

    It 'builds the documented three-stage HMAC signature chain' {
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes('zip-bytes')
        $stream = [System.IO.MemoryStream]::new($bodyBytes, $false)
        try {
            $headers = & $module {
                param($BodyStream)
                New-BHESignedHeaders `
                    -Method POST `
                    -PathAndQuery '/api/v2/file-upload/42' `
                    -TokenId 'test-token-id' `
                    -TokenKey 'test-token-key' `
                    -RequestDate ([DateTime]::Parse('2026-07-28T13:14:15Z')) `
                    -BodyStream $BodyStream
            } $stream

            $key = [System.Text.Encoding]::UTF8.GetBytes('test-token-key')
            $operation = [System.Text.Encoding]::UTF8.GetBytes('POST/api/v2/file-upload/42')
            $date = [System.Text.Encoding]::UTF8.GetBytes('2026-07-28T13')

            $hmac = [System.Security.Cryptography.HMACSHA256]::new($key)
            $operationDigest = $hmac.ComputeHash($operation)
            $hmac.Dispose()
            $hmac = [System.Security.Cryptography.HMACSHA256]::new($operationDigest)
            $dateDigest = $hmac.ComputeHash($date)
            $hmac.Dispose()
            $hmac = [System.Security.Cryptography.HMACSHA256]::new($dateDigest)
            $bodyDigest = $hmac.ComputeHash($bodyBytes)
            $hmac.Dispose()

            $headers.Authorization | Should Be 'bhesignature test-token-id'
            $headers.RequestDate | Should Match '^2026-07-28T13:14:15'
            $headers.Signature | Should Be ([Convert]::ToBase64String($bodyDigest))
            $stream.Position | Should Be 0
        }
        finally {
            $stream.Dispose()
        }
    }
}

Describe 'BHEUploadData file handling' {
    BeforeEach {
        $script:testRoot = Join-Path -Path $TestDrive -ChildPath ([Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:testRoot | Out-Null
    }

    It 'accepts a ZIP containing a JSON collection file' {
        $jsonPath = Join-Path $script:testRoot 'computers.json'
        Set-Content -LiteralPath $jsonPath -Value '{"data":[],"meta":{"count":0}}'
        $zipPath = Join-Path $script:testRoot 'collection.zip'
        Compress-Archive -LiteralPath $jsonPath -DestinationPath $zipPath

        { & $module { param($Path) Test-BHEZipFile -Path $Path } $zipPath } | Should Not Throw
    }

    It 'rejects a ZIP with no JSON collection file' {
        $textPath = Join-Path $script:testRoot 'readme.txt'
        Set-Content -LiteralPath $textPath -Value 'not collector data'
        $zipPath = Join-Path $script:testRoot 'invalid.zip'
        Compress-Archive -LiteralPath $textPath -DestinationPath $zipPath

        { & $module { param($Path) Test-BHEZipFile -Path $Path } $zipPath } | Should Throw
    }

    It 'round-trips upload state and retains a backup on update' {
        $statePath = Join-Path $script:testRoot 'state.json'
        $state = [pscustomobject]@{
            schema_version = 1
            files = @([pscustomobject]@{ sha256 = 'abc'; upload_job_id = 7 })
        }

        & $module { param($Path, $State) Write-BHEState -StatePath $Path -State $State } $statePath $state
        $loaded = & $module { param($Path) Read-BHEState -StatePath $Path } $statePath
        $loaded.files[0].sha256 | Should Be 'abc'

        $state.files += [pscustomobject]@{ sha256 = 'def'; upload_job_id = 8 }
        & $module { param($Path, $State) Write-BHEState -StatePath $Path -State $State } $statePath $state
        Test-Path -LiteralPath "$statePath.bak" | Should Be $true
    }

    It 'does not let retained or renamed old ZIPs starve a new ZIP' {
        $inbox = Join-Path $script:testRoot 'inbox'
        New-Item -ItemType Directory -Path $inbox | Out-Null

        $knownJson = Join-Path $script:testRoot 'known.json'
        Set-Content -LiteralPath $knownJson -Value '{"data":[{"name":"known"}],"meta":{"count":1}}'
        $knownZip = Join-Path $inbox 'known.zip'
        Compress-Archive -LiteralPath $knownJson -DestinationPath $knownZip
        $renamedZip = Join-Path $inbox 'renamed-copy.zip'
        Copy-Item -LiteralPath $knownZip -Destination $renamedZip

        $newJson = Join-Path $script:testRoot 'new.json'
        Set-Content -LiteralPath $newJson -Value '{"data":[{"name":"new"}],"meta":{"count":1}}'
        $newZip = Join-Path $inbox 'new.zip'
        Compress-Archive -LiteralPath $newJson -DestinationPath $newZip

        $knownItem = Get-Item -LiteralPath $knownZip
        $knownHash = & $module {
            param($Path)
            Get-BHEValidatedZipSha256 -Path $Path
        } $knownZip
        $statePath = Join-Path $script:testRoot 'state.json'
        $state = [pscustomobject]@{
            schema_version = 1
            files = @([pscustomobject]@{
                sha256 = $knownHash
                source_path = $knownItem.FullName
                size_bytes = $knownItem.Length
                last_write_utc = $knownItem.LastWriteTimeUtc.ToString('o')
                upload_job_id = 7
            })
        }
        & $module {
            param($Path, $State)
            Write-BHEState -StatePath $Path -State $State
        } $statePath $state

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $inbox `
            -StatePath $statePath `
            -MinFileAgeMinutes 0 `
            -MaxFilesPerRun 1 `
            -DryRun

        $summary.Found | Should Be 3
        $summary.Skipped | Should Be 2
        $summary.WouldUpload | Should Be 1
        $summary.Failed | Should Be 0
    }

    It 'rejects a completed folder inside the input folder' {
        $inbox = Join-Path $script:testRoot 'inbox'
        $completed = Join-Path $inbox 'completed'
        New-Item -ItemType Directory -Path $inbox | Out-Null
        $statePath = Join-Path $script:testRoot 'state.json'

        {
            Invoke-BHEFolderUpload `
                -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
                -InputFolder $inbox `
                -CompletedFolder $completed `
                -StatePath $statePath `
                -DryRun
        } | Should Throw
    }

    It 'uses the upload job ID when a completed filename already exists' {
        $completed = Join-Path $script:testRoot 'completed'
        New-Item -ItemType Directory -Path $completed | Out-Null
        Set-Content -LiteralPath (Join-Path $completed 'collection.zip') -Value 'existing'

        $destination = & $module {
            param($Folder)
            Get-BHECompletedDestination `
                -CompletedFolder $Folder `
                -FileName 'collection.zip' `
                -JobId 123
        } $completed

        [System.IO.Path]::GetFileName($destination) | Should Be 'collection.job-123.zip'
    }

    It 'reserves distinct completed names for same-named files in one batch' {
        $completed = Join-Path $script:testRoot 'completed'
        $reserved = @{}

        $firstDestination = & $module {
            param($Folder, $Reserved)
            Get-BHECompletedDestination `
                -CompletedFolder $Folder `
                -FileName 'collection.zip' `
                -JobId 124 `
                -ReservedPaths $Reserved
        } $completed $reserved
        $secondDestination = & $module {
            param($Folder, $Reserved)
            Get-BHECompletedDestination `
                -CompletedFolder $Folder `
                -FileName 'collection.zip' `
                -JobId 124 `
                -ReservedPaths $Reserved
        } $completed $reserved

        [System.IO.Path]::GetFileName($firstDestination) | Should Be 'collection.zip'
        [System.IO.Path]::GetFileName($secondDestination) | Should Be 'collection.job-124.zip'
    }
}

Describe 'BHEUploadData upload orchestration' {
    BeforeEach {
        $script:testRoot = Join-Path -Path $TestDrive -ChildPath ([Guid]::NewGuid().ToString('N'))
        $script:inbox = Join-Path $script:testRoot 'inbox'
        $script:completed = Join-Path $script:testRoot 'completed'
        New-Item -ItemType Directory -Path $script:inbox -Force | Out-Null

        $jsonPath = Join-Path $script:testRoot 'computers.json'
        Set-Content -LiteralPath $jsonPath -Value '{"data":[{"name":"host"}],"meta":{"count":1}}'
        $script:zipPath = Join-Path $script:inbox 'collection.zip'
        Compress-Archive -LiteralPath $jsonPath -DestinationPath $script:zipPath

        $secureKey = ConvertTo-SecureString 'test-token-key' -AsPlainText -Force
        $script:credential = [pscredential]::new('test-token-id', $secureKey)
        $script:statePath = Join-Path $script:testRoot 'state.json'
    }

    It 'starts, uploads, ends, and only then records the ZIP' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":42}}'
                    FileSha256 = $null
                }
            }
            if ($PathAndQuery -eq '/api/v2/file-upload/42') {
                return [pscustomobject]@{ StatusCode = 202; Body = ''; FileSha256 = 'unused' }
            }
            if ($PathAndQuery -eq '/api/v2/file-upload/42/end') {
                return [pscustomobject]@{ StatusCode = 200; Body = ''; FileSha256 = $null }
            }
            throw "Unexpected mocked path: $PathAndQuery"
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0

        $summary.Uploaded | Should Be 1
        $summary.Failed | Should Be 0
        $savedState = Get-Content -LiteralPath $script:statePath -Raw | ConvertFrom-Json
        $savedState.files[0].upload_job_id | Should Be 42
        $savedState.files[0].move_status | Should Be 'completed'
        Test-Path -LiteralPath $script:zipPath | Should Be $false
        Test-Path -LiteralPath (Join-Path $script:completed 'collection.zip') | Should Be $true
        $summary.Moved | Should Be 1
        $summary.MovePending | Should Be 0
        Assert-MockCalled Invoke-BHEApiRequest -ModuleName BHEUploadData -Times 3 -Exactly -Scope It
    }

    It 'does not record the ZIP when ending the API job fails' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":43}}'
                    FileSha256 = $null
                }
            }
            if ($PathAndQuery -eq '/api/v2/file-upload/43') {
                return [pscustomobject]@{ StatusCode = 202; Body = ''; FileSha256 = 'unused' }
            }
            throw 'Simulated end-job failure'
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0

        $summary.Uploaded | Should Be 0
        $summary.Failed | Should Be 1
        Test-Path -LiteralPath $script:statePath | Should Be $false
        Test-Path -LiteralPath $script:zipPath | Should Be $true
        Test-Path -LiteralPath $script:completed | Should Be $false
        Assert-MockCalled Invoke-BHEApiRequest -ModuleName BHEUploadData -Times 3 -Exactly -Scope It
    }

    It 'records a pending move when completed-folder processing fails' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":45}}'
                    FileSha256 = $null
                }
            }
            return [pscustomobject]@{ StatusCode = 200; Body = ''; FileSha256 = $null }
        } -ModuleName BHEUploadData
        Mock Move-BHEUploadedFile {
            throw 'Simulated completed-folder permission failure'
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0

        $summary.Uploaded | Should Be 1
        $summary.Moved | Should Be 0
        $summary.MovePending | Should Be 1
        $summary.Failed | Should Be 1
        Test-Path -LiteralPath $script:zipPath | Should Be $true
        $savedState = Get-Content -LiteralPath $script:statePath -Raw | ConvertFrom-Json
        $savedState.files[0].move_status | Should Be 'pending'
        $savedState.files[0].upload_job_id | Should Be 45
    }

    It 'recovers a pending move without uploading the ZIP again' {
        Mock Move-BHEUploadedFile {
            $destinationDirectory = [System.IO.Path]::GetDirectoryName($DestinationPath)
            [System.IO.Directory]::CreateDirectory($destinationDirectory) | Out-Null
            [System.IO.File]::Copy($SourcePath, $DestinationPath)
            [System.IO.File]::Delete($SourcePath)
        } -ModuleName BHEUploadData

        $zipItem = Get-Item -LiteralPath $script:zipPath
        $zipHash = & $module {
            param($Path)
            Get-BHEValidatedZipSha256 -Path $Path
        } $script:zipPath
        $completedPath = Join-Path $script:completed 'collection.zip'
        $state = [pscustomobject]@{
            schema_version = 1
            files = @([pscustomobject]@{
                sha256 = $zipHash
                file_name = $zipItem.Name
                source_path = $zipItem.FullName
                size_bytes = $zipItem.Length
                last_write_utc = $zipItem.LastWriteTimeUtc.ToString('o')
                upload_job_id = 44
                uploaded_at_utc = [DateTime]::UtcNow.ToString('o')
                completed_path = $completedPath
                move_status = 'pending'
                moved_at_utc = $null
            })
        }
        & $module {
            param($Path, $State)
            Write-BHEState -StatePath $Path -State $State
        } $script:statePath $state

        Mock Invoke-BHEApiRequest {
            throw 'The API must not be called while recovering a pending move.'
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0

        $summary.Moved | Should Be 1
        $summary.MovePending | Should Be 0
        $summary.Uploaded | Should Be 0
        $summary.Failed | Should Be 0
        Test-Path -LiteralPath $script:zipPath | Should Be $false
        Test-Path -LiteralPath $completedPath | Should Be $true
        $savedState = Get-Content -LiteralPath $script:statePath -Raw | ConvertFrom-Json
        $savedState.files[0].move_status | Should Be 'completed'
        Assert-MockCalled Invoke-BHEApiRequest -ModuleName BHEUploadData -Times 0 -Exactly -Scope It
    }
}

Describe 'BHEUploadData batch upload orchestration' {
    BeforeEach {
        $script:testRoot = Join-Path -Path $TestDrive -ChildPath ([Guid]::NewGuid().ToString('N'))
        $script:inbox = Join-Path $script:testRoot 'inbox'
        $script:completed = Join-Path $script:testRoot 'completed'
        New-Item -ItemType Directory -Path $script:inbox -Force | Out-Null

        $jsonPath1 = Join-Path $script:testRoot 'computers-one.json'
        Set-Content -LiteralPath $jsonPath1 -Value '{"data":[{"name":"host-one"}],"meta":{"count":1}}'
        $script:zipPath1 = Join-Path $script:inbox 'collection-one.zip'
        Compress-Archive -LiteralPath $jsonPath1 -DestinationPath $script:zipPath1

        $jsonPath2 = Join-Path $script:testRoot 'computers-two.json'
        Set-Content -LiteralPath $jsonPath2 -Value '{"data":[{"name":"host-two"}],"meta":{"count":1}}'
        $script:zipPath2 = Join-Path $script:inbox 'collection-two.zip'
        Compress-Archive -LiteralPath $jsonPath2 -DestinationPath $script:zipPath2

        $secureKey = ConvertTo-SecureString 'test-token-key' -AsPlainText -Force
        $script:credential = [pscredential]::new('test-token-id', $secureKey)
        $script:statePath = Join-Path $script:testRoot 'state.json'
    }

    It 'uses a separate start and end sequence per ZIP when batch mode is disabled' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":49}}'
                    FileSha256 = $null
                }
            }
            return [pscustomobject]@{ StatusCode = 202; Body = ''; FileSha256 = 'unused' }
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0

        $summary.Uploaded | Should Be 2
        $summary.Failed | Should Be 0
        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 2 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/start' }
        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 2 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/49/end' }
    }

    It 'uploads multiple ZIPs and ends one shared job' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":50}}'
                    FileSha256 = $null
                }
            }
            return [pscustomobject]@{ StatusCode = 202; Body = ''; FileSha256 = 'unused' }
        } -ModuleName BHEUploadData
        Mock Move-BHEUploadedFile {
            $destinationDirectory = [System.IO.Path]::GetDirectoryName($DestinationPath)
            [System.IO.Directory]::CreateDirectory($destinationDirectory) | Out-Null
            [System.IO.File]::Copy($SourcePath, $DestinationPath)
            [System.IO.File]::Delete($SourcePath)
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0 `
            -BatchUploadEnabled

        $summary.Uploaded | Should Be 2
        $summary.Moved | Should Be 2
        $summary.MovePending | Should Be 0
        $summary.Failed | Should Be 0
        $savedState = Get-Content -LiteralPath $script:statePath -Raw | ConvertFrom-Json
        @($savedState.files).Count | Should Be 2
        @($savedState.files | Select-Object -ExpandProperty upload_job_id -Unique).Count | Should Be 1
        $savedState.files[0].upload_job_id | Should Be 50
        Test-Path -LiteralPath $script:zipPath1 | Should Be $false
        Test-Path -LiteralPath $script:zipPath2 | Should Be $false
        Test-Path -LiteralPath (Join-Path $script:completed 'collection-one.zip') | Should Be $true
        Test-Path -LiteralPath (Join-Path $script:completed 'collection-two.zip') | Should Be $true

        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 1 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/start' }
        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 2 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/50' }
        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 1 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/50/end' }
    }

    It 'does not close or record a batch when one file upload fails' {
        Mock Invoke-BHEApiRequest {
            if ($PathAndQuery -eq '/api/v2/file-upload/start') {
                return [pscustomobject]@{
                    StatusCode = 201
                    Body = '{"data":{"id":51}}'
                    FileSha256 = $null
                }
            }
            if ($PathAndQuery -eq '/api/v2/file-upload/51' -and
                [System.IO.Path]::GetFileName($FilePath) -eq 'collection-two.zip') {
                throw 'Simulated second-file upload failure'
            }
            return [pscustomobject]@{ StatusCode = 202; Body = ''; FileSha256 = 'unused' }
        } -ModuleName BHEUploadData

        $summary = Invoke-BHEFolderUpload `
            -BloodHoundUrl 'https://example.bloodhoundenterprise.io' `
            -InputFolder $script:inbox `
            -CompletedFolder $script:completed `
            -StatePath $script:statePath `
            -Credential $script:credential `
            -MinFileAgeMinutes 0 `
            -MaxRetries 0 `
            -BatchUploadEnabled

        $summary.Uploaded | Should Be 0
        $summary.Moved | Should Be 0
        $summary.Failed | Should Be 1
        Test-Path -LiteralPath $script:statePath | Should Be $false
        Test-Path -LiteralPath $script:zipPath1 | Should Be $true
        Test-Path -LiteralPath $script:zipPath2 | Should Be $true
        Assert-MockCalled Invoke-BHEApiRequest `
            -ModuleName BHEUploadData `
            -Times 0 `
            -Exactly `
            -Scope It `
            -ParameterFilter { $PathAndQuery -eq '/api/v2/file-upload/51/end' }
    }
}
