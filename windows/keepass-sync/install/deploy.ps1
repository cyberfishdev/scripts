#Requires -Version 7.4
param([string] $Source = (Split-Path -Parent $PSScriptRoot), [switch] $CopyPackage,
      [string] $ExpectedKeyHash, [switch] $RemoveShared)
$ErrorActionPreference = 'Stop'
$programs = [Environment]::GetFolderPath('ProgramFiles')
$target = Join-Path $programs 'KeePass Sync'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
$admin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
. (Join-Path $PSScriptRoot 'integrity.ps1')

function Remove-PackageFiles([string] $Folder) {
    foreach ($name in $packageFiles + @('signer.xml','package.sig')) {
        [IO.File]::Delete((Join-Path $Folder $name))
    }
    foreach ($dir in 'scripts\languages','scripts','install','') {
        try { [IO.Directory]::Delete([IO.Path]::Combine($Folder, $dir)) }
        catch { Write-Warning "Additional files retained under $Folder" }
    }
}

if ($RemoveShared) {
    if (-not $admin -or $Source -ne $target) { throw 'Run the installed remover as administrator.' }
    Assert-Package $target
    if ((Read-Host 'Remove program files for ALL users? Sign out all users and uninstall from each account first. Type REMOVE') -ceq 'REMOVE') {
        Remove-PackageFiles $target
    }
    return
}

if (-not $CopyPackage) {
    if ($admin) { throw 'Start setup without administrator rights. Only copying the package requires elevation.' }
    if ($Source -ne $target) {
        if ((Split-Path -Parent $PSHOME) -ne (Join-Path $programs 'PowerShell')) {
            throw 'Run install.cmd with PowerShell installed under Program Files\PowerShell.'
        }
        if ([IO.Directory]::Exists($target) -and -not [IO.File]::Exists((Join-Path $Source 'package.sig'))) {
            throw 'Update is unsigned. Sign the reviewed source first with install\sign.ps1.'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Source 'package.sig'))) {
            & (Join-Path $PSScriptRoot 'sign.ps1')
        }
        $trusted = if ([IO.Directory]::Exists($target)) { $target } else { $Source }
        Assert-Package $Source $trusted
        $fingerprint = (Get-FileHash -LiteralPath (Join-Path $trusted 'signer.xml')).Hash
        Write-Host "SHA-256 signing key: $fingerprint"
        # Updates run the installed copier. Never start the user setup elevated.
        $copier = Join-Path $trusted 'install\deploy.ps1'
        $argsForAdmin = '-NoProfile -ExecutionPolicy RemoteSigned -File "{0}" -CopyPackage -Source "{1}" -ExpectedKeyHash {2}' -f $copier, $Source, $fingerprint
        $result = Start-Process -FilePath $pwsh -Verb RunAs -ArgumentList $argsForAdmin -WorkingDirectory $programs -PassThru -Wait
        if ($result.ExitCode -ne 0) { throw 'Installation in Program Files failed.' }
    }
    Assert-Package $target
    & (Join-Path $target 'install\install.ps1') -SourceFolder $Source
    return
}

if (-not $admin) { throw 'Administrator rights required for deployment.' }
$update = [IO.Directory]::Exists($target)
if ($update) {
    if ((Get-Item -LiteralPath $target).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid installation folder.' }
    Assert-Package $target
    Assert-Package $Source $target
} else { Assert-Package $Source }
$id = [guid]::NewGuid().ToString('N')
$stage = Join-Path $programs "KeePassSync-$id"
$previous = Join-Path $programs "KeePassSync-old-$id"
try {
    foreach ($name in $packageFiles + @('signer.xml','package.sig')) {
        $path = Join-Path $stage $name
        [void] [IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        # New files inherit Program Files permissions. Never copy source ACLs.
        [IO.File]::WriteAllBytes($path, [IO.File]::ReadAllBytes((Join-Path $Source $name)))
    }
    if ((Get-FileHash -LiteralPath (Join-Path $stage 'signer.xml')).Hash -ne $ExpectedKeyHash) {
        throw 'Package key changed during installation.'
    }
    Assert-Package $stage
    if ($update) { [IO.Directory]::Move($target, $previous) }
    try { [IO.Directory]::Move($stage, $target) }
    catch {
        if ($update) { [IO.Directory]::Move($previous, $target) }
        throw
    }
    if ($update) { Remove-PackageFiles $previous }
} finally {
    if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) }
}
