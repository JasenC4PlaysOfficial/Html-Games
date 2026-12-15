@echo off
rem Makes Windows show its administrator prompts ("Do you want to allow this app to make changes to your
rem device?") as a normal window instead of on a separate dimmed screen. Then the Remote Desktop host can
rem show them to you, and the rest of the PC stays usable while one waits. They still have to be answered
rem at the PC. Run this AT THE PC: Windows asks permission first, on that dimmed screen.
rem Undo-Show-Admin-Prompts.bat puts it back.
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
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" /v PromptOnSecureDesktop /t REG_DWORD /d 0 /f >nul
if errorlevel 1 (
  echo Something went wrong - nothing was changed.
) else (
  echo Done. Administrator prompts now show as a normal window, so you can see
  echo them from Remote Desktop. They still have to be answered at the PC.
  echo Undo-Show-Admin-Prompts.bat puts it back.
)
pause
