@echo off
rem Stops the host from starting by itself when you sign in to Windows.
del "%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\Remote Desktop Host.lnk" 2>nul
echo Done. The host no longer starts by itself.
pause
