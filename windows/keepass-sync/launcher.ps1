#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string] $Database,
    [string] $Config = (Join-Path $env:LOCALAPPDATA 'KeePassSync\config.json'),
    [switch] $ValidateOnly,
    [switch] $RetryUpload
)
$ErrorActionPreference = 'Stop'
try {
    . (Join-Path $PSScriptRoot 'install/integrity.ps1')
    Assert-Package $PSScriptRoot
} catch {
    Add-Type -AssemblyName System.Windows.Forms
    [void] [Windows.Forms.MessageBox]::Show("Signaturprüfung fehlgeschlagen. KeePass Sync wurde gestoppt.`n$($_.Exception.Message)", 'KeePass Sync', 'OK', 'Error')
    exit 1
}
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
    if ($result -notin @(0, 2)) {
        $code = '{0} (0x{0:X8})' -f $result
        try {
            Add-Content -LiteralPath $parameters.LogFile -Value "$(Get-Date -Format o) pwsh.exe (sync.ps1) exited with code $code." -ErrorAction Stop
        } catch { Write-Warning $_.Exception.Message }
        throw (New-AppError 'LauncherFailed' @($code, $parameters.LogFile))
    }
    exit $result
}
catch {
    Show-LauncherFailure $_.Exception
    exit 1
}
