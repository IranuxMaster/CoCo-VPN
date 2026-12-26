rem CoCo VPN only: other VPN apps must stay as they are. The installer looks for this line (controlscript.js).
rem Define directories for logs
set "USER_ORG_DIR=%AppData%\CoCoVPN"
set "USER_APP_DIR=%USER_ORG_DIR%\CoCoVPN"
set "SYS_APP_DIR=%ProgramData%\CoCoVPN"

taskkill /IM "CoCoVPN.exe" /F
sc stop CoCoVPN-service
rem The service releases the split tunnel driver when it stops by itself
for /L %%i in (1,1,15) do (
    sc query CoCoVPN-service | find "STOPPED" >nul && goto stopped
    ping -n 2 127.0.0.1 >nul
)
:stopped
sc delete CoCoVPN-service
sc stop AmneziaWGTunnel$CoCoVPN
sc delete AmneziaWGTunnel$CoCoVPN
taskkill /IM "CoCoVPN-service.exe" /F
sc stop CoCoVPNSplitTunnel
sc delete CoCoVPNSplitTunnel

rem Delete the service log under ProgramData
if exist "%SYS_APP_DIR%\log" rmdir /S /Q "%SYS_APP_DIR%\log"
rem Under ProgramData, what the service moved aside belongs to somebody else: only empty folders go
for /D %%i in ("%SYS_APP_DIR%\log.old-*" "%SYS_APP_DIR%.old-*") do rd "%%i" 2>nul
rem Inside the installation folder: the service's own working folder, with everything in it
for /D %%i in ("%~dp0run" "%~dp0run.old-*") do rmdir /S /Q "%%i"
rem Try to remove application dir if empty
rd "%SYS_APP_DIR%" 2>nul

rem Delete client logs under current user's AppData\Roaming (Organization\Application)
if exist "%USER_APP_DIR%\log" rmdir /S /Q "%USER_APP_DIR%\log"
rem Try to remove app and org directories if empty
rd "%USER_APP_DIR%" 2>nul
rd "%USER_ORG_DIR%" 2>nul

exit /b 0
