#Requires -Version 7.4
[CmdletBinding()]
param(
    [string]$Config = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'),
    [switch]$DryRun,
    [switch]$ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'helper.ps1')

$maxDeletions = 50
$changeThreshold = 0.5

function Read-BackupConfig([string]$Path) {
    $data = Read-JsonConfig $Path
    $settings = $data.Settings
    Import-Language (Get-ConfigValue $settings 'Language' 'en')
    $allowed = @('Device', 'Sources', 'RcloneConfig', 'RcloneExe', 'KumaUrl', 'Insecure', 'Debug', 'Language', 'ScheduleIntervalHours')
    foreach ($property in $settings.PSObject.Properties.Name) {
        if ($property -notin $allowed) { throw (New-AppError 'ConfigUnknown' @($property)) }
    }
    $device = Get-ConfigValue $settings 'Device' ''
    if (-not (Test-BackupName $device)) { throw (New-AppError 'DeviceInvalid') }
    $sources = Get-ConfigValue $settings 'Sources' @()
    if ($sources -isnot [array] -or $sources.Count -eq 0) { throw (New-AppError 'NoSources') }
    foreach ($source in $sources) {
        if ($source -isnot [PSCustomObject]) { throw (New-AppError 'SourceObject') }
        $sourceName = Get-ConfigValue $source 'Name' ''
        if (-not (Test-BackupName $sourceName)) {
            throw (New-AppError 'SourceName' @($sourceName))
        }
        $sourcePath = Get-ConfigValue $source 'Path' ''
        if ($sourcePath -isnot [string] -or [string]::IsNullOrWhiteSpace($sourcePath)) {
            throw (New-AppError 'ConfigString' @('Sources.Path'))
        }
    }
    foreach ($name in @('RcloneConfig', 'RcloneExe', 'KumaUrl')) {
        if ((Get-ConfigValue $settings $name '') -isnot [string]) { throw (New-AppError 'ConfigString' @($name)) }
    }
    $names = @($sources | ForEach-Object { $_.Name })
    if (@($names | Sort-Object -Unique).Count -ne $names.Count) { throw (New-AppError 'DuplicateSources') }
    $null = Get-ConfigFlag $settings 'Insecure'
    $null = Get-ConfigFlag $settings 'Debug'
    $interval = Get-ConfigValue $settings 'ScheduleIntervalHours' 4
    if (($interval -isnot [int] -and $interval -isnot [long]) -or $interval -lt 1 -or $interval -gt 24) {
        throw (New-AppError 'ConfigNumber' @('ScheduleIntervalHours', 24))
    }
    return $data
}

function Get-ConfigFile([string]$Directory, [string]$Path) {
    $Path = Resolve-ConfigPath $Path $Directory
    if (-not $Path) { throw (New-AppError 'MissingPath') }
    $file = Get-Item -LiteralPath $Path
    if ($file.PSIsContainer) { throw (New-AppError 'FileExpected' @($Path)) }
    return $file.FullName
}

function New-RcloneJob($ConfigData, [string]$Log) {
    $settings = $ConfigData.Settings
    $file = Get-ConfigFile $ConfigData.Directory (Get-ConfigValue $settings 'RcloneConfig' '')
    $executable = Resolve-ConfigPath (Get-ConfigValue $settings 'RcloneExe' 'rclone.exe') $ConfigData.Directory -Executable
    $insecure = Get-ConfigFlag $settings 'Insecure'
    $logLevel = 'INFO'
    if (Get-ConfigFlag $settings 'Debug') { $logLevel = 'DEBUG' }
    $arguments = @('--config', $file, "--no-check-certificate=$($insecure.ToString().ToLowerInvariant())",
        '--ask-password=false',
        '--contimeout', '15s', '--timeout', '2m', '--retries', '1',
        '--log-file', $Log, '--log-level', $logLevel)

    return @{
        Executable = (Get-Command $executable -CommandType Application | Select-Object -First 1).Path
        Arguments = $arguments
    }
}

function Wait-BackupServer($Job) {
    # Give a waking homeserver time to respond before planning the backup.
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if ((Invoke-Rclone $Job.Executable (@('lsd', 'backup:') + $Job.Arguments)) -eq 0) {
            return
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds (20 * $attempt) }
    }
    throw (New-AppError 'ServerUnavailable')
}

function Read-BackupHashes($Job, [string]$Path, [string[]]$Options, [string]$State, [switch]$AllowMissing) {
    $hashes = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $report = Join-Path $State "hashes-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        # Plain WebDAV has no reliable content hashes. Hash the downloaded bytes.
        $arguments = @('hashsum', 'SHA-256', $Path, '--download', '--output-file', $report) + $Options
        $exitCode = Invoke-Rclone $Job.Executable $arguments
        if ($AllowMissing -and $exitCode -eq 3) {
            # A vanished subfolder can also give exit code 3. Check the target root.
            $listing = @('lsf', $Path, '--max-depth', '1') + $Options
            if ((Invoke-Rclone $Job.Executable $listing) -eq 3) { return ,$hashes }
        }
        if ($exitCode -ne 0) { throw (New-AppError 'PreviewFailed' @($Path)) }
        foreach ($line in [IO.File]::ReadLines($report)) {
            # rclone writes the digest, two spaces, then the path verbatim.
            if ($line -notmatch '\A([0-9a-f]{64})  (.+)\z' -or
                -not $hashes.TryAdd($Matches[2], $Matches[1])) {
                throw (New-AppError 'PreviewInvalid' @($Path))
            }
        }
        return ,$hashes
    } finally { Remove-Item -LiteralPath $report -ErrorAction SilentlyContinue }
}

function Get-BackupPlan($Job, [string]$Device, $Source, [string]$State) {
    $path = Resolve-BackupSource $Device $Source
    $target = "backup:$Device/$($Source.Name)"
    $options = $Job.Arguments + @('--exclude', $markerName)
    $local = Read-BackupHashes $Job $path $options $State
    if ($local.PSBase.Count -eq 0) { throw (New-AppError 'SourceEmpty' @($path)) }
    $remote = Read-BackupHashes $Job $target $options $State -AllowMissing

    $deleted = 0
    $changed = 0
    foreach ($entry in $remote.GetEnumerator()) {
        if (-not $local.ContainsKey($entry.Key)) { $deleted++ }
        elseif ($local[$entry.Key] -ne $entry.Value) { $changed++ }
    }

    # Measure changes against the existing mirror so new files cannot dilute the warning.
    $existing = $remote.PSBase.Count
    $added = $local.PSBase.Count - $existing + $deleted
    $affected = $changed + $deleted
    $share = 0
    if ($existing -gt 0) { $share = $affected / $existing }
    return @{
        Source = $Source
        Path = $path
        Target = $target
        Options = $options
        Summary = @($Source.Name, $added, $changed, $deleted, $existing, $share)
        NeedsWarning = $deleted -gt $maxDeletions -or $share -gt $changeThreshold
        DeleteCount = $deleted
        HasChanges = ($added + $affected) -gt 0
    }
}

function Sync-BackupSource($Job, [string]$Device, $Plan) {
    if ((Resolve-BackupSource $Device $Plan.Source) -cne $Plan.Path) {
        throw (New-AppError 'SourceChanged' @($Plan.Source.Name))
    }
    # Enforce the previewed deletion count even if more files disappear during sync.
    $sync = @('sync', $Plan.Path, $Plan.Target, '--ignore-times', '--delete-after',
        '--max-delete', "$($Plan.DeleteCount)") + $Plan.Options
    if ((Invoke-Rclone $Job.Executable $sync) -ne 0) {
        throw (New-AppError 'SyncFailed' @($Plan.Source.Name))
    }
    $check = @('check', $Plan.Path, $Plan.Target, '--download') + $Plan.Options
    if ((Invoke-Rclone $Job.Executable $check) -ne 0) {
        throw (New-AppError 'CheckFailed' @($Plan.Source.Name))
    }
}

function Invoke-BackupPlans($Job, $Settings, [string]$State, [string]$Log, [switch]$Preview) {
    # Plan every source before allowing the first write to WebDAV.
    $plans = @(foreach ($source in $Settings.Sources) {
        $plan = Get-BackupPlan $Job $Settings.Device $source $State
        Add-Content -LiteralPath $Log -Encoding UTF8 -Value (Get-Text 'PlanSummary' $plan.Summary -English)
        if ($Preview -or (Get-ConfigFlag $Settings 'Debug')) { Write-Host (Get-Text 'PlanSummary' $plan.Summary) }
        $plan
    })
    $warnings = @($plans | Where-Object { $_.NeedsWarning })
    if ($warnings.Count -gt 0) {
        $summary = ($warnings | ForEach-Object { Get-Text 'PlanSummary' $_.Summary }) -join "`r`n"
        $title = Get-Text 'ChangeWarningTitle'
        Add-Content -LiteralPath $Log -Encoding UTF8 -Value (Get-Text 'ChangeWarningTitle' -English)
        if ($Preview) {
            Write-Warning (Get-Text 'PreviewChangeWarning') -WarningAction Continue
        } else {
            $message = Get-Text 'ChangeWarningBody' @($maxDeletions, $changeThreshold, $summary)
            Show-BackupNotification $title $message Warning
        }
    }
    if ($Preview) { return }
    foreach ($plan in $plans) {
        # A matching source has already passed the content check in the preview.
        if (-not $plan.HasChanges) { continue }
        $source = $plan.Source
        if (Get-ConfigFlag $Settings 'Debug') { Write-Host (Get-Text 'Progress' @($source.Name, $source.Path)) }
        Sync-BackupSource $Job $Settings.Device $plan
    }
}

function Send-KumaResult($Settings, [string]$Status) {
    if (-not (Get-ConfigValue $Settings 'KumaUrl' '')) { return }
    try {
        $url = [uri]$Settings.KumaUrl
        if (-not $url.IsAbsoluteUri -or $url.Scheme -notin @('https', 'http') -or
            $url.UserInfo -or $url.Fragment -or $url.AbsolutePath -cnotmatch '/api/push/[A-Za-z0-9_-]+$') {
            throw (New-AppError 'KumaInvalid')
        }
        $push = [UriBuilder]::new($url)
        $push.Query = "status=$Status&msg=windows-backup"
        $null = Invoke-WebRequest -Uri $push.Uri -TimeoutSec 10 -MaximumRedirection 0
    } catch { Write-Warning (Get-Text 'KumaFailed') }
}

function Show-BackupNotification([string]$Title, [string]$Message, [string]$Icon) {
    if (-not [Environment]::UserInteractive) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $notification = New-Object System.Windows.Forms.NotifyIcon
        try {
            $notification.Icon = [Drawing.SystemIcons]::Warning
            $notification.Text = 'Homeserver Backup'
            $notification.Visible = $true
            $notification.ShowBalloonTip(8000, $Title, $Message, [Windows.Forms.ToolTipIcon] $Icon)
            for ($tick = 0; $tick -lt 32; $tick++) {
                [Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 250
            }
        } finally { $notification.Dispose() }
    } catch { Write-Warning (Get-Text 'DesktopFailed') -WarningAction Continue }
}

function Invoke-Backup($ConfigData, [switch]$Preview) {
    $settings = $ConfigData.Settings
    $state = Join-Path $env:LOCALAPPDATA "HomeserverBackup\$($settings.Device)"
    $null = [IO.Directory]::CreateDirectory($state)
    $log = Join-Path $state 'backup.log'
    $showProgress = Get-ConfigFlag $settings 'Debug'
    # Hold the per-device lock through the preview, transfer and verification.
    try { $lock = [IO.File]::Open((Join-Path $state 'backup.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
        if (($_.Exception.GetBaseException().HResult -band 0xffff) -in 32, 33) {
            throw (New-AppError 'AlreadyRunning')
        }
        throw
    }
    $result = 'down'
    try {
        if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -ge 5MB) {
            Move-Item -LiteralPath $log -Destination "$log.1" -Force
        }
        Add-Content -LiteralPath $log -Encoding UTF8 -Value "[$(Get-Date -Format o)] Start, DryRun=$Preview"
        foreach ($source in $settings.Sources) { $null = Resolve-BackupSource $settings.Device $source }
        $job = New-RcloneJob $ConfigData $log
        Wait-BackupServer $job
        Invoke-BackupPlans $job $settings $state $log -Preview:$Preview
        $result = 'up'
    } catch {
        try { Add-Content -LiteralPath $log -Encoding UTF8 -Value "[$(Get-Date -Format o)] $($_.Exception.Message)" }
        catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) -WarningAction Continue }
        throw
    } finally {
        try {
            if (-not $Preview) { Send-KumaResult $settings $result }
            if ($showProgress -and (Test-Path -LiteralPath $log)) {
                Get-Content -LiteralPath $log -Tail 30 -ErrorAction Continue | Out-Host
            }
        }
        finally { $lock.Dispose() }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }

try {
    $data = Read-BackupConfig $Config
    if ($ValidateOnly) {
        foreach ($source in $data.Settings.Sources) { $null = Resolve-BackupSource $data.Settings.Device $source }
        Write-Host (Get-Text 'Validated')
        return
    }
    Invoke-Backup $data -Preview:$DryRun
} catch {
    $message = Get-UserError $_.Exception
    if ($ValidateOnly) { throw $message }
    Write-Warning $message
    if (-not $DryRun) {
        Show-BackupNotification (Get-Text 'FailureTitle') (Get-Text 'FailureBody' @($message)) Error
    }
    exit 1
}
