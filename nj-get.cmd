@echo off
rem Download files from the board through the tunnel
rem   nj-get.cmd <remote-path> [local-path]
rem   nj-get.cmd /home/user/out.log C:\work\
if "%~1"=="" (
  echo usage: nj-get.cmd ^<remote-path^> [local-path]
  echo        local-path defaults to current directory
  exit /b 2
)
set "LOCAL=%~2"
if "%LOCAL%"=="" set "LOCAL=."
scp -r "nj:%~1" "%LOCAL%"
if errorlevel 1 pause
