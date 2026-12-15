@echo off
rem Puts Windows' administrator prompts back on their separate dimmed screen (the Windows default).
rem Undoes Show-Admin-Prompts.bat. Run this AT THE PC: Windows asks permission first.
set "RD_SELF=%~f0"
fltmc >nul 2>&1
if errorlevel 1 (
  if "%~1"=="again" (
    echo Windows did not give administrator rights, so nothing was changed.
    pause
    exit /b 1
  )
  echo Windows will now ask for permission. Answer it at this PC.
  powershell -NoProfile -Command "try { Start-Process -FilePath $env:RD_SELF -ArgumentList 'again' -Verb RunAs } catch { exit 1 }"
  if errorlevel 1 (
    echo Permission was not given, so nothing was changed.
    pause
  )
  exit /b
)
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" /v PromptOnSecureDesktop /t REG_DWORD /d 1 /f >nul
if errorlevel 1 (
  echo Something went wrong - nothing was changed.
) else (
  echo Done. Administrator prompts are back on Windows' separate dimmed screen.
)
pause
