#Requires -Version 7.4


function Enable-ProjectScriptExecution {
    $machinePolicy = Get-ExecutionPolicy -Scope MachinePolicy
    $userPolicy = Get-ExecutionPolicy -Scope UserPolicy
    if ($machinePolicy -ne 'Undefined' -or $userPolicy -ne 'Undefined') { return }

    # Ignore the temporary policy of the installer process.
    $policy = Get-ExecutionPolicy -Scope CurrentUser
    if ($policy -eq 'Undefined') { $policy = Get-ExecutionPolicy -Scope LocalMachine }
    if ($policy -notin @('Restricted', 'Undefined')) { return }
    if (-not (Confirm-Setup 'Allow local scripts and signed downloads for this Windows account by setting RemoteSigned?' $true)) { return }
    try {
        Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
    } catch {
        Write-Warning 'Could not change your account''s execution policy. The installer continues with its temporary process policy.'
    }
}

function Save-SetupConfig {
    param([string] $Staged, [string] $Config)
    if (Test-Path -LiteralPath $Config -PathType Leaf) {
        $previous = "$Config.$([guid]::NewGuid().ToString('N')).bak"
        [IO.File]::Replace($Staged, $Config, $previous)
        Write-Host ('Previous settings saved to {0}.' -f $previous)
    } else {
        [IO.File]::Move($Staged, $Config)
    }
    Write-Host ('Settings saved to {0}.' -f $Config)
}

function Read-SetupValue {
    param([string] $Label, [string] $Default = '')
    $prompt = $Label
    if ($Default) { $prompt += " [$Default]" }
    $value = (Read-Host $prompt).Trim()
    if ($value) { return $value }
    return $Default
}

function Confirm-Setup {
    param([string] $Label, [bool] $Default = $false)
    $hint = 'y/N'
    if ($Default) { $hint = 'Y/n' }
    $answer = (Read-Host "$Label ($hint)").Trim()
    if (-not $answer) { return $Default }
    return $answer -match '^(y|yes|j|ja)$'
}

function Read-SetupPath {
    param([string] $Label, [string] $Default = '', [switch] $Folder)
    $value = Read-SetupValue "$Label (? opens a picker, - clears the path)" $Default
    if (-not $value -or $value -eq '-') { return '' }
    if ($value -eq '?') {
        Add-Type -AssemblyName System.Windows.Forms
        if ($Folder) {
            $dialog = [Windows.Forms.FolderBrowserDialog]::new()
            $dialog.Description = $Label
        } else {
            $dialog = [Windows.Forms.SaveFileDialog]::new()
            $dialog.Title = $Label
            $dialog.OverwritePrompt = $false
            $dialog.CheckPathExists = $true
        }
        try {
            if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'Setup cancelled.' }
            if ($Folder) { $value = $dialog.SelectedPath } else { $value = $dialog.FileName }
        } finally { $dialog.Dispose() }
    }
    $value = [Environment]::ExpandEnvironmentVariables($value.Trim('"'))
    if ($value -match '[<>"|\x00-\x1f]' -or -not [IO.Path]::IsPathFullyQualified($value)) {
        throw ('Enter an absolute Windows path: {0}' -f $value)
    }
    return [IO.Path]::GetFullPath($value)
}

function Find-SetupRclone {
    $packageDirectory = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    $paths = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\rclone.exe')
        (Join-Path $env:ProgramFiles 'WinGet\Links\rclone.exe')
        (Get-Command rclone.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    )
    $paths += @(Get-ChildItem -LiteralPath $packageDirectory -Directory -Filter 'Rclone.Rclone_*' -ErrorAction SilentlyContinue |
        Get-ChildItem -Recurse -File -Filter rclone.exe | Sort-Object LastWriteTime -Descending |
        Select-Object -ExpandProperty FullName)
    foreach ($path in $paths) {
        if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return $path }
    }
}

function Initialize-SetupRclone {
    param([string] $ConfiguredPath)

    $script:wingetInstallRclone = @(
        'install', '--id', 'Rclone.Rclone', '--exact', '--source', 'winget',
        '--accept-package-agreements', '--accept-source-agreements'
    )
    $rclone = if ([IO.Path]::IsPathFullyQualified($ConfiguredPath) -and
        (Test-Path -LiteralPath $ConfiguredPath -PathType Leaf)) {
        $ConfiguredPath
    } else {
        Find-SetupRclone
    }
    if (-not $rclone) {
        $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
        if (-not $winget) { throw 'WinGet is missing. Install or update Microsoft App Installer, then retry.' }
        Write-Host 'Rclone is missing. The following WinGet command will install it:'
        Write-Host "winget $($script:wingetInstallRclone -join ' ')"
        $null = Read-Host 'Press Enter to continue'
        & $winget.Source @script:wingetInstallRclone | Out-Host
        if ($LASTEXITCODE -ne 0) { throw ('{0} failed with exit code {1}. See the output above.' -f 'winget', $LASTEXITCODE) }
        $rclone = Find-SetupRclone
    }
    if (-not $rclone) { $rclone = Read-SetupPath 'Path to rclone.exe' }
    if (-not $rclone -or -not (Test-Path -LiteralPath $rclone -PathType Leaf)) { throw 'rclone.exe could not be found.' }
    $rclone = [IO.Path]::GetFullPath($rclone)
    & $rclone version | Out-Host
    if ($LASTEXITCODE -ne 0) { throw ('{0} failed with exit code {1}. See the output above.' -f 'rclone version', $LASTEXITCODE) }
    Write-Host ('Using rclone at {0}' -f $rclone)
    return $rclone
}

function Test-SetupBackupServer {
    param($Settings)
    $options = @('--config', $Settings.RcloneConfig, '--ask-password=false', '--contimeout', '15s', '--timeout', '60s', '--retries', '1')
    if ($Settings.Insecure) { $options += '--no-check-certificate' }
    & $Settings.RcloneExe lsd 'backup:' @options | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} failed with exit code {1}. See the output above.' -f 'rclone lsd', $LASTEXITCODE)
    }
}

function Initialize-SetupMarkers {
    param($Settings)
    $newMarkers = foreach ($source in $Settings.Sources) {
        $directory = Resolve-BackupSource $Settings.Device $source -AllowMissingMarker
        $path = Join-Path $directory $markerName
        $expected = "$($Settings.Device)/$($source.Name)"
        if (-not (Test-Path -LiteralPath $path)) { @{ Path = $path; Value = $expected } }
    }
    if ($newMarkers) {
        $newMarkers | ForEach-Object { Write-Host $_.Path }
        if (-not (Confirm-Setup 'Create missing source markers at the paths above?' $true)) { throw 'Setup cancelled.' }
        foreach ($marker in $newMarkers) {
            # Refuse to overwrite a marker created by another setup.
            $stream = [IO.File]::Open($marker.Path, 'CreateNew', 'Write', 'None')
            try { $stream.Write([Text.Encoding]::UTF8.GetBytes($marker.Value)) }
            finally { $stream.Dispose() }
        }
    }
}

function Invoke-SetupScript {
    param([string] $Path, [string[]] $Arguments)
    & (Join-Path $PSHOME 'pwsh.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File $Path @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw ('{0} failed with exit code {1}. See the output above.' -f [IO.Path]::GetFileName($Path), $LASTEXITCODE) }
}

function Register-BackupSchedule {
    param([string] $Launcher, [string] $Config, [string] $Device, [ValidateRange(1, 24)][int] $IntervalHours)
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $name = "Homeserver Backup - $Device - $($identity.User.Value)"
        $parameters = @('-NoLogo', '-NoProfile', '-NonInteractive', '-STA', '-WindowStyle', 'Hidden',
            '-ExecutionPolicy', 'RemoteSigned', '-File', $Launcher, '-Config', $Config)
        $arguments = ($parameters | ForEach-Object { ConvertTo-WindowsArgument $_ }) -join ' '
        $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'pwsh.exe') -Argument $arguments
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours($IntervalHours) -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
        $options = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $options -Principal $principal -Force | Out-Null
        return $name
    } finally { $identity.Dispose() }
}
