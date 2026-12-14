@echo off
setlocal
chcp 65001 >nul
set PYTHONUTF8=1
where py >nul 2>nul
if %ERRORLEVEL%==0 (
  py -3 "%~dp0scripts\vm_recovery.py" %*
) else (
  python "%~dp0scripts\vm_recovery.py" %*
)
set RC=%ERRORLEVEL%
if "%~1"=="" pause
exit /b %RC%
