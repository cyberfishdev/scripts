#Requires -Version 7.4
# Offline tests use temporary sources and a fake rclone. Optional native tests stay local.
[CmdletBinding()]
param([switch] $WithRclone, [switch] $WithWindowsLauncher)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
foreach ($file in (Get-ChildItem -LiteralPath $projectRoot -Filter '*.ps1' -File -Recurse)) {
    $tokens = $null; $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}
. (Join-Path $projectRoot 'scripts/backup.ps1')
. (Join-Path $projectRoot 'install/helper.ps1')
$realRclone = (Get-Command Invoke-Rclone).ScriptBlock
$root = Join-Path ([IO.Path]::GetTempPath()) ('Backup tests ' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $root "Photos & Films [2026] (Zoë's album)"
[void] [IO.Directory]::CreateDirectory($source)
$configFile = Join-Path $root 'config.json'
$marker = Join-Path $source '.homeserver-backup-source'
$payload = Join-Path $source 'Image [1].txt'
$rcloneConfig = Join-Path $root 'rclone.conf'
[IO.File]::WriteAllText($rcloneConfig, '')
$checks = 0

function Assert {
    param([bool] $Condition, [string] $Label)
    if (-not $Condition) { throw "FAILED: $Label" }
    $script:checks++
}
function Assert-Rejected {
    param([scriptblock] $Action, [string] $Label, [string] $ErrorKey)
    $rejected = $false
    try { & $Action | Out-Null }
    catch { $rejected = -not $ErrorKey -or $_.Exception.Data['MessageKey'] -eq $ErrorKey }
    Assert $rejected $Label
}
function Write-TestConfig {
    param([string] $Path = $source)
    @{
        Device = 'test-pc'; Language = 'en'; Sources = @(@{ Name = 'documents'; Path = $Path })
        RcloneConfig = $rcloneConfig; KumaUrl = ''; Debug = $false; Insecure = $false; ScheduleIntervalHours = 4
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configFile -Encoding UTF8
}
try {
    $staged = Join-Path $root 'config.setup-test.json'
    $generated = Join-Path $root 'generated.json'
    [IO.File]::WriteAllText($staged, '{"Device":"first"}')
    Save-SetupConfig $staged $generated
    Assert ((Get-Content -LiteralPath $generated -Raw | ConvertFrom-Json).Device -eq 'first') 'First install creates a config'
    [IO.File]::WriteAllText($staged, '{"Device":"second"}')
    Save-SetupConfig $staged $generated
    $previous = @(Get-ChildItem -LiteralPath $root -Filter 'generated.json.*.bak' -File)
    Assert ($previous.Count -eq 1) 'Reinstall saves the previous config'
    Assert ((Get-Content -LiteralPath $previous[0].FullName -Raw | ConvertFrom-Json).Device -eq 'first') 'Previous config keeps its settings'
    foreach ($code in @('de', 'en')) {
        Import-Language $code
        $failure = New-AppError 'SourceEmpty' @('source')
        Assert ($failure.Message -eq 'Source contains no backup files: source') 'Internal errors stay English'
        Assert ((Get-UserError $failure).Contains('source')) 'Localized errors keep their values'
    }
    Import-Language en
    Assert ((ConvertTo-WindowsArgument 'C:\Program Files\') -ceq '"C:\Program Files\\"') 'Quote trailing backslashes'
    Assert ((ConvertTo-WindowsArgument 'a"b') -ceq '"a\"b"') 'Quote embedded quotation marks'
    Assert ((ConvertTo-WindowsArgument 'a & b [1]') -ceq '"a & b [1]"') 'Keep shell characters literal'
    Write-TestConfig
    $data = Read-BackupConfig $configFile
    Assert ($data.Settings.Sources.Count -eq 1) 'Keep a single-source JSON array'
    Assert ((Read-BackupConfig $configFile).Settings.ScheduleIntervalHours -eq 4) 'Accept a valid scheduler interval'
    $data.Settings.ScheduleIntervalHours = 25
    $data.Settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configFile -Encoding UTF8
    Assert-Rejected { Read-BackupConfig $configFile } 'Reject an out-of-range scheduler interval' 'ConfigNumber'
    Write-TestConfig
    $data.Settings.Debug = 'false'
    $data.Settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configFile -Encoding UTF8
    Assert-Rejected { Read-BackupConfig $configFile } 'Reject string booleans'
    Write-TestConfig
    $settings = (Read-BackupConfig $configFile).Settings
    $settings | Add-Member -NotePropertyName Typo -NotePropertyValue 1
    $settings | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configFile -Encoding UTF8
    Assert-Rejected { Read-BackupConfig $configFile } 'Reject unknown settings'
    Write-TestConfig
    $validConfig = [IO.File]::ReadAllText($configFile)
    [IO.File]::WriteAllText($configFile, "[$validConfig]")
    Assert-Rejected { Read-BackupConfig $configFile } 'Reject an array containing a single valid config'
    [IO.File]::WriteAllText($configFile, '{"Device":"test-pc","Sources":[null]}')
    Assert-Rejected { Read-BackupConfig $configFile } 'Reject null source entries with a config error' 'SourceObject'
    Write-TestConfig
    $data = Read-BackupConfig $configFile
    $item = $data.Settings.Sources[0]
    if ($env:OS -eq 'Windows_NT') {
        Assert-Rejected { Resolve-BackupSource 'test-pc' $item } 'Reject a missing source marker'
        [IO.File]::WriteAllText($marker, 'test-pc/documents')
        Assert-Rejected { Resolve-BackupSource 'test-pc' $item } 'Reject an empty source'
        [IO.File]::WriteAllText($payload, 'original')
        [IO.File]::WriteAllText($marker, '')
        Assert-Rejected { Resolve-BackupSource 'test-pc' $item } 'Reject an empty marker with the marker error' 'MarkerMismatch'
        [IO.File]::WriteAllText($marker, 'test-pc/documents')
        Assert ((Resolve-BackupSource 'test-pc' $item) -eq $source) 'Accept a marked source with special characters'
        Remove-Item -LiteralPath $marker
        Assert ((Resolve-BackupSource 'test-pc' $item -AllowMissingMarker) -eq $source) 'Installer can check a safe source before creating its marker'
        Assert-Rejected { Resolve-BackupSource 'test-pc' $item } 'Runtime still rejects a missing source marker'
        [IO.File]::WriteAllText($marker, 'other-pc/documents')
        Assert-Rejected { Resolve-BackupSource 'test-pc' $item } 'Reject a marker for another device'
        [IO.File]::WriteAllText($marker, 'test-pc/documents')
        $rootItem = [PSCustomObject]@{ Name = 'documents'; Path = [IO.Path]::GetPathRoot($source) }
        Assert-Rejected { Resolve-BackupSource 'test-pc' $rootItem } 'Reject a drive root'
    }
    $realResolveSource = (Get-Command Resolve-BackupSource).ScriptBlock
    $script:resolvedSource = $source
    function Resolve-BackupSource {
        param([string] $Device, $Source)
        return $script:resolvedSource
    }
    $job = @{ Executable = 'fake-rclone'; Arguments = @() }
    $log = Join-Path $root 'backup.log'
    $script:localFiles = @{}
    $script:remoteFiles = @{}
    $script:remoteHashExitCode = 0
    $script:remoteListExitCode = 0
    $script:notifications = @()
    $script:events = @()
    $script:syncCalls = 0
    $script:checkCalls = 0
    $script:appliedCap = -1
    $script:failCheck = $false
    function Show-BackupNotification {
        param([string] $Title, [string] $Message, [string] $Icon)
        $script:notifications += @{ Title = $Title; Message = $Message; Icon = $Icon }
        $script:events += 'warning'
    }
    function Invoke-Rclone {
        param([string] $Executable, [string[]] $Arguments)
        if ($Arguments[0] -eq 'hashsum') {
            $files = $script:localFiles
            if ($Arguments[2] -like 'backup:*') {
                if ($script:remoteHashExitCode) { return $script:remoteHashExitCode }
                $files = $script:remoteFiles
            }
            $index = [array]::IndexOf($Arguments, '--output-file')
            $lines = @($files.GetEnumerator() | ForEach-Object { "$($_.Value)  $($_.Key)" })
            [IO.File]::WriteAllLines($Arguments[$index + 1], [string[]] $lines)
        }
        elseif ($Arguments[0] -eq 'lsf') {
            return $script:remoteListExitCode
        }
        elseif ($Arguments[0] -eq 'sync') {
            $index = [array]::IndexOf($Arguments, '--max-delete')
            if ($index -lt 0) { throw 'Live sync must enforce the deletion limit.' }
            $script:appliedCap = [int] $Arguments[$index + 1]
            $script:events += 'sync'
            $script:syncCalls++
        }
        elseif ($Arguments[0] -eq 'check') {
            $script:events += 'check'
            $script:checkCalls++
            if ($script:failCheck) { return 1 }
        }
        return 0
    }
    for ($i = 0; $i -lt 160; $i++) {
        $script:remoteFiles["doc-$i.txt"] = 'a' * 64
        if ($i -lt 110) { $script:localFiles["doc-$i.txt"] = 'a' * 64 }
    }
    $plan = Get-BackupPlan $job 'test-pc' $item $root
    Assert (-not $plan.NeedsWarning -and $plan.DeleteCount -eq 50) 'Exactly 50 deletions below the percentage threshold do not warn'
    $script:localFiles.Remove('doc-109.txt')
    $previewWarnings = @(Invoke-BackupPlans $job $data.Settings $root $log -Preview 3>&1)
    Assert ($previewWarnings.Count -eq 1 -and $previewWarnings[0] -is [Management.Automation.WarningRecord]) 'Dry run reports the threshold warning'
    Assert ($script:syncCalls -eq 0 -and $script:checkCalls -eq 0 -and $script:notifications.Count -eq 0) 'Dry run makes no transfers and shows no desktop warning'
    Invoke-BackupPlans $job $data.Settings $root $log
    Assert (($script:events -join ',') -eq 'warning,sync,check') 'The desktop warning is followed by sync and verification'
    Assert ($script:notifications.Count -eq 1 -and $script:notifications[0].Icon -eq 'Warning') '51 deletions send one desktop warning'
    Assert ($script:notifications[0].Message.Contains('51 to delete')) 'Desktop warning reports the planned deletions'
    Assert ($script:appliedCap -eq 51) 'Live sync caps deletions at the previewed count'

    $script:remoteFiles = @{ 'one.txt' = 'a' * 64; 'two.txt' = 'a' * 64 }
    $script:localFiles = @{ 'one.txt' = 'b' * 64; 'two.txt' = 'a' * 64; 'new.txt' = 'b' * 64 }
    $plan = Get-BackupPlan $job 'test-pc' $item $root
    Assert (-not $plan.NeedsWarning) 'Exactly half of existing files affected does not warn'
    $script:events = @()
    Invoke-BackupPlans $job $data.Settings $root $log
    Assert (($script:events -join ',') -eq 'sync,check') 'A normal changed source syncs and verifies without a desktop notification'
    $script:localFiles['two.txt'] = 'b' * 64
    $plan = Get-BackupPlan $job 'test-pc' $item $root
    Assert ($plan.NeedsWarning -and $plan.DeleteCount -eq 0) 'New files do not dilute the content-change threshold'
    $script:events = @()
    Invoke-BackupPlans $job $data.Settings $root $log
    Assert (($script:events -join ',') -eq 'warning,sync,check') 'Content changes alone can trigger a warning and continue'
    $script:localFiles.Remove('two.txt')
    Assert ((Get-BackupPlan $job 'test-pc' $item $root).NeedsWarning) 'Deletions and content changes count together'
    $script:localFiles = $script:remoteFiles.Clone()
    $script:events = @()
    Invoke-BackupPlans $job $data.Settings $root $log
    Assert ($script:events.Count -eq 0) 'An unchanged source needs no warning, sync, or additional check'

    $script:remoteHashExitCode = 3
    Assert-Rejected { Get-BackupPlan $job 'test-pc' $item $root } 'Do not treat an interrupted remote scan as an empty mirror' 'PreviewFailed'
    $script:remoteListExitCode = 3
    $plan = Get-BackupPlan $job 'test-pc' $item $root
    Assert (-not $plan.NeedsWarning -and $plan.DeleteCount -eq 0) 'First backup has no previous mirror to compare'
    $script:failCheck = $true
    Assert-Rejected { Sync-BackupSource $job 'test-pc' $plan } 'Report a failed content check' 'CheckFailed'
    Assert ($script:appliedCap -eq 0) 'A preview without deletions prevents any deletes in live sync'
    $script:failCheck = $false
    $before = $script:syncCalls
    $script:resolvedSource = Join-Path $root 'different-directory'
    Assert-Rejected { Sync-BackupSource $job 'test-pc' $plan } 'Recheck the source path after the preview' 'SourceChanged'
    Assert ($script:syncCalls -eq $before) 'Changed source path prevents sync'
    Set-Item -Path Function:\Resolve-BackupSource -Value $realResolveSource
    Set-Item -Path Function:\Invoke-Rclone -Value $realRclone
    if ($env:OS -eq 'Windows_NT') {
        if ($WithRclone) {
            $rclone = (Get-Command rclone.exe -CommandType Application).Source
            $target = Join-Path $root 'Local target [2]'
            $arguments = @('copy', ($source + '\'), $target, '--config', $rcloneConfig, '--exclude', '.homeserver-backup-source')
            Assert ((Invoke-Rclone $rclone $arguments) -eq 0) 'Real local rclone transfer'
            Assert ((Get-FileHash -LiteralPath (Join-Path $target 'Image [1].txt')).Hash -eq
                (Get-FileHash -LiteralPath $payload).Hash) 'Native transfer preserves contents'
            $hashJob = @{ Executable = $rclone; Arguments = @('--config', $rcloneConfig) }
            $hashes = Read-BackupHashes $hashJob $target $hashJob.Arguments $root
            Assert ($hashes['Image [1].txt'] -eq (Get-FileHash -LiteralPath $payload).Hash) 'Read a native rclone SHA-256 report'
        }
        if ($WithWindowsLauncher) {
            $code = Start-ScriptProcess (Join-Path $projectRoot 'launcher.ps1') @('-Config', $configFile, '-ValidateOnly') $false
            Assert ($code -eq 0) 'Windows launcher validates without contacting the server'
        }
    }
    else { Write-Host 'Windows source/native/launcher checks skipped on this platform.' }
    Write-Host "$checks checks passed. Temporary data only; no WebDAV or Kuma calls."
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
