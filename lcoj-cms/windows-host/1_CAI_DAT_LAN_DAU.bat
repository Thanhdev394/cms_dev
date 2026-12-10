@echo off
setlocal EnableExtensions EnableDelayedExpansion

net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this file as Administrator.
    pause
    exit /b 1
)

set "DISTRO_NAME=CMS-PhongThi"
set "WSL_TAR=%~dp0CMS-PhongThi.tar"
set "WSL_ROOT=%LOCALAPPDATA%\LCOJ-CMS\WSL"

wsl.exe --status >nul 2>&1
if errorlevel 1 (
    echo ERROR: WSL2 is not installed or enabled. Install WSL2 and try again.
    pause
    exit /b 1
)

powershell.exe -NoProfile -Command "$names = & wsl.exe --list --quiet 2>$null; $names = $names | ForEach-Object { ([string]$_).Replace([char]0, '').Trim() }; if ($names -contains 'CMS-PhongThi') { exit 0 } else { exit 1 }"
if errorlevel 1 (
    if not exist "%WSL_TAR%" (
        set /p "WSL_TAR=Enter the full path to the CMS-PhongThi .tar file: "
    )
    if not exist "!WSL_TAR!" (
        echo ERROR: The WSL import archive was not found.
        pause
        exit /b 1
    )
    if not exist "%WSL_ROOT%" mkdir "%WSL_ROOT%"
    wsl.exe --import "%DISTRO_NAME%" "%WSL_ROOT%" "!WSL_TAR!" --version 2
    if errorlevel 1 (
        echo ERROR: WSL import failed.
        pause
        exit /b 1
    )
) else (
    echo WSL distribution CMS-PhongThi already exists. Import skipped.
)

netsh advfirewall firewall delete rule name="LCOJ-CMS-LAN" >nul 2>&1
netsh advfirewall firewall add rule name="LCOJ-CMS-LAN" dir=in action=allow protocol=TCP localport=8888,8890,8891 profile=any
if errorlevel 1 (
    echo ERROR: Could not create the Windows Firewall rule.
    pause
    exit /b 1
)

echo Initial setup completed.
echo Restart Windows if WSL2 requested a system update.
pause
exit /b 0
