@echo off
rem ------------------------------------------------------------------
rem One-stop Windows setup for the touchpad LAN daemon.
rem  - locates touchpad-helper.exe (next to this script, or in build\)
rem  - opens inbound TCP 4321 in Windows Firewall (needs admin once)
rem  - optionally registers the daemon to start hidden at login
rem  - starts the daemon hidden in the background right now
rem ------------------------------------------------------------------
setlocal
title Touchpad helper setup

set "HERE=%~dp0"

rem ---- locate the daemon --------------------------------------------------
set "EXE="
if exist "%HERE%touchpad-helper.exe"       set "EXE=%HERE%touchpad-helper.exe"
if exist "%HERE%build\touchpad-helper.exe" set "EXE=%HERE%build\touchpad-helper.exe"

if defined EXE goto :found
if not exist "%HERE%build_windows.bat" goto :nofind

echo touchpad-helper.exe not found next to setup.bat.
echo Building it now...
call "%HERE%build_windows.bat"
if exist "%HERE%build\touchpad-helper.exe" set "EXE=%HERE%build\touchpad-helper.exe"
if defined EXE goto :found

:nofind
echo.
echo Could not find touchpad-helper.exe. Copy setup.bat next to the exe
echo and re-run, or run build_windows.bat first.
echo.
pause
exit /b 1

:found
echo Using daemon: %EXE%
echo.

rem ---- firewall rule (elevated, once) ------------------------------------
echo [1/4] Firewall...
netsh advfirewall firewall show rule name="Touchpad-4321" >nul 2>&1
if errorlevel 1 goto :addrule
echo       Rule Touchpad-4321 already exists.
goto :afterfire

:addrule
echo       Adding rule 'Touchpad-4321' (inbound TCP 4321) - accept the UAC prompt.
powershell -NoProfile -Command "Start-Process netsh -ArgumentList 'advfirewall','firewall','add','rule','name=Touchpad-4321','dir=in','action=allow','protocol=TCP','localport=4321' -Verb RunAs -Wait"
netsh advfirewall firewall show rule name="Touchpad-4321" >nul 2>&1
if errorlevel 1 echo       WARNING: rule not created. Run this script as Administrator (right-click, Run as administrator).
:afterfire
echo.

rem ---- USB forwarding (best effort) ---------------------------------------
echo [2/4] USB forwarding (adb reverse)...
where adb >nul 2>&1
if errorlevel 1 (
    echo       adb not found in PATH - skipped ^(LAN/Wi-Fi mode still works^).
    goto :afterusb
)
adb reverse tcp:4321 tcp:4321 >nul 2>&1
if errorlevel 1 (
    echo       No USB device / debugging not authorized - daemon will retry.
    echo       Connect the phone; no manual adb command needed.
) else (
    echo       Active: phone 127.0.0.1:4321 -^> this PC 127.0.0.1:4321.
)
:afterusb
echo.

rem ---- optional startup registration -------------------------------------
echo [3/4] Auto-start on login?
set /P ADD=[Y/N]? 
if /I "%ADD%"=="Y" goto :addstartup
echo       Skipped.
goto :afterstart

:addstartup
set "STARTUP=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
rem Migration: old installs used a .bat that flashed a console window.
if exist "%STARTUP%\touchpad-daemon.bat" del "%STARTUP%\touchpad-daemon.bat"
>  "%STARTUP%\touchpad-daemon.vbs" echo Set sh = CreateObject("WScript.Shell")
>> "%STARTUP%\touchpad-daemon.vbs" echo sh.Run """%EXE%"" --listen 4321 --host 0.0.0.0", 0, False
echo       Added touchpad-daemon.vbs to your Startup folder (hidden, no console).
:afterstart
echo.

rem ---- start it now ------------------------------------------------------
echo [4/4] Starting daemon...
netstat -ano | findstr ":4321" | findstr "LISTENING" >nul 2>&1
if errorlevel 1 goto :launch
echo       Port 4321 already in use - daemon may already be running.
goto :done

:launch
rem Start it with a hidden window so no console stays on screen.
powershell -NoProfile -WindowStyle Hidden -Command "Start-Process -FilePath '%EXE%' -ArgumentList '--listen','4321','--host','0.0.0.0' -WindowStyle Hidden"
echo       Daemon running hidden in the background on 0.0.0.0:4321.

:done
echo.
echo Done. On the phone: open the app, Settings, tap Scan.
echo It should discover this laptop on the same hotspot/wifi and connect.
echo.
pause