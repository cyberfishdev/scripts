#Requires -Version 7.4
[CmdletBinding()]
param(
    [string] $Config = (Join-Path $PSScriptRoot 'config.json'),
    [switch] $DryRun,
    [switch] $ValidateOnly
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/helper.ps1')
try {
    $data = Read-JsonConfig $Config
    Import-Language (Get-ConfigValue $data.Settings 'Language' 'en')
    $arguments = @('-Config', $data.File)
    if ($DryRun) { $arguments += '-DryRun' }
    if ($ValidateOnly) { $arguments += '-ValidateOnly' }
    $visible = Get-ConfigFlag $data.Settings 'Debug'
    exit (Start-ScriptProcess (Join-Path $PSScriptRoot 'scripts/backup.ps1') $arguments $visible)
}
catch {
    Show-LauncherFailure $_.Exception
    exit 1
}
