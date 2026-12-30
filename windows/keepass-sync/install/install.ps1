#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$PSNativeCommandArgumentPassing = 'Standard'
$directory = Split-Path -Parent $PSScriptRoot
. (Join-Path $directory 'scripts/helper.ps1')
. (Join-Path $PSScriptRoot 'helper.ps1')

function Read-KeePassSetup {
    param([System.Collections.IDictionary] $Settings, [string] $Directory)
    $vaultExe = Get-Command KeePassXC.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $defaultExe = Resolve-ConfigPath $Settings.KeePassExe $Directory
    if ($vaultExe) { $defaultExe = $vaultExe.Source }
    $Settings.KeePassExe = Read-SetupPath 'Path to KeePassXC.exe' $defaultExe
    if (-not $Settings.KeePassExe -or -not (Test-Path -LiteralPath $Settings.KeePassExe -PathType Leaf)) {
        throw 'Choose your installed KeePassXC.exe.'
    }
    $Settings.LocalDatabase = Read-SetupPath 'Local .kdbx working file' (Resolve-ConfigPath $Settings.LocalDatabase $Directory)
    $Settings.ICloudDatabase = Read-SetupPath 'Optional iCloud .kdbx backup file (- disables it)' (Resolve-ConfigPath $Settings.ICloudDatabase $Directory)
    if ($Settings.ICloudDatabase -and -not (Test-Path -LiteralPath (Split-Path -LiteralPath $Settings.ICloudDatabase) -PathType Container)) {
        throw ('Create the iCloud folder first: {0}' -f $Settings.ICloudDatabase)
    }
    $Settings.RemoteFile = Read-SetupValue 'Remote database, e.g. webdav:/keepass/vault.kdbx' $Settings.RemoteFile
    $Settings.SkipCertificateCheck = Confirm-Setup 'Skip WebDAV certificate validation?' $Settings.SkipCertificateCheck
}

function Test-KeePassConnection {
    param([System.Collections.IDictionary] $Settings)
    $previous = $env:RCLONE_CONFIG_PASS
    $password = $null
    $temp = Join-Path ([IO.Path]::GetTempPath()) "kee-pass-setup-$([guid]::NewGuid().ToString('N')).kdbx"
    try {
        if ($Settings.RclonePasswordFile) {
            $password = Import-Clixml -LiteralPath $Settings.RclonePasswordFile
            if ($password -isnot [securestring]) { throw 'The rclone password file must contain a Windows DPAPI SecureString.' }
            $env:RCLONE_CONFIG_PASS = [pscredential]::new('rclone', $password).GetNetworkCredential().Password
        }
        $remote = $Settings.RemoteFile.Split(':', 2)[0] + ':'
        Invoke-SetupRclone $Settings @('lsd', $remote) | Out-Host
        $data = Invoke-SetupRclone $Settings @('lsjson', $Settings.RemoteFile, '--stat') -AllowMissing
        $localExists = Test-Path -LiteralPath $Settings.LocalDatabase -PathType Leaf
        if ($data -and ($item = $data | ConvertFrom-Json)) {
            if ($item.IsDir -or $item.Size -lt 12) { throw ('The database could not be read as a complete KDBX file: {0}' -f $Settings.RemoteFile) }
            Invoke-SetupRclone $Settings @('copyto', $Settings.RemoteFile, $temp) | Out-Null
            if ((Get-Item -LiteralPath $temp).Length -ne $item.Size) { throw ('The database could not be read as a complete KDBX file: {0}' -f $Settings.RemoteFile) }
        } elseif (-not $localExists) {
            throw 'The database is missing both locally and on WebDAV. Choose a test database on either side first.'
        }
        foreach ($file in @($Settings.LocalDatabase, $temp)) {
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
            $header = @(Get-Content -LiteralPath $file -AsByteStream -TotalCount 12)
            if ($header.Count -lt 12 -or [Convert]::ToHexString([byte[]] $header[0..7]) -ne '03D9A29A67FB4BB5') {
                throw ('The database could not be read as a complete KDBX file: {0}' -f $file)
            }
        }
    } finally {
        $env:RCLONE_CONFIG_PASS = $previous
        if ($password -is [securestring]) { $password.Dispose() }
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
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
    $runtimeLanguage = (Read-SetupValue 'KeePass Sync notification language (en/de)' $settings.Language).ToLowerInvariant()
    if ($runtimeLanguage -notin 'en', 'de') { throw 'Choose en or de for KeePass Sync notifications.' }
    $settings.Language = 'en'
    $settings['RcloneExe'] = Initialize-SetupRclone -ConfiguredPath $settings['RcloneExe']
    $default = Resolve-ConfigPath $settings['RcloneConfig'] $directory
    if (-not $default) { $default = Join-Path $directory 'rclone.conf' }
    $settings['RcloneConfig'] = Read-SetupPath 'Location of rclone.conf' $default
    if (-not $settings.RcloneConfig) { throw 'Setup cancelled.' }
    $configExists = Test-Path -LiteralPath $settings.RcloneConfig -PathType Leaf
    if (-not $configExists -or (Confirm-Setup 'Open rclone config to review or edit the remote?')) {
        [void] [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $settings.RcloneConfig))
        Write-Host 'In rclone config, create a WebDAV remote and note its name. Enter the server URL and credentials in rclone. Quit rclone config when done.'
        $null = Read-Host 'Press Enter to start rclone config'
        & $settings.RcloneExe config --config $settings.RcloneConfig
        if ($LASTEXITCODE -ne 0) { throw ('{0} failed with exit code {1}. See the output above.' -f 'rclone config', $LASTEXITCODE) }
    }
    if (-not (Test-Path -LiteralPath $settings.RcloneConfig -PathType Leaf)) { throw 'The rclone config file was not created or could not be found.' }

    $settings['RclonePasswordFile'] = Read-SetupPath 'Optional DPAPI password file for an encrypted rclone config' (Resolve-ConfigPath $settings['RclonePasswordFile'] $directory)
    Read-KeePassSetup $settings $directory

    # Keep relative settings anchored to the real config directory.
    $staged = Join-Path $directory "config.setup-$([guid]::NewGuid().ToString('N')).json"
    try {
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        Write-Host 'Checking the settings and WebDAV connection.'
        Invoke-SetupScript $launcher @('-Config', $staged, '-ValidateOnly')
        Test-KeePassConnection $settings

        $settings.Language = $runtimeLanguage
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        Save-SetupConfig $staged $config
    } finally {
        if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
    }

    Enable-ProjectScriptExecution
    if (Confirm-Setup 'Register KeePass Sync for .kdbx files?' $true) {
        Write-Host 'The next step registers KeePass Sync for .kdbx files for this Windows user and creates a launcher shortcut in the project folder. Choose your default app in Windows Settings.'
        $null = Read-Host 'Press Enter to register KeePass Sync'
        Invoke-SetupScript (Join-Path $PSScriptRoot 'register.ps1') @('-Config', $config)
        Write-Host 'In Windows Settings > Apps > Default apps, search for .kdbx and choose KeePass Sync.'
        $null = Read-Host 'Press Enter to open Windows Default apps settings'
        try { Start-Process 'ms-settings:defaultapps' }
        catch { Write-Verbose $_.Exception.Message }
    }
    Write-Host ('Setup complete. Start the project with {0}.' -f $launcher)
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
