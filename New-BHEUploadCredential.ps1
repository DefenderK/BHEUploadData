[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$CredentialPath
)

$ErrorActionPreference = 'Stop'

if (-not [System.IO.Path]::IsPathRooted($CredentialPath)) {
    throw 'CredentialPath must be an absolute path.'
}

$directory = [System.IO.Path]::GetDirectoryName($CredentialPath)
[System.IO.Directory]::CreateDirectory($directory) | Out-Null

Write-Host 'Enter the BloodHound API token ID as the user name.'
Write-Host 'Enter the BloodHound API token key as the password.'
$credential = Get-Credential -Message 'BloodHound API token'
$credential | Export-Clixml -LiteralPath $CredentialPath

Write-Host "Saved the DPAPI-protected credential to '$CredentialPath'."
Write-Host 'The scheduled task must run as this same Windows user on this computer.'
