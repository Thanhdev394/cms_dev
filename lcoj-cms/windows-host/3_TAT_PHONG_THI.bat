@echo off
setlocal EnableExtensions

net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this file as Administrator.
    pause
    exit /b 1
)

set "DISTRO_NAME=CMS-PhongThi"
wsl.exe -d "%DISTRO_NAME%" -- bash /opt/lcoj-cms/core/manage_services.sh stop
if errorlevel 1 (
    echo ERROR: CMS or PostgreSQL did not stop cleanly.
    echo WSL was left running to protect the PostgreSQL database.
    pause
    exit /b 1
)

for %%P in (8888 8890 8891) do (
    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=%%P protocol=tcp >nul 2>&1
)

wsl.exe --shutdown
if errorlevel 1 (
    echo ERROR: WSL shutdown failed.
    pause
    exit /b 1
)

echo CMS services and PostgreSQL have been stopped. WSL2 is shut down.
pause
exit /b 0
