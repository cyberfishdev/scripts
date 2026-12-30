# KeePassXC WebDAV sync

KeePassXC has no built-in cloud sync (yet). I used to copy my vault into iCloud by
hand, and KeePassium did not always see the latest copy. Using WebDAV gives
KeePassXC and KeePassium a shared vault they can both reach.

This is a small powershell wrapper script, that syncs before opening and after closing keepassxc via webdav, and additonally copies the lastest version to Icloud Drive on windows and keeps the last 10 versions there. 

## Prerequisites

- Windows 11 
- KeePassXC
- A webdav server with own account and read and write access
- WinGet (if not installed) [Microsoft WinGet setup](https://learn.microsoft.com/windows/package-manager/winget/)

### Optional 

- PowerShell 7.4 or newer (Will be installed by the installer script)
- Rclone (Will be installed by the installer script)
- iCloud Drive mount for Windows

## Setup
1. Copy the entire `keepass-sync` folder to a permanent location, such as
   `C:\Tools\KeePassSync`.

2. Open the `install` folder and double-click `install.cmd`. Choose a language
   for KeePass Sync. The installer finds rclone or installs it otherwise. It offers to
   start its interactive config. Create a `webdav` remote with your server URL and credentials, remember its name, then quit `rclone config`.

3. Choose `KeePassXC.exe` and your local `.kdbx` file. Enter the remote vault
   path, for example `webdav:/keepass/vault.kdbx`. If you want an iCloud backup,
   choose a file in an existing iCloud Drive folder. Type `?` to browse or `-`
   to clear an optional path.

4. Setup checks the WebDAV connection and saves `config.json`. Accept the
   registration, then go to **Windows Settings → Apps → Default apps** and
   choose **KeePass Sync** for `.kdbx` files.

## Launcher shortcut and symlink

Registration creates `KeePass Sync.lnk` with its own icon. Copy it to your
Desktop to open the synced vault. For an existing installation, run
`.\install\register.ps1` from the project folder to create the shortcut.

To link to the whole project folder, run this in an administrator Command
Prompt. Replace the first path with the new link and the second with your
installation folder. [Windows mklink](https://learn.microsoft.com/windows-server/administration/windows-commands/mklink)

```cmd
mklink /D "C:\Tools\KeePassSync-Link" "C:\Tools\KeePassSync"
```

## How to use

Double-click your configured vault or run `.\launcher.ps1`. Quit KeePassXC
completely, including the tray icon. Wait for sync to finish before opening
the vault on another device. Check `%LOCALAPPDATA%\KeePassSync\wrapper.log`
for `Wrapper finished (exit 0)`.

## When both copies change

A popup names the read-only `*-MERGE-*.kdbx` file on your Desktop before
KeePassXC opens. Sync pauses while that file exists. Every start and complete
exit checks WebDAV and refreshes the Desktop copy if it changed.

Merge into your local vault and save it, then delete the Desktop copy. You
can also delete it to keep your local version. If WebDAV changed since the
last comparison, the script recreates the file for you to review. Keep
the `*.pending-upload.json` file next to your vault.

Use `.\launcher.ps1 -RetryUpload` to retry sync without opening KeePassXC.

## Uninstall

Quit KeePassXC and wait for sync to finish. If KeePass Sync is the default
for `.kdbx`, choose KeePassXC under **Windows Settings → Apps → Default apps**.
[Windows default apps](https://learn.microsoft.com/windows/apps/develop/windows-integration/default-apps-platform)

In PowerShell 7, run these commands from the installed copy of the project
using the same Windows account as setup.

```powershell
.\install\uninstall.ps1 -WhatIf
.\install\uninstall.ps1
```

The uninstaller removes this copy's app registration, launcher shortcuts,
project files and settings (including its local `rclone.conf`), and KeePass Sync
AppData. Your vaults, backups, externally stored rclone configuration, KeePassXC,
PowerShell and rclone remain available.
