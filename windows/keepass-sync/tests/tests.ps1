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
    Assert ((Get-SyncDirection (State 'A' $now) (State 'B' $older)) -eq 'Push') 'First sync pushes newer local'
    Assert ((Get-SyncDirection (State 'A' $older) (State 'B' $now)) -eq 'Pull') 'First sync pulls newer remote'
    Assert ((Get-SyncDirection $null (State 'B' $now)) -eq 'Pull') 'Missing local downloads'
    Assert ((Get-SyncDirection (State 'A' $now) $null) -eq 'Push') 'Missing remote uploads'
    Assert-Throws { Get-SyncDirection $null $null } 'Both missing stop sync'
    Assert-Throws { Get-SyncDirection (State 'A' $now) (State 'B' $now) } 'Equal time and size with different bytes conflict'
    Assert-Throws { Get-SyncDirection (State 'A' $now 999) (State 'B' $now 10) } 'Larger file does not resolve a tie'
    Assert-Throws { Get-SyncDirection (State 'A' $now) (State 'B' ($now.AddTicks(1))) } 'Fractional seconds do not resolve a tie'
    Assert ((Get-SyncDirection (State 'A' $older) (State 'C' $now) 'C') -eq 'Push') 'Only local changed despite older timestamp'
    Assert ((Get-SyncDirection (State 'C' $now) (State 'B' $older) 'C') -eq 'Pull') 'Only remote changed despite older timestamp'
    Assert-Throws { Get-SyncDirection (State 'A' $now) (State 'B' $older) 'C' } 'Both changed since baseline conflict'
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
    Assert (@(Get-ChildItem -LiteralPath (Get-BackupFolder) -Filter '*.bak').Count -eq 2) 'Local backup retention'
    Assert ((Get-DatabaseState $ICloudDatabase).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Latest iCloud copy updated'
    $unrelated = Join-Path (Get-ICloudHistoryFolder) 'manual.kdbx'
    Copy-Item -LiteralPath $LocalDatabase -Destination $unrelated
    Remove-OldICloudHistory
    Assert (Test-Path -LiteralPath $unrelated) 'Retention leaves manual files alone'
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
    function Get-RemoteMetadata {
        if (-not (Test-Path -LiteralPath $script:fakeRemote)) { return $null }
        $f = Get-Item -LiteralPath $script:fakeRemote
        [PSCustomObject]@{ ModifiedUtc = $f.LastWriteTimeUtc; Size = $f.Length }
    }
    function Invoke-RcloneCopy {
        param([string] $Source, [string] $Destination)
        $download = $Source -eq $RemoteFile
        if ($download) { $Source = $script:fakeRemote }
        if ($Destination -eq $RemoteFile) { $Destination = $script:fakeRemote }
        if ($download -and $script:failDownload) {
            [System.IO.File]::WriteAllText($Destination, 'partial download')
            throw 'Simulated network failure'
        }
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        if ($download -and $script:mutateOnDownload) {
            Write-TestDatabase $script:fakeRemote 11
            [System.IO.File]::SetLastWriteTimeUtc($script:fakeRemote, [DateTime]::UtcNow.AddMinutes(1))
        }
    }
    Write-TestDatabase $LocalDatabase 7
    Sync-AllCopies
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Session exit uploads local changes'
    Assert ((Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json).BaselineHash -eq (Get-DatabaseState $LocalDatabase).Hash) 'Success saves the common hash for the next run'
    Write-TestDatabase $fakeRemote 8
    Sync-AllCopies
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Remote-only change downloads when closed'
    function Get-LocalPath { param([string] $Path) return [System.IO.Path]::GetFullPath($Path) }
    function Initialize-Sync {}
    Write-TestDatabase $LocalDatabase 9
    Write-TestDatabase $fakeRemote 10
    $localBefore = (Get-DatabaseState $LocalDatabase).Hash
    $remoteBefore = (Get-DatabaseState $fakeRemote).Hash
    $script:desktopDirectory = Join-Path $root 'missing-desktop'
    Assert-Throws { Invoke-SessionSync } 'Unavailable Desktop stops conflict handling'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Desktop failure preserves local'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq $remoteBefore) 'Desktop failure preserves WebDAV'
    $script:desktopDirectory = Join-Path $root 'Desktop'

    Assert ((Invoke-SessionSync) -eq 'Conflict') 'Exit sync creates the merge file'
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
    Assert (@(Get-ChildItem -LiteralPath $root -Filter '*.remote-*.tmp').Count -eq 0) 'Failed downloads are cleaned up'
    $script:failDownload = $false
    $download = New-DatabaseSnapshot $fakeRemote
    Assert-Throws { Receive-Database $download 'unexpected-local-hash' } 'Do not replace a changed local file'
    Assert ((Get-DatabaseState $LocalDatabase).Hash -eq $localBefore) 'Failed replacement preserves local file'

    $script:sessionEvents = @()
    $script:editDuringSession = $true
    function Show-ConflictDialog {
        param([string] $Message)
        Assert ($Message.Contains([IO.Path]::GetFileName($mergeFile))) 'Startup popup names the Desktop merge file'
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
    Assert ((Invoke-KeePassSession) -eq 2) 'Even identical copies stay paused until deletion'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open') 'Warning repeats on every startup with the file present'

    Remove-Item -LiteralPath $mergeFile -Force
    Write-TestDatabase $fakeRemote 14
    Assert ((Invoke-KeePassSession) -eq 2) 'An unreviewed WebDAV update recreates the deleted comparison'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open,popup,open') 'Recreated file is shown before opening'
    Assert ((Get-DatabaseState $mergeFile).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'Recreated file contains the newer remote'
    Write-TestDatabase $LocalDatabase 15
    $mergedHash = (Get-DatabaseState $LocalDatabase).Hash
    Remove-Item -LiteralPath $mergeFile -Force
    Assert ((Invoke-KeePassSession) -eq 0) 'Deleting the current comparison resumes normal sync'
    Assert (($script:sessionEvents -join ',') -eq 'popup,open,popup,open,popup,open,open') 'Deleting the current merge file stops the popup'
    Assert ((Get-DatabaseState $fakeRemote).Hash -eq $mergedHash) 'Deletion authorizes publishing the local result'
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
    Invoke-SessionSync

    $legacyCopy = Join-Path $script:desktopDirectory "vault-CONFLICT-local-20260101-120000000-$([guid]::NewGuid().ToString('N')).kdbx"
    Write-TestDatabase $legacyCopy 17
    $legacyHash = (Get-DatabaseState $legacyCopy).Hash
    $marker = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
    $marker.ComparisonFile = $legacyCopy
    $marker.PSObject.Properties.Remove('ComparisonHash')
    $marker | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding UTF8
    Assert ((Invoke-SessionSync) -eq 'Conflict') 'A legacy comparison file also keeps sync paused'
    Assert ((Get-DatabaseState $legacyCopy).Hash -eq (Get-DatabaseState $fakeRemote).Hash) 'A legacy comparison gets the current WebDAV contents'
    $legacyBackups = @(Get-ChildItem -LiteralPath (Get-BackupFolder) -Filter '*.bak' |
        Get-FileHash | Where-Object Hash -eq $legacyHash)
    Assert ($legacyBackups.Count -eq 1) 'Refreshing a legacy comparison preserves its original contents in a backup'
    Remove-Item -LiteralPath $legacyCopy -Force
    Invoke-SessionSync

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
    Assert-Throws { Invoke-SessionSync } 'Reject comparison paths outside the actual Desktop'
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
    $script:RcloneExe = 'fake-rclone.exe'
    $script:RcloneConfig = ''
    $script:RclonePasswordFile = ''
    # Restore the real initializer; only executable lookup is mocked.
    Set-Item -Path Function:\Initialize-Sync -Value $realInitializer
    function Get-Command {
        [CmdletBinding()]
        param([string] $Name, [string] $CommandType)
        [PSCustomObject]@{ Source = 'fake-rclone.exe' }
    }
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
        SkipCertificateCheck = $true; KeePassExe = 'KeePassXC.exe'; RcloneExe = 'rclone.exe'
    }
    $data = @{ Settings = $settings; Directory = $root; File = (Join-Path $root 'config.json') }
    $parameters = Get-SyncParameters $data
    Assert ($parameters.LocalDatabase -eq (Join-Path $root 'vault.kdbx')) 'Config paths resolve relative to the JSON file'
    Assert ($parameters.ICloudDatabase -eq '') 'Config keeps optional iCloud disabled'
    Assert ($parameters.SkipCertificateCheck) 'Config preserves explicit certificate bypass'
    Assert ($parameters.MergeGuideUrl -eq $settings.MergeGuideUrl) 'Config supplies the merge guide URL'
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
