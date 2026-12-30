# Windows backup to your homeserver

This tool mirrors selected Windows folders to WebDAV using rclone. It checks
that each source is present, previews content changes and deletions, and verifies the uploaded
contents. Start at `launcher.ps1` in the main folder. `scripts/backup.ps1`
does the backup. The installer reads `config.example.json` and creates
your `config.json` beside the launcher.

## Desktop warning for unusual changes

The backup shows a Windows desktop notification when a source would delete
more than 50 files or when more than half of its existing backup files are
changed or missing. Newly added files do not count toward that percentage.
An empty destination has no previous files to compare.

The backup continues automatically and allows up to the previewed number of
deletions per source. The log records the counts for every source. A dry run
reports the warning in its output and log.

SHA-256 comparisons download the existing WebDAV files. Identical sources need
no transfer. Sources with changes are synced and checked again. Keep server
snapshots or a separate versioned backup to recover from a harmful sync.

## Prerequisites

- Windows 10 or 11, a WebDAV account with read/write access, and source folders
  that the Windows account running the job can read.
- WinGet. In a terminal, run `winget --version`. If it is missing, install or
  update **App Installer** in the Microsoft Store. Open a new terminal and try
  again. On a managed PC, ask your administrator to enable it.
  [Microsoft WinGet setup](https://learn.microsoft.com/windows/package-manager/winget/)
- PowerShell 7.4 or newer and rclone. The installer installs either one through
  WinGet when it cannot find it. Uptime Kuma is optional.

## Usage

1. Copy the entire `backup` folder to a permanent location outside your backup
   sources, such as `C:\Tools\Backup`. For a downloaded ZIP you trust, use
   **Properties → Unblock** on the ZIP before extracting it if Windows blocks
   the scripts. The installer can also unblock the downloaded scripts in this
   project after you review them.
2. Open the `install` folder and double-click `install.cmd`. Choose a language
   for backup notifications. The English installer finds rclone and offers to
   start its interactive config. Setup saves the full path to `rclone.exe` in
   `config.json`. Create a remote called
   `backup`, choose `webdav`, and enter your server URL and credentials.
   A typical URL is `https://<WEBDAV_HOST>:<PORT>/<BACKUP_PATH>/`.
   Quit `rclone config` to return to setup.
3. Enter a device ID, such as `desktop`, then choose each source folder and
   give it a stable name, such as `documents`. Type `?` at a path prompt
   to browse. Press Enter at an empty source prompt to finish. Confirm the
   source marker files that setup needs to create. Leave Kuma blank to skip it.
4. Setup checks the WebDAV connection, validates the sources, and runs a dry
   run before saving `config.json`. The dry run shows pending changes in the
   log and leaves server files untouched.
5. Accept the schedule to create a task named `Homeserver Backup - …` in
   Windows Task Scheduler. It starts after four hours and repeats every four
   hours while this Windows user is signed in. To try it now, right-click the
   task and select **Run**, or use the manual command below.

If local scripts are blocked, the installer offers to set `RemoteSigned` for
your Windows account after the setup checks. Managed policy takes precedence.

Open **PowerShell 7** in the project folder for manual runs and tests:

```powershell
.\tests\tests.ps1                       # Offline, temporary data
.\launcher.ps1 -ValidateOnly            # Local configuration and source checks
.\launcher.ps1 -DryRun                  # Preview against WebDAV
.\launcher.ps1                          # Real backup
```

For the offline tests with a real local rclone transfer and launcher check,
run `.\tests\tests.ps1 -WithRclone -WithWindowsLauncher`. Use a test source and
remote folder for your first real backup, then check the result on WebDAV.
Logs are in `%LOCALAPPDATA%\HomeserverBackup\<DEVICE>\backup.log`.
Set `"Debug": true` in `config.json` to show the backup window.

Rerun the installer to change your setup. It saves the previous config beside
the new one. Keep both private if they contain a Kuma token. When upgrading
from an older scheduled task, disable that task after checking the new one.

## Uninstall

Wait for any backup to finish. In PowerShell 7, run these commands from the
installed copy of the project using the same Windows account as setup.

```powershell
.\install\uninstall.ps1 -WhatIf
.\install\uninstall.ps1
```

The uninstaller removes scheduled tasks for this copy, project files and
settings (including its local `rclone.conf`), AppData state and logs, and matching source markers
from the current configuration. Your source data, WebDAV backups, externally
stored rclone configuration, PowerShell and rclone remain available.
