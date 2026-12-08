@echo off
chcp 65001 >nul
title L3 R2 isolated-user prepare (no EXE launch)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0stageA3_user_prepare.ps1"
echo.
echo ============================================================
echo  Window stays open. Copy the result JSON path above, then
echo  press any key to close.
echo ============================================================
pause >nul
