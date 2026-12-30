#Requires -Version 7.4
<#
.SYNOPSIS
Registers KeePass Sync and creates a launcher shortcut in the project folder.
.DESCRIPTION
Run from the final installation folder. Then select KeePass Sync for .kdbx in
Windows Settings > Apps > Default apps. No admin rights or UserChoice edits.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $Config = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Registration requires Windows.' }
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'scripts/helper.ps1')
$data = Read-JsonConfig $Config
$parameters = Get-SyncParameters $data
$KeePassExe = $parameters.KeePassExe
$launcher = Join-Path $projectRoot 'launcher.ps1'
$wrapper = Join-Path $projectRoot 'scripts/sync.ps1'
$iconPath = Join-Path $projectRoot 'KeePassSync.ico'
foreach ($path in @($launcher, $wrapper, $KeePassExe, $iconPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "File not found: $path" }
    if ($path.Contains('"') -or $path.Contains("`r") -or $path.Contains("`n")) { throw 'Invalid path.' }
}
$hostExe = Join-Path $PSHOME 'pwsh.exe'
$launcherArguments = '-NoLogo -NoProfile -NonInteractive -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}" -Config "{1}"' -f $launcher, $data.File
$command = '"{0}" {1} -Database "%1"' -f $hostExe, $launcherArguments
$icon = '"{0}",0' -f $iconPath
$shortcutPath = Join-Path $projectRoot 'KeePass Sync.lnk'
$classes = 'HKCU:\Software\Classes'
$programId = 'KeePassSync.Database'
$capabilities = 'HKCU:\Software\KeePassSync\Capabilities'
if ($PSCmdlet.ShouldProcess('KeePass Sync', 'Register .kdbx support for the current user and create the launcher shortcut')) {
    [void] (New-Item -Path "$classes\$programId\shell\open\command" -Force)
    Set-Item -LiteralPath "$classes\$programId" -Value 'KeePass Sync database'
    Set-Item -LiteralPath "$classes\$programId\shell\open\command" -Value $command
    [void] (New-Item -Path "$classes\$programId\Application" -Force)
    [void] (New-ItemProperty -LiteralPath "$classes\$programId\Application" -Name ApplicationName -PropertyType String -Value 'KeePass Sync' -Force)
    [void] (New-Item -Path "$classes\$programId\DefaultIcon" -Force)
    Set-Item -LiteralPath "$classes\$programId\DefaultIcon" -Value $icon
    [void] (New-Item -Path "$classes\.kdbx\OpenWithProgids" -Force)
    [void] (New-ItemProperty -LiteralPath "$classes\.kdbx\OpenWithProgids" -Name $programId -PropertyType String -Value '' -Force)
    [void] (New-Item -Path "$capabilities\FileAssociations" -Force)
    [void] (New-ItemProperty -LiteralPath $capabilities -Name ApplicationName -PropertyType String -Value 'KeePass Sync' -Force)
    [void] (New-ItemProperty -LiteralPath $capabilities -Name ApplicationDescription -PropertyType String -Value 'KeePassXC with WebDAV sync before opening and after quitting.' -Force)
    [void] (New-ItemProperty -LiteralPath $capabilities -Name ApplicationIcon -PropertyType String -Value $icon -Force)
    [void] (New-ItemProperty -LiteralPath "$capabilities\FileAssociations" -Name '.kdbx' -PropertyType String -Value $programId -Force)
    [void] (New-Item -Path 'HKCU:\Software\RegisteredApplications' -Force)
    [void] (New-ItemProperty -LiteralPath 'HKCU:\Software\RegisteredApplications' -Name KeePassSync -PropertyType String -Value 'Software\KeePassSync\Capabilities' -Force)
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $hostExe
    $shortcut.Arguments = $launcherArguments
    $shortcut.WorkingDirectory = $projectRoot
    $shortcut.IconLocation = "$iconPath,0"
    $shortcut.Save()
    Write-Host "Created launcher shortcut: $shortcutPath"
    Write-Host 'Registered KeePass Sync. Open Windows Settings > Apps > Default apps.'
    Write-Host 'Search for .kdbx and select KeePass Sync. Then double-click your configured local vault to test.'
    Write-Host 'Only the database configured in config.json is synced. Other .kdbx files open directly in KeePassXC.'
}
