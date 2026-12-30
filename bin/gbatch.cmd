@echo off
setlocal
set "SCRIPT=%~dp0gbatch"
where py >nul 2>&1
if %errorlevel%==0 (
  py -3 "%SCRIPT%" %*
  exit /b %errorlevel%
)
python "%SCRIPT%" %*
exit /b %errorlevel%
