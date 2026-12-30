#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param([switch] $Gui)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run this uninstaller on Windows.' }

$projectRoot = Split-Path -Parent $PSScriptRoot
$installed = $projectRoot -eq (Join-Path $env:LOCALAPPDATA 'KeePassSync\App')
if ($installed) {
    . (Join-Path $PSScriptRoot 'integrity.ps1')
    Assert-Package $projectRoot
}
. (Join-Path $PSScriptRoot 'helper.ps1')
$launcher = Join-Path $projectRoot 'launcher.ps1'
$silentLauncher = if ($installed) { Join-Path $PSScriptRoot 'launcher.vbs' } else { Join-Path $projectRoot 'launcher.vbs' }
$launcherArgument = '(?:-File\s+)?"(?:' + [regex]::Escape($launcher) + '|' + [regex]::Escape($silentLauncher) + ')"'
$classes = 'HKCU:\Software\Classes'
$programId = 'KeePassSync.Database'
$programKey = "$classes\$programId"
$commandKey = "$programKey\shell\open\command"
$command = if (Test-Path -LiteralPath $commandKey) { (Get-Item -LiteralPath $commandKey).GetValue('') }
$ownsRegistration = $command -and $command -match $launcherArgument

if ($Gui -and -not $WhatIfPreference) {
    Add-Type -AssemblyName System.Windows.Forms
    $prompt = "Remove this installation's registration and shortcuts?`n`n$projectRoot`n`nProgram files, settings, credentials, and backups will be kept."
    if ([Windows.Forms.MessageBox]::Show($prompt, 'KeePass Sync', 'YesNo', 'Question', 'Button2') -ne 'Yes') { return }
    $ConfirmPreference = 'None'
}
if (-not $PSCmdlet.ShouldProcess($projectRoot, 'Remove KeePass Sync registration and generated shortcuts only')) { return }
$ConfirmPreference = 'None'

if ($ownsRegistration) {
    $userChoice = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.kdbx\UserChoice'
    if ((Get-ItemPropertyValue -LiteralPath $userChoice -Name ProgId -ErrorAction SilentlyContinue) -eq $programId) {
        if (-not $Gui) { throw 'Choose a new default app for .kdbx in Windows Settings > Apps > Default apps.' }
        [void] [Windows.Forms.MessageBox]::Show('First choose KeePassXC as the default app for .kdbx files, then run uninstall again.', 'KeePass Sync')
        Start-Process 'ms-settings:defaultapps'
        return
    }

    $registry = [Microsoft.Win32.Registry]::CurrentUser
    $icon = '"{0}",0' -f (Join-Path $projectRoot 'KeePassSync.ico')
    $items = @(Get-RegistrationValues $command $icon)
    [array]::Reverse($items)
    foreach ($item in $items) { Restore-RegistrationValue $registry $item $null }
    $program = "Software\Classes\$programId"
    $paths = @($items.Path | Where-Object { $_ -like "$program*" -or $_ -like 'Software\KeePassSync\*' })
    Remove-EmptyRegistrationKeys $registry ($paths + @("$program\shell\open", "$program\shell", 'Software\KeePassSync'))
    Update-AssociationCache
}

$desktop = [Environment]::GetFolderPath('DesktopDirectory')
$linkFolder = if ($installed) { [Environment]::GetFolderPath('Programs') } else { $projectRoot }
foreach ($folder in $desktop, $linkFolder) {
    if (-not $folder) { continue }
    $link = Join-Path $folder 'KeePass Sync.lnk'
    if (Test-Path -LiteralPath $link -PathType Leaf) {
        $shell = New-Object -ComObject WScript.Shell
        if ($shell.CreateShortcut($link).Arguments -match $launcherArgument) {
            Remove-Item -LiteralPath $link -Force
        }
    }
}
if (-not $installed -and (Test-Path -LiteralPath $silentLauncher -PathType Leaf)) {
    $source = Get-Content -LiteralPath $silentLauncher -Raw
    if ($source -and $source.Contains('""' + $launcher + '""')) { Remove-Item -LiteralPath $silentLauncher }
}
if ($installed) { Remove-Item -LiteralPath $projectRoot -Recurse -Force }
Write-Host 'Shortcuts removed. Settings, credentials and backups were kept.'
if ($Gui) { [void] [Windows.Forms.MessageBox]::Show('Uninstall complete. Settings and your data were kept.', 'KeePass Sync') }
