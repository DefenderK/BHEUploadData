[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

try {
    $resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
    $config = Get-Content -LiteralPath $resolvedConfigPath -Raw | ConvertFrom-Json

    $requiredProperties = @(
        'BloodHoundUrl',
        'InputFolder',
        'CredentialPath',
        'StatePath'
    )
    foreach ($propertyName in $requiredProperties) {
        if ($null -eq $config.$propertyName -or
            [string]::IsNullOrWhiteSpace([string]$config.$propertyName)) {
            throw "Configuration property '$propertyName' is required."
        }
    }

    foreach ($pathProperty in @(
        'InputFolder',
        'CompletedFolder',
        'CredentialPath',
        'StatePath',
        'LogPath'
    )) {
        if ($null -ne $config.$pathProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$config.$pathProperty) -and
            -not [System.IO.Path]::IsPathRooted([string]$config.$pathProperty)) {
            throw "Configuration property '$pathProperty' must be an absolute path."
        }
    }

    $modulePath = Join-Path -Path $PSScriptRoot -ChildPath 'BHEUploadData.psm1'
    Import-Module -Name $modulePath -Force

    $credential = $null
    if (-not $DryRun) {
        $credential = Import-Clixml -LiteralPath ([string]$config.CredentialPath)
        if ($credential -isnot [System.Management.Automation.PSCredential]) {
            throw "CredentialPath does not contain a PSCredential: $($config.CredentialPath)"
        }
    }

    $arguments = @{
        BloodHoundUrl     = [string]$config.BloodHoundUrl
        InputFolder       = [string]$config.InputFolder
        StatePath         = [string]$config.StatePath
        Credential        = $credential
        DryRun            = $DryRun
    }

    foreach ($optionalProperty in @(
        'CompletedFolder',
        'LogPath',
        'MinFileAgeMinutes',
        'MaxFilesPerRun',
        'MaxRetries',
        'RetryBaseSeconds',
        'BatchUploadEnabled',
        'Recurse'
    )) {
        if ($null -ne $config.$optionalProperty) {
            $arguments[$optionalProperty] = $config.$optionalProperty
        }
    }

    $summary = Invoke-BHEFolderUpload @arguments
    $summary | Format-List
    if ($summary.Failed -gt 0) {
        exit 1
    }
    exit 0
}
catch {
    Write-Error $_
    exit 1
}
