#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string] $Database,
    [string] $Config = (Join-Path $PSScriptRoot 'config.json'),
    [switch] $ValidateOnly,
    [switch] $RetryUpload
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/helper.ps1')


if ($MyInvocation.InvocationName -eq '.') { return }
try {
    $data = Read-JsonConfig $Config
    Import-Language (Get-ConfigValue $data.Settings 'Language' 'en')
    $parameters = Get-SyncParameters $data
    if ($ValidateOnly) {
        Write-Host (Get-Text 'Validated')
        exit 0
    }
    if ($Database) {
        $requested = [IO.Path]::GetFullPath($Database)
        if ([IO.Path]::GetExtension($requested) -ne '.kdbx' -or -not (Test-Path -LiteralPath $requested -PathType Leaf)) {
            throw (New-AppError 'OpenFileMissing' @($requested))
        }
        if ($requested -ne $parameters.LocalDatabase) {
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = $parameters.KeePassExe
            $start.ArgumentList.Add($requested)
            $start.UseShellExecute = $false
            $process = [Diagnostics.Process]::Start($start)
            $process.Dispose()
            exit 0
        }
    }
    $arguments = @()
    foreach ($name in $parameters.Keys) {
        $value = $parameters[$name]
        if ($value -is [bool]) {
            if ($value) { $arguments += "-$name" }
        }
        elseif ([string] $value -ne '') { $arguments += @("-$name", [string] $value) }
    }
    if ($RetryUpload) { $arguments += '-RetryUpload' }
    $visible = Get-ConfigFlag $data.Settings 'ShowConsole'
    if ($visible) { $arguments += '-PauseOnExit' }
    $result = Start-ScriptProcess (Join-Path $PSScriptRoot 'scripts/sync.ps1') $arguments $visible
    if ($result -notin @(0, 2)) { throw (New-AppError 'LauncherFailed' @($result, $parameters.LogFile)) }
    exit $result
}
catch {
    Show-LauncherFailure $_.Exception
    exit 1
}
