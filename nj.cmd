@echo off
rem Shortcut for the natapp SSH tunnel (Host "nj" in %USERPROFILE%\.ssh\config)
rem
rem   nj.cmd                          -> interactive shell (double-click friendly)
rem   nj.cmd "uname -a"               -> run one command
rem   nj.cmd -L 8080:127.0.0.1:8080   -> forward board port 8080 to local 8080
rem   nj.cmd -D 1080                  -> SOCKS proxy on 127.0.0.1:1080
ssh nj %*
if errorlevel 1 pause
