@echo off
title Remote Desktop Host
rem Starts the host on this PC. Leave the black window open (minimised is fine); close it to stop.
rem The first time, it asks to download Cloudflare's tunnel program - answer Y.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0RemoteDesktopHost.ps1" %*
if errorlevel 1 pause
