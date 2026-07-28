[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$ScriptPath,

    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [string]$TaskName = 'BloodHound Enterprise ZIP Uploader',

    [ValidateRange(5, 1440)]
    [int]$IntervalMinutes = 30
)

$ErrorActionPreference = 'Stop'
$resolvedScriptPath = (Resolve-Path -LiteralPath $ScriptPath).Path
$resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path

$powerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$actionArguments = '-NoLogo -NoProfile -NonInteractive -File "{0}" -ConfigPath "{1}"' -f
    $resolvedScriptPath, $resolvedConfigPath

if ($PSCmdlet.ShouldProcess($TaskName, 'Register scheduled task for the current Windows user')) {
    $existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $existingTask) {
        throw "A scheduled task named '$TaskName' already exists. Choose another TaskName or review the existing task manually."
    }

    $action = New-ScheduledTaskAction `
        -Execute $powerShellPath `
        -Argument $actionArguments `
        -ErrorAction Stop
    $trigger = New-ScheduledTaskTrigger `
        -Once `
        -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval ([TimeSpan]::FromMinutes($IntervalMinutes)) `
        -ErrorAction Stop
    $settings = New-ScheduledTaskSettingsSet `
        -MultipleInstances IgnoreNew `
        -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::FromHours(2)) `
        -ErrorAction Stop

    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Settings $settings `
        -Description 'Uploads new SharpHound ZIP files to BloodHound Enterprise.' `
        -ErrorAction Stop | Out-Null

    Write-Host "Registered scheduled task '$TaskName'."
    Write-Host 'Open Task Scheduler to set the desired service account and select Run whether user is logged on or not.'
}
