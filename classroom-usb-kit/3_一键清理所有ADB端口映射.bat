@echo off
setlocal
title [3] Clear All Classroom USB ADB Tunnels (19999 / 8765)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0usb_tunnel.ps1" -Mode clear %*
echo.
pause
endlocal
