@echo off
rem Apply `adb reverse` so the phone can reach this PC over USB.
rem The daemon itself only speaks TCP; USB has no TCP route without this.
setlocal
set "PORT=%~1"
if "%PORT%"=="" set "PORT=4321"

where adb >nul 2>&1
if errorlevel 1 (
    echo [adb-reverse] adb not found in PATH.
    echo               Install Android platform-tools, then enable USB debugging.
    exit /b 1
)

adb reverse tcp:%PORT% tcp:%PORT% >nul 2>&1
if errorlevel 1 (
    echo [adb-reverse] Failed. Connect the phone via USB and authorize debugging.
    echo               If several devices are attached, use: adb -s ^<serial^> reverse ...
    exit /b 1
)

echo [adb-reverse] USB active: phone 127.0.0.1:%PORT% -^> this PC 127.0.0.1:%PORT%
