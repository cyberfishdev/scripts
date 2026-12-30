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
    if ([IO.File]::Exists($previous) -and [Windows.Forms.MessageBox]::Show("Eigene bisherige Einstellungen übernehmen?`n$previous", 'KeePass Sync', 'YesNo', 'Question', 'Button2') -eq 'Yes') {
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
if (-not $rclone -and [Windows.Forms.MessageBox]::Show('rclone wurde nicht gefunden. Jetzt über WinGet installieren?', 'KeePass Sync', 'YesNo', 'Question') -eq 'Yes') {
    $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($winget) {
        & $winget.Source install --id Rclone.Rclone --exact --source winget --accept-package-agreements --accept-source-agreements
        $rclone = Find-RcloneExe ''
    }
    if (-not $rclone) { [void] [Windows.Forms.MessageBox]::Show('Bitte WinGet prüfen oder rclone.exe manuell auswählen.', 'KeePass Sync') }
}
if ($rclone) { $settings.RcloneExe = $rclone }
$exe = Find-KeePassExe $settings.KeePassExe
if (-not $exe) {
    $exe = Get-Command KeePassXC.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
}
if (-not $exe) {
    $question = 'KeePassXC wurde nicht gefunden. Jetzt über WinGet installieren? Mit Nein kannst du eine vorhandene KeePassXC.exe auswählen.'
    if ([Windows.Forms.MessageBox]::Show($question, 'KeePass Sync', 'YesNo', 'Question') -eq 'Yes') {
        $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
        if ($winget) {
            & $winget.Source install --id KeePassXCTeam.KeePassXC --exact --source winget --accept-package-agreements --accept-source-agreements
            $exe = Find-KeePassExe $settings.KeePassExe
            if (-not $exe) {
                [void] [Windows.Forms.MessageBox]::Show("WinGet-Exit-Code $LASTEXITCODE. Bitte KeePassXC.exe manuell auswählen.", 'KeePass Sync')
            }
        } else {
            [void] [Windows.Forms.MessageBox]::Show('WinGet fehlt. Installiere den App-Installer aus dem Microsoft Store oder wähle KeePassXC.exe manuell aus.', 'KeePass Sync')
        }
    }
}
if ($exe) { $settings.KeePassExe = $exe }
Import-Language 'de'
$form = [Windows.Forms.Form]::new()
$form.Text = 'KeePass Sync – Einrichtung'
$form.Icon = [Drawing.Icon]::new((Join-Path $root 'KeePassSync.ico'))
$form.StartPosition = 'CenterScreen'
$form.ClientSize = [Drawing.Size]::new(700, 568)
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
    LocalDatabase = 'Lokale Datenbank'
    ICloudDatabase = 'iCloud (leer = aus)'
    RcloneExe = 'rclone.exe'
    RcloneConfig = 'rclone.conf (optional)'
    RclonePasswordFile = 'DPAPI-Datei (optional)'
    RemoteFile = 'rclone-Dateipfad'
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
$null = Add-SetupControl Label 'rclone.conf-Passwort' 16 273 155
$password = Add-SetupControl TextBox '' 176 270 450
$password.UseSystemPasswordChar = $true
$password.PlaceholderText = 'Speichern erstellt DPAPI-Datei · Leer = bisherige Datei nutzen'
$null = Add-SetupControl Label 'Beispiel test:/path oder test:/keepass/vault.kdbx · Exakten Dateipfad angeben.' 16 308 670
$null = Add-SetupControl Label 'WebDAV über „rclone config“ einrichten. HTTP überträgt Zugangsdaten ungeschützt.' 16 334 670
$console = Add-SetupControl CheckBox 'Diagnosekonsole anzeigen' 16 362 300
$console.Checked = $settings.ShowConsole
$english = Add-SetupControl CheckBox 'Englische Meldungen' 340 362 320
$english.Checked = $settings.Language -eq 'en'
$desktop = Add-SetupControl CheckBox 'Desktop-Verknüpfung erstellen' 16 392 300
$desktop.Checked = $true
$register = Add-SetupControl CheckBox 'Für .kdbx registrieren' 340 392 320
$register.Checked = $true
$status = Add-SetupControl Label 'Beim Speichern wird die Verbindung geprüft. Es erfolgt kein Upload.' 16 433 664 52
$check = Add-SetupControl Button 'Verbindung testen' 16 501 190 38
$cancel = Add-SetupControl Button 'Abbrechen' 363 501 145 38
$save = Add-SetupControl Button 'Speichern' 520 501 160 38
$configure = Add-SetupControl Button 'rclone config' 216 501 135 38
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
        $status.Text = 'Nach Abschluss von rclone config bitte die Verbindung testen.'
    } catch { $status.Text = Get-UserError $_.Exception }
})
$cancel.DialogResult = 'Cancel'
$form.CancelButton = $cancel

function Invoke-Setup([bool] $SaveChanges) {
    $createdPasswordFile = $null
    $save.Enabled = $check.Enabled = $false
    $form.UseWaitCursor = $true
    $status.Text = 'Prüfe WebDAV …'
    $status.Refresh()
    $temp = Join-Path ([IO.Path]::GetTempPath()) "KeePass-$([guid]::NewGuid()).kdbx"
    $staged = Join-Path $userFolder "config.setup-$([guid]::NewGuid()).json"
    try {
        $next = [ordered]@{}
        foreach ($key in $settings.Keys) { $next[$key] = $settings[$key] }
        $next.RemoteFile = $fields.RemoteFile.Text.Trim()
        Assert-RemoteFile $next.RemoteFile
        $next.RcloneExe = Find-RcloneExe $fields.RcloneExe.Text.Trim()
        if (-not $next.RcloneExe) { throw (New-AppError 'RcloneMissing') }
        $next.RcloneConfig = Resolve-ConfigPath $fields.RcloneConfig.Text.Trim() $userFolder
        $next.RclonePasswordFile = Resolve-ConfigPath $fields.RclonePasswordFile.Text.Trim() $userFolder
        if ($password.TextLength) { $next.RclonePasswordFile = '' }
        $connection = New-RcloneRemote $next
        if ($password.TextLength) { $connection.Environment.RCLONE_CONFIG_PASS = $password.Text }
        $remote = Receive-RcloneFile $connection $temp
        $status.Text = if ($remote) { 'WebDAV-Datei lesbar. Schreibzugriff wurde nicht getestet.' }
                       else { 'Remote-Datei fehlt. Adresse prüfen. Erster Upload nur nach Bestätigung.' }
        $configPath = $next.RcloneConfig
        if (-not $configPath) {
            $location = Invoke-Rclone $connection @('config', 'file')
            $configPath = ($location.Trim() -split '\r?\n')[-1]
        }
        $protection = Get-RcloneConfigStatus $configPath
        if ($password.TextLength -and $protection -ne 'Encrypted') {
            throw 'Passwort nur für eine verschlüsselte rclone.conf eingeben. Verschlüsselung über „rclone config“ einrichten.'
        }
        if ($protection -eq 'Plain') {
            $status.Text += ' Achtung: rclone.conf ist unverschlüsselt.'
            if ($SaveChanges) {
                $warning = "Die rclone.conf ist unverschlüsselt. Wer sie lesen kann, kann Zugangsdaten auslesen. Über rclone config kannst du die Datei verschlüsseln. Trotzdem fortfahren?"
                if ([Windows.Forms.MessageBox]::Show($form, $warning, 'KeePass Sync', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { return }
            }
        } elseif ($protection -eq 'Encrypted') {
            $status.Text += ' rclone.conf ist verschlüsselt.'
        } else { $status.Text += ' Verschlüsselungsstatus unbekannt.' }
        if (-not $SaveChanges) { return }
        foreach ($key in 'KeePassExe','LocalDatabase','ICloudDatabase') {
            $path = $fields[$key].Text.Trim().Trim('"')
            if ($path -and $path -notmatch '^[A-Za-z]:[\\/]') { throw "Lokalen Pfad angeben – $key" }
            $next[$key] = Resolve-ConfigPath $path $userFolder
        }
        if ([IO.File]::Exists($next.LocalDatabase)) { Assert-DatabaseFile $next.LocalDatabase }
        if (-not [IO.File]::Exists($next.KeePassExe)) { throw 'KeePassXC.exe auswählen.' }
        if (-not $remote -and -not [IO.File]::Exists($next.LocalDatabase)) { throw 'Beide Datenbanken fehlen.' }
        if ($next.ICloudDatabase -and -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($next.ICloudDatabase))) {
            throw 'iCloud-Ordner fehlt. Feld zum Deaktivieren leeren.'
        }
        $next.ShowConsole = $console.Checked
        $next.Language = if ($english.Checked) { 'en' } else { 'de' }
        if ($password.TextLength) {
            $folder = Join-Path $env:LOCALAPPDATA 'KeePassSync\Config'
            $createdPasswordFile = Save-RclonePassword $folder $password.Text
            $next.RclonePasswordFile = $createdPasswordFile
        }
        $next | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $staged -Encoding utf8
        $null = Get-SyncParameters (Read-JsonConfig $staged)
        $options = @{ Config = $config; SettingsFile = $staged; CommitConfig = $true; ShortcutOnly = -not $register.Checked; Desktop = $desktop.Checked }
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
        $save.Enabled = $check.Enabled = $true
        $form.UseWaitCursor = $false
    }
}
$check.Add_Click({ Invoke-Setup $false })
$save.Add_Click({ Invoke-Setup $true })
try {
    if ($form.ShowDialog() -eq 'OK') {
        [void] [Windows.Forms.MessageBox]::Show("Einstellungen gespeichert. Starte KeePass Sync.lnk im Startmenü oder über die Desktop-Verknüpfung.", 'KeePass Sync')
        if (-not $register.Checked) { return }
        Start-Process 'ms-settings:defaultapps?registeredAppUser=KeePassSync'
    }
} finally { $form.Dispose() }
