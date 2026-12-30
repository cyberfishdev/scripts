@echo off
setlocal
set "PWSH="
set "PWSH_INSTALL_ARGS=install --id Microsoft.PowerShell --scope machine --exact --source winget --accept-package-agreements --accept-source-agreements"
call :check "%ProgramFiles%\PowerShell\7\pwsh.exe"
if defined PWSH goto run
if /i "%~1"=="uninstall" goto failed
where.exe $PATH:winget.exe >nul 2>nul
if errorlevel 1 goto missing
echo PowerShell 7.4 or newer is required. WinGet will run:
echo winget %PWSH_INSTALL_ARGS%
pause
winget %PWSH_INSTALL_ARGS%
if errorlevel 1 goto failed
call :check "%ProgramFiles%\PowerShell\7\pwsh.exe"
if not defined PWSH goto failed
:run
if /i "%~1"=="uninstall" goto uninstall
set "DEPLOY=%~dp0deploy.ps1"
if exist "%ProgramFiles%\KeePass Sync\install\deploy.ps1" set "DEPLOY=%ProgramFiles%\KeePass Sync\install\deploy.ps1"
for %%I in ("%~dp0..") do set "SOURCE=%%~fI"
"%PWSH%" -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%DEPLOY%" -Source "%SOURCE%"
if errorlevel 1 goto failed
exit /b 0
:uninstall
"%PWSH%" -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%~dp0uninstall.ps1" -Gui
if errorlevel 1 pause
exit /b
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
echo Setup did not complete. For downloaded files review and unblock the ZIP before extracting. Check the message above.
:finish
pause
exit /b 1
