#Requires -Version 7.4
# Explicit release step. The private key stays in the signing user's Windows profile.
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windows required.' }
. (Join-Path $PSScriptRoot 'integrity.ps1')
$root = Split-Path -Parent $PSScriptRoot
$bytes = Get-PackageBytes $root
Write-Host "Package to sign: $root"
$packageFiles | Write-Host
if ((Read-Host 'Review the source, then type SIGN to continue. Press Enter to cancel') -cne 'SIGNIEREN') {
    throw 'Signing cancelled.'
}
$name = 'KeePassSync.PackageSigning.v1'
if ([Security.Cryptography.CngKey]::Exists($name)) {
    $key = [Security.Cryptography.CngKey]::Open($name)
} else {
    $options = [Security.Cryptography.CngKeyCreationParameters]::new()
    $options.Parameters.Add([Security.Cryptography.CngProperty]::new('Length', [BitConverter]::GetBytes(3072), 'None'))
    $options.KeyUsage = 'Signing'
    $options.ExportPolicy = 'None'
    $options.UIPolicy = [Security.Cryptography.CngUIPolicy]::new([Security.Cryptography.CngUIProtectionLevels]::ProtectKey)
    $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::Rsa, $name, $options)
}
try {
    $rsa = [Security.Cryptography.RSACng]::new($key)
    try {
        $signature = $rsa.SignData($bytes, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss)
        [IO.File]::WriteAllText((Join-Path $root 'signer.xml'), $rsa.ToXmlString($false))
        [IO.File]::WriteAllBytes((Join-Path $root 'package.sig'), $signature)
    } finally { $rsa.Dispose() }
} finally { $key.Dispose() }
Assert-Package $root
