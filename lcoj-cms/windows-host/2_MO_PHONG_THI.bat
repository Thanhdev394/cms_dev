@echo off
setlocal EnableExtensions EnableDelayedExpansion

net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this file as Administrator.
    pause
    exit /b 1
)

set "DISTRO_NAME=CMS-PhongThi"
set "CONTEST_ID=%~1"
if not defined CONTEST_ID (
    echo ERROR: Pass a CMS contest ID as the first argument.
    pause
    exit /b 2
)
set "WSL_IP="

for /f "tokens=1" %%I in ('wsl.exe -d "%DISTRO_NAME%" -- hostname -I 2^>nul') do (
    if not defined WSL_IP set "WSL_IP=%%I"
)
if not defined WSL_IP (
    echo ERROR: Could not read the current WSL2 IP address.
    pause
    exit /b 1
)

sc config iphlpsvc start= auto >nul 2>&1
sc start iphlpsvc >nul 2>&1

for %%P in (8888 8890 8891) do (
    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=%%P protocol=tcp >nul 2>&1
    netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=%%P connectaddress=!WSL_IP! connectport=%%P protocol=tcp
    if errorlevel 1 (
        echo ERROR: Could not configure portproxy for port %%P.
        pause
        exit /b 1
    )
)

netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=8889 protocol=tcp >nul 2>&1
rem Admin remains bound to WSL loopback and is not port-proxied to the LAN.

wsl.exe -d "%DISTRO_NAME%" -- bash /opt/lcoj-cms/core/manage_services.sh start "%CONTEST_ID%"
if errorlevel 1 (
    echo ERROR: CMS services did not start. Review WSL CMS logs before continuing.
    pause
    exit /b 1
)

powershell.exe -NoProfile -Command "$deadline = (Get-Date).AddSeconds(90); do { try { $response = Invoke-WebRequest -Uri 'http://127.0.0.1:8889/' -TimeoutSec 2 -UseBasicParsing; if ($response.StatusCode -eq 200) { exit 0 } } catch {}; Start-Sleep -Seconds 2 } while ((Get-Date) -lt $deadline); exit 1"
if errorlevel 1 (
    echo ERROR: Admin port 8889 did not return HTTP 200 within 90 seconds.
    pause
    exit /b 1
)

set "HOST_IP="
for /f "tokens=*" %%I in ('powershell.exe -NoProfile -Command "$config = Get-NetIPConfiguration | Where-Object { $_.NetAdapter.Status -eq [System.Net.NetworkInformation.OperationalStatus]::Up -and $_.IPv4DefaultGateway } | Select-Object -First 1; if ($config -and $config.IPv4Address) { $config.IPv4Address.IPAddress }"') do (
    if not defined HOST_IP set "HOST_IP=%%I"
)
if not defined HOST_IP set "HOST_IP=localhost"

echo WSL2 IP: !WSL_IP!
echo Teacher LAN address: !HOST_IP!
echo Contestant URL: http://!HOST_IP!:8888
echo Ranking URL: http://!HOST_IP!:8890
echo Proctor URL: http://!HOST_IP!:8891
start "" "http://localhost:8889/"
start "" "http://localhost:8890/"
exit /b 0
