# Fixed list. Never take paths to copy or verify from an incoming manifest.
$packageFiles = @(
    'launcher.ps1', 'KeePassSync.ico', 'config.example.json',
    'scripts/helper.ps1', 'scripts/sync.ps1', 'scripts/webdav.ps1',
    'scripts/languages/de.ini', 'scripts/languages/en.ini',
    'install/install.cmd', 'install/uninstall.cmd', 'install/launcher.vbs',
    'install/install.ps1', 'install/uninstall.ps1', 'install/register.ps1',
    'install/helper.ps1', 'install/integrity.ps1', 'install/deploy.ps1',
    'install/sign.ps1'
)

function Get-PackageBytes([string] $Folder) {
    $lines = foreach ($name in $packageFiles) {
        $hash = Get-FileHash -LiteralPath (Join-Path $Folder $name) -Algorithm SHA256 -ErrorAction Stop
        "$name $($hash.Hash)"
    }
    return ,([Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))
}

function Assert-Package([string] $Folder, [string] $TrustedFolder = $Folder) {
    $key = [IO.File]::ReadAllText((Join-Path $TrustedFolder 'signer.xml'))
    if ($key -cne [IO.File]::ReadAllText((Join-Path $Folder 'signer.xml'))) { throw 'Unexpected KeePass Sync signing key.' }
    $signature = [IO.File]::ReadAllBytes((Join-Path $Folder 'package.sig'))
    $rsa = [Security.Cryptography.RSA]::Create()
    try {
        $rsa.FromXmlString($key)
        if ($rsa.KeySize -lt 2048 -or -not $rsa.VerifyData((Get-PackageBytes $Folder), $signature, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss)) {
            throw 'Invalid KeePass Sync package signature. Installation or launch stopped.'
        }
    } finally { $rsa.Dispose() }
}
