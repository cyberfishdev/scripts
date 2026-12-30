@echo off
setlocal
set "PWSH="
set "PWSH_INSTALL_ARGS=install --id Microsoft.PowerShell --exact --source winget --accept-package-agreements --accept-source-agreements"
for %%P in ("%ProgramFiles%\PowerShell\7\pwsh.exe" "%ProgramW6432%\PowerShell\7\pwsh.exe" "%LOCALAPPDATA%\Microsoft\WinGet\Links\pwsh.exe") do call :check "%%~fP"
if not defined PWSH for /f "delims=" %%P in ('where.exe $PATH:pwsh.exe 2^>nul') do call :check "%%P"
if defined PWSH goto run
where.exe $PATH:winget.exe >nul 2>nul
if errorlevel 1 goto missing
echo PowerShell 7.4 or newer is required. WinGet will run:
echo winget %PWSH_INSTALL_ARGS%
pause
winget %PWSH_INSTALL_ARGS%
if errorlevel 1 goto failed
for %%P in ("%ProgramFiles%\PowerShell\7\pwsh.exe" "%ProgramW6432%\PowerShell\7\pwsh.exe" "%LOCALAPPDATA%\Microsoft\WinGet\Links\pwsh.exe") do call :check "%%~fP"
if not defined PWSH goto failed
:run
set "PROJECT_INSTALL_DIR=%~dp0"
"%PWSH%" -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -Command "& { $ErrorActionPreference = 'Stop'; $entry = Join-Path $env:PROJECT_INSTALL_DIR 'install.ps1'; $names = 'install.ps1','uninstall.ps1','helper.ps1','register.ps1','..\launcher.ps1','..\scripts\helper.ps1','..\scripts\sync.ps1','..\tests\tests.ps1'; $blocked = foreach ($name in $names) { $path = Join-Path $env:PROJECT_INSTALL_DIR $name; if (Get-Item -LiteralPath $path -Stream Zone.Identifier -ErrorAction SilentlyContinue) { $path } }; if ($blocked) { $blocked | ForEach-Object { Write-Host ('Windows marked this downloaded script as blocked: ' + $_) }; $answer = Read-Host 'Review these paths, then enter y to remove their download block. Enter cancels'; if ($answer -notmatch '^(y|yes|j|ja)$') { exit 1 }; Unblock-File -LiteralPath $blocked; Write-Host 'Download blocks removed from the listed scripts.' }; Write-Host 'Starting KeePass Sync setup. It checks dependencies, configures rclone, validates the vault paths, and saves config.json after a successful connection test.'; & $entry }"
if errorlevel 1 goto failed
pause
exit /b 0
:check
if defined PWSH exit /b 0
if not exist "%~1" exit /b 0
"%~1" -NoLogo -NoProfile -NonInteractive -Command "if ($PSVersionTable.PSVersion -lt [version]'7.4') { exit 1 }" >nul 2>nul
if not errorlevel 1 set "PWSH=%~1"
exit /b 0
:missing
echo WinGet is missing. Install or update App Installer from Microsoft Store, then open a new terminal.
echo See Prerequisites in ..\README.md.
goto finish
:failed
echo Setup did not complete. Check the message above.
:finish
pause
exit /b 1
