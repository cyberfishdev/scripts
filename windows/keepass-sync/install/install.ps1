#Requires -Version 7.4
param([string] $SourceFolder)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windows required.' }
Add-Type -AssemblyName System.Windows.Forms
[Windows.Forms.Application]::EnableVisualStyles()
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'scripts/helper.ps1')
. (Join-Path $PSScriptRoot 'helper.ps1')
$userFolder = Join-Path $env:LOCALAPPDATA 'KeePassSync'
[void] [IO.Directory]::CreateDirectory($userFolder)
$config = Join-Path $userFolder 'config.json'
$settings = Get-Content -LiteralPath (Join-Path $root 'config.example.json') -Raw | ConvertFrom-Json -AsHashtable
$defaultsFile = $config
if (-not [IO.File]::Exists($config) -and $SourceFolder -and $SourceFolder -ne $root) {
    $previous = Join-Path $SourceFolder 'config.json'
    if ([IO.File]::Exists($previous) -and [Windows.Forms.MessageBox]::Show("Reuse your previous settings?`n$previous", 'KeePass Sync', 'YesNo', 'Question', 'Button2') -eq 'Yes') {
        $defaultsFile = $previous
    }
}
$defaultsFolder = Split-Path -Parent $defaultsFile
if (Test-Path -LiteralPath $defaultsFile) {
    $old = Get-Content -LiteralPath $defaultsFile -Raw | ConvertFrom-Json -AsHashtable
    if ($old -isnot [Collections.IDictionary]) { throw 'Invalid config.json' }
    foreach ($key in $old.Keys) {
        if ($key -notin 'SkipCertificateCheck','CredentialFile') {
            $settings[$key] = $old[$key]
        }
    }
}
foreach ($key in 'KeePassExe','LocalDatabase','ICloudDatabase','RcloneConfig','RclonePasswordFile') {
    $settings[$key] = Resolve-ConfigPath $settings[$key] $defaultsFolder
}
$rclone = Find-RcloneExe (Resolve-ConfigPath $settings.RcloneExe $defaultsFolder -Executable)
if (-not $rclone -and [Windows.Forms.MessageBox]::Show('rclone was not found. Install it with WinGet now?', 'KeePass Sync', 'YesNo', 'Question') -eq 'Yes') {
    $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($winget) {
        & $winget.Source install --id Rclone.Rclone --exact --source winget --accept-package-agreements --accept-source-agreements
        $rclone = Find-RcloneExe ''
    }
    if (-not $rclone) { [void] [Windows.Forms.MessageBox]::Show('Check WinGet or select rclone.exe manually.', 'KeePass Sync') }
}
if ($rclone) { $settings.RcloneExe = $rclone }
$exe = Find-KeePassExe $settings.KeePassExe
if (-not $exe) {
    $exe = Get-Command KeePassXC.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
}
if (-not $exe) {
    $question = 'KeePassXC was not found. Install it with WinGet now? Choose No to select an existing KeePassXC.exe.'
    if ([Windows.Forms.MessageBox]::Show($question, 'KeePass Sync', 'YesNo', 'Question') -eq 'Yes') {
        $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
        if ($winget) {
            & $winget.Source install --id KeePassXCTeam.KeePassXC --exact --source winget --accept-package-agreements --accept-source-agreements
            $exe = Find-KeePassExe $settings.KeePassExe
            if (-not $exe) {
                [void] [Windows.Forms.MessageBox]::Show("WinGet exited with code $LASTEXITCODE. Select KeePassXC.exe manually.", 'KeePass Sync')
            }
        } else {
            [void] [Windows.Forms.MessageBox]::Show('WinGet is missing. Install App Installer from the Microsoft Store or select KeePassXC.exe manually.', 'KeePass Sync')
        }
    }
}
if ($exe) { $settings.KeePassExe = $exe }
Import-Language 'en'
$form = [Windows.Forms.Form]::new()
$form.Text = 'KeePass Sync Setup'
$form.Icon = [Drawing.Icon]::new((Join-Path $root 'KeePassSync.ico'))
$form.StartPosition = 'CenterScreen'
$form.ClientSize = [Drawing.Size]::new(700, 604)
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.AutoScaleMode = 'Dpi'

function Add-SetupControl($Type, $Text, $X, $Y, $Width, $Height = 26) {
    $control = New-Object "System.Windows.Forms.$Type"
    $control.SetBounds($X, $Y, $Width, $Height)
    $control.Text = [string]$Text
    $form.Controls.Add($control)
    return $control
}

$fields = @{}
$labels = [ordered]@{
    KeePassExe = 'KeePassXC.exe'
    LocalDatabase = 'Local database'
    ICloudDatabase = 'iCloud (blank = off)'
    RcloneExe = 'rclone.exe'
    RcloneConfig = 'rclone.conf (optional)'
    RclonePasswordFile = 'DPAPI file (optional)'
    RemoteFile = 'rclone file path'
}
$y = 18
foreach ($key in $labels.Keys) {
    $null = Add-SetupControl Label $labels[$key] 16 ($y + 3) 155
    $fields[$key] = Add-SetupControl TextBox $settings[$key] 176 $y 450
    if ($key -ne 'RemoteFile') {
        $browse = Add-SetupControl Button '…' 634 ($y - 2) 46
        $browse.Tag = $key
        $browse.Add_Click({
            param($sender, $eventArgs)
            $name = $sender.Tag
            $picker = if ($name -notin 'LocalDatabase','ICloudDatabase') {
                [Windows.Forms.OpenFileDialog]::new()
            } else {
                [Windows.Forms.SaveFileDialog]@{ Filter = 'KeePass|*.kdbx'; OverwritePrompt = $false }
            }
            try { if ($picker.ShowDialog() -eq 'OK') { $fields[$name].Text = $picker.FileName } }
            finally { $picker.Dispose() }
        })
    }
    $y += 36
}
$null = Add-SetupControl Label 'rclone.conf password' 16 273 155
$password = Add-SetupControl TextBox '' 176 270 450
$password.UseSystemPasswordChar = $true
$password.PlaceholderText = 'Save creates a DPAPI file. Leave blank to reuse the existing file.'
$null = Add-SetupControl Label 'Enter the exact file path, e.g. test:/path or test:/keepass/vault.kdbx.' 16 308 670
$null = Add-SetupControl Label 'Set up WebDAV with rclone config. HTTP can expose credentials.' 16 334 670
$skipCertificate = Add-SetupControl CheckBox 'Skip TLS certificate validation (unsafe)' 16 362 500
$skipCertificate.Checked = [bool]$settings.SkipCertificateCheck
$console = Add-SetupControl CheckBox 'Show diagnostic console' 16 392 300
$console.Checked = $settings.ShowConsole
$german = Add-SetupControl CheckBox 'German dialogs' 340 392 320
$german.Checked = $settings.Language -eq 'de'
$desktop = Add-SetupControl CheckBox 'Create desktop shortcut' 16 422 300
$desktop.Checked = $true
$register = Add-SetupControl CheckBox 'Register for .kdbx files' 340 422 320
$register.Checked = $true
$status = Add-SetupControl Label 'Saving tests the connection without uploading any files.' 16 463 664 52
$check = Add-SetupControl Button 'Test connection' 16 531 136 38
$configure = Add-SetupControl Button 'rclone config' 160 531 120 38
$cancel = Add-SetupControl Button 'Cancel' 288 531 120 38
$saveAnyway = Add-SetupControl Button 'Save anyway' 416 531 124 38
$save = Add-SetupControl Button 'Save' 548 531 132 38
$configure.Add_Click({
    try {
        $tool = Find-RcloneExe $fields.RcloneExe.Text.Trim()
        if (-not $tool) { throw (New-AppError 'RcloneMissing') }
        $arguments = @('config')
        if ($fields.RcloneConfig.Text.Trim()) { $arguments += @('--config', $fields.RcloneConfig.Text.Trim()) }
        $info = [Diagnostics.ProcessStartInfo]::new($tool)
        $info.UseShellExecute = $true
        foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($info)
        $process.Dispose()
        $status.Text = 'Test the connection after finishing rclone config.'
    } catch { $status.Text = Get-UserError $_.Exception }
})
$cancel.DialogResult = 'Cancel'
$form.CancelButton = $cancel

function Invoke-Setup([bool] $SaveChanges, [bool] $SkipConnectionTest = $false, [bool] $SkipRegistration = $false) {
    $createdPasswordFile = $null
    $save.Enabled = $saveAnyway.Enabled = $check.Enabled = $false
    $form.UseWaitCursor = $true
    $status.Text = 'Checking WebDAV…'
    $status.Refresh()
    $temp = Join-Path ([IO.Path]::GetTempPath()) "KeePass-$([guid]::NewGuid()).kdbx"
    $staged = Join-Path $userFolder "config.setup-$([guid]::NewGuid()).json"
    try {
        $next = [ordered]@{}
        foreach ($key in $settings.Keys) { $next[$key] = $settings[$key] }
        $next.RemoteFile = $fields.RemoteFile.Text.Trim()
        $next.SkipCertificateCheck = $skipCertificate.Checked
        Assert-RemoteFile $next.RemoteFile
        $next.RcloneExe = Find-RcloneExe $fields.RcloneExe.Text.Trim()
        if (-not $next.RcloneExe) { throw (New-AppError 'RcloneMissing') }
        $next.RcloneConfig = Resolve-ConfigPath $fields.RcloneConfig.Text.Trim() $userFolder
        $next.RclonePasswordFile = Resolve-ConfigPath $fields.RclonePasswordFile.Text.Trim() $userFolder
        if ($password.TextLength) { $next.RclonePasswordFile = '' }
        $remote = $null
        $protection = 'Unknown'
        if (-not $SkipConnectionTest) {
            $connection = New-RcloneRemote $next
            if ($password.TextLength) { $connection.Environment.RCLONE_CONFIG_PASS = $password.Text }
            $remote = Receive-RcloneFile $connection $temp
            $status.Text = if ($remote) { 'WebDAV file is readable. Write access was not tested.' }
                           else { 'Remote file missing. Check the path. The first upload requires confirmation.' }
            $configPath = $next.RcloneConfig
            if (-not $configPath) {
                $location = Invoke-Rclone $connection @('config', 'file')
                $configPath = ($location.Trim() -split '\r?\n')[-1]
            }
            $protection = Get-RcloneConfigStatus $configPath
        } else {
            $status.Text = 'Connection test skipped. Settings will be saved without checking WebDAV.'
        }
        if ($password.TextLength -and -not $SkipConnectionTest -and $protection -ne 'Encrypted') {
            throw 'Only enter a password for an encrypted rclone.conf. Enable encryption in rclone config.'
        }
        if (-not $SkipConnectionTest -and $protection -eq 'Plain') {
            $status.Text += ' Warning! rclone.conf is unencrypted.'
            if ($SaveChanges) {
                $warning = "Anyone who can read the unencrypted rclone.conf can recover your credentials. You can enable encryption in rclone config. Continue anyway?"
                if ([Windows.Forms.MessageBox]::Show($form, $warning, 'KeePass Sync', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { return }
            }
        } elseif (-not $SkipConnectionTest -and $protection -eq 'Encrypted') {
            $status.Text += ' rclone.conf is encrypted.'
        } elseif (-not $SkipConnectionTest) { $status.Text += ' Encryption status unknown.' }
        if (-not $SaveChanges) { return }
        foreach ($key in 'KeePassExe','LocalDatabase','ICloudDatabase') {
            $path = $fields[$key].Text.Trim().Trim('"')
            if ($path -and $path -notmatch '^[A-Za-z]:[\\/]') { throw "Enter a local path for $key." }
            $next[$key] = Resolve-ConfigPath $path $userFolder
        }
        if ([IO.File]::Exists($next.LocalDatabase)) { Assert-DatabaseFile $next.LocalDatabase }
        if (-not [IO.File]::Exists($next.KeePassExe)) { throw 'Select KeePassXC.exe.' }
        if (-not $SkipConnectionTest -and -not $remote -and -not [IO.File]::Exists($next.LocalDatabase)) { throw 'Both the local and remote databases are missing.' }
        if ($next.ICloudDatabase -and -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($next.ICloudDatabase))) {
            throw 'The iCloud folder is missing. Clear the field to disable iCloud.'
        }
        $next.ShowConsole = $console.Checked
        $next.Language = if ($german.Checked) { 'de' } else { 'en' }
        if ($password.TextLength) {
            $folder = Join-Path $env:LOCALAPPDATA 'KeePassSync\Config'
            $createdPasswordFile = Save-RclonePassword $folder $password.Text
            $next.RclonePasswordFile = $createdPasswordFile
        }
        $next | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        $null = Get-SyncParameters (Read-JsonConfig $staged)
        $options = @{ Config = $config; SettingsFile = $staged; CommitConfig = $true; ShortcutOnly = $SkipRegistration -or -not $register.Checked; Desktop = $desktop.Checked }
        & (Join-Path $PSScriptRoot 'register.ps1') @options
        $createdPasswordFile = $null
        $password.Clear()
        $form.DialogResult = 'OK'
    } catch {
        $status.Text = Get-UserError $_.Exception
        [void] [Windows.Forms.MessageBox]::Show($form, $status.Text, 'KeePass Sync', 'OK', 'Warning')
    } finally {
        if ($createdPasswordFile) { [IO.File]::Delete($createdPasswordFile) }
        [IO.File]::Delete($temp)
        [IO.File]::Delete($staged)
        $save.Enabled = $saveAnyway.Enabled = $check.Enabled = $true
        $form.UseWaitCursor = $false
    }
}
$check.Add_Click({ Invoke-Setup $false })
$save.Add_Click({ Invoke-Setup $true })
$saveAnyway.Add_Click({ Invoke-Setup $true $true $true })
try {
    if ($form.ShowDialog() -eq 'OK') {
        [void] [Windows.Forms.MessageBox]::Show("Settings saved. Start KeePass Sync from the Start menu or desktop shortcut.", 'KeePass Sync')
        if ($SkipRegistration -or -not $register.Checked) { return }
        Start-Process 'ms-settings:defaultapps?registeredAppUser=KeePassSync'
    }
} finally { $form.Dispose() }
