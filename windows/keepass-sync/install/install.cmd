@echo off
setlocal
set "PWSH="
set "PWSH_INSTALL_ARGS=install --id Microsoft.PowerShell --scope user --exact --source winget --accept-package-agreements --accept-source-agreements"
if defined PROCESSOR_ARCHITEW6432 (
    "%SystemRoot%\Sysnative\cmd.exe" /d /c ""%~f0" "%~1""
    exit /b
)
call :findPowerShell
if defined PWSH goto run
if defined FOUND_PWSH goto incompatible
if /i "%~1"=="uninstall" goto failed
where.exe $PATH:pwsh.exe >nul 2>nul
if not errorlevel 1 (
    echo A separate PowerShell installation was found on PATH:
    where.exe $PATH:pwsh.exe
    echo KeePass Sync setup needs PowerShell 7.4 or newer.
)
set "WINGET="
for /f "delims=" %%W in ('where.exe $PATH:winget.exe 2^>nul') do if not defined WINGET set "WINGET=%%W"
if not defined WINGET goto missing
echo PowerShell 7.4 or newer is required.
echo winget %PWSH_INSTALL_ARGS%
choice /C YN /N /M "Install PowerShell for this user now? [Y/N] "
if errorlevel 2 exit /b 1
winget install --id Microsoft.PowerShell --scope user --exact --source winget --accept-package-agreements --accept-source-agreements
if errorlevel 1 goto powerShellFailed
call :findPowerShell
if not defined PWSH goto powerShellMissing
:run
echo Using "%PWSH%"
if /i "%~1"=="uninstall" goto uninstall
set "DEPLOY=%~dp0deploy.ps1"
if exist "%LOCALAPPDATA%\KeePassSync\App\install\deploy.ps1" set "DEPLOY=%LOCALAPPDATA%\KeePassSync\App\install\deploy.ps1"
for %%I in ("%~dp0..") do set "SOURCE=%%~fI"
"%PWSH%" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $entry=$env:DEPLOY; $source=$env:SOURCE; $files=@($entry,(Join-Path $source 'install\install.ps1'),(Join-Path $source 'install\sign.ps1'),(Join-Path $source 'install\integrity.ps1'),(Join-Path $source 'install\helper.ps1'),(Join-Path $source 'scripts\helper.ps1'),(Join-Path $source 'scripts\sync.ps1'),(Join-Path $source 'scripts\webdav.ps1'),(Join-Path $source 'launcher.ps1')); $blocked=@($files | Where-Object { Test-Path -LiteralPath $_ -and (Get-Item -LiteralPath $_ -Stream Zone.Identifier -ErrorAction SilentlyContinue) }); if ($blocked.Count) { Write-Host 'Windows marked these scripts as downloaded:'; $blocked | ForEach-Object { Write-Host $_ }; if ((Read-Host 'Review the files, then type UNBLOCK to remove these download marks. Enter cancels') -cne 'UNBLOCK') { exit 1 }; Unblock-File -LiteralPath $blocked }; & $entry -Source $source"
if errorlevel 1 goto failed
exit /b 0
:uninstall
"%PWSH%" -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%~dp0uninstall.ps1" -Gui
if errorlevel 1 pause
exit /b
:findPowerShell
call :check "%ProgramFiles%\PowerShell\7\pwsh.exe"
call :check "%LOCALAPPDATA%\Programs\PowerShell\7\pwsh.exe"
for /d %%D in ("%LOCALAPPDATA%\Programs\PowerShell\7.*") do call :check "%%~fD\pwsh.exe"
call :check "%LOCALAPPDATA%\Microsoft\WinGet\Links\pwsh.exe"
for /f "delims=" %%P in ('where.exe $PATH:pwsh.exe 2^>nul') do call :check "%%P"
for /d %%D in ("%ProgramFiles%\PowerShell\7.*") do call :check "%%~fD\pwsh.exe"
exit /b 0
:check
if defined PWSH exit /b 0
if not exist "%~1" exit /b 0
set "FOUND_PWSH=%~1"
"%~1" -NoLogo -NoProfile -NonInteractive -Command "$v = $PSVersionTable.PSVersion; if ($v.Major -gt 7 -or ($v.Major -eq 7 -and $v.Minor -ge 4)) { exit 0 }; Write-Host ('Found PowerShell ' + $v); exit 1"
if "%ERRORLEVEL%"=="0" set "PWSH=%~1"
exit /b 0
:incompatible
echo Found "%FOUND_PWSH%" but the version check failed.
echo Check the error above. Upgrade to PowerShell 7.4 or newer if needed.
goto finish
:missing
echo WinGet is missing. Install or update App Installer from Microsoft Store, then open a new terminal.
goto finish
:powerShellFailed
echo PowerShell installation failed or was cancelled. Exit code %ERRORLEVEL%.
echo Check WinGet output, then run install.cmd again.
goto finish
:powerShellMissing
echo PowerShell 7.4 or later was not found at "%ProgramFiles%\PowerShell\7\pwsh.exe".
goto finish
:failed
echo Setup did not complete. Check the message above.
:finish
pause
exit /b 1
