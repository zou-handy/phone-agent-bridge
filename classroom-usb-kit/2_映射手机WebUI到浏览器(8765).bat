@echo off
setlocal
title [2/2] Phone WebUI Browser ONLY (forward 8765)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0usb_tunnel.ps1" -Mode webui %*
if errorlevel 1 pause
endlocal
