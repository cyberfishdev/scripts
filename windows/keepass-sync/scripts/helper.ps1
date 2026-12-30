#Requires -Version 7.4
Set-StrictMode -Version Latest

[Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
$script:messages = @{}
$script:englishMessages = @{}

. (Join-Path $PSScriptRoot 'webdav.ps1')

function Import-Language {
    param([ValidateSet('de', 'en')][string] $Language = 'en')
    $directory = Join-Path $PSScriptRoot 'languages'
    foreach ($code in @('en', $Language) | Select-Object -Unique) {
        $messages = @{}
        $path = Join-Path $directory "$code.ini"
        foreach ($line in [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8)) {
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
            $parts = $line.Split([char[]] @('='), 2)
            if ($parts.Count -ne 2 -or $messages.ContainsKey($parts[0])) { throw "Invalid language file: $path" }
            $messages[$parts[0]] = $parts[1]
        }
        if ($code -eq 'en') { $script:englishMessages = $messages }
        $script:messages = $messages
    }
}

function Get-Text {
    param([string] $Key, [object[]] $Values = @(), [switch] $English)
    $table = $script:messages
    if ($English) { $table = $script:englishMessages }
    if (-not $table.ContainsKey($Key)) { return $Key }
    return ($table[$Key].Replace('\n', "`r`n") -f $Values)
}

function New-AppError {
    param([string] $Key, [object[]] $Values = @())
    $englishValues = @($Values | ForEach-Object {
        if ($_ -is [Exception]) { $_.Message } else { $_ }
    })
    $exception = [InvalidOperationException]::new((Get-Text $Key $englishValues -English))
    $exception.Data['MessageKey'] = $Key
    $exception.Data['MessageValues'] = $Values
    return $exception
}

function Get-UserError {
    param([Exception] $Exception)
    if ($Exception.Data.Contains('Causes')) {
        return (@($Exception.Data['Causes'] | ForEach-Object { Get-UserError $_ }) -join "`r`n")
    }
    if ($Exception.Data.Contains('MessageKey')) {
        $values = @($Exception.Data['MessageValues'] | ForEach-Object {
            if ($_ -is [Exception]) { Get-UserError $_ } else { $_ }
        })
        return Get-Text $Exception.Data['MessageKey'] $values
    }
    return $Exception.Message
}

function Read-JsonConfig {
    param([string] $Path)
    $file = Get-Item -LiteralPath $Path
    if ($file.PSIsContainer) { throw 'Expected a JSON configuration file.' }
    $settings = Get-Content -LiteralPath $file.FullName -Encoding UTF8 -Raw | ConvertFrom-Json
    if ($null -eq $settings -or $settings -isnot [PSCustomObject]) { throw 'Configuration must be one JSON object.' }
    return @{ Settings = $settings; Directory = $file.DirectoryName; File = $file.FullName }
}

function Get-ConfigValue {
    param($Settings, [string] $Name, $Default = $null)
    $property = $Settings.PSObject.Properties[$Name]
    if ($null -eq $property) { return ,$Default }
    return ,$property.Value
}

function Get-ConfigFlag {
    param($Settings, [string] $Name, [bool] $Default = $false)
    $value = Get-ConfigValue $Settings $Name $Default
    if ($value -isnot [bool]) { throw (New-AppError 'ConfigBoolean' @($Name)) }
    return $value
}

function Resolve-ConfigPath {
    param([string] $Path, [string] $Directory, [switch] $Executable)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $path = [Environment]::ExpandEnvironmentVariables($Path)
    if ($Executable -and $path -notmatch '[\\/:]') { return $path }
    if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $Directory $path }
    return [IO.Path]::GetFullPath($path)
}

function Find-KeePassExe([string] $ConfiguredPath) {
    foreach ($path in @(
        $ConfiguredPath
        if ($env:ProgramW6432) { "$env:ProgramW6432\KeePassXC\KeePassXC.exe" }
        "$env:ProgramFiles\KeePassXC\KeePassXC.exe"
        "$env:LOCALAPPDATA\Programs\KeePassXC\KeePassXC.exe"
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\KeePassXC.exe"
    )) {
        if ([IO.Path]::GetFileName($path) -eq 'KeePassXC.exe' -and [IO.File]::Exists($path)) { return $path }
    }
}

function ConvertTo-WindowsArgument {
    param([AllowEmptyString()][string] $Value)
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Start-ScriptProcess {
    param([string] $Script, [string[]] $Arguments, [bool] $Visible)
    $hostPath = Join-Path $PSHOME 'pwsh.exe'
    $allArguments = @('-NoLogo', '-NoProfile', '-STA', '-ExecutionPolicy', 'RemoteSigned')
    if (-not $Visible) { $allArguments += '-NonInteractive' }
    $allArguments += @('-File', $Script) + $Arguments
    $quoted = ($allArguments | ForEach-Object { ConvertTo-WindowsArgument $_ }) -join ' '
    $style = 'Hidden'
    if ($Visible) { $style = 'Normal' }
    $process = Start-Process -FilePath $hostPath -ArgumentList $quoted -WindowStyle $style -PassThru -Wait
    try { return $process.ExitCode }
    finally { $process.Dispose() }
}

function Show-LauncherFailure {
    param([Exception] $Exception)
    $message = Get-UserError $Exception
    Write-Warning $message
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void] [Windows.Forms.MessageBox]::Show($message, 'Launcher', 'OK', 'Error')
    }
    catch { Write-Warning 'Could not show the launcher error dialog.' }
}

function Get-SyncParameters($Data) {
    $settings = $Data.Settings
    $defaults = @{
        KeePassExe = "$env:ProgramFiles\KeePassXC\KeePassXC.exe"
        ICloudDatabase = ''
        RcloneExe = 'rclone.exe'; RcloneConfig = ''; RclonePasswordFile = ''
        BackupDirectory = "$env:LOCALAPPDATA\KeePassSync\Backups"
        LogFile = "$env:LOCALAPPDATA\KeePassSync\wrapper.log"
    }
    $ranges = @{
        Retries = @(3, 10); ConnectTimeoutSeconds = @(15, 3600); TransferTimeoutSeconds = @(60, 3600)
        BackupKeep = @(10, 1000); ICloudHistoryKeep = @(10, 1000)
    }
    $allowed = @('RemoteFile', 'LocalDatabase', 'MergeGuideUrl', 'Language', 'ShowConsole', 'CredentialFile', 'SkipCertificateCheck') +
        @($defaults.Keys) + @($ranges.Keys)
    foreach ($name in $settings.PSObject.Properties.Name) {
        if ($name -notin $allowed) { throw (New-AppError 'ConfigUnknown' @($name)) }
    }
    if (Get-ConfigFlag $settings 'SkipCertificateCheck') { throw (New-AppError 'LegacyTLS') }
    $parameters = @{}
    foreach ($name in @('RemoteFile', 'LocalDatabase')) {
        $value = Get-ConfigValue $settings $name ''
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            throw (New-AppError 'ConfigString' @($name))
        }
        $parameters[$name] = $value
    }
    Assert-RemoteFile $parameters.RemoteFile
    $guideUrl = Get-ConfigValue $settings 'MergeGuideUrl' 'https://support.keepassium.com/de/kb/database-merge/'
    $parsedGuideUrl = $null
    if ($guideUrl -isnot [string] -or
        -not [uri]::TryCreate($guideUrl, [UriKind]::Absolute, [ref] $parsedGuideUrl) -or
        $parsedGuideUrl.Scheme -ne 'https' -or $parsedGuideUrl.Host -ne 'support.keepassium.com') {
        throw (New-AppError 'ConfigString' @('MergeGuideUrl'))
    }
    $parameters.MergeGuideUrl = $guideUrl
    $parameters.LocalDatabase = Resolve-ConfigPath $parameters.LocalDatabase $Data.Directory
    foreach ($name in $defaults.Keys) {
        $value = Get-ConfigValue $settings $name $defaults[$name]
        if ($value -isnot [string]) { throw (New-AppError 'ConfigString' @($name)) }
        $parameters[$name] = Resolve-ConfigPath $value $Data.Directory -Executable:($name -eq 'RcloneExe')
    }
    foreach ($name in @('LocalDatabase', 'ICloudDatabase')) {
        if ($parameters[$name] -and [IO.Path]::GetExtension($parameters[$name]) -ne '.kdbx') {
            throw (New-AppError 'ExpectedKdbx' @($parameters[$name]))
        }
    }
    if ($parameters.ICloudDatabase -and $parameters.ICloudDatabase -eq $parameters.LocalDatabase) {
        throw (New-AppError 'PathsEqual')
    }
    foreach ($name in $ranges.Keys) {
        $value = Get-ConfigValue $settings $name $ranges[$name][0]
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt $ranges[$name][1]) {
            throw (New-AppError 'ConfigNumber' @($name, $ranges[$name][1]))
        }
        $parameters[$name] = $value
    }
    $parameters.Language = Get-ConfigValue $settings 'Language' 'en'
    if ([IO.Path]::GetFileName($parameters.KeePassExe) -ne 'KeePassXC.exe') { throw (New-AppError 'KeePassMissing' @($parameters.KeePassExe)) }
    $resolvedExe = Find-KeePassExe $parameters.KeePassExe
    if ($resolvedExe) { $parameters.KeePassExe = $resolvedExe }
    if ([IO.Path]::GetExtension($parameters.LogFile) -ne '.log') { throw (New-AppError 'ConfigString' @('LogFile')) }
    $null = Get-ConfigFlag $settings 'ShowConsole'
    return $parameters
}

Import-Language 'en'
