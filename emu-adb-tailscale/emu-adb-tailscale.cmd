@echo off
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0emu-adb-tailscale.ps1" %*
exit /b %ERRORLEVEL%
