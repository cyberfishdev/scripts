# Called from tests.ps1. No live app registrations or network connections.
# Exercise the verifier with a throwaway key. No changes to the Windows key store.
. (Join-Path $projectRoot 'install/integrity.ps1')
$package = Join-Path $root 'package'
foreach ($name in $packageFiles) {
    $file = Join-Path $package $name
    [void] [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
    [IO.File]::Copy((Join-Path $projectRoot $name), $file)
}
Assert ('config.json' -notin $packageFiles -and 'install/sign.ps1' -in $packageFiles) 'Deployment includes signing tool and excludes settings'
$testKeyPair = [Security.Cryptography.RSA]::Create(2048)
try {
    $sig = $testKeyPair.SignData((Get-PackageBytes $package), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pss)
    [IO.File]::WriteAllText((Join-Path $package 'signer.xml'), $testKeyPair.ToXmlString($false))
    [IO.File]::WriteAllBytes((Join-Path $package 'package.sig'), $sig)
    Assert-Package $package
    [IO.File]::WriteAllText((Join-Path $root 'signer.xml'), 'wrong publisher')
    Assert-Throws { Assert-Package $package $root } 'Reject an update from a different signer'
    foreach ($name in 'scripts/sync.ps1','install/launcher.vbs','install/install.cmd','config.example.json') {
        $file = Join-Path $package $name
        [IO.File]::AppendAllText($file, 'modified')
        Assert-Throws { Assert-Package $package } "Reject changed package file $name"
        [IO.File]::Copy((Join-Path $projectRoot $name), $file, $true)
    }
    Assert-Package $package
    [IO.File]::Delete((Join-Path $package 'package.sig'))
    Assert-Throws { Assert-Package $package } 'A missing signature blocks startup'
} finally { $testKeyPair.Dispose() }

$fixture = Join-Path $root 'rclone.conf'
Assert ((Get-RcloneConfigStatus $fixture) -eq 'Unknown') 'Missing config is not reported as encrypted'
[IO.File]::WriteAllText($fixture, "[vault]" + [Environment]::NewLine + 'type = webdav')
Assert ((Get-RcloneConfigStatus $fixture) -eq 'Plain') 'Recognize plain rclone configuration'
[IO.File]::WriteAllLines($fixture, @('# encrypted config', '', 'RCLONE_ENCRYPT_V0:', 'fixture'))
Assert ((Get-RcloneConfigStatus $fixture) -eq 'Encrypted') 'Recognize encrypted rclone configuration after comments'

$existingLink = Join-Path $root 'existing.lnk'
$newLink = Join-Path $root 'new.lnk'
[IO.File]::WriteAllText($existingLink, 'old')
Assert-Throws {
    Invoke-SetupTransaction $null @() @($existingLink, $newLink) {
        [IO.File]::WriteAllText($existingLink, 'replacement')
        [IO.File]::WriteAllText($newLink, 'new')
        throw 'Simulated failure saving config'
    }
} 'Installer propagates an error during commit'
Assert ([IO.File]::ReadAllText($existingLink) -eq 'old') 'Rollback restores existing shortcut'
Assert (-not [IO.File]::Exists($newLink)) 'Rollback removes newly created shortcut'
Assert-Throws { Invoke-SetupTransaction $null @() @($root) {} } 'Installer rejects a folder as a shortcut destination'

# Use a real child process to cover redirection, spaces, non-zero status and timeout.
$child = Join-Path $root 'fake rclone.ps1'
@'
param([string] $Operation)
switch ($Operation) {
    'slow' { Start-Sleep -Seconds 30 }
    'missing' { exit 4 }
    'fail' { [Console]::Error.WriteLine('secret-test-token'); exit 1 }
    'echo' { [Console]::Write($args[0]) }
}
'@ | Set-Content -LiteralPath $child
$fake = @{ Exe = (Get-Process -Id $PID).Path; Environment = @{}; Options = @() }
$prefix = @('-NoProfile','-NonInteractive','-File',$child)
Assert ((Invoke-Rclone $fake ($prefix + @('echo','test:/two words'))) -eq 'test:/two words') 'Remote path reaches child as one argument'
Assert ($null -eq (Invoke-Rclone $fake ($prefix + 'missing') -AllowMissing)) 'Missing remote is accepted when requested'
Assert-Throws { Invoke-Rclone $fake ($prefix + 'missing') } 'Missing remote is an error during ordinary transfer'
$childError = $null
try { Invoke-Rclone $fake ($prefix + 'fail') } catch { $childError = $_.Exception }
Assert ($childError -and $childError.Message -notmatch 'secret-test-token') 'Raw stderr is discarded'
Write-SyncError 'Child' $childError
Write-SyncError 'Other' ([Exception]::new('secret-test-token'))
Assert ((Get-Content -LiteralPath $LogFile -Raw) -notmatch 'secret-test-token') 'Log excludes unrelated exception details'
$timer = [Diagnostics.Stopwatch]::StartNew()
$timeoutError = $null
try { Invoke-Rclone $fake ($prefix + 'slow') -TimeoutSeconds 1 } catch { $timeoutError = $_.Exception }
Assert ($timeoutError -and $timeoutError.Data['MessageKey'] -eq 'RcloneTimeout' -and $timer.Elapsed.TotalSeconds -lt 12) 'Child timeout interrupts the process'

$tool = Get-Command rclone -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($tool) {
    $source = Join-Path $root 'local rclone fixture.kdbx'
    $destination = Join-Path $root 'local rclone download.kdbx'
    Write-TestDatabase $source 72
    $localRemote = @{ Exe = $tool.Source; File = $source; Environment = @{}; Options = @('--config', (Join-Path $root 'empty.conf'), '--retries', '1') }
    $received = Receive-RcloneFile $localRemote $destination
    Assert ($received.Hash -eq (Get-FileHash -LiteralPath $source).Hash) 'Installed rclone can stat and copy a local KDBX fixture'
    [IO.File]::WriteAllText($source, 'HTML error page instead of KDBX')
    Assert-Throws { Receive-RcloneFile $localRemote $destination } 'Installed rclone cannot pass off an HTML error as a vault'
} else { Write-Host 'SKIP real rclone transfer (rclone not on PATH)' }

if ($IsWindows) {
    $secretFile = Save-RclonePassword $root 'dpapi-test-password'
    Assert (-not [IO.File]::ReadAllText($secretFile).Contains('dpapi-test-password')) 'DPAPI file excludes plaintext'
    $savedSecret = Import-Clixml -LiteralPath $secretFile
    Assert ([pscredential]::new('rclone', $savedSecret).GetNetworkCredential().Password -ceq 'dpapi-test-password') 'Current Windows user can decrypt the saved password'
    $savedSecret.Dispose()
    Assert ((Save-RclonePassword $root 'replacement') -ne $secretFile) 'New password preserves the prior file'
    $testKey = "Software\KeePassSync-Tests-$([guid]::NewGuid())"
    $hive = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($testKey)
    try {
        $items = @(Get-RegistrationValues 'test command' 'test icon')
        $shared = 'Software\RegisteredApplications'
        $other = $hive.CreateSubKey($shared)
        $other.SetValue('OtherApp', 'keep')
        $other.Dispose()
        Assert-Throws { Invoke-SetupTransaction $hive $items @() { throw 'cancel' } } 'Registry rollback after failure'
        Assert ($null -eq $hive.OpenSubKey('Software\Classes')) 'Rollback removes only newly created empty keys'
        Invoke-SetupTransaction $hive $items @() {}
        Invoke-SetupTransaction $hive $items @() {}
        $app = $hive.OpenSubKey($shared)
        Assert ($app.GetValue('KeePassSync') -eq 'Software\KeePassSync\Capabilities') 'Repeated registration succeeds'
        $app.Dispose()
        $program = 'Software\Classes\KeePassSync.Database'
        $extra = $hive.OpenSubKey($program, $true)
        $extra.SetValue('ThirdParty', 'keep')
        $extra.SetValue('', 'custom name')
        $extra.Dispose()
        foreach ($item in $items) { Restore-RegistrationValue $hive $item $null }
        Remove-EmptyRegistrationKeys $hive @($program)
        $extra = $hive.OpenSubKey($program)
        Assert ($extra.GetValue('ThirdParty') -eq 'keep' -and $extra.GetValue('') -eq 'custom name') 'Uninstall preserves foreign and changed values'
        $extra.Dispose()
        $app = $hive.OpenSubKey($shared)
        Assert ($app.GetValue('OtherApp') -eq 'keep' -and $null -eq $app.GetValue('KeePassSync')) 'Shared registry entries survive'
        $app.Dispose()
    } finally {
        $hive.Dispose()
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testKey)
    }
}
