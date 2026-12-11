@echo off
setlocal
title [1/2] Phone Agent to PC Bridge ONLY (reverse 19999)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bridge_server.ps1" %*
if errorlevel 1 pause
endlocal
