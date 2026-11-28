@echo off
setlocal
chcp 65001 >nul
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\build_android.ps1"
if errorlevel 1 (
  echo.
  echo Android build failed. Review the error above.
  pause
  exit /b 1
)
echo.
echo Android build completed.
pause
