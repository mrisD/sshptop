@echo off
rem Upload files to the board through the tunnel
rem   nj-put.cmd <local-path> [remote-path]
rem   nj-put.cmd C:\work\test.py /home/user/
if "%~1"=="" (
  echo usage: nj-put.cmd ^<local-path^> [remote-path]
  echo        remote-path defaults to ~/
  exit /b 2
)
set "REMOTE=%~2"
if "%REMOTE%"=="" set "REMOTE=~/"
scp -r "%~1" "nj:%REMOTE%"
if errorlevel 1 pause
