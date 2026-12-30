#Requires -Version 7.4
# Offline regression checks. Uses temporary, synthetic files and a mocked WebDAV remote.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$wrapper = Join-Path $projectRoot 'scripts/sync.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($wrapper, [ref] $tokens, [ref] $parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
foreach ($scriptFile in (Get-ChildItem -LiteralPath $projectRoot -Filter '*.ps1' -File -Recurse)) {
    $scriptErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($scriptFile.FullName, [ref] $tokens, [ref] $scriptErrors)
    if ($scriptErrors.Count) { throw ($scriptErrors | Out-String) }
}
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('KeePassSync-test-' + [Guid]::NewGuid().ToString('N'))
[void] [System.IO.Directory]::CreateDirectory($root)
$checks = 0
function Assert {
    param([bool] $Condition, [string] $Label)
    if (-not $Condition) { throw "FAILED: $Label" }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock] $Action, [string] $Label)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert $threw $Label
}
function Write-TestDatabase {
    param([string] $Path, [byte] $Value)
    # Header-shaped fixtures, not real databases. No passwords or real records.
    [byte[]] $bytes = 0x03, 0xD9, 0xA2, 0x9A, 0x67, 0xFB, 0x4B, 0xB5, 0, 0, 4, 0, $Value
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}
function State {
    param([string] $Hash, [DateTime] $Time, [long] $Size = 100)
    [PSCustomObject]@{ Hash = $Hash; ModifiedUtc = $Time; Size = $Size }
}
try {
    # Dot sourcing loads the real functions without starting a session.
    . $wrapper -RemoteFile 'test:/vault.kdbx' -LocalDatabase (Join-Path $root 'vault.kdbx')
    . (Join-Path $projectRoot 'install/helper.ps1')
    $realInitializer = (Get-Command Initialize-Sync).ScriptBlock
    $staged = Join-Path $root 'config.setup-test.json'
    $generated = Join-Path $root 'generated.json'
    [IO.File]::WriteAllText($staged, '{"RemoteFile":"test:/vault.kdbx","ICloudDatabase":""}')
    Save-SetupConfig $staged $generated
    $generatedSettings = Read-JsonConfig $generated
    Assert ($generatedSettings.Settings.ICloudDatabase -eq '') 'First install creates a config with optional iCloud disabled'
    $script:messages = @{}
    foreach ($Language in @('de', 'en')) {
        Import-Language $Language
        Assert ((Get-Text 'FailureBody' @('detail {0}', 'log')).Contains('detail {0}')) 'Literal format arguments'
        Assert ((Get-Text 'OfflineBody' @('error', 'vault', 'today')).Contains('vault')) 'Offline dialog formatting'
        Assert ((Get-Text 'MergeGuide') -ne 'MergeGuide') 'Conflict dialog has a localized guide label'
    }
    $Language = 'en'
    Import-Language $Language
    $script:LocalDatabase = Join-Path $root 'vault.kdbx'
    $script:ICloudDatabase = Join-Path $root 'cloud.kdbx'
    $script:RemoteFile = 'test:/vault.kdbx'
    $script:BackupDirectory = Join-Path $root 'backups'
    $script:BackupKeep = 2
    $script:ICloudHistoryKeep = 2
    $script:LogFile = Join-Path $root 'test.log'
    $script:pendingFile = "$LocalDatabase.pending-upload.json"
    $script:baselineHash = $null
    $script:initialLocalHash = $null
    $script:comparisonFile = $null
    $script:comparisonHash = $null
    $script:desktopDirectory = Join-Path $root 'Desktop'
    [void] [System.IO.Directory]::CreateDirectory($script:desktopDirectory)
    $now = [DateTime]::new(2026, 1, 1, 12, 0, 0, [DateTimeKind]::Utc)
    $older = $now.AddMinutes(-1)
    Assert ((Get-SyncDirection (State 'A' $now) (State 'A' $older)) -eq 'None') 'Same bytes ignore timestamps'
    Assert ((Get-SyncDirection (State 'A' $now) (State 'B' $older)) -eq 'Conflict') 'First sync requires a choice despite timestamps'
    Assert ((Get-SyncDirection (State 'A' $older) (State 'B' $now)) -eq 'Conflict') 'First sync requires a choice despite timestamps'
    Assert ((Get-SyncDirection $null (State 'B' $now)) -eq 'Pull') 'Missing local downloads'
    Assert ((Get-SyncDirection (State 'A' $now) $null) -eq 'Push') 'Missing remote uploads'
    Assert-Throws { Get-SyncDirection $null $null } 'Both missing stop sync'
    Assert ((Get-SyncDirection (State 'A' $now) (State 'B' $now)) -eq 'Conflict') 'Equal time and size with different bytes conflict'
    Assert ((Get-SyncDirection (State 'A' $now 999) (State 'B' $now 10)) -eq 'Conflict') 'Larger file does not resolve a tie'
    Assert ((Get-SyncDirection (State 'A' $now) (State 'B' ($now.AddTicks(1)))) -eq 'Conflict') 'Fractional seconds do not resolve a tie'
    Assert ((Get-SyncDirection (State 'A' $older) (State 'C' $now) 'C') -eq 'Push') 'Only local changed despite older timestamp'
    Assert ((Get-SyncDirection (State 'C' $now) (State 'B' $older) 'C') -eq 'Pull') 'Only remote changed despite older timestamp'
    Assert ((Get-SyncDirection (State 'A' $now) (State 'B' $older) 'C') -eq 'Conflict') 'Both changed since baseline conflict'
    Assert-Throws { Get-SyncDirection (State 'A' $now) $null 'A' } 'Deletion after a common version stops sync'
    Write-TestDatabase $LocalDatabase 1
    Assert-DatabaseFile $LocalDatabase
    $invalid = Join-Path $root 'error.html'
    [System.IO.File]::WriteAllText($invalid, '<html>unauthorized</html>')
    Assert-Throws { Assert-DatabaseFile $invalid } 'Reject HTML response'
    [System.IO.File]::WriteAllBytes($invalid, [byte[]] @(3, 0xD9))
    Assert-Throws { Assert-DatabaseFile $invalid } 'Reject truncated file'
    $snapshot = New-DatabaseSnapshot $LocalDatabase
    Write-TestDatabase $LocalDatabase 2
    Assert ((Get-DatabaseState $snapshot).Hash -ne (Get-DatabaseState $LocalDatabase).Hash) 'Snapshot stays unchanged after another save'
    if ($env:OS -eq 'Windows_NT') {
        Assert-Throws { Get-LocalPath 'C:relative.kdbx' } 'Reject drive-relative paths'
        Assert-Throws { Get-LocalPath 'C:\vault.kdbx:stream' } 'Reject alternate data streams'
        Assert-Throws { Get-LocalPath '\\server\share\vault.kdbx' } 'Reject network working files'
        $writer = [System.IO.File]::Open($LocalDatabase, 'Open', 'ReadWrite', 'ReadWrite')
        try { Assert-Throws { New-DatabaseSnapshot $LocalDatabase } 'Do not copy an active writer' }
        finally { $writer.Dispose() }
    }
    Copy-ToICloud $snapshot
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq (Get-DatabaseState $snapshot).Hash) 'iCloud uses frozen source'
    Copy-ToICloud $snapshot
    Assert (@(Get-ICloudHistoryFiles).Count -eq 1) 'Unchanged content does not consume history'
    foreach ($value in 3..6) {
        Write-TestDatabase $LocalDatabase $value
        $copy = New-DatabaseSnapshot $LocalDatabase
        Copy-ToICloud $copy
        Save-DatabaseBackup $copy local
        Remove-Item -LiteralPath $copy
    }
    Assert (@(Get-ICloudHistoryFiles).Count -eq 2) 'Cloud history retention'
    Assert (@(Get-ChildItem -LiteralPath (Get-BackupFolder) -Filter '*.kdbx').Count -eq 2) 'Local backup retention'
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Latest iCloud copy updated'
    $unrelated = Join-Path (Get-ICloudHistoryFolder) 'manual.kdbx'
    Copy-Item -LiteralPath $LocalDatabase -Destination $unrelated
    Remove-OldICloudHistory
    Assert (Test-Path -LiteralPath $unrelated) 'Retention leaves manual files alone'
    . (Join-Path $PSScriptRoot 'setup.ps1')
    $script:approveCloud = $false
    function Confirm-ICloudReplacement { return $script:approveCloud }
    Write-TestDatabase $ICloudDatabase 88
    $externalHash = (Get-DatabaseState $ICloudDatabase).Hash
    Copy-ToICloud $LocalDatabase
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq $externalHash) 'Declining an external iCloud edit preserves it'
    $script:approveCloud = $true
    Copy-ToICloud $LocalDatabase
    $savedCloud = Get-ChildItem -LiteralPath (Get-BackupFolder) -Filter '*-icloud-*.kdbx' | Select-Object -First 1
    Assert ($savedCloud -and (Get-DatabaseState $savedCloud.FullName).Hash -eq $externalHash) 'Confirmed replacement preserves previous bytes'
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Approved iCloud replacement verified'
    $script:baselineHash = (Get-DatabaseState $LocalDatabase).Hash
    $script:initialLocalHash = $script:baselineHash
    Write-PendingSession
    Write-PendingSession
    $pending = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    Assert ($pending.BaselineHash -eq $script:baselineHash) 'Atomic marker update keeps baseline'
    # Simulate WebDAV with a temporary local file.
    $script:fakeRemote = Join-Path $root 'server.kdbx'
    $script:mutateOnDownload = $false
    $script:failDownload = $false
    Copy-Item -LiteralPath $LocalDatabase -Destination $fakeRemote
    function Assert-KeePassClosed {}
    function Get-RemoteSnapshot([string] $Destination) {
        if (-not (Test-Path -LiteralPath $script:fakeRemote)) { return $null }
        if ($script:failDownload) {
            [IO.File]::WriteAllText($Destination, 'partial download')
            throw 'Simulated network failure'
        }
        Copy-Item -LiteralPath $script:fakeRemote -Destination $Destination -Force
        if ($script:mutateOnDownload) {
            Write-TestDatabase $script:fakeRemote 11
            throw 'Simulated response interruption'
        }
        return Get-DatabaseState $Destination
    }
    function Send-Database($Source, $Remote) {
        if ((Get-DatabaseState $script:fakeRemote).Hash -ne $Remote.Hash) { throw 'Precondition failed' }
        Copy-Item -LiteralPath $Source -Destination $script:fakeRemote -Force
    }
    Write-TestDatabase $LocalDatabase 7
    [IO.File]::WriteAllText("$pendingFile.recovery", 'pending')
    $script:failDownload = $true
    Assert-Throws { Sync-AllCopies } 'Network failure during recovery'
    Assert ([IO.File]::Exists("$pendingFile.recovery")) 'Failure preserves recovery marker'
    $script:failDownload = $false
    Sync-AllCopies
    Assert (-not [IO.File]::Exists("$pendingFile.recovery")) 'Verified sync clears recovery marker'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Session exit uploads local changes'
    Assert ((Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json).BaselineHash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Success saves the common hash for the next run'
    Write-TestDatabase $fakeRemote 8
    Sync-AllCopies
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Remote-only change downloads when closed'
    function Get-LocalPath { param([string] $Path) return [System.IO.Path]::GetFullPath($Path) }
    function Initialize-Sync {}
    [IO.File]::WriteAllText("$pendingFile.recovery", 'pending')
    Write-TestDatabase $LocalDatabase 9
    Write-TestDatabase $fakeRemote 10
    $localBefore = (Get-DatabaseState $LocalDatabase).Hash
    $remoteBefore = (Get-DatabaseState $fakeRemote).Hash
    $script:desktopDirectory = Join-Path $root 'missing-desktop'
    Assert ((Invoke-SessionSync) -eq 'Conflict') 'Exit sync creates the merge file without a Desktop'
    $script:desktopDirectory = Join-Path $root 'Desktop'
    Assert ([IO.File]::Exists("$pendingFile.recovery")) 'Unresolved conflict keeps recovery marker'
    $mergeFile = $script:comparisonFile
    Assert ([IO.Path]::GetFileName($mergeFile) -like 'vault-MERGE-*.kdbx') 'Merge file has a recognizable name'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq $remoteBefore) 'Merge file contains WebDAV bytes'
    Assert ((Get-Item -LiteralPath $mergeFile).IsReadOnly) 'Merge file is read-only'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Conflict preserves local file'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq $remoteBefore) 'Conflict preserves WebDAV'
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq $localBefore) 'Conflict still backs up local to iCloud'
    $marker = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    Assert ($marker.ComparisonFile -eq $mergeFile -and $marker.ComparisonHash -eq $remoteBefore) 'Merge path and hash survive restart'

    $script:mutateOnDownload = $true
    Assert-Throws { Invoke-SessionSync } 'Remote change during download aborts refresh'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq $remoteBefore) 'Racing download preserves the last usable merge file'
    $script:mutateOnDownload = $false
    $script:failDownload = $true
    Assert-Throws { Invoke-SessionSync } 'Partial download aborts refresh'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq $remoteBefore) 'Partial download preserves merge file'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Partial download preserves local file'
    Assert (@(Get-ChildItem -LiteralPath (Join-Path (Get-BackupFolder) 'Work') -Filter 'remote-*.kdbx').Count -eq 0) 'Failed downloads are cleaned up'
    $script:failDownload = $false
    $download = New-DatabaseSnapshot $fakeRemote
    Assert-Throws { Receive-Database $download 'unexpected-local-hash' } 'Do not replace a changed local file'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Failed replacement preserves local file'

    $script:sessionEvents = @()
    $script:editDuringSession = $true
    $script:approveMerge = $false
    $script:confirmations = 0
    $script:changeDuringConfirmation = $false
    function Confirm-SyncAction([string] $Key) {
        Assert ($Key -eq 'ConfirmMerge') 'Only ask for merge completion'
        $script:confirmations++
        if ($script:changeDuringConfirmation) { Write-TestDatabase $LocalDatabase 99 }
        return $script:approveMerge
    }
    $script:pendingPopups = 0
    function Show-ConflictDialog {
        param([string] $Message, [string] $GuideUrl)
        Assert ($GuideUrl -eq $MergeGuideUrl -and $GuideUrl.StartsWith('https://')) 'Popup displays the merge guide URL'
        Assert ($Message.Contains($mergeFile)) 'Popup shows the full comparison path'
        if (-not $Message.Contains($LocalDatabase)) {
            $script:pendingPopups++
            return
        }
        Assert ($Message.Contains([IO.Path]::GetFileName($mergeFile))) 'Startup popup names the merge file'
        Assert ((Get-DatabaseState $mergeFile).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Popup comes after the startup refresh'
        $script:sessionEvents += 'popup'
    }
    function Open-KeePassAndWait {
        $script:sessionEvents += 'open'
        if ($script:editDuringSession) {
            Write-TestDatabase $LocalDatabase 12
            $stamp = [IO.File]::GetLastWriteTimeUtc($fakeRemote)
            Write-TestDatabase $fakeRemote 13
            [IO.File]::SetLastWriteTimeUtc($fakeRemote, $stamp)
        }
    }
    Assert ((Invoke-KeePassSession) -eq 2) 'Unresolved session reports paused sync'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open') 'Popup precedes opening KeePass'
    Assert ($script:pendingPopups -eq 1) 'Exit conflict opens a visible notice'
    $script:RetryUpload = $true
    Assert ((Invoke-KeePassSession) -eq 2) 'Retry stops at an unresolved conflict'
    $script:RetryUpload = $false
    Assert ($script:pendingPopups -eq 2) 'Retry also opens a conflict notice'
    Assert ($script:comparisonFile -eq $mergeFile) 'Refresh updates the same file'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Exit refresh detects changed bytes with same size and timestamp'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -ne (Get-DatabaseState $fakeRemote).Hash) 'Exit does not publish local edits with a merge open'
    Assert ((Get-Item -LiteralPath $mergeFile).IsReadOnly) 'Refreshed file is read-only'
    $script:editDuringSession = $false

    $script:failDownload = $true
    $startupError = $null
    try { $null = Invoke-KeePassSession }
    catch { $startupError = Get-UserError $_.Exception }
    Assert ($startupError -and $startupError.Contains($mergeFile)) 'A failed startup refresh still identifies the existing merge file'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open') 'A failed startup refresh does not open KeePass'
    $script:failDownload = $false

    Copy-Item -LiteralPath $fakeRemote -Destination $LocalDatabase -Force
    Assert ((Invoke-KeePassSession) -eq 2) 'Even identical copies stay paused until confirmation'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open') 'Warning repeats on every startup with the file present'

    Remove-Item -LiteralPath $mergeFile -Force
    Write-TestDatabase $fakeRemote 14
    Assert ((Invoke-KeePassSession) -eq 2) 'An unreviewed WebDAV update recreates the deleted comparison'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open,popup,open') 'Recreated file is shown before opening'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Recreated file contains the newer remote'
    Write-TestDatabase $LocalDatabase 15
    $mergedHash = (Get-DatabaseState $LocalDatabase).Hash
    Remove-Item -LiteralPath $mergeFile -Force
    Assert ($script:confirmations -eq 0) 'No approval prompt for changed server or existing file'
    Assert ((Invoke-SessionSync) -eq 'AwaitingConfirmation') 'Deletion during editing waits for the next launch'
    $script:RetryUpload = $true
    Assert ((Invoke-KeePassSession) -eq 2) 'Retry cannot approve a deleted comparison'
    $script:RetryUpload = $false
    Assert ($script:confirmations -eq 0 -and -not [IO.File]::Exists($mergeFile)) 'Exit and retry preserve deletion'
    Assert ((Invoke-SessionSync -AtStartup) -eq 'Conflict') 'Declining completion restores the comparison'
    Assert ($script:confirmations -eq 1 -and [IO.File]::Exists($mergeFile)) 'Ask before resuming'
    Assert ((Get-DatabaseState $fakeRemote).Hash -ne $mergedHash) 'No upload on refusal'
    Remove-Item -LiteralPath $mergeFile -Force
    $script:approveMerge = $true
    $script:changeDuringConfirmation = $true
    Assert ((Invoke-SessionSync -AtStartup) -eq 'Conflict') 'A concurrent local edit invalidates confirmation'
    Assert ((Get-DatabaseState $fakeRemote).Hash -ne $mergedHash) 'Stale snapshot is not published'
    $script:changeDuringConfirmation = $false
    Write-TestDatabase $LocalDatabase 15
    Remove-Item -LiteralPath $mergeFile -Force
    Assert ((Invoke-KeePassSession) -eq 0) 'Confirmed local merge resumes normal sync'
    Assert ($script:confirmations -eq 3) 'Deletion requires an explicit confirmation'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open,popup,open,open') 'Successful merge opens only the local database'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq $mergedHash) 'Confirmation authorizes publishing the local result'
    $marker = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    Assert ($marker.BaselineHash -eq $mergedHash -and -not $marker.ComparisonFile -and -not $marker.ComparisonHash) 'Resolution clears merge state and saves the new baseline'

    $script:initialLocalHash = $mergedHash
    $script:baselineHash = $null
    Write-PendingSession
    Write-TestDatabase $LocalDatabase 16
    [IO.File]::SetLastWriteTimeUtc($LocalDatabase, [IO.File]::GetLastWriteTimeUtc($fakeRemote).AddMinutes(1))
    Assert ((Invoke-SessionSync) -eq 'Conflict') 'Offline edits without a known common version require a merge'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq $mergedHash) 'Unverified offline edits cannot overwrite WebDAV'
    Remove-Item -LiteralPath $script:comparisonFile -Force
    Invoke-SessionSync -AtStartup

    $legacyCopy = Join-Path $script:desktopDirectory "vault-CONFLICT-local-20260101-120000000-$([guid]::NewGuid().ToString('N')).kdbx"
    Write-TestDatabase $legacyCopy 17
    $legacyHash = (Get-DatabaseState $legacyCopy).Hash
    $marker = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    $marker.ComparisonFile = $legacyCopy
    $marker.PSObject.Properties.Remove('ComparisonHash')
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert ((Invoke-SessionSync) -eq 'Conflict') 'A legacy comparison file also keeps sync paused'
    Assert ((Get-DatabaseState $legacyCopy).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'A legacy comparison gets the current WebDAV contents'
    $legacyBackups = @(Get-ChildItem -LiteralPath (Get-BackupFolder) -Filter '*.kdbx' |
        Get-FileHash | Where-Object { $_.Hash -eq $legacyHash })
    Assert ($legacyBackups.Count -eq 1) 'Refreshing a legacy comparison preserves its original contents in a backup'
    Remove-Item -LiteralPath $script:comparisonFile -Force
    Invoke-SessionSync -AtStartup

    # Test marker validation without depending on installed apps or Windows paths.
    $localBefore = (Get-DatabaseState $LocalDatabase).Hash
    $marker = @{ RemoteFile = 'other:/vault.kdbx'; LocalDatabase = $LocalDatabase; ICloudDatabase = $ICloudDatabase }
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert-Throws { Invoke-SessionSync } 'Reject changed targets before syncing'
    $marker.RemoteFile = $RemoteFile
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert-Throws { Invoke-SessionSync } 'Legacy markers require manual recovery'
    $marker.BaselineHash = ''
    $marker.InitialLocalHash = $localBefore
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert-Throws { Invoke-SessionSync } 'Corrupt hashes require manual recovery'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Marker errors preserve local file'
    $marker.BaselineHash = $localBefore
    $marker.ComparisonFile = $fakeRemote
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert-Throws { Invoke-SessionSync } 'Reject comparison paths outside the allowed folders'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Invalid comparison marker preserves local file'
    # WebDAV-only sessions must also work when disabling a previous iCloud target.
    $script:comparisonFile = $null
    $cloudPath = $ICloudDatabase
    $historyFolder = Get-ICloudHistoryFolder
    $cloudBefore = (Get-DatabaseState $cloudPath).Hash
    $historyBefore = @(Get-ChildItem -LiteralPath $historyFolder -Filter '*.kdbx' -File).Count
    Copy-Item -LiteralPath $LocalDatabase -Destination $fakeRemote -Force
    $script:baselineHash = (Get-DatabaseState $LocalDatabase).Hash
    $script:initialLocalHash = $script:baselineHash
    Write-PendingSession
    $commonBeforeDisablingICloud = $script:baselineHash
    $script:ICloudDatabase = ''
    Set-Item -Path Function:\Initialize-Sync -Value $realInitializer
    function New-RcloneRemote {}
    Invoke-SessionSync
    $webdavOnlyMarker = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    Assert ($webdavOnlyMarker.ICloudDatabase -eq '') 'Disabling iCloud updates pending target'
    Assert ($webdavOnlyMarker.BaselineHash -eq $commonBeforeDisablingICloud) 'Disabling iCloud preserves conflict history'
    Write-TestDatabase $LocalDatabase 40
    Invoke-SessionSync
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'WebDAV-only session uploads local changes'
    Write-TestDatabase $fakeRemote 41
    Invoke-SessionSync
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'WebDAV-only session downloads remote changes'
    Assert ((Get-DatabaseState $cloudPath).Hash -eq $cloudBefore) 'Disabled iCloud file stays untouched'
    Assert (@(Get-ChildItem -LiteralPath $historyFolder -Filter '*.kdbx' -File).Count -eq $historyBefore) 'Disabled iCloud history stays untouched'

    Write-TestDatabase $LocalDatabase 42
    Write-TestDatabase $fakeRemote 43
    Assert ((Invoke-SessionSync) -eq 'Conflict') 'Changes between successful runs conflict with iCloud disabled'
    Assert ((Get-DatabaseState $script:comparisonFile).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'WebDAV-only merge file matches WebDAV'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -ne (Get-DatabaseState $fakeRemote).Hash) 'WebDAV-only conflict keeps both versions'
    Assert ((Get-DatabaseState $cloudPath).Hash -eq $cloudBefore) 'WebDAV-only conflict leaves iCloud untouched'
    # Launcher configuration is parsed independently of real tools or network access.
    $settings = [PSCustomObject]@{
        RemoteFile = 'test:/vault.kdbx'; LocalDatabase = 'vault.kdbx'
        MergeGuideUrl = 'https://support.keepassium.com/de/kb/database-merge/'
        ICloudDatabase = ''; Language = 'de'; ShowConsole = $false
        RclonePasswordFile = 'login.xml'; KeePassExe = 'KeePassXC.exe'
    }
    $data = @{ Settings = $settings; Directory = $root; File = (Join-Path $root 'config.json') }
    $parameters = Get-SyncParameters $data
    Assert ($parameters.LocalDatabase -eq (Join-Path $root 'vault.kdbx')) 'Config paths resolve relative to the JSON file'
    Assert ($parameters.ICloudDatabase -eq '') 'Config keeps optional iCloud disabled'
    Assert ($parameters.RclonePasswordFile -eq (Join-Path $root 'login.xml')) 'Config resolves the protected credential path'
    Assert ($parameters.MergeGuideUrl -eq $settings.MergeGuideUrl) 'Config supplies the merge guide URL'
    $settings.RemoteFile = 'test:/path'
    Assert ((Get-SyncParameters $data).RemoteFile -ceq 'test:/path') 'Preserve an exact extensionless rclone file path'
    $settings.RemoteFile = 'test:/'
    Assert-RemoteFile 'test:/'
    Assert ((Get-SyncParameters $data).RemoteFile -ceq 'test:/') 'Allow the rclone remote root path'
    foreach ($badPath in 'C:/vault.kdbx','test:/dir/','test:/../vault','https://server/vault.kdbx','http://server/vault.kdbx','--config:/vault') {
        Assert-Throws { Assert-RemoteFile $badPath } "Reject invalid remote $badPath"
    }
    $settings.ShowConsole = 'false'
    Assert-Throws { Get-SyncParameters $data } 'Reject string booleans'
    $settings.ShowConsole = $false
    $settings | Add-Member -NotePropertyName Typo -NotePropertyValue 1
    Assert-Throws { Get-SyncParameters $data } 'Reject misspelled config fields'
    $settings.PSObject.Properties.Remove('Typo')
    Import-Language de
    $errorRecord = New-AppError 'ConfigBoolean' @('ShowConsole')
    Assert ($errorRecord.Message -eq 'ShowConsole must be true or false.') 'Internal errors stay English'
    Assert ((Get-UserError $errorRecord) -ne $errorRecord.Message) 'User errors follow the selected language'
    Write-Host "$checks checks passed. No real databases, network, or dialogs used."
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
