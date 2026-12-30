@echo off
setlocal
set "PWSH="
set "PWSH_INSTALL_ARGS=install --id Microsoft.PowerShell --scope machine --exact --source winget --accept-package-agreements --accept-source-agreements"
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
    echo Shared setup needs PowerShell 7.4 or newer in Program Files.
)
where.exe $PATH:winget.exe >nul 2>nul
if errorlevel 1 goto missing
echo PowerShell 7.4 or newer is required. Windows will ask for administrator approval to run:
echo winget %PWSH_INSTALL_ARGS%
choice /C YN /N /M "Install PowerShell for all users now? [Y/N] "
if errorlevel 2 exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "try { $winget = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'; if (-not (Test-Path -LiteralPath $winget)) { throw 'WinGet app execution alias is missing. Enable it in Windows Settings or install PowerShell 7 manually.' }; $p = Start-Process -FilePath $winget -Verb RunAs -ArgumentList $env:PWSH_INSTALL_ARGS -Wait -PassThru -ErrorAction Stop; exit $p.ExitCode } catch { Write-Host $_.Exception.Message; exit 1 }"
if not "%ERRORLEVEL%"=="0" goto powerShellFailed
call :findPowerShell
if not defined PWSH goto powerShellMissing
:run
echo Using "%PWSH%"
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
:findPowerShell
call :check "%ProgramFiles%\PowerShell\7\pwsh.exe"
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
echo Run the WinGet command above in an administrator terminal, then restart setup as a normal user.
goto finish
:powerShellMissing
echo PowerShell 7.4 or later was not found at "%ProgramFiles%\PowerShell\7\pwsh.exe".
goto finish
:failed
echo Setup did not complete. Check the message above.
:finish
pause
exit /b 1
