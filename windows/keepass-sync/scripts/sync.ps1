#Requires -Version 7.4
<#
.SYNOPSIS
Syncs a WebDAV database with its local copy before and after KeePassXC.
.DESCRIPTION
Requires an existing rclone WebDAV remote. iCloud is an optional backup destination.
Omit ICloudDatabase or leave it empty to sync with WebDAV only.
Close KeePassXC completely (including its tray icon) for the final sync.
There is no sync while KeePassXC runs. First sync uses the newer file;
equal timestamps with different contents and concurrent edits stop the sync.
The session marker retains the last common content hash. Conflicts create a
read-only WebDAV copy on the Desktop and pause sync until it is deleted.
If startup sync fails, a usable local database can be opened with explicit
confirmation. Exit sync failures show a Windows error dialog. No tray process.
#>
[CmdletBinding()]
param(
    # One database on an existing rclone remote, including its filename.
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $RemoteFile,

    # KeePassXC opens and edits this local Windows file.
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $LocalDatabase,

    # Optional fixed destination filename in the local iCloud folder.
    [string] $ICloudDatabase = '',

    # Executables and credentials: rclone.exe is resolved through PATH by default.
    [string] $KeePassExe = "$env:ProgramFiles\KeePassXC\KeePassXC.exe",
    [string] $RcloneExe = 'rclone.exe',
    [string] $RcloneConfig,
    [string] $RclonePasswordFile,
    # Retries and timeouts bound the wait when the network is unavailable.
    [ValidateRange(1, 10)]
    [int] $Retries = 3,
    [ValidateRange(1, 3600)]
    [int] $ConnectTimeoutSeconds = 15,
    [ValidateRange(1, 3600)]
    [int] $TransferTimeoutSeconds = 60,
    [string] $LogFile = "$env:LOCALAPPDATA\KeePassSync\wrapper.log",
    # AppData: preserve previous local/server versions as .bak files before overwriting.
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
    [switch] $PauseOnExit,
    # Accept a self-signed HTTPS certificate without verifying the server identity.
    [switch] $SkipCertificateCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'helper.ps1')

function Write-Log {
    param([string] $Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    # A log write failure must not prevent opening the local database.
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }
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
    Get-ChildItem -LiteralPath $folder -Filter '*.bak' -File |
        Sort-Object -Property Name -Descending |
        Select-Object -Skip $BackupKeep |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }
}

function Save-DatabaseBackup {
    # Complete the backup before allowing the previous version to be replaced.
    param([string] $Source, [ValidateSet('local', 'server')] [string] $Kind)
    $folder = Get-BackupFolder
    [void] [System.IO.Directory]::CreateDirectory($folder)
    $name = '{0:yyyyMMddTHHmmssfffffffZ}-{1}-{2}.bak' -f [DateTime]::UtcNow, $Kind, [Guid]::NewGuid().ToString('N')
    $backup = Join-Path $folder $name
    $temporaryFile = "$backup.tmp"
    try {
        Copy-Item -LiteralPath $Source -Destination $temporaryFile
        if ((Get-Item -LiteralPath $temporaryFile).Length -eq 0) { throw (New-AppError 'BackupEmpty') }
        [System.IO.File]::Move($temporaryFile, $backup)
        Write-Log "Backup saved: $backup"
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
    if (@(Get-Process -Name $processName -ErrorAction SilentlyContinue).Count -gt 0) {
        throw (New-AppError 'AlreadyRunning')
    }
}

function Invoke-Rclone {
    param([string[]] $Arguments, [switch] $AllowMissing)
    $arguments += @(
        '--retries', "$Retries",
        '--contimeout', "${ConnectTimeoutSeconds}s",
        '--timeout', "${TransferTimeoutSeconds}s", '--stats', '0', '--log-level', 'ERROR',
        # Hidden runs must not wait for an invisible rclone password prompt.
        '--ask-password=false'
    )
    if ($RcloneConfig) {
        $arguments += @('--config', $RcloneConfig)
    }
    if ($SkipCertificateCheck) {
        $arguments += '--no-check-certificate'
    }
    $previousPassword = [Environment]::GetEnvironmentVariable('RCLONE_CONFIG_PASS', 'Process')
    $passwordPointer = [IntPtr]::Zero
    try {
        if ($null -ne $script:configPassword) {
            $passwordPointer = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($script:configPassword)
            $env:RCLONE_CONFIG_PASS = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordPointer)
        }
        $PSNativeCommandArgumentPassing = 'Standard'
        $PSNativeCommandUseErrorActionPreference = $false
        $output = @(& $RcloneExe @arguments 2>&1)
        $result = $LASTEXITCODE
    }
    finally {
        # Expose an optional DPAPI password only for the rclone call.
        # Restore the previous process environment afterwards.
        [Environment]::SetEnvironmentVariable('RCLONE_CONFIG_PASS', $previousPassword, 'Process')
        if ($passwordPointer -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordPointer)
        }
    }
    if ($result -ne 0) {
        if ($AllowMissing -and $result -in @(3, 4)) { return $null }
        $details = ($output | Select-Object -Last 10 | Out-String).Trim()
        throw (New-AppError 'RcloneFailed' @($arguments[0], $result, $details))
    }
    return ($output | Out-String).Trim()
}

function Invoke-RcloneCopy {
    param([string] $Source, [string] $Destination)
    Write-Log "rclone copyto: $Source -> $Destination"
    $null = Invoke-Rclone -Arguments @('copyto', $Source, $Destination, '--ignore-times')
}

function Get-RemoteMetadata {
    # Fetch modification time and size before deciding whether to transfer any data.
    $json = Invoke-Rclone -Arguments @('lsjson', $RemoteFile, '--stat') -AllowMissing
    if ($null -eq $json) { return $null }
    $item = $json | ConvertFrom-Json
    if ($item.IsDir -or $item.Size -le 0) {
        throw (New-AppError 'RemoteInvalid')
    }
    if ($item.ModTime -is [DateTime]) {
        $modified = [DateTimeOffset]::new($item.ModTime)
    } elseif ($item.ModTime -is [DateTimeOffset]) {
        $modified = $item.ModTime
    } else {
        $modified = [DateTimeOffset]::Parse($item.ModTime, [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($modified.Year -lt 1971) { throw (New-AppError 'RemoteTimeInvalid') }
    return [PSCustomObject]@{ ModifiedUtc = $modified.UtcDateTime; Size = [long] $item.Size }
}

function Get-SyncDirection {
    param($Local, $Remote, [string] $BaselineHash)
    if ($null -eq $Local -and $null -eq $Remote) { throw (New-AppError 'NeitherExists') }
    if ($null -ne $Local -and $null -ne $Remote -and $Local.Hash -eq $Remote.Hash) { return 'None' }
    if ($BaselineHash) {
        if ($null -eq $Local -or $null -eq $Remote) { throw (New-AppError 'MissingSinceSync') }
        $localChanged = $Local.Hash -ne $BaselineHash
        $remoteChanged = $Remote.Hash -ne $BaselineHash
        if ($localChanged -and $remoteChanged) { Stop-SyncConflict 'Conflict' }
        if ($remoteChanged) {
            return 'Pull'
        }
        return 'Push'
    }
    if ($null -eq $Local) { return 'Pull' }
    if ($null -eq $Remote) { return 'Push' }
    # WebDAV times have second precision. File size cannot resolve a content conflict.
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $localTime = $Local.ModifiedUtc.ToString('yyyyMMddHHmmss', $culture)
    $remoteTime = $Remote.ModifiedUtc.ToString('yyyyMMddHHmmss', $culture)
    $comparison = [string]::CompareOrdinal($localTime, $remoteTime)
    if ($comparison -gt 0) { return 'Push' }
    if ($comparison -lt 0) { return 'Pull' }
    Stop-SyncConflict 'EqualTimeConflict'
}

function Stop-SyncConflict {
    param([string] $Key)
    $exception = New-AppError $Key
    $exception.Data['KeePassSyncConflict'] = $true
    throw $exception
}

function Show-ConflictDialog {
    param([string] $Message)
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
        $guide.Text = Get-Text 'MergeGuide'
        $guide.Tag = $MergeGuideUrl
        $guide.AutoSize = $true
        $guide.Location = [System.Drawing.Point]::new(16, 319)
        $guide.Add_LinkClicked({
            param($sender, $eventArgs)
            try { Start-Process -FilePath $sender.Tag -ErrorAction Stop }
            catch {
                [void] [System.Windows.Forms.MessageBox]::Show(
                    $sender.FindForm(), (Get-Text 'MergeGuideFailed' @($sender.Tag)),
                    (Get-Text 'MergeGuide'), 'OK', 'Warning'
                )
            }
        })
        $form.Controls.Add($guide)

        $button = [System.Windows.Forms.Button]::new()
        $button.Text = 'OK'
        $button.Location = [System.Drawing.Point]::new(466, 347)
        $button.Size = [System.Drawing.Size]::new(218, 34)
        $button.DialogResult = 'OK'
        $form.Controls.Add($button)
        $form.AcceptButton = $button
        $form.CancelButton = $button
        $null = $form.ShowDialog()
    } finally { $form.Dispose() }
}

function Save-ConflictCopy {
    param([string] $Source, [string] $RemoteHash)
    if (-not $script:desktopDirectory -or -not (Test-Path -LiteralPath $script:desktopDirectory -PathType Container)) {
        throw (New-AppError 'DesktopMissing')
    }
    if (-not $script:comparisonFile) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($LocalDatabase)
        $script:comparisonFile = Join-Path $script:desktopDirectory "$name-MERGE-$([Guid]::NewGuid().ToString('N')).kdbx"
        Write-PendingSession
    }
    $copy = $script:comparisonFile
    $existing = Test-Path -LiteralPath $copy -PathType Leaf
    if ($existing -and (Get-DatabaseState $copy).Hash -eq $RemoteHash) {
        (Get-Item -LiteralPath $copy).IsReadOnly = $true
        return
    }
    $temporary = "$copy.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::Copy($Source, $temporary, $false)
        if ((Get-DatabaseState $temporary).Hash -ne $RemoteHash) { throw (New-AppError 'ConflictCopyFailed') }
        if ($existing) {
            $file = Get-Item -LiteralPath $copy
            # A comparison from the old picker can contain the only copy of local edits.
            if (-not $script:comparisonHash) { Save-DatabaseBackup -Source $copy -Kind local }
            $file.IsReadOnly = $false
            try { [System.IO.File]::Replace($temporary, $copy, [NullString]::Value) }
            finally {
                if (Test-Path -LiteralPath $copy -PathType Leaf) { (Get-Item -LiteralPath $copy).IsReadOnly = $true }
            }
        } else {
            (Get-Item -LiteralPath $temporary).IsReadOnly = $true
            [System.IO.File]::Move($temporary, $copy)
        }
        Write-Log "WebDAV merge copy saved: $copy"
    }
    finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
}

function Assert-DatabaseFile {
    param([string] $Path)
    # Catch empty/truncated files and HTML error pages; decryption stays with KeePassXC.
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $header = New-Object byte[] 8
        if ($stream.Length -lt 12 -or $stream.Read($header, 0, 8) -ne 8 -or
            [BitConverter]::ToString($header) -ne '03-D9-A2-9A-67-FB-4B-B5') {
            throw (New-AppError 'InvalidDatabase' @($Path))
        }
    }
    finally { $stream.Dispose() }
}

function New-DatabaseSnapshot {
    param([string] $Source)
    $snapshot = "$LocalDatabase.snapshot-$([Guid]::NewGuid().ToString('N')).tmp"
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
    [void] [System.IO.Directory]::CreateDirectory($folder)
    if (@(Get-ICloudHistoryFiles).Count -gt 0 -and (Test-Path -LiteralPath $ICloudDatabase -PathType Leaf) -and
        (Get-FileHash -LiteralPath $Source).Hash -eq (Get-FileHash -LiteralPath $ICloudDatabase).Hash) {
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
    } while ((Test-Path -LiteralPath $snapshot) -or (Test-Path -LiteralPath "$snapshot.tmp"))
    $snapshotTemporary = "$snapshot.tmp"
    $latestTemporary = "$ICloudDatabase.copy-$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        # The .tmp suffix exists only while copying. Completed versions end in .kdbx.
        Copy-Item -LiteralPath $Source -Destination $snapshotTemporary
        if ((Get-Item -LiteralPath $snapshotTemporary).Length -eq 0) { throw (New-AppError 'ICloudEmpty') }
        [System.IO.File]::Move($snapshotTemporary, $snapshot)
        Write-Log "iCloud history saved: $snapshot"

        # Both copies use the same snapshot. Replace only after a complete copy.
        Copy-Item -LiteralPath $Source -Destination $latestTemporary
        if (Test-Path -LiteralPath $ICloudDatabase -PathType Leaf) {
            [System.IO.File]::Replace($latestTemporary, $ICloudDatabase, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($latestTemporary, $ICloudDatabase)
        }
        [System.IO.File]::SetLastWriteTimeUtc($ICloudDatabase, $local.LastWriteTimeUtc)
        Write-Log "Latest local iCloud database updated: $ICloudDatabase"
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

function Get-RemoteSnapshot {
    param([string] $Destination)
    $remote = Get-RemoteMetadata
    if ($null -eq $remote) { return $null }
    Invoke-RcloneCopy -Source $RemoteFile -Destination $Destination
    Assert-DatabaseFile $Destination
    $download = Get-DatabaseState $Destination
    $confirmed = Get-RemoteMetadata
    if ($download.Size -ne $remote.Size -or $null -eq $confirmed -or
        $confirmed.Size -ne $remote.Size -or $confirmed.ModifiedUtc -ne $remote.ModifiedUtc) {
        throw (New-AppError 'RemoteChanged')
    }
    [System.IO.File]::SetLastWriteTimeUtc($Destination, $remote.ModifiedUtc)
    $remote | Add-Member -NotePropertyName Hash -NotePropertyValue $download.Hash
    return $remote
}

function Sync-Database {
    param([string] $Snapshot)
    $local = $null
    if ($Snapshot) { $local = Get-DatabaseState $Snapshot }
    $remoteFileSnapshot = "$LocalDatabase.remote-$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $remote = Get-RemoteSnapshot $remoteFileSnapshot
        $direction = $null
        $confirmedMerge = $false
        $hasComparison = $script:comparisonFile -and (Test-Path -LiteralPath $script:comparisonFile)
        if ($hasComparison -and -not (Test-Path -LiteralPath $script:comparisonFile -PathType Leaf)) {
            throw (New-AppError 'ComparisonPathInvalid')
        }
        if ($script:comparisonHash -or $hasComparison) {
            if ($null -eq $local -or $null -eq $remote) { throw (New-AppError 'MissingSinceSync') }
            if (-not (Test-Path -LiteralPath $script:desktopDirectory -PathType Container)) { throw (New-AppError 'DesktopMissing') }
            if ($hasComparison -or $remote.Hash -ne $script:comparisonHash) {
                $direction = 'Conflict'
            } else {
                # Deleting the desktop copy accepts the local result against those exact remote bytes.
                $confirmedMerge = $true
                $direction = if ($local.Hash -eq $remote.Hash) { 'None' } else { 'Push' }
            }
        }
        if (-not $direction) {
            try {
                $direction = Get-SyncDirection $local $remote $script:baselineHash
                if ($direction -ne 'None' -and -not $script:baselineHash -and $script:initialLocalHash -and
                    ($null -eq $local -or $local.Hash -ne $script:initialLocalHash)) {
                    Stop-SyncConflict 'NoBaseline'
                }
            }
            catch {
                if (-not $_.Exception.Data.Contains('KeePassSyncConflict') -or
                    $null -eq $local -or $null -eq $remote) { throw }
                Write-Log $_.Exception.Message
                $direction = 'Conflict'
            }
        }
        if ($direction -eq 'Conflict') {
            try {
                Save-ConflictCopy $remoteFileSnapshot $remote.Hash
                $script:comparisonHash = $remote.Hash
                Write-PendingSession
            }
            catch {
                $_.Exception.Data['KeePassSyncConflict'] = $true
                throw
            }
            return $direction
        }
        Write-Log "Sync decision: $direction"
        switch ($direction) {
            'Pull' {
                Receive-Database -Source $remoteFileSnapshot -ExpectedLocalHash $(if ($local) { $local.Hash })
                $script:baselineHash = $remote.Hash
            }
            'Push' {
                Save-DatabaseBackup -Source $Snapshot -Kind local
                if ($null -ne $remote) { Save-DatabaseBackup -Source $remoteFileSnapshot -Kind server }
                # Detect changes during the download/backup before overwriting the server.
                # shortcut: rclone has no conditional PUT here; use one editing device at a time.
                $latest = Get-RemoteMetadata
                if (($null -eq $latest) -ne ($null -eq $remote) -or
                    ($null -ne $remote -and ($latest.Size -ne $remote.Size -or $latest.ModifiedUtc -ne $remote.ModifiedUtc))) {
                    throw (New-AppError 'RemoteChanged')
                }
                if ($confirmedMerge) {
                    $latest = Get-RemoteSnapshot $remoteFileSnapshot
                    if ($null -eq $latest -or $latest.Hash -ne $remote.Hash) { throw (New-AppError 'RemoteChanged') }
                }
                Invoke-RcloneCopy -Source $Snapshot -Destination $RemoteFile
                $script:baselineHash = $local.Hash
            }
            'None' { $script:baselineHash = $local.Hash }
        }
        $script:comparisonFile = $null
        $script:comparisonHash = $null
        # Commit the baseline before iCloud: a failed backup must not lose conflict detection.
        Write-PendingSession
        return $direction
    }
    finally {
        if (Test-Path -LiteralPath $remoteFileSnapshot) { Remove-Item -LiteralPath $remoteFileSnapshot -Force }
    }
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

function Sync-AllCopies {
    $snapshot = $null
    try {
        if (Test-Path -LiteralPath $LocalDatabase -PathType Leaf) { $snapshot = New-DatabaseSnapshot $LocalDatabase }
        $failures = @()
        $causes = @()
        $syncError = $null
        try {
            $direction = Sync-Database -Snapshot $snapshot
            if ($direction -eq 'Pull') {
                if ($snapshot) { Remove-Item -LiteralPath $snapshot -Force }
                $snapshot = New-DatabaseSnapshot $LocalDatabase
            }
        }
        catch {
            $syncError = $_.Exception
            $failures += $_.Exception.Message
            $causes += $_.Exception
        }
        # Even with WebDAV offline/conflicted, keep a backup of the frozen local version.
        if ($snapshot -and $ICloudDatabase) {
            try { Copy-ToICloud -Source $snapshot }
            catch { $failures += $_.Exception.Message; $causes += $_.Exception }
        }
        if ($failures.Count -gt 0) {
            $failure = [System.InvalidOperationException]::new(($failures -join "`r`n"))
            $failure.Data['Causes'] = $causes
            if ($null -ne $syncError -and $syncError.Data.Contains('KeePassSyncConflict')) {
                $failure.Data['KeePassSyncConflict'] = $true
            }
            throw $failure
        }
        if ($direction -eq 'Conflict') { return $direction }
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
    if ($RemoteFile -notmatch '^[A-Za-z0-9_][A-Za-z0-9_. -]*:.+\.kdbx$' -or $RemoteFile -match '^[A-Za-z]:') {
        throw (New-AppError 'RemotePathInvalid')
    }
    $script:RcloneExe = (Get-Command -Name $RcloneExe -CommandType Application -ErrorAction Stop).Source
    if ($RcloneConfig) {
        $script:RcloneConfig = Get-LocalPath $RcloneConfig
        if (-not (Test-Path -LiteralPath $RcloneConfig -PathType Leaf)) {
            throw (New-AppError 'ConfigMissing' @($RcloneConfig))
        }
    }
    if ($RclonePasswordFile) {
        if (-not $RcloneConfig) {
            throw (New-AppError 'PasswordConfigRequired')
        }
        $script:RclonePasswordFile = Get-LocalPath $RclonePasswordFile
        $password = Import-Clixml -LiteralPath $RclonePasswordFile
        if ($password -isnot [System.Security.SecureString]) {
            throw (New-AppError 'PasswordFileInvalid')
        }
        if ($script:configPassword -is [System.Security.SecureString]) { $script:configPassword.Dispose() }
        $script:configPassword = $password
    }
}

function Invoke-SessionSync {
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
            # The real Windows Desktop can be redirected to a network share.
            $comparisonPath = [System.IO.Path]::GetFullPath([string] $pending.ComparisonFile)
            if (-not $script:desktopDirectory) { throw (New-AppError 'DesktopMissing') }
            $desktopPath = [System.IO.Path]::GetFullPath($script:desktopDirectory).TrimEnd([char[]] @('\', '/'))
            $vaultName = [regex]::Escape([System.IO.Path]::GetFileNameWithoutExtension($LocalDatabase))
            $copyName = [System.IO.Path]::GetFileName($comparisonPath)
            if ($comparisonPath.Contains('"') -or [System.IO.Path]::GetDirectoryName($comparisonPath) -ne $desktopPath -or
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
        if (Test-Path -LiteralPath $LocalDatabase -PathType Leaf) {
            $snapshot = New-DatabaseSnapshot $LocalDatabase
            try { $script:initialLocalHash = (Get-DatabaseState $snapshot).Hash }
            finally { Remove-Item -LiteralPath $snapshot -Force }
        }
    }
    [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LocalDatabase))
    Write-PendingSession
    Initialize-Sync
    Sync-AllCopies
}

function Open-KeePassAndWait {
    # Wait for the process to exit, rather than watching only its visible window.
    # KeePassXC must quit completely. Minimizing to its tray icon does not count.
    Assert-KeePassClosed
    Write-Log "Opening local database: $LocalDatabase"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $KeePassExe
    $startInfo.ArgumentList.Add($LocalDatabase)
    if ($script:comparisonFile -and (Test-Path -LiteralPath $script:comparisonFile -PathType Leaf)) {
        Assert-DatabaseFile $script:comparisonFile
        $startInfo.ArgumentList.Add($script:comparisonFile)
    }
    $startInfo.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        Write-Log "Waiting for KeePassXC (PID $($process.Id)) to exit completely."
        $process.WaitForExit()
        Write-Log "KeePassXC exited with code $($process.ExitCode)."
        if ($process.ExitCode -ne 0) {
            throw (New-AppError 'KeePassExitFailed' @($process.ExitCode))
        }
    }
    finally { $process.Dispose() }
    Assert-KeePassClosed
}

function Invoke-KeePassSession {
    # 1. Sync before opening. Offer the local offline copy only when this attempt fails.
    $startResult = $null
    try { $startResult = Invoke-SessionSync }
    catch {
        $message = $_.Exception.Message
        Write-Log "Start sync failed: $message"
        if ($script:comparisonFile) {
            throw (New-AppError 'ComparisonRefreshFailed' @((Get-UserError $_.Exception), $script:comparisonFile))
        }
        if ($RetryUpload -or $_.Exception.Data.Contains('KeePassSyncConflict')) { throw }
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
    if ($RetryUpload) {
        if ($startResult -eq 'Conflict') {
            Write-Log (Get-Text 'ComparisonPending' @($script:comparisonFile))
            return 2
        }
        return 0
    }
    # Never overwrite an existing marker belonging to different sync targets.
    if (-not (Test-Path -LiteralPath $pendingFile)) {
        Write-PendingSession
    }
    # 2. Let the user edit the local database while the wrapper waits for KeePassXC to exit.
    if ($script:comparisonFile -and (Test-Path -LiteralPath $script:comparisonFile -PathType Leaf)) {
        Show-ConflictDialog (Get-Text 'ComparisonNotice' @($LocalDatabase, $script:comparisonFile))
    }
    Open-KeePassAndWait
    # 3. Refresh an unresolved merge after exit, or resume normal sync.
    try {
        if ((Invoke-SessionSync) -eq 'Conflict') {
            Write-Log (Get-Text 'ComparisonPending' @($script:comparisonFile))
            return 2
        }
    }
    catch {
        $failure = New-AppError 'ExitSyncFailed' @($_.Exception)
        Write-Log "Exit sync failed: $($failure.Message)"
        if (Show-Failure -Message (Get-UserError $failure)) { return 2 }
        return 1
    }
    return 0
}

if ($MyInvocation.InvocationName -eq '.') { return }

$mutex = $null
$ownsMutex = $false
$exitCode = 0
$script:configPassword = $null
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
    if ($SkipCertificateCheck) { Write-Warning (Get-Text 'UnsafeTLS') }

    # A second session could overwrite local edits: allow only one wrapper across the host.
    $mutex = [System.Threading.Mutex]::new($false, 'Global\KeePassXC-Rclone-Wrapper')
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw (New-AppError 'WrapperRunning') }

    $LocalDatabase = Get-LocalPath $LocalDatabase
    $KeePassExe = Get-LocalPath $KeePassExe
    if (-not (Test-Path -LiteralPath $KeePassExe -PathType Leaf)) {
        throw (New-AppError 'KeePassMissing' @($KeePassExe))
    }
    Assert-KeePassClosed
    $pendingFile = "$LocalDatabase.pending-upload.json"
    $exitCode = Invoke-KeePassSession
}
catch {
    $message = $_.Exception.Message
    try { Write-Log "ERROR: $message" }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }
    Write-Warning (Get-UserError $_.Exception)
    $exitCode = if (Show-Failure -Message (Get-UserError $_.Exception)) { 2 } else { 1 }
}
finally {
    # Release the optional password and mutex even after a failure.
    try { Write-Log "Wrapper finished (exit $exitCode)." }
    catch { Write-Warning (Get-Text 'LogFailed' @($_.Exception.Message)) }
    if ($script:configPassword -is [System.Security.SecureString]) { $script:configPassword.Dispose() }
    if ($PauseOnExit) {
        try { $null = Read-Host (Get-Text 'PausePrompt' @($exitCode)) }
        catch { Write-Warning (Get-Text 'PauseFailed') }
    }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
}
exit $exitCode
