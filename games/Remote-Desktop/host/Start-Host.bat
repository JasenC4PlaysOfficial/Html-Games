@echo off
title Remote Desktop Host
rem Starts the host on this PC. Every monitor is shared automatically, so whoever connects can
rem switch between them. Leave the windows that open running (minimised is fine).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0RemoteDesktopHost.ps1" %*
if errorlevel 1 pause
