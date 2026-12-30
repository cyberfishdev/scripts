#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param()

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run this uninstaller on Windows.' }

$projectRoot = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $projectRoot 'launcher.ps1'
$taskPrefix = 'Homeserver Backup - '
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try { $sid = $identity.User.Value }
finally { $identity.Dispose() }
$taskSuffix = " - $sid"
$launcherArgument = '(?:^|\s)"?-File"?\s+"' + [regex]::Escape($launcher) + '"(?:\s|$)'
$tasks = @(Get-ScheduledTask | Where-Object {
    $_.TaskPath -eq '\' -and $_.TaskName -like "$taskPrefix*$taskSuffix" -and
    ($_.Actions.Arguments -match $launcherArgument)
})

$config = Join-Path $projectRoot 'config.json'
$settings = if (Test-Path -LiteralPath $config -PathType Leaf) {
    try { Get-Content -LiteralPath $config -Raw | ConvertFrom-Json -AsHashtable }
    catch { Write-Warning 'Could not read config.json. Source markers will be left in place.' }
}
$devicePattern = '\A[a-z0-9][a-z0-9_-]{0,62}\z'
$devices = @($settings.Device) + @(foreach ($task in $tasks) {
    $task.TaskName.Substring($taskPrefix.Length, $task.TaskName.Length - $taskPrefix.Length - $taskSuffix.Length)
})
$devices = $devices -cmatch $devicePattern | Sort-Object -Unique

if (-not $PSCmdlet.ShouldProcess($projectRoot, 'Remove Homeserver Backup tasks, settings, logs and project files')) { return }
$ConfirmPreference = 'None'
if ($tasks.State -contains 'Running' -or $tasks.State -contains 'Queued') {
    throw 'A scheduled backup is running. Wait for it to finish and run this script again.'
}
foreach ($task in $tasks) {
    Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath
}

foreach ($device in $devices) {
    $state = Join-Path $env:LOCALAPPDATA "HomeserverBackup\$device"
    if (Test-Path -LiteralPath $state -PathType Container) {
        Remove-Item -LiteralPath $state -Recurse -Force
    }
}

$helper = Join-Path $projectRoot 'scripts/helper.ps1'
if ($settings.Device -cmatch $devicePattern -and $settings.Sources -and (Test-Path -LiteralPath $helper -PathType Leaf)) {
    . $helper
    foreach ($source in $settings.Sources) {
        try {
            $directory = Resolve-BackupSource $settings.Device $source -AllowMissingMarker
            $marker = Join-Path $directory $markerName
            if (Test-Path -LiteralPath $marker -PathType Leaf) { Remove-Item -LiteralPath $marker -Force }
        } catch { Write-Warning ("Source marker at '{0}' was left in place. {1}" -f $source.Path, $_.Exception.Message) }
    }
}

$files = @(
    '.gitignore', 'README.md', 'REVIEW.md', 'checklist.md', 'config.example.json',
    'launcher.ps1', 'rclone.conf', 'install/install.cmd', 'install/install.ps1',
    'install/helper.ps1', 'scripts/backup.ps1', 'scripts/helper.ps1',
    'scripts/languages/de.ini', 'scripts/languages/en.ini', 'tests/tests.ps1', 'config.json'
)
Get-ChildItem -LiteralPath $projectRoot -File -Force |
    Where-Object Name -Match '^config\.(?:json\.[a-f0-9]{32}\.bak|setup-[a-f0-9]{32}\.json)$' |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
foreach ($file in $files) {
    $path = Join-Path $projectRoot $file
    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
}
Remove-Item -LiteralPath $PSCommandPath -Force
Write-Host 'Homeserver Backup was removed.'
