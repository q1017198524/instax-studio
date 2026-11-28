@echo off
setlocal
chcp 65001 >nul
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\build_windows.ps1"
if errorlevel 1 (
  echo.
  echo Windows build failed. Review the error above.
  pause
  exit /b 1
)
echo.
echo Windows build completed.
pause
