@echo off
chcp 65001 >nul
title Run A3 as ClashAutoNodeL3 (runas)
echo This launches the isolated-user prepare script under ClashAutoNodeL3.
echo A password prompt appears below; type the ClashAutoNodeL3 password (hidden).
echo.
runas /user:ClashAutoNodeL3 "C:\ProgramData\ClashAutoNode-L3\scripts\l3_user_session.cmd"
echo.
echo If runas failed (e.g. wrong password), read the message above and retry.
pause
