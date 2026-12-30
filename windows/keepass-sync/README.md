# KeePass Sync for Windows

KeePassXC has no built-in cloud sync (yet). I used to copy my vault into iCloud by
hand, and KeePassium did not always see the latest copy. Using WebDAV gives
KeePassXC and KeePassium a shared vault they can both reach.

This is a small powershell wrapper script, that syncs before opening and after closing keepassxc via webdav, and additonally copies the lastest version to Icloud Drive on windows and keeps the last 10 versions there. 

## Setup

1. Close KeePassXC. Review the source before running it. For a trusted ZIP
   marked as downloaded, unblock the ZIP in Properties before extracting.
2. Run `install\install.cmd` as your normal user. For an unsigned first install,
   review the listed files and type `SIGN` to sign them locally. Approve
   UAC to install the shared package in `%ProgramFiles%\KeePass Sync`.
   User setup runs under the original account. Setup offers missing PowerShell
   7.4+ (machine install), KeePassXC and rclone via WinGet. Setup checks
   `%ProgramFiles%\PowerShell\7` and versioned `7.*` folders. A failed
   version check stops setup. If only a per-user copy exists, setup asks
   before installing a shared copy. The shortcut needs
   Windows Script Host with VBScript. No permanent policy change is made.
3. Choose the local file and your rclone path, e.g. `webdav:/keepass/vault.kdbx`.
   Use **rclone config** to create a WebDAV remote if needed. Leave the config
   path empty for rclone's default or select an existing rclone.conf. Leave iCloud
   empty to disable backups to iCloud. For an encrypted rclone.conf, enter
   its password once in **rclone.conf password**. Leave it blank to keep an
   existing DPAPI file or use a plain configuration.
4. Use **Test connection** to check the download, then **Save**.
   Check the remote and file path before
   confirming a first upload. Setup does not test write permission.
5. Start **KeePass Sync.lnk**. If you selected registration, choose KeePass Sync
   for .kdbx in Windows Default apps. You can also use the shortcut alone.

Each additional user runs `%ProgramFiles%\KeePass Sync\install\install.cmd`
once without elevation. This also edits existing settings. Each user gets
a Start menu link and optionally a Desktop link and per-user file association.
Keep local vaults separate. Never edit the same remote from two accounts
at once. The wrapper lock is per user and does not coordinate remote writes.

Unchecking the registration or Desktop option skips that action during setup. Use uninstall
to remove an existing registration.

### Saving the rclone password

Enable config encryption in **rclone config** first. When you save setup,
the installer checks the connection and stores the rclone config password
under `%LOCALAPPDATA%\KeePassSync\Config` using Windows DPAPI. Testing alone
does not save a password. Only the XML path goes into config.json. Programs
running as your Windows user can decrypt the password. Replacing it leaves
the previous file intact for older configurations.

### Package verification and updates

Setup and launcher verify a detached RSA-PSS signature over SHA-256 file
hashes, including scripts, VBS, CMD, translations, icon and defaults. The
private key stays in the signing account's Windows CNG key store. Only the
public key and signature are installed. No Windows root certificate is added.
This is package signing, not PowerShell Authenticode. It does not satisfy
an AllSigned policy. The initial download and bootstrap must be trusted.
Verification depends on Program Files permissions. It cannot protect against
an administrator replacing the verifier, a hijacked shortcut or malicious
programs running as you. Your editable config and third-party tools are
outside the signed package.

For a wrapper update, close all sessions and use a reviewed source tree.
Run `pwsh -NoProfile -File .\install\sign.ps1` on the original signing
account and machine, then run `install\install.cmd`. An invalid signature
stops setup. A different signing key requires a new installation. If the
private key is lost, remove the shared package first and review the new
source before signing it again. Other accounts only need the installed files.

### Existing installations

For a portable installation, unregister its old shortcuts and associations
using its own uninstaller before switching. If `config.json` exists beside
the source launcher, setup offers to reuse it for the current user only.


Setup reuses saved rclone paths, remotes and password file settings. Keep the
same remote name and path to retain the previous sync state. The old option
to disable TLS verification is removed on save. Use trusted certificates.

Set `RemoteFile` to an exact rclone file path. For example, `test:/path`
addresses the file named `path` on remote `test`. Directories are rejected.
For an existing URL-based setup, create a WebDAV remote in **rclone config**
and replace the URL in setup with the rclone path. The old login file stays
on disk. Changing the path creates a separate sync history.

Configure the WebDAV server URL and credentials in rclone. Prefer HTTPS.
An HTTP-only server also works via a WebDAV remote with an `http://` URL.
HTTP exposes traffic and may expose credentials. Use it only over a protected
connection such as a VPN. Never enter your vault master password in rclone.

## WinGet updates

Quit KeePassXC and wait for sync to finish before upgrading:

```powershell
winget upgrade --id KeePassXCTeam.KeePassXC --exact --source winget
winget upgrade --id Rclone.Rclone --exact --source winget
winget upgrade --id Microsoft.PowerShell --exact --source winget
```

Setup installs missing dependencies on request. Existing versions stay in place
if compatible. WinGet updates these packages separately from the wrapper.
Use machine-wide PowerShell 7 under Program Files. If a custom installation
moves outside the standard paths, rerun setup and select the new executable.

## Sync and recovery

- With no common version, differing files always require a decision. A missing
  local file can be downloaded. Creating a missing WebDAV file requires approval.
  If a previously synced copy disappears, restore it manually before resuming.
- Conflicts show a foreground dialog even with `ShowConsole` disabled.
  It includes the comparison filename, full path and clickable merge guide.
  Exit and retry notices ask you to reopen KeePass Sync to resolve the conflict.
  Click **Copy file path**, then **OK** to open only the local database.
  In KeePassXC use **Database → Merge From Database** and paste the path.
  Review and save the result. Delete only the indicated merge file and
  quit KeePassXC completely. On the next normal launch confirm that the
  saved local file should replace the server copy. Declining restores the
  merge file. A changed server version requires a fresh merge. Neither
  quitting nor retrying an upload can confirm completion.
- rclone rechecks the server file before upload and downloads it again to
  verify the uploaded SHA-256 hash before advancing sync state. There is no
  atomic write lock. Edit on one device at a time.
  The blue icon identifies the wrapper launch. It does not confirm sync.
- After an abnormal KeePassXC exit the final upload is skipped. Review the
  local vault and backup before allowing the next sync. Use
  `.\launcher.ps1 -RetryUpload` for an ordinary failed transfer. It does not
  approve new uploads, recovery or conflicts.
- Wait for `Wrapper finished (exit 0)` in the log before switching devices.
  iCloud failures are reported separately. An iCloud backup stores the latest
  copy plus ten versions by default.

## Data locations

Shared scripts live under `%ProgramFiles%\KeePass Sync`. User-specific files
including config.json and its previous versions live under `%LOCALAPPDATA%\KeePassSync`:

- `Config` holds DPAPI files for rclone and may contain older WebDAV logins.
- `Backups` holds ten versions per vault by default, state.json, the Merge
  folder and temporary Work files. Keep state.json. Old working copies are
  cleaned up after 24 hours on the next launch.
- `wrapper.log` rotates at 2 MiB with four older logs.
- `Registry` holds pre-registration exports of existing shared keys.

## Uninstall

Quit KeePassXC and wait for sync to finish. If KeePass Sync is your default
.kdbx app, choose KeePassXC in Windows Settings first. Double-click
`install\uninstall.cmd` from the installed folder and confirm. To preview
the operation use `.\install\uninstall.ps1 -WhatIf` in PowerShell 7.

This removes only that account's registration and shortcuts. It keeps
vaults, credentials, config, state, logs and backups. Once all users have
unregistered and closed the app, an administrator can remove shared files
from an elevated PowerShell 7 window outside the installation directory.

```powershell
& "$env:ProgramFiles\KeePass Sync\install\deploy.ps1" -RemoveShared
```

Type `REMOVE` to confirm. The signing key remains in the original user's
key store. Unrelated files are retained.

## Checking older registrations

Earlier versions could replace shared per-user keys. Inspect the current
values without changing them in PowerShell:

```powershell
reg.exe query "HKCU\Software\RegisteredApplications"
reg.exe query "HKCU\Software\Classes\.kdbx\OpenWithProgids"
```

These lists alone do not prove anything was deleted. Export the current
keys before restoring missing values from a known earlier backup. Without
an older backup, repair affected apps using their installers. Uninstalling
KeePass Sync cannot recreate third-party values.

## Recovery and offline checks

The first time an existing iCloud target differs from the vault, or after
an external edit, the wrapper asks before replacing it. Choosing No skips
that backup. A previous version must be backed up before replacement.
The history and current copy are checked with SHA-256. A recovery flag
survives errors and conflicts until WebDAV and the saved sync state agree.

Each automated rclone call has a 180 second time limit. The wrapper logs
the action and exit code without raw rclone output. Setup reports the
encryption status of the selected rclone.conf and warns before accepting
a plain file. Use **rclone config** to change encryption yourself.

On a handled installation error, setup attempts to restore the previous
registration values, shortcuts and config. Registry exports are
retained. This does not undo WinGet installs or edits made in rclone config.

Run the suite in PowerShell 7.4+ from the project directory:

```powershell
pwsh -NoProfile -File .\tests\tests.ps1
```

Tests use synthetic data, temporary files, a local child process and a
disposable per-user registry key on Windows. The optional rclone check
copies only local fixtures and skips if rclone is unavailable.
