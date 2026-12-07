@echo off
rem Reset the USB path when the phone cannot reach the daemon:
rem  - restarts the adb server to clear stale half-open tunnels
rem  - restarts touchpad-helper so port 4321 gets a fresh listener
rem  - re-applies `adb reverse tcp:4321 tcp:4321`
setlocal EnableExtensions EnableDelayedExpansion
title To Board - reset USB

set "HERE=%~dp0"
set "EXE="
if exist "%HERE%touchpad-helper.exe"       set "EXE=%HERE%touchpad-helper.exe"
if exist "%HERE%build\touchpad-helper.exe" set "EXE=%HERE%build\touchpad-helper.exe"
if not defined EXE (
    echo [reset-usb] touchpad-helper.exe not found.
    echo             Build it first with native\build_windows.bat.
    ping -n 6 127.0.0.1 >nul
    exit /b 1
)

where adb >nul 2>&1
if errorlevel 1 (
    echo [reset-usb] adb not found in PATH.
    echo             Install Android platform-tools and enable USB debugging.
    ping -n 6 127.0.0.1 >nul
    exit /b 1
)

echo [1/5] Stopping adb server to clear stale USB tunnels...
adb kill-server >nul 2>&1

echo [2/5] Stopping touchpad-helper...
taskkill /F /IM touchpad-helper.exe >nul 2>&1
ping -n 2 127.0.0.1 >nul

echo [3/5] Starting adb server...
adb start-server >nul 2>&1

echo [4/5] Starting touchpad-helper hidden...
powershell -NoProfile -WindowStyle Hidden -Command "Start-Process -FilePath '%EXE%' -ArgumentList '--listen','4321','--host','0.0.0.0' -WindowStyle Hidden"
ping -n 2 127.0.0.1 >nul

echo [5/5] Waiting for an authorized USB device...
set "TRIES=0"
:waitdevice
adb devices | findstr /R /C:"device$" >nul 2>&1
if not errorlevel 1 goto :reverse
set /a TRIES+=1
if !TRIES! GEQ 15 goto :nodevice
ping -n 2 127.0.0.1 >nul
goto :waitdevice

:reverse
adb reverse tcp:4321 tcp:4321 >nul 2>&1
if errorlevel 1 (
    echo [reset-usb] Failed to apply adb reverse.
    echo             Reconnect the phone and authorize USB debugging.
    ping -n 6 127.0.0.1 >nul
    exit /b 1
)
echo [reset-usb] Done. Phone 127.0.0.1:4321 -^> PC 127.0.0.1:4321.
echo             The app should reconnect automatically.
echo.
ping -n 6 127.0.0.1 >nul
exit /b 0

:nodevice
echo [reset-usb] Daemon restarted, but no authorized USB device appeared after 15s.
echo             Connect the phone, enable USB debugging, then run this again.
echo.
ping -n 6 127.0.0.1 >nul
exit /b 1
