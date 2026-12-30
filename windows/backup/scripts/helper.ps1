#Requires -Version 7.4
Set-StrictMode -Version Latest

[Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
$script:messages = @{}
$script:englishMessages = @{}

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
    $settings = Get-Content -LiteralPath $file.FullName -Encoding UTF8 -Raw | ConvertFrom-Json -NoEnumerate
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

function ConvertTo-WindowsArgument {
    param([AllowEmptyString()][string] $Value)
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Start-ScriptProcess {
    param([string] $Script, [string[]] $Arguments, [bool] $Visible)
    $hostPath = Join-Path $PSHOME 'pwsh.exe'
    $allArguments = @('-NoLogo', '-NoProfile', '-STA')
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

$markerName = '.homeserver-backup-source'

function Test-BackupName($Name) {
    return $Name -is [string] -and $Name -cmatch '\A[a-z0-9][a-z0-9_-]{0,62}\z'
}

function Test-SourceHasFiles([string]$Path) {
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Path)
    while ($pending.Count -gt 0) {
        foreach ($entry in Get-ChildItem -LiteralPath ($pending.Pop()) -Force) {
            if ($entry.Name -ieq $markerName -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                continue
            }
            if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
            else { return $true }
        }
    }
    return $false
}

function Resolve-BackupSource([string]$Device, $Source, [switch]$AllowMissingMarker) {
    if (-not (Test-BackupName $Source.Name)) { throw (New-AppError 'SourceName' @($Source.Name)) }
    $path = ([string]$Source.Path).Replace('/', '\')
    if ($path -notmatch '\A(?:[A-Za-z]:\\[^\\]|\\\\[^\\]+\\[^\\]+\\[^\\])' -or
        $path -match '\A\\\\[?.]\\') {
        throw (New-AppError 'SourceAbsolute' @($path))
    }
    $path = [IO.Path]::GetFullPath($path).TrimEnd('\')
    if ($path.Length -le [IO.Path]::GetPathRoot($path).TrimEnd('\').Length) {
        throw (New-AppError 'SourceRoot' @($path))
    }
    try { $directory = Get-Item -LiteralPath $path -Force }
    catch [System.Management.Automation.ItemNotFoundException] { throw (New-AppError 'SourceMissing' @($path)) }
    if (-not $directory.PSIsContainer) { throw (New-AppError 'SourceMissing' @($path)) }
    for ($parent = $directory; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw (New-AppError 'SourceLinked' @($path))
        }
    }
    # The marker prevents a different folder from replacing this source on WebDAV.
    $marker = Get-Item -LiteralPath (Join-Path $directory.FullName $markerName) -Force -ErrorAction SilentlyContinue
    if ($null -ne $marker) {
        if ($marker.PSIsContainer -or ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [IO.File]::ReadAllText($marker.FullName).Trim() -cne "$Device/$($Source.Name)") {
            throw (New-AppError 'MarkerMismatch' @($path))
        }
    } elseif (-not $AllowMissingMarker) {
        throw (New-AppError 'MarkerMismatch' @($path))
    }
    if (-not (Test-SourceHasFiles $directory.FullName)) { throw (New-AppError 'SourceEmpty' @($path)) }
    return $directory.FullName
}

Import-Language 'en'

function Invoke-Rclone {
    param(
        [string]$Executable,
        [string[]]$Arguments
    )

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.StandardOutput.BaseStream.CopyTo([IO.Stream]::Null)
        $process.WaitForExit()
        return $process.ExitCode
    } finally { $process.Dispose() }
}
