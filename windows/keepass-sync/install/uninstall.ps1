#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param()

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run this uninstaller on Windows.' }

$projectRoot = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $projectRoot 'launcher.ps1'
$launcherArgument = '(?:^|\s)-File\s+"' + [regex]::Escape($launcher) + '"(?:\s|$)'
$classes = 'HKCU:\Software\Classes'
$programId = 'KeePassSync.Database'
$programKey = "$classes\$programId"
$commandKey = "$programKey\shell\open\command"
$command = if (Test-Path -LiteralPath $commandKey) { (Get-Item -LiteralPath $commandKey).GetValue('') }
$ownsRegistration = -not $command -or $command -match $launcherArgument

if (-not $PSCmdlet.ShouldProcess($projectRoot, 'Remove KeePass Sync registration, shortcuts, settings, log and project files')) { return }
$ConfirmPreference = 'None'

if ($ownsRegistration) {
    Add-Type -Namespace KeePassSync -Name Shell -MemberDefinition @'
    [System.Runtime.InteropServices.DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);
'@
    $userChoice = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.kdbx\UserChoice'
    if ((Get-ItemPropertyValue -LiteralPath $userChoice -Name ProgId -ErrorAction SilentlyContinue) -eq $programId) {
        Write-Warning 'Choose a new default app for .kdbx in Windows Settings > Apps > Default apps.'
    }

    $registeredApps = 'HKCU:\Software\RegisteredApplications'
    $openWith = "$classes\.kdbx\OpenWithProgids"
    if ((Test-Path -LiteralPath $registeredApps) -and (Get-Item -LiteralPath $registeredApps).GetValueNames() -contains 'KeePassSync') {
        Remove-ItemProperty -LiteralPath $registeredApps -Name KeePassSync
    }
    if ((Test-Path -LiteralPath $openWith) -and (Get-Item -LiteralPath $openWith).GetValueNames() -contains $programId) {
        Remove-ItemProperty -LiteralPath $openWith -Name $programId
    }
    $capabilities = 'HKCU:\Software\KeePassSync\Capabilities'
    foreach ($key in $capabilities, $programKey) {
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
    }
    $appKey = Split-Path -Parent $capabilities
    if (Test-Path -LiteralPath $appKey) {
        $key = Get-Item -LiteralPath $appKey
        if ($key.SubKeyCount -eq 0 -and $key.ValueCount -eq 0) { Remove-Item -LiteralPath $appKey }
    }

    # SHCNE_ASSOCCHANGED refreshes cached file associations in Explorer.
    [KeePassSync.Shell]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
    $appData = Join-Path $env:LOCALAPPDATA 'KeePassSync'
    if (Test-Path -LiteralPath $appData -PathType Container) {
        Remove-Item -LiteralPath $appData -Recurse -Force
    }
}

$desktop = [Environment]::GetFolderPath('DesktopDirectory')
if ($desktop) {
    $desktopShortcut = Join-Path $desktop 'KeePass Sync.lnk'
    if (Test-Path -LiteralPath $desktopShortcut -PathType Leaf) {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($desktopShortcut)
        if ($shortcut.Arguments -match $launcherArgument) { Remove-Item -LiteralPath $desktopShortcut -Force }
    }
}

$files = @(
    '.gitignore', 'README.md', 'REVIEW.md', 'checklist.md', 'config.example.json',
    'launcher.ps1', 'rclone.conf', 'KeePassSync.ico', 'KeePass Sync.lnk',
    'install/install.cmd', 'install/install.ps1', 'install/helper.ps1', 'install/register.ps1',
    'scripts/sync.ps1', 'scripts/helper.ps1', 'scripts/languages/de.ini',
    'scripts/languages/en.ini', 'tests/tests.ps1', 'config.json'
)
Get-ChildItem -LiteralPath $projectRoot -File -Force |
    Where-Object Name -Match '^config\.(?:json\.[a-f0-9]{32}\.bak|setup-[a-f0-9]{32}\.json)$' |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
foreach ($file in $files) {
    $path = Join-Path $projectRoot $file
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
}
Remove-Item -LiteralPath $PSCommandPath -Force
Write-Host 'KeePass Sync was removed.'
