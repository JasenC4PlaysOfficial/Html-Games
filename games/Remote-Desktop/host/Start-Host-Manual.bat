@echo off
title Remote Desktop Host
rem Fallback: starts the host and lets YOU pick which single screen to share in the browser's own dialog.
rem Only needed if Start-Host.bat does not manage to share the screen by itself.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0RemoteDesktopHost.ps1" -Manual %*
if errorlevel 1 pause
