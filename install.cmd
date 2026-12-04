@echo off
rem natapp SSH installer (wrapper) - see install.ps1
rem
rem deploy:  install.cmd -Target <ip> -SshUser <user> -Token <token> [-IdentityFile <key>]
rem config:  install.cmd -Addr <host:port> -User <user> [-IdentityFile <key>]
rem remove:  install.cmd -Target <ip> -SshUser <user> [-IdentityFile <key>] -Uninstall
rem
rem no args -> prints usage
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
if errorlevel 1 pause
