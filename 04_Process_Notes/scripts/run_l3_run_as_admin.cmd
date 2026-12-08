@echo off
chcp 65001 >nul
title Launch L3 ONE-SHOT run as ClashAutoNodeL3 (runas)
echo This launches the single controlled L3 run under ClashAutoNodeL3.
echo A password prompt appears below; type the ClashAutoNodeL3 password (hidden).
echo.
runas /user:ClashAutoNodeL3 "C:\ProgramData\ClashAutoNode-L3\scripts\l3_run_once.cmd"
echo.
echo If runas failed (wrong password), read the message and retry.
pause
