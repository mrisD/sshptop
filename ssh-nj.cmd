@echo off
rem natapp ssh helper - see ssh-nj.ps1
rem usage: ssh-nj.cmd <host:port> [-User <name>] [-NoConnect]
rem   e.g. ssh-nj.cmd your-free.natappfree.cc:33436 -User dky
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ssh-nj.ps1" %*
if errorlevel 1 pause
