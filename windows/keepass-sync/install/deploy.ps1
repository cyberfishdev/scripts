#Requires -Version 7.4
param([string] $Source = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
$target = Join-Path $env:LOCALAPPDATA 'KeePassSync\App'
. (Join-Path $PSScriptRoot 'integrity.ps1')

if ($Source -ne $target) {
    if (-not (Test-Path -LiteralPath (Join-Path $Source 'package.sig'))) {
        & (Join-Path $PSScriptRoot 'sign.ps1')
    }
    $trusted = if ([IO.Directory]::Exists($target)) { $target } else { $Source }
    Assert-Package $Source $trusted
    $stage = Join-Path $env:LOCALAPPDATA ('KeePassSync\App-' + [guid]::NewGuid().ToString('N'))
    $previous = Join-Path $env:LOCALAPPDATA ('KeePassSync\App-old-' + [guid]::NewGuid().ToString('N'))
    try {
        foreach ($name in $packageFiles + @('signer.xml','package.sig')) {
            $path = Join-Path $stage $name
            [void] [IO.Directory]::CreateDirectory((Split-Path -Parent $path))
            [IO.File]::WriteAllBytes($path, [IO.File]::ReadAllBytes((Join-Path $Source $name)))
        }
        Assert-Package $stage
        if ([IO.Directory]::Exists($target)) { [IO.Directory]::Move($target, $previous) }
        try { [IO.Directory]::Move($stage, $target) }
        catch {
            if ([IO.Directory]::Exists($previous)) { [IO.Directory]::Move($previous, $target) }
            throw
        }
        if ([IO.Directory]::Exists($previous)) { Remove-Item -LiteralPath $previous -Recurse -Force }
    } finally {
        if ([IO.Directory]::Exists($stage)) { Remove-Item -LiteralPath $stage -Recurse -Force }
    }
}
Assert-Package $target
& (Join-Path $target 'install\install.ps1') -SourceFolder $Source
