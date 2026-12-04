@echo off
rem Makes the host start by itself every time you sign in to Windows.
rem Undo it with Remove-From-Startup.bat.
set "RD_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Startup')) 'Remote Desktop Host.lnk')); $s.TargetPath = (Join-Path $env:RD_DIR 'Start-Host.bat'); $s.WorkingDirectory = $env:RD_DIR; $s.WindowStyle = 7; $s.Save()"
if errorlevel 1 (
  echo Something went wrong - the startup shortcut was not created.
) else (
  echo Done. The host will start by itself each time you sign in to Windows.
  echo Run Start-Host.bat once first if you have not chosen a password yet.
)
pause
