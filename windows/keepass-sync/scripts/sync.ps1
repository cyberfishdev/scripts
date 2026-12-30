#Requires -Version 7.4
<#
.SYNOPSIS
Syncs a WebDAV database with its local copy before and after KeePassXC.
.DESCRIPTION
Uses rclone for WebDAV transfers. iCloud is an optional backup destination.
Omit ICloudDatabase or leave it empty to sync with WebDAV only.
Close KeePassXC completely (including its tray icon) for the final sync.
First sync requires a decision when the two databases differ.
Uploads are verified before saving the baseline. Edit on one device at a time.
If startup sync fails, a usable local database can be opened with explicit
confirmation. Exit sync failures show a Windows error dialog. No tray process.
#>
[CmdletBinding()]
param(
    # Exact file path on a named rclone remote.
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $RemoteFile,

    # KeePassXC opens and edits this local Windows file.
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $LocalDatabase,

    # Optional fixed destination filename in the local iCloud folder.
    [string] $ICloudDatabase = '',

    [string] $KeePassExe = "$env:ProgramFiles\KeePassXC\KeePassXC.exe",
    [string] $RcloneExe = 'rclone.exe',
    [string] $RcloneConfig,
    [string] $RclonePasswordFile,
    [ValidateRange(1, 10)][int] $Retries = 3,
    [ValidateRange(1, 3600)]
    [int] $ConnectTimeoutSeconds = 15,
    [ValidateRange(1, 3600)]
    [int] $TransferTimeoutSeconds = 60,
    [string] $LogFile = "$env:LOCALAPPDATA\KeePassSync\wrapper.log",
    # AppData: preserve previous local/server versions as .kdbx files before overwriting.
    [string] $BackupDirectory = "$env:LOCALAPPDATA\KeePassSync\Backups",
    [ValidateRange(1, 1000)]
    [int] $BackupKeep = 10,
    # iCloud: keep ten dated .kdbx versions plus the fixed latest file.
    [ValidateRange(1, 1000)]
    [int] $ICloudHistoryKeep = 10,
    [ValidateSet('de', 'en')]
    [string] $Language = 'en',
    [string] $MergeGuideUrl = 'https://support.keepassium.com/de/kb/database-merge/',
    # Sync and exit without starting KeePassXC or offering offline opening.
    [switch] $RetryUpload,
    # Debug option for visible runs: wait for Enter before exiting.
    [switch] $PauseOnExit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'helper.ps1')

function Write-Log {
    param([string] $Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    # A log write failure must not prevent opening the local database.
    try {
        if ([IO.File]::Exists($LogFile) -and [IO.FileInfo]::new($LogFile).Length -ge 2MB) {
            for ($i = 4; $i -ge 1; $i--) {
                $source = if ($i -eq 1) { $LogFile } else { "$LogFile.$($i - 1)" }
                if ([IO.File]::Exists($source)) { [IO.File]::Move($source, "$LogFile.$i", $true) }
            }
        }
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }
}

function Write-SyncError([string] $Stage, [Exception] $ErrorObject) {
    $key = $ErrorObject.Data['MessageKey']
    if ($key -in 'RcloneFailed','RcloneTimeout','KeePassExitFailed') {
        Write-Log "$Stage - $($ErrorObject.Message)"
    } else {
        if (-not $key) { $key = $ErrorObject.GetType().Name }
        Write-Log "$Stage - $key"
    }
}

function Show-Failure {
    param([string] $Message)
    # A native Windows dialog stays visible even when launched from a shortcut.
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void] [System.Windows.Forms.MessageBox]::Show(
            (Get-Text 'FailureBody' @($Message, $LogFile)), (Get-Text 'FailureTitle'),
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
        # Tell the launcher that this error has already been shown to the user.
        return $true
    }
    catch {
        Write-Warning (Get-Text 'NotificationFailed' @($_.Exception.Message))
        return $false
    }
}

function Confirm-OfflineOpen {
    # Opening a potentially stale local version requires explicit user consent.
    param([string] $Message)
    $file = Get-Item -LiteralPath $LocalDatabase
    Add-Type -AssemblyName System.Windows.Forms
    $answer = [System.Windows.Forms.MessageBox]::Show(
        (Get-Text 'OfflineBody' @($Message, $LocalDatabase, $file.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))),
        (Get-Text 'OfflineTitle'),
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    return $answer -eq [System.Windows.Forms.DialogResult]::Yes
}

function Get-BackupFolder {
    # The path hash separates identically named databases and their retention limits.
    $hasher = [System.Security.Cryptography.SHA256]::Create()
    try {
        $identity = $LocalDatabase.ToLowerInvariant() + '|' + $RemoteFile
        $hash = [BitConverter]::ToString($hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identity))).Replace('-', '')
    }
    finally { $hasher.Dispose() }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($LocalDatabase)
    return Join-Path $BackupDirectory "$name-$($hash.Substring(0, 12))"
}

function Remove-OldBackups {
    # Sort by the timestamp in the filename; the content's modification time may be much older.
    $folder = Get-BackupFolder
    Get-ChildItem -LiteralPath $folder -File |
        Where-Object { $_.Name -match '^\d{8}T\d{13}Z-(local|server|icloud)-[a-f0-9]{32}\.(bak|kdbx)$' } |
        Sort-Object -Property Name -Descending |
        Select-Object -Skip $BackupKeep |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
}

function Save-DatabaseBackup {
    # Complete the backup before allowing the previous version to be replaced.
    param([string] $Source, [ValidateSet('local', 'server', 'icloud')] [string] $Kind)
    $folder = Get-BackupFolder
    [void] [System.IO.Directory]::CreateDirectory($folder)
    $name = '{0:yyyyMMddTHHmmssfffffffZ}-{1}-{2}.kdbx' -f [DateTime]::UtcNow, $Kind, [Guid]::NewGuid().ToString('N')
    $backup = Join-Path $folder $name
    $temporaryFile = "$backup.partial.kdbx"
    try {
        Copy-Item -LiteralPath $Source -Destination $temporaryFile
        if ((Get-FileHash -LiteralPath $temporaryFile).Hash -ne (Get-FileHash -LiteralPath $Source).Hash) { throw 'Backup verification failed.' }
        if ((Get-Item -LiteralPath $temporaryFile).Length -eq 0) { throw (New-AppError 'BackupEmpty') }
        [System.IO.File]::Move($temporaryFile, $backup)
        Write-Log "Backup saved ($Kind)."
        Remove-OldBackups
    }
    finally {
        if (Test-Path -LiteralPath $temporaryFile) {
            Remove-Item -LiteralPath $temporaryFile -Force
        }
    }
}

function Get-LocalPath {
    param([string] $Path)
    if ($Path -notmatch '^[A-Za-z]:[\\/]' -or $Path.Contains('"') -or $Path.Substring(2).Contains(':')) {
        throw (New-AppError 'AbsolutePath' @($Path))
    }
    return [System.IO.Path]::GetFullPath($Path)
}

function Assert-KeePassClosed {
    $processName = [System.IO.Path]::GetFileNameWithoutExtension($KeePassExe)
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if (Get-Process -Name $processName -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session }) {
        throw (New-AppError 'AlreadyRunning')
    }
}

function Confirm-SyncAction([string] $Key) {
    Add-Type -AssemblyName System.Windows.Forms
    return [Windows.Forms.MessageBox]::Show((Get-Text $Key @($LocalDatabase, $RemoteFile)),
        'KeePass Sync', 'YesNo', 'Warning', 'Button2') -eq 'Yes'
}

function Get-SyncDirection {
    param($Local, $Remote, [string] $BaselineHash)
    if ($null -eq $Local -and $null -eq $Remote) { throw (New-AppError 'NeitherExists') }
    if ($null -ne $Local -and $null -ne $Remote -and $Local.Hash -eq $Remote.Hash) { return 'None' }
    if ($BaselineHash) {
        if ($null -eq $Local -or $null -eq $Remote) { throw (New-AppError 'MissingSinceSync') }
        $localChanged = $Local.Hash -ne $BaselineHash
        $remoteChanged = $Remote.Hash -ne $BaselineHash
        if ($localChanged -and $remoteChanged) { return 'Conflict' }
        if ($remoteChanged) {
            return 'Pull'
        }
        return 'Push'
    }
    if ($null -eq $Local) { return 'Pull' }
    if ($null -eq $Remote) { return 'Push' }
    return 'Conflict'
}

function Show-ConflictDialog {
    param([string] $Message, [string] $GuideUrl)
    Add-Type -AssemblyName System.Windows.Forms
    $form = [System.Windows.Forms.Form]::new()
    try {
        $form.Text = Get-Text 'ConflictTitle'
        $form.ClientSize = [System.Drawing.Size]::new(700, 397)
        $form.Font = [System.Drawing.SystemFonts]::MessageBoxFont
        $form.StartPosition = 'CenterScreen'
        $form.FormBorderStyle = 'FixedDialog'
        $form.MinimizeBox = $false
        $form.MaximizeBox = $false
        $form.TopMost = $true

        $body = [System.Windows.Forms.TextBox]::new()
        $body.Multiline = $true
        $body.ReadOnly = $true
        $body.ScrollBars = 'Vertical'
        $body.Location = [System.Drawing.Point]::new(16, 16)
        $body.Size = [System.Drawing.Size]::new(668, 290)
        $body.Text = $Message
        $form.Controls.Add($body)

        $guide = [System.Windows.Forms.LinkLabel]::new()
        $guide.Text = $GuideUrl
        $guide.UseMnemonic = $false
        $guide.Size = [Drawing.Size]::new(668, 38)
        $guide.Location = [System.Drawing.Point]::new(16, 309)
        $guide.Add_LinkClicked({
            param($sender, $eventArgs)
            try { Start-Process -FilePath $sender.Text -ErrorAction Stop }
            catch {
                [void] [System.Windows.Forms.MessageBox]::Show(
                    $sender.FindForm(), (Get-Text 'MergeGuideFailed' @($sender.Text)),
                    (Get-Text 'MergeGuide'), 'OK', 'Warning'
                )
            }
        })
        $form.Controls.Add($guide)

        $copy = [Windows.Forms.Button]::new()
        $copy.Text = Get-Text 'CopyPath'
        $copy.SetBounds(336, 347, 180, 34)
        $copy.Add_Click({
            try { [Windows.Forms.Clipboard]::SetText($script:comparisonFile) }
            catch { [void] [Windows.Forms.MessageBox]::Show($form, (Get-Text 'CopyFailed')) }
        })
        $form.Controls.Add($copy)
        $ok = [Windows.Forms.Button]::new()
        $ok.Text = 'OK'
        $ok.SetBounds(526, 347, 158, 34)
        $ok.DialogResult = 'OK'
        $form.Controls.Add($ok)
        $form.AcceptButton = $ok
        [void] $form.ShowDialog()
    } finally { $form.Dispose() }
}

function Save-ConflictCopy {
    param([string] $Source, [string] $RemoteHash)
    if ($script:comparisonFile -and (Split-Path -Parent $script:comparisonFile) -eq $script:desktopDirectory -and -not [IO.File]::Exists($script:comparisonFile)) {
        $script:comparisonFile = $null
    }
    if (-not $script:comparisonFile) {
        $folder = Join-Path (Get-BackupFolder) 'Merge'
        [void] [IO.Directory]::CreateDirectory($folder)
        $name = [System.IO.Path]::GetFileNameWithoutExtension($LocalDatabase)
        $script:comparisonFile = Join-Path $folder "$name-MERGE-$([Guid]::NewGuid().ToString('N')).kdbx"
        Write-PendingSession
    }
    $copy = $script:comparisonFile
    $existing = Test-Path -LiteralPath $copy -PathType Leaf
    if ($existing -and (Get-DatabaseState $copy).Hash -eq $RemoteHash) {
        (Get-Item -LiteralPath $copy).IsReadOnly = $true
        return
    }
    $temporary = "$copy.$([Guid]::NewGuid().ToString('N')).kdbx"
    try {
        [System.IO.File]::Copy($Source, $temporary, $false)
        if ((Get-DatabaseState $temporary).Hash -ne $RemoteHash) { throw (New-AppError 'ConflictCopyFailed') }
        if ($existing) {
            $file = Get-Item -LiteralPath $copy
            # A comparison from the old picker can contain the only copy of local edits.
            if ((Get-DatabaseState $copy).Hash -ne $script:comparisonHash) { Save-DatabaseBackup -Source $copy -Kind local }
            $file.IsReadOnly = $false
            try { [System.IO.File]::Replace($temporary, $copy, [NullString]::Value) }
            finally {
                if (Test-Path -LiteralPath $copy -PathType Leaf) { (Get-Item -LiteralPath $copy).IsReadOnly = $true }
            }
        } else {
            (Get-Item -LiteralPath $temporary).IsReadOnly = $true
            [System.IO.File]::Move($temporary, $copy)
        }
        Write-Log 'WebDAV merge copy saved.'
    }
    finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
}

function New-WorkingPath {
    param([string] $Kind)
    $folder = Join-Path (Get-BackupFolder) 'Work'
    [void] [IO.Directory]::CreateDirectory($folder)
    return Join-Path $folder "$Kind-$([Guid]::NewGuid().ToString('N')).kdbx"
}

function New-DatabaseSnapshot {
    param([string] $Source)
    $snapshot = New-WorkingPath 'local'
    $inputStream = $null
    $outputStream = $null
    try {
        # Reject active writers and keep the source stable while copying on Windows.
        $inputStream = [System.IO.File]::Open($Source, 'Open', 'Read', 'Read')
        $modified = [System.IO.File]::GetLastWriteTimeUtc($Source)
        $outputStream = [System.IO.File]::Open($snapshot, 'CreateNew', 'Write', 'None')
        $inputStream.CopyTo($outputStream)
        $outputStream.Dispose()
        $outputStream = $null
        [System.IO.File]::SetLastWriteTimeUtc($snapshot, $modified)
        Assert-DatabaseFile $snapshot
        return $snapshot
    }
    catch {
        if ($null -ne $outputStream) { $outputStream.Dispose() }
        if (Test-Path -LiteralPath $snapshot) { Remove-Item -LiteralPath $snapshot -Force }
        throw
    }
    finally { if ($null -ne $inputStream) { $inputStream.Dispose() } }
}

function Get-DatabaseState {
    param([string] $Path)
    $file = Get-Item -LiteralPath $Path
    return [PSCustomObject]@{
        ModifiedUtc = $file.LastWriteTimeUtc
        Size = $file.Length
        Hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    }
}

function Get-ICloudHistoryFolder {
    # For example, vault.kdbx has its own vault.history folder.
    $name = [System.IO.Path]::GetFileNameWithoutExtension($ICloudDatabase)
    return Join-Path (Split-Path -Parent $ICloudDatabase) "$name.history"
}

function Get-ICloudHistoryFiles {
    # New version filenames contain only a UTC timestamp and the .kdbx extension.
    # Legacy backup-<timestamp>-<ID>.kdbx files also count towards the retention limit.
    $pattern = '^(?:(?:backup|sync)-)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.\d{7}Z(?:-[A-Za-z0-9]+)?\.kdbx$'
    Get-ChildItem -LiteralPath (Get-ICloudHistoryFolder) -Filter '*.kdbx' -File |
        Where-Object { $_.Name -match $pattern }
}

function Remove-OldICloudHistory {
    param([string] $NewestSnapshot)
    $olderToKeep = $ICloudHistoryKeep
    if ($NewestSnapshot) { $olderToKeep-- }
    # Always retain the current snapshot, even with equal or regressed clock readings.
    Get-ICloudHistoryFiles |
        Where-Object { $_.FullName -ne $LocalDatabase -and $_.FullName -ne $NewestSnapshot } |
        Sort-Object -Property @{ Expression = { $_.Name -replace '^(?:backup|sync)-', '' } } -Descending |
        Select-Object -Skip $olderToKeep |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
}

function Confirm-ICloudReplacement {
    Add-Type -AssemblyName System.Windows.Forms
    return [Windows.Forms.MessageBox]::Show((Get-Text 'CloudReplace' @($ICloudDatabase)),
        'KeePass Sync', 'YesNo', 'Warning', 'Button2') -eq 'Yes'
}

function Copy-ToICloud {
    # Both backup destinations receive exactly the same frozen bytes.
    param([string] $Source)
    $local = Get-Item -LiteralPath $Source
    if ($local.PSIsContainer -or $local.Length -eq 0) { throw (New-AppError 'ArchiveInvalid') }
    # The iCloud parent must already exist, to catch typos in the configured path.
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $ICloudDatabase) -PathType Container)) {
        throw (New-AppError 'ICloudMissing' @($ICloudDatabase))
    }
    if (Test-Path -LiteralPath $ICloudDatabase -PathType Container) {
        throw (New-AppError 'ICloudDirectory' @($ICloudDatabase))
    }
    $folder = Get-ICloudHistoryFolder
    $backupFolder = Get-BackupFolder
    [void] [IO.Directory]::CreateDirectory($backupFolder)
    $state = Join-Path $backupFolder 'icloud.json'
    $sourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $existingHash = $null
    if ([IO.File]::Exists($ICloudDatabase)) {
        $existingHash = (Get-FileHash -LiteralPath $ICloudDatabase).Hash
        $previous = if ([IO.File]::Exists($state)) { Get-Content -LiteralPath $state -Raw | ConvertFrom-Json }
        $known = $previous -and $previous.Path -eq $ICloudDatabase -and $previous.Hash -eq $existingHash
        if ($existingHash -ne $sourceHash) {
            if (-not $known -and ($RetryUpload -or -not (Confirm-ICloudReplacement))) {
                Write-Log 'iCloud replacement skipped.'
                return
            }
            Assert-DatabaseFile $ICloudDatabase
            $latest = if ($known -and [IO.Directory]::Exists($folder)) {
                Get-ICloudHistoryFiles | Sort-Object Name -Descending | Select-Object -First 1
            }
            if (-not $latest -or (Get-FileHash -LiteralPath $latest.FullName).Hash -ne $existingHash) {
                Save-DatabaseBackup -Source $ICloudDatabase -Kind icloud
            }
        }
    }
    [void] [IO.Directory]::CreateDirectory($folder)
    if ($existingHash -eq $sourceHash -and @(Get-ICloudHistoryFiles).Count -gt 0) {
        Remove-OldICloudHistory
        return
    }
    # Timestamp and .kdbx only, for example 2026-12-28_18-30-10.1234567Z.kdbx.
    # Resolve a name collision by advancing one tick instead of replacing an older version.
    $snapshotTime = [DateTime]::UtcNow
    do {
        $stamp = $snapshotTime.ToString('yyyy-MM-dd_HH-mm-ss.fffffffZ', [System.Globalization.CultureInfo]::InvariantCulture)
        $snapshot = Join-Path $folder "$stamp.kdbx"
        $snapshotTime = $snapshotTime.AddTicks(1)
    } while ((Test-Path -LiteralPath $snapshot) -or (Test-Path -LiteralPath "$snapshot.partial.kdbx"))
    $snapshotTemporary = "$snapshot.partial.kdbx"
    $latestTemporary = "$ICloudDatabase.copy-$([Guid]::NewGuid().ToString('N')).kdbx"
    try {
        Copy-Item -LiteralPath $Source -Destination $snapshotTemporary
        if ((Get-FileHash -LiteralPath $snapshotTemporary).Hash -ne $sourceHash) { throw (New-AppError 'CloudVerify') }
        [System.IO.File]::Move($snapshotTemporary, $snapshot)
        Write-Log 'iCloud history saved.'

        # Both copies use the same snapshot. Replace only after a complete copy.
        Copy-Item -LiteralPath $Source -Destination $latestTemporary
        if ((Get-FileHash -LiteralPath $latestTemporary).Hash -ne $sourceHash) { throw (New-AppError 'CloudVerify') }
        if ($existingHash) {
            if ((Get-FileHash -LiteralPath $ICloudDatabase).Hash -ne $existingHash) { throw (New-AppError 'CloudChanged') }
            [System.IO.File]::Replace($latestTemporary, $ICloudDatabase, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($latestTemporary, $ICloudDatabase)
        }
        [System.IO.File]::SetLastWriteTimeUtc($ICloudDatabase, $local.LastWriteTimeUtc)
        if ((Get-FileHash -LiteralPath $ICloudDatabase).Hash -ne $sourceHash) { throw (New-AppError 'CloudVerify') }
        @{ Path = $ICloudDatabase; Hash = $sourceHash } | ConvertTo-Json | Set-Content -LiteralPath "$state.new"
        [IO.File]::Move("$state.new", $state, $true)
        Write-Log 'iCloud copy verified.'
        Remove-OldICloudHistory -NewestSnapshot $snapshot
    }
    finally {
        foreach ($temporaryFile in @($snapshotTemporary, $latestTemporary)) {
            if (Test-Path -LiteralPath $temporaryFile) { Remove-Item -LiteralPath $temporaryFile -Force }
        }
    }
}

function Receive-Database {
    param([string] $Source, [string] $ExpectedLocalHash)
    Assert-KeePassClosed
    $modified = [System.IO.File]::GetLastWriteTimeUtc($Source)
    # File.Replace needs a source on the destination volume.
    if ([IO.Path]::GetPathRoot($Source) -ne [IO.Path]::GetPathRoot($LocalDatabase)) {
        $staged = "$LocalDatabase.transfer-$([guid]::NewGuid().ToString('N')).kdbx"
        try {
            [IO.File]::Copy($Source, $staged)
            Receive-Database -Source $staged -ExpectedLocalHash $ExpectedLocalHash
        }
        finally { [IO.File]::Delete($staged) }
        return
    }
    if (Test-Path -LiteralPath $LocalDatabase) {
        # Do not replace a file changed since this sync took its snapshot.
        $current = New-DatabaseSnapshot $LocalDatabase
        try {
            if ((Get-DatabaseState $current).Hash -ne $ExpectedLocalHash) { throw (New-AppError 'LocalChanged') }
            Save-DatabaseBackup -Source $current -Kind local
        }
        finally { Remove-Item -LiteralPath $current -Force }
        [System.IO.File]::Replace($Source, $LocalDatabase, [NullString]::Value)
    }
    else { [System.IO.File]::Move($Source, $LocalDatabase) }
    [System.IO.File]::SetLastWriteTimeUtc($LocalDatabase, $modified)
}

function Get-RemoteSnapshot([string] $Destination) {
    Receive-RcloneFile $script:connection $Destination
}

function Send-Database($Source, $Remote) {
    # rclone has no atomic comparison here. Recheck the bytes just before writing.
    $check = New-WorkingPath 'remote'
    try {
        $latest = Get-RemoteSnapshot $check
        if (($null -eq $latest) -ne ($null -eq $Remote) -or ($latest -and $latest.Hash -ne $Remote.Hash)) {
            throw (New-AppError 'RemoteChanged')
        }
        $null = Invoke-Rclone $script:connection @('copyto', $Source, $script:connection.File, '--ignore-times')
    } finally { [IO.File]::Delete($check) }
}

function Sync-Database {
    param([string] $Snapshot, [switch] $AtStartup)
    $local = if ($Snapshot) { Get-DatabaseState $Snapshot }
    $remoteFileSnapshot = New-WorkingPath 'remote'
    try {
        $remote = Get-RemoteSnapshot $remoteFileSnapshot
        if ($script:comparisonFile) {
            if (-not $local -or -not $remote) { throw (New-AppError 'MissingSinceSync') }
            $direction = 'Conflict'
            # Deletion signals completion only for the exact server version shown.
            if ($script:comparisonHash -eq $remote.Hash -and
                -not (Test-Path -LiteralPath $script:comparisonFile -ErrorAction Stop)) {
                if (-not $AtStartup -or $RetryUpload) { return 'AwaitingConfirmation' }
                if ((Confirm-SyncAction 'ConfirmMerge') -and
                    (Get-DatabaseState $LocalDatabase).Hash -eq $local.Hash) {
                    $direction = if ($local.Hash -eq $remote.Hash) { 'None' } else { 'Push' }
                }
            }
        } else {
            $direction = Get-SyncDirection $local $remote $script:baselineHash
        }
        Write-Log "Sync decision: $direction"
        switch ($direction) {
            'Conflict' {
                Save-ConflictCopy $remoteFileSnapshot $remote.Hash
                $script:comparisonHash = $remote.Hash
                Write-PendingSession
                return 'Conflict'
            }
            'Pull' {
                Receive-Database -Source $remoteFileSnapshot -ExpectedLocalHash $(if ($local) { $local.Hash })
                $script:baselineHash = $remote.Hash
            }
            'Push' {
                if (-not $remote) {
                    if ($RetryUpload -or -not (Confirm-SyncAction 'ConfirmUpload')) { return 'Cancelled' }
                }
                Save-DatabaseBackup -Source $Snapshot -Kind local
                if ($remote) { Save-DatabaseBackup -Source $remoteFileSnapshot -Kind server }
                Send-Database $Snapshot $remote
                $verified = Get-RemoteSnapshot $remoteFileSnapshot
                if (-not $verified -or $verified.Hash -ne $local.Hash) { throw (New-AppError 'RemoteChanged') }
                $script:baselineHash = $local.Hash
            }
            'None' { $script:baselineHash = $local.Hash }
            default { throw 'Invalid sync decision.' }
        }
        $script:comparisonFile = $null
        $script:comparisonHash = $null
        Write-PendingSession
        [IO.File]::Delete("$pendingFile.recovery")
        if (-not $local) { return 'LocalCreated' }
        if (-not $remote) { return 'RemoteCreated' }
        return $direction
    } finally { [IO.File]::Delete($remoteFileSnapshot) }
}

function Write-PendingSession {
    $temporary = "$pendingFile.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        @{
            RemoteFile = $RemoteFile
            LocalDatabase = $LocalDatabase
            ICloudDatabase = $ICloudDatabase
            BaselineHash = $script:baselineHash
            InitialLocalHash = $script:initialLocalHash
            ComparisonFile = $script:comparisonFile
            ComparisonHash = $script:comparisonHash
        } | ConvertTo-Json | Set-Content -LiteralPath $temporary -Encoding UTF8
        if (Test-Path -LiteralPath $pendingFile) { [System.IO.File]::Replace($temporary, $pendingFile, [NullString]::Value) }
        else { [System.IO.File]::Move($temporary, $pendingFile) }
    }
    finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
}

function Sync-AllCopies([switch] $AtStartup) {
    $snapshot = $null
    try {
        if (Test-Path -LiteralPath $LocalDatabase -PathType Leaf) { $snapshot = New-DatabaseSnapshot $LocalDatabase }
        try {
            $direction = Sync-Database -Snapshot $snapshot -AtStartup:$AtStartup
            if ($ICloudDatabase -and $direction -in 'Pull', 'LocalCreated') {
                if ($snapshot) { Remove-Item -LiteralPath $snapshot -Force }
                $snapshot = New-DatabaseSnapshot $LocalDatabase
            }
        } finally {
            if ($snapshot -and $ICloudDatabase -and (Test-Path -LiteralPath $snapshot)) {
                try { Copy-ToICloud -Source $snapshot }
                catch {
                    Write-SyncError 'iCloud' $_.Exception
                    Add-Type -AssemblyName System.Windows.Forms
                    [void] [Windows.Forms.MessageBox]::Show((Get-Text 'CloudWarning' @((Get-UserError $_.Exception))), 'KeePass Sync', 'OK', 'Warning')
                }
            }
        }
        return $direction
    }
    finally { if ($snapshot -and (Test-Path -LiteralPath $snapshot)) { Remove-Item -LiteralPath $snapshot -Force } }
}

function Initialize-Sync {
    # Run these checks inside the sync attempt so failures can still offer offline opening.
    $script:BackupDirectory = Get-LocalPath $BackupDirectory
    if ($ICloudDatabase) { $script:ICloudDatabase = Get-LocalPath $ICloudDatabase }
    if ($LocalDatabase -eq $ICloudDatabase) { throw (New-AppError 'PathsEqual') }
    foreach ($path in @($LocalDatabase, $ICloudDatabase)) {
        if (-not $path) { continue }
        if ([System.IO.Path]::GetExtension($path) -ne '.kdbx') {
            throw (New-AppError 'ExpectedKdbx' @($path))
        }
    }
    $script:connection = New-RcloneRemote @{
        RemoteFile = $RemoteFile; RcloneExe = $RcloneExe
        RcloneConfig = $RcloneConfig; RclonePasswordFile = $RclonePasswordFile
        ConnectTimeoutSeconds = $ConnectTimeoutSeconds; TransferTimeoutSeconds = $TransferTimeoutSeconds; Retries = $Retries
    }
}

function Invoke-SessionSync([switch] $AtStartup) {
    if ([string]::IsNullOrWhiteSpace($ICloudDatabase)) { $script:ICloudDatabase = '' }
    else { $script:ICloudDatabase = Get-LocalPath $ICloudDatabase }
    $script:comparisonFile = $null
    $script:comparisonHash = $null
    if (Test-Path -LiteralPath $pendingFile) {
        $pending = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
        if ($pending.RemoteFile -cne $RemoteFile -or $pending.LocalDatabase -ne $LocalDatabase) {
            throw (New-AppError 'PendingTargets')
        }
        # Old markers cannot tell whether both copies changed. Require manual recovery.
        if (-not ($pending.PSObject.Properties.Name -contains 'BaselineHash') -or
            -not ($pending.PSObject.Properties.Name -contains 'InitialLocalHash')) { throw (New-AppError 'LegacyPending') }
        foreach ($hash in @($pending.BaselineHash, $pending.InitialLocalHash)) {
            if ($null -ne $hash -and ($hash -isnot [string] -or $hash -notmatch '^[A-Fa-f0-9]{64}$')) {
                throw (New-AppError 'PendingInvalid')
            }
        }
        $script:baselineHash = $pending.BaselineHash
        $script:initialLocalHash = $pending.InitialLocalHash
        if ($pending.PSObject.Properties.Name -contains 'ComparisonFile' -and $pending.ComparisonFile) {
            # Keep pending comparisons from older Desktop-based installations valid.
            $comparisonPath = [System.IO.Path]::GetFullPath([string] $pending.ComparisonFile)
            $allowedFolders = @(Join-Path (Get-BackupFolder) 'Merge')
            if ($script:desktopDirectory) { $allowedFolders += $script:desktopDirectory }
            $vaultName = [regex]::Escape([System.IO.Path]::GetFileNameWithoutExtension($LocalDatabase))
            $copyName = [System.IO.Path]::GetFileName($comparisonPath)
            if ($comparisonPath.Contains('"') -or [System.IO.Path]::GetDirectoryName($comparisonPath) -notin $allowedFolders -or
                $copyName -notmatch "^$vaultName-(?:MERGE|CONFLICT-(?:local|remote)-[0-9]{8}-[0-9]{9})-[a-f0-9]{32}\.kdbx$" -or
                $comparisonPath -in @($LocalDatabase, $ICloudDatabase)) {
                throw (New-AppError 'ComparisonPathInvalid')
            }
            $script:comparisonFile = $comparisonPath
        }
        if ($pending.PSObject.Properties.Name -contains 'ComparisonHash' -and $null -ne $pending.ComparisonHash) {
            if (-not $script:comparisonFile -or $pending.ComparisonHash -isnot [string] -or
                $pending.ComparisonHash -notmatch '^[A-Fa-f0-9]{64}$') { throw (New-AppError 'PendingInvalid') }
            $script:comparisonHash = $pending.ComparisonHash
        }
        Write-Log 'Loaded saved sync state.'
    }
    else {
        $script:baselineHash = $null
        $script:initialLocalHash = $null

    }
    [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LocalDatabase))
    Write-PendingSession
    Initialize-Sync
    Sync-AllCopies -AtStartup:$AtStartup
}

function Set-KeePassWindowIcon {
    param([Diagnostics.Process] $Process)
    $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'KeePassSync.ico'
    Add-Type -AssemblyName System.Drawing
    Add-Type -Namespace KeePassSync -Name Window -MemberDefinition @'
    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    public static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint message, IntPtr kind,
        IntPtr icon, uint flags, uint timeout, out IntPtr result);
'@
    # A minimized startup may have no visible main window.
    for ($attempt = 0; $attempt -lt 50; $attempt++) {
        if ($Process.WaitForExit(200)) { return }
        $Process.Refresh()
        $window = $Process.MainWindowHandle
        if ($window -eq [IntPtr]::Zero) { continue }
        $icon = [Drawing.Icon]::new($path, 32, 32)
        $previous = [IntPtr]::Zero
        # WM_SETICON only affects this instance. KeePassXC owns the previous icons.
        foreach ($kind in 1, 0) {
            [void] [KeePassSync.Window]::SendMessageTimeout($window, 0x80, [IntPtr]$kind, $icon.Handle, 2, 1000, [ref]$previous)
        }
        return $icon
    }
}

function Open-KeePassAndWait {
    # Wait for the process to exit, rather than watching only its visible window.
    # KeePassXC must quit completely. Minimizing to its tray icon does not count.
    Assert-KeePassClosed
    Write-Log 'Opening local database.'
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $KeePassExe
    $startInfo.ArgumentList.Add($LocalDatabase)
    $startInfo.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $windowIcon = $null
    try {
        Write-Log "Waiting for KeePassXC (PID $($process.Id)) to exit completely."
        try { $windowIcon = Set-KeePassWindowIcon $process }
        catch { Write-SyncError 'Window icon' $_.Exception }
        $process.WaitForExit()
        $code = '{0} (0x{0:X8})' -f $process.ExitCode
        Write-Log "KeePassXC exited with code $code."
        if ($process.ExitCode -ne 0) {
            throw (New-AppError 'KeePassExitFailed' @($code))
        }
    }
    finally {
        if ($windowIcon) { $windowIcon.Dispose() }
        $process.Dispose()
    }
    Assert-KeePassClosed
}

function Show-PendingConflict {
    Write-Log 'Comparison pending.'
    $notice = Get-Text 'ComparisonPending' @($script:comparisonFile, [IO.Path]::GetFileName($script:comparisonFile))
    Show-ConflictDialog $notice $MergeGuideUrl
}

function Invoke-KeePassSession {
    # 1. Sync before opening. Offer the local offline copy only when this attempt fails.
    $startResult = $null
    try { $startResult = Invoke-SessionSync -AtStartup }
    catch {
        Write-SyncError 'Startup' $_.Exception
        if ($script:comparisonFile) {
            throw (New-AppError 'ComparisonRefreshFailed' @((Get-UserError $_.Exception), $script:comparisonFile))
        }
        if ($RetryUpload) { throw }
        if (-not (Test-Path -LiteralPath $LocalDatabase -PathType Leaf) -or
            (Get-Item -LiteralPath $LocalDatabase).Length -eq 0) {
            throw (New-AppError 'StartupFailed' @($_.Exception))
        }
        Assert-DatabaseFile $LocalDatabase
        if (-not (Confirm-OfflineOpen -Message (Get-UserError $_.Exception))) {
            Write-Log 'Offline opening declined. KeePassXC was not started.'
            return 2
        }
        Write-Log 'User confirmed opening the local database offline.'
    }
    if ($startResult -in 'Cancelled', 'AwaitingConfirmation') { return 2 }
    if ($RetryUpload) {
        if ($startResult -eq 'Conflict') {
            Show-PendingConflict
            return 2
        }
        return 0
    }
    # Never overwrite an existing marker belonging to different sync targets.
    if (-not (Test-Path -LiteralPath $pendingFile)) {
        Write-PendingSession
    }
    # 2. Let the user edit the local database while the wrapper waits for KeePassXC to exit.
    if ($startResult -eq 'Conflict') {
        $reviewedRemote = $script:comparisonHash
        $notice = Get-Text 'ComparisonNotice' @($LocalDatabase, $script:comparisonFile, [IO.Path]::GetFileName($script:comparisonFile))
        Show-ConflictDialog $notice $MergeGuideUrl
    }
    elseif ($startResult -in 'None', 'LocalCreated', 'RemoteCreated', 'Pull') {
        Add-Type -AssemblyName System.Windows.Forms
        [void] [Windows.Forms.MessageBox]::Show(
            (Get-Text "Sync$startResult" @($LocalDatabase, $RemoteFile)), 'KeePass Sync', 'OK', 'Information'
        )
    }
    try { Open-KeePassAndWait }
    catch {
        $failure = $_
        [IO.File]::WriteAllText("$pendingFile.recovery", [DateTime]::UtcNow.ToString('o'))
        try {
            $saved = New-DatabaseSnapshot $LocalDatabase
            try { Save-DatabaseBackup $saved local } finally { [IO.File]::Delete($saved) }
        } catch { Write-SyncError 'Recovery' $_.Exception }
        throw $failure
    }
    # 3. Refresh an unresolved merge after exit, or resume normal sync.
    try {
        $endResult = Invoke-SessionSync
        if ($endResult -in 'Cancelled', 'AwaitingConfirmation') { return 2 }
        if ($endResult -eq 'Conflict') {
            if ($startResult -ne 'Conflict' -or $reviewedRemote -ne $script:comparisonHash) {
                Show-PendingConflict
            }
            return 2
        }
    }
    catch {
        $failure = New-AppError 'ExitSyncFailed' @($_.Exception)
        Write-SyncError 'Exit' $_.Exception
        if (Show-Failure -Message (Get-UserError $failure)) { return 2 }
        return 1
    }
    return 0
}

if ($MyInvocation.InvocationName -eq '.') { return }

$mutex = $null
$ownsMutex = $false
$exitCode = 0
$script:connection = $null
$script:baselineHash = $null
$script:initialLocalHash = $null
$script:comparisonFile = $null
$script:comparisonHash = $null
$script:desktopDirectory = [Environment]::GetFolderPath('DesktopDirectory')
try {
    Import-Language $Language
    if ($env:OS -ne 'Windows_NT') { throw (New-AppError 'WindowsRequired') }
    $LogFile = Get-LocalPath $LogFile
    [void] [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($LogFile))
    Write-Log "Starting wrapper (PID $PID)."


    # A second session could overwrite local edits: allow one wrapper per Windows user.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $mutex = [System.Threading.Mutex]::new($false, "Global\KeePassXC-Rclone-Wrapper-$sid")
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw (New-AppError 'WrapperRunning') }

    $LocalDatabase = Get-LocalPath $LocalDatabase
    $KeePassExe = Get-LocalPath $KeePassExe
    if (-not (Test-Path -LiteralPath $KeePassExe -PathType Leaf)) {
        throw (New-AppError 'KeePassMissing' @($KeePassExe))
    }
    Assert-KeePassClosed
    $folder = Get-BackupFolder
    [void] [IO.Directory]::CreateDirectory($folder)
    $pendingFile = Join-Path $folder 'state.json'
    $legacy = "$LocalDatabase.pending-upload.json"
    if (-not [IO.File]::Exists($pendingFile) -and [IO.File]::Exists($legacy)) {
        $old = Get-Content -LiteralPath $legacy -Raw | ConvertFrom-Json
        if ($old.LocalDatabase -ne $LocalDatabase) { throw (New-AppError 'PendingTargets') }
        if ($old.RemoteFile -ceq $RemoteFile) {
            [IO.File]::Copy($legacy, $pendingFile)
        } elseif ($RetryUpload -or -not (Confirm-SyncAction 'ConfirmMigration')) {
            $exitCode = 2
            exit $exitCode
        }
    }
    if ([IO.File]::Exists("$pendingFile.recovery")) {
        if ($RetryUpload -or -not (Confirm-SyncAction 'ConfirmRecovery')) {
            $exitCode = 2
            exit $exitCode
        }
    }
    $work = Join-Path $folder 'Work'
    if (Test-Path -LiteralPath $work -PathType Container) {
        Get-ChildItem -LiteralPath $work -File |
            Where-Object { $_.Name -match '^(local|remote)-[a-f0-9]{32}\.kdbx$' -and $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-1) } |
            Remove-Item -Force
    }
    $exitCode = Invoke-KeePassSession
}
catch {
    try { Write-SyncError 'Wrapper' $_.Exception }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }
    Write-Warning (Get-UserError $_.Exception)
    $exitCode = if (Show-Failure -Message (Get-UserError $_.Exception)) { 2 } else { 1 }
}
finally {
    # Release the mutex even after a failure.
    try { Write-Log "Wrapper finished (exit $exitCode)." }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }

    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
    if ($PauseOnExit) {
        try { $null = Read-Host (Get-Text 'PausePrompt' @($exitCode)) }
        catch { Write-Warning (Get-Text 'PauseFailed') }
    }
}
exit $exitCode
