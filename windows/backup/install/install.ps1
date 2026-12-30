#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$PSNativeCommandArgumentPassing = 'Standard'
$directory = Split-Path -Parent $PSScriptRoot
. (Join-Path $directory 'scripts/helper.ps1')
. (Join-Path $PSScriptRoot 'helper.ps1')

function Read-BackupSetup {
    param([System.Collections.IDictionary] $Settings)
    $Settings.Device = (Read-SetupValue 'Device ID used in the remote path' $Settings.Device).ToLowerInvariant()
    if (-not (Test-BackupName $Settings.Device)) { throw ('Use a lowercase identifier with letters, digits, hyphens or underscores: {0}' -f $Settings.Device) }

    $existing = @($Settings.Sources)
    if ($existing.Count -gt 0) { $existing | Format-Table Name, Path | Out-Host }
    if ($existing.Count -eq 0 -or -not (Confirm-Setup 'Keep the existing source folders?' $true)) {
        $Settings.Sources = @(while ($true) {
            $folder = Read-SetupPath 'Backup source folder (Enter when done)' -Folder
            if (-not $folder) { break }
            $name = Read-SetupValue 'Short source name used on the server'
            if (-not (Test-BackupName $name)) { throw ('Use a lowercase identifier with letters, digits, hyphens or underscores: {0}' -f $name) }
            @{ Name = $name; Path = $folder }
        })
    }
    if ($Settings.Sources.Count -eq 0) { throw 'Select at least one source folder.' }
    if (@($Settings.Sources.Name | Sort-Object -Unique).Count -ne $Settings.Sources.Count -or
        @($Settings.Sources.Path | Sort-Object -Unique).Count -ne $Settings.Sources.Count) {
        throw 'Source folders and names must be unique.'
    }
    if ($Settings.KumaUrl) {
        if (-not (Confirm-Setup 'Keep the configured Kuma monitoring URL?' $true)) { $Settings.KumaUrl = '' }
    } else {
        $Settings.KumaUrl = Read-Host 'Optional Uptime Kuma push URL (blank to skip)'
    }
    $Settings.Insecure = Confirm-Setup 'Skip WebDAV certificate validation?' $Settings.Insecure
}

try {
    if (-not $IsWindows) { throw 'Run this installer on Windows.' }
    $config = Join-Path $directory 'config.json'
    $launcher = Join-Path $directory 'launcher.ps1'
    $settings = Get-Content -LiteralPath (Join-Path $directory 'config.example.json') -Raw | ConvertFrom-Json -AsHashtable
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        $previous = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json -AsHashtable
        foreach ($name in $previous.Keys) { $settings[$name] = $previous[$name] }
    }
    $runtimeLanguage = (Read-SetupValue 'Backup notification language (en/de)' $settings.Language).ToLowerInvariant()
    if ($runtimeLanguage -notin 'en', 'de') { throw 'Choose en or de for backup notifications.' }
    $settings.Language = 'en'
    $settings.ScheduleIntervalHours = [int] (Read-SetupValue 'Backup interval in hours (1-24)' "$($settings.ScheduleIntervalHours)")
    if ($settings.ScheduleIntervalHours -lt 1 -or $settings.ScheduleIntervalHours -gt 24) {
        throw 'Backup interval must be between 1 and 24 hours.'
    }
    $configuredRclone = Resolve-ConfigPath $settings['RcloneExe'] $directory -Executable
    $settings['RcloneExe'] = Initialize-SetupRclone -ConfiguredPath $configuredRclone
    $default = Resolve-ConfigPath $settings['RcloneConfig'] $directory
    if (-not $default) { $default = Join-Path $directory 'rclone.conf' }
    $settings['RcloneConfig'] = Read-SetupPath 'Location of rclone.conf' $default
    if (-not $settings.RcloneConfig) { throw 'Setup cancelled.' }
    $configExists = Test-Path -LiteralPath $settings.RcloneConfig -PathType Leaf
    if (-not $configExists -or (Confirm-Setup 'Open rclone config to review or edit the remote?')) {
        [void] [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $settings.RcloneConfig))
        Write-Host 'In rclone config, create a remote named backup. Choose webdav and enter the server URL and credentials. Quit rclone config when done.'
        $null = Read-Host 'Press Enter to start rclone config'
        & $settings.RcloneExe config --config $settings.RcloneConfig
        if ($LASTEXITCODE -ne 0) { throw ('{0} failed with exit code {1}. See the output above.' -f 'rclone config', $LASTEXITCODE) }
    }
    if (-not (Test-Path -LiteralPath $settings.RcloneConfig -PathType Leaf)) { throw 'The rclone config file was not created or could not be found.' }

    Read-BackupSetup $settings

    # Keep relative settings anchored to the real config directory.
    $staged = Join-Path $directory "config.setup-$([guid]::NewGuid().ToString('N')).json"
    try {
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        Write-Host 'Checking the settings and WebDAV connection.'
        Test-SetupBackupServer $settings
        Initialize-SetupMarkers $settings
        $backup = Join-Path $directory 'scripts/backup.ps1'
        Invoke-SetupScript $backup @('-Config', $staged, '-DryRun')

        $settings.Language = $runtimeLanguage
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        Save-SetupConfig $staged $config
    } finally {
        if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
    }

    Enable-ProjectScriptExecution
    if (Confirm-Setup ('Schedule the backup every {0} hours for this Windows account?' -f $settings.ScheduleIntervalHours) $true) {
        $task = Register-BackupSchedule $launcher $config $settings.Device $settings.ScheduleIntervalHours
        Write-Host ('Scheduled task registered: {0}' -f $task)
    }
    Write-Host ('Setup complete. Start the project with {0}.' -f $launcher)
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
