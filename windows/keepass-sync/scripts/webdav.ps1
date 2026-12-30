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

function Find-RcloneExe([string] $ConfiguredPath) {
    foreach ($path in @(
        $ConfiguredPath
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\rclone.exe"
        "$env:ProgramFiles\WinGet\Links\rclone.exe"
        "$env:ProgramFiles\rclone\rclone.exe"
        (Get-Command rclone.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    )) {
        if ($path -and [IO.Path]::IsPathFullyQualified($path) -and [IO.Path]::GetFileName($path) -eq 'rclone.exe' -and [IO.File]::Exists($path)) { return $path }
    }
    foreach ($base in $env:LOCALAPPDATA, $env:ProgramFiles) {
        $exe = Get-ChildItem -Path "$base\Microsoft\WinGet\Packages\Rclone.Rclone_*\*\rclone.exe","$base\WinGet\Packages\Rclone.Rclone_*\*\rclone.exe" -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
}

function Assert-RemoteFile([string] $RemoteFile) {
    # Require a named remote and an exact file path. Exclude drive letters and URLs.
    if ($RemoteFile -notmatch '^\w[\w. -]+:(?!//)(?:/|/?[^/\\\x00-\x1f]+(?:/[^/\\\x00-\x1f]+)*)\z' -or
        $RemoteFile -match '[:/]\.{1,2}(/|$)') {
        throw (New-AppError 'RemotePathInvalid')
    }
}

function New-RcloneRemote {
    param($Settings)
    Assert-RemoteFile $Settings.RemoteFile
    $exe = Find-RcloneExe $Settings.RcloneExe
    if (-not $exe) { throw (New-AppError 'RcloneMissing') }
    $remote = @{
        Exe = $exe
        File = $Settings.RemoteFile
        Environment = @{}
        Options = @('--ask-password=false', '--stats=0', '--log-level=ERROR',
            '--contimeout', "$($Settings.ConnectTimeoutSeconds)s", '--timeout', "$($Settings.TransferTimeoutSeconds)s",
            '--retries', "$($Settings.Retries)")
    }
    if ($Settings.SkipCertificateCheck) { $remote.Options += '--no-check-certificate' }
    if ($Settings.RcloneConfig) {
        if (-not [IO.File]::Exists($Settings.RcloneConfig)) { throw (New-AppError 'ConfigMissing' @($Settings.RcloneConfig)) }
        $remote.Options += @('--config', $Settings.RcloneConfig)
    }
    if ($Settings.RclonePasswordFile) {
        $secret = Import-Clixml -LiteralPath $Settings.RclonePasswordFile
        if ($secret -isnot [securestring]) { throw (New-AppError 'PasswordFileInvalid') }
        $remote.Environment.RCLONE_CONFIG_PASS = [pscredential]::new('rclone', $secret).GetNetworkCredential().Password
    }
    return $remote
}

function Invoke-Rclone {
    param($Remote, [string[]] $Arguments, [switch] $AllowMissing,
          [ValidateRange(1,3600)][int] $TimeoutSeconds = 180)
    $info = [Diagnostics.ProcessStartInfo]::new($Remote.Exe)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in ($Arguments + $Remote.Options)) { $info.ArgumentList.Add($arg) }
    foreach ($key in $Remote.Environment.Keys) { $info.Environment[$key] = $Remote.Environment[$key] }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        # Drain stderr, but never forward raw server responses or credentials to a log.
        $errors = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            if (-not $process.HasExited) { $process.Kill($true) }
            [void] $process.WaitForExit(5000)
            throw (New-AppError 'RcloneTimeout' @($Arguments[0], $TimeoutSeconds))
        }
        if ($AllowMissing -and $process.ExitCode -in 3, 4) { return $null }
        if ($process.ExitCode) { throw (New-AppError 'RcloneFailed' @($Arguments[0], $process.ExitCode)) }
        if (-not $output.Wait(5000)) { throw (New-AppError 'RcloneTimeout' @($Arguments[0], $TimeoutSeconds)) }
        return $output.Result
    } finally { $process.Dispose() }
}

function Receive-RcloneFile($Remote, [string] $Destination) {
    $json = Invoke-Rclone $Remote @('lsjson', $Remote.File, '--stat') -AllowMissing
    if ($null -eq $json) { return $null }
    $item = $json | ConvertFrom-Json
    if ($item.IsDir -or $item.Size -lt 12) { throw (New-AppError 'RemoteInvalid') }
    $null = Invoke-Rclone $Remote @('copyto', $Remote.File, $Destination, '--ignore-times')
    Assert-DatabaseFile $Destination
    if ([IO.FileInfo]::new($Destination).Length -ne $item.Size) { throw (New-AppError 'RemoteChanged') }
    return Get-FileHash -LiteralPath $Destination -Algorithm SHA256
}
