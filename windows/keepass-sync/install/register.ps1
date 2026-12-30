#Requires -Version 7.4
<#
.SYNOPSIS
Registers KeePass Sync and creates a launcher shortcut in the user Start menu.
.DESCRIPTION
Run from the final installation folder. Then select KeePass Sync for .kdbx in
Windows Settings > Apps > Default apps. No admin rights or UserChoice edits.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch] $Desktop,
    [string] $SettingsFile,
    [switch] $CommitConfig,
    [switch] $ShortcutOnly,
    [string] $Config = (Join-Path $env:LOCALAPPDATA 'KeePassSync\config.json')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Registration requires Windows.' }
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'scripts/helper.ps1')
. (Join-Path $PSScriptRoot 'helper.ps1')
if ($CommitConfig -and -not $SettingsFile) { throw 'Missing staged settings.' }
if (-not $SettingsFile) { $SettingsFile = $Config }
$data = Read-JsonConfig $SettingsFile
$Config = [IO.Path]::GetFullPath($Config)
$parameters = Get-SyncParameters $data
$KeePassExe = $parameters.KeePassExe
$launcher = Join-Path $projectRoot 'launcher.ps1'
$silentLauncher = Join-Path $PSScriptRoot 'launcher.vbs'
$wrapper = Join-Path $projectRoot 'scripts/sync.ps1'
$iconPath = Join-Path $projectRoot 'KeePassSync.ico'
foreach ($path in @($launcher, $silentLauncher, $wrapper, $KeePassExe, $iconPath, $SettingsFile)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "File not found: $path" }
    if ($path.Contains('"') -or $path.Contains("`r") -or $path.Contains("`n")) { throw 'Invalid path.' }
}
if ($Config -match '["\r\n]') { throw 'Invalid config path.' }
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$launcherArguments = '"{0}"' -f $silentLauncher
$command = '"{0}" //B //NoLogo "{1}" "%1"' -f $wscript, $silentLauncher
$icon = '"{0}",0' -f $iconPath
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Programs')) 'KeePass Sync.lnk'
$classes = 'HKCU:\Software\Classes'
$programId = 'KeePassSync.Database'
$existing = Get-Item -LiteralPath "$classes\$programId\shell\open\command" -ErrorAction SilentlyContinue
if (-not $ShortcutOnly -and $existing -and $existing.GetValue('') -notmatch [regex]::Escape('"' + $silentLauncher + '"') -and
    $existing.GetValue('') -notmatch [regex]::Escape('"' + $launcher + '"')) {
    throw 'Another installation owns this registration. Unregister it from its own folder first.'
}
if (-not $PSCmdlet.ShouldProcess($projectRoot, 'Create KeePass Sync shortcuts and requested file association')) { return }
if (-not $ShortcutOnly) {
    $applications = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Software\RegisteredApplications')
    $applications.Dispose()
    $registered = Get-ItemPropertyValue -LiteralPath 'HKCU:\Software\RegisteredApplications' -Name KeePassSync -ErrorAction SilentlyContinue
    if ($registered -and $registered -ne 'Software\KeePassSync\Capabilities') { throw 'The name KeePassSync is already registered.' }
    $backup = Join-Path $env:LOCALAPPDATA "KeePassSync\Registry\$([guid]::NewGuid())"
    [void] [IO.Directory]::CreateDirectory($backup)
    foreach ($key in 'Software\RegisteredApplications','Software\Classes\.kdbx\OpenWithProgids') {
        if (Test-Path -LiteralPath "HKCU:\$key") {
            $file = Join-Path $backup "$(Split-Path -Leaf $key).reg"
            & "$env:SystemRoot\System32\reg.exe" export "HKCU\$key" $file | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Registry backup failed for $key" }
        }
    }
}

$shell = New-Object -ComObject WScript.Shell
$links = @($shortcutPath)
if ($Desktop) {
    $links += Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'KeePass Sync.lnk'
}
foreach ($link in $links) {
    if (-not [IO.File]::Exists($link)) { continue }
    $arguments = $shell.CreateShortcut($link).Arguments
    if ($arguments -notmatch [regex]::Escape('"' + $launcher + '"') -and
        $arguments -notmatch [regex]::Escape('"' + $silentLauncher + '"')) { throw "Unrelated shortcut already exists at $link" }
}
$entries = if (-not $ShortcutOnly) { Get-RegistrationValues $command $icon }
$files = @($links)
if ($CommitConfig) { $files += $Config }
Invoke-SetupTransaction ([Microsoft.Win32.Registry]::CurrentUser) $entries $files {
    foreach ($link in $links) {
        $shortcut = $shell.CreateShortcut($link)
        $shortcut.TargetPath = $wscript
        $shortcut.Arguments = $launcherArguments
        $shortcut.WorkingDirectory = $projectRoot
        $shortcut.IconLocation = "$iconPath,0"
        $shortcut.Save()
    }
    if ($CommitConfig) { Save-SetupConfig $SettingsFile $Config }
}
if (-not $ShortcutOnly) {
    try { Update-AssociationCache }
    catch { Write-Warning 'Restart Explorer to refresh file associations.' }
}
