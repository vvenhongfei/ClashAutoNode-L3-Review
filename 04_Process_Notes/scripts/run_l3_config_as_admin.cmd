@echo off
chcp 65001 >nul
title Run L3 config-only launch as ClashAutoNodeL3 (runas)
echo This launches the EXE under ClashAutoNodeL3 for SECRET ENTRY ONLY.
echo A password prompt appears; type the ClashAutoNodeL3 password (hidden).
echo.
runas /user:ClashAutoNodeL3 "C:\ProgramData\ClashAutoNode-L3\scripts\l3_config_launch_and_verify.cmd"
echo.
pause
