#Requires -Version 7.4

function Save-RclonePassword([string] $Folder, [string] $Password) {
    if (-not $IsWindows) { throw 'Windows DPAPI required.' }
    [void] [IO.Directory]::CreateDirectory($Folder)
    $path = Join-Path $Folder "rclone-$([guid]::NewGuid()).xml"
    $secret = ConvertTo-SecureString $Password -AsPlainText -Force
    try {
        $secret | Export-Clixml -LiteralPath $path -NoClobber -ErrorAction Stop
        return $path
    } finally { $secret.Dispose() }
}

function Save-SetupConfig {
    param([string] $Staged, [string] $Config)
    if (Test-Path -LiteralPath $Config -PathType Leaf) {
        $previous = "$Config.$([guid]::NewGuid().ToString('N')).bak"
        [IO.File]::Replace($Staged, $Config, $previous)
        Write-Host ('Previous settings saved to {0}.' -f $previous)
    } else {
        [IO.File]::Move($Staged, $Config)
    }
    Write-Host ('Settings saved to {0}.' -f $Config)
}

# Both setup and uninstall use the same list. Never delete a shared key.
function Get-RegistrationValues([string] $Command, [string] $Icon) {
    $id = 'KeePassSync.Database'
    $program = "Software\Classes\$id"
    $caps = 'Software\KeePassSync\Capabilities'
    return @(
        [pscustomobject]@{ Path = "$program\shell\open\command"; Name = ''; Value = $Command }
        [pscustomobject]@{ Path = $program; Name = ''; Value = 'KeePass Sync database' }
        [pscustomobject]@{ Path = "$program\Application"; Name = 'ApplicationName'; Value = 'KeePass Sync' }
        [pscustomobject]@{ Path = "$program\DefaultIcon"; Name = ''; Value = $Icon }
        [pscustomobject]@{ Path = 'Software\Classes\.kdbx\OpenWithProgids'; Name = $id; Value = '' }
        [pscustomobject]@{ Path = "$caps\FileAssociations"; Name = '.kdbx'; Value = $id }
        [pscustomobject]@{ Path = $caps; Name = 'ApplicationName'; Value = 'KeePass Sync' }
        [pscustomobject]@{ Path = $caps; Name = 'ApplicationDescription'; Value = 'KeePassXC with WebDAV sync before opening and after quitting.' }
        [pscustomobject]@{ Path = $caps; Name = 'ApplicationIcon'; Value = $Icon }
        [pscustomobject]@{ Path = 'Software\RegisteredApplications'; Name = 'KeePassSync'; Value = $caps }
    )
}

function Set-RegistrationValues($Registry, $Entries, $Undo) {
    foreach ($item in $Entries) {
        $key = $Registry.OpenSubKey($item.Path, $true)
        if (-not $key) {
            $parent = $item.Path
            while ($parent) {
                $existing = $Registry.OpenSubKey($parent)
                if ($existing) { $existing.Dispose(); break }
                $Undo.CreatedKeys.Add($parent)
                $parent = [IO.Path]::GetDirectoryName($parent)
            }
            $key = $Registry.CreateSubKey($item.Path)
        }
        try {
            $old = $key.GetValue($item.Name, $null, 'DoNotExpandEnvironmentNames')
            if ($null -ne $old) {
                if ($key.GetValueKind($item.Name) -ne 'String') { throw "Unexpected registry value type at $($item.Path)" }
                if ($old -ceq $item.Value) { continue }
                if ($item.Path -notlike '*\shell\open\command') { throw "Registration conflict at $($item.Path)" }
            }
            $Undo.Changes.Add(@{ Item = $item; Previous = $old })
            $key.SetValue($item.Name, $item.Value, 'String')
        } finally { $key.Dispose() }
    }
}

function Restore-RegistrationValue($Registry, $Item, $Previous) {
    $key = $Registry.OpenSubKey($Item.Path, $true)
    if (-not $key) { return }
    try {
        $current = $key.GetValue($Item.Name, $null, 'DoNotExpandEnvironmentNames')
        if ($null -eq $current -or $key.GetValueKind($Item.Name) -ne 'String' -or $current -cne $Item.Value) { return }
        if ($null -eq $Previous) { $key.DeleteValue($Item.Name, $false) }
        else { $key.SetValue($Item.Name, $Previous, 'String') }
    } finally { $key.Dispose() }
}

function Remove-EmptyRegistrationKeys($Registry, $Paths) {
    foreach ($path in ($Paths | Sort-Object -Descending -Unique)) {
        $key = $Registry.OpenSubKey($path)
        if (-not $key) { continue }
        try { $empty = $key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0 }
        finally { $key.Dispose() }
        if ($empty) { $Registry.DeleteSubKey($path, $false) }
    }
}

function Invoke-SetupTransaction($Registry, $Entries, $Files, [scriptblock] $Apply) {
    $undo = @{ Changes = [Collections.Generic.List[object]]::new(); CreatedKeys = [Collections.Generic.List[string]]::new() }
    $original = @{}
    foreach ($path in $Files) {
        if ([IO.Directory]::Exists($path)) { throw "Expected a file at $path" }
        $original[$path] = $null
        if ([IO.File]::Exists($path)) { $original[$path] = [IO.File]::ReadAllBytes($path) }
    }
    $started = $false
    try {
        Set-RegistrationValues $Registry $Entries $undo
        $started = $true
        & $Apply
    } catch {
        $failure = $_
        foreach ($change in $undo.Changes) {
            try { Restore-RegistrationValue $Registry $change.Item $change.Previous }
            catch { Write-Warning "Registry rollback failed: $_" }
        }
        try { Remove-EmptyRegistrationKeys $Registry $undo.CreatedKeys }
        catch { Write-Warning "Registry cleanup failed: $_" }
        if (-not $started) { throw $failure }
        foreach ($path in $original.Keys) {
            try {
                if ($null -eq $original[$path]) { [IO.File]::Delete($path) }
                else { [IO.File]::WriteAllBytes($path, $original[$path]) }
            } catch { Write-Warning "Could not restore $path" }
        }
        throw $failure
    }
}

function Update-AssociationCache {
    if (-not ('KeePassSync.Shell' -as [type])) {
        Add-Type -Namespace KeePassSync -Name Shell -MemberDefinition @'
    [System.Runtime.InteropServices.DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);
'@
    }
    [KeePassSync.Shell]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
}

function Get-RcloneConfigStatus([string] $Path) {
    if (-not $Path -or -not [IO.File]::Exists($Path)) { return 'Unknown' }
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if ($line -match '^\s*(#|;|$)') { continue }
        if ($line -match '^RCLONE_ENCRYPT_V\d+:') { return 'Encrypted' }
        if ($line -match '^\s*\[') { return 'Plain' }
        return 'Unknown'
    }
    return 'Unknown'
}
