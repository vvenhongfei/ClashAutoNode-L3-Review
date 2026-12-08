@echo off
chcp 65001 >nul
title L3 ONE-SHOT RUN - ClashAutoNodeL3 (read-only, <=10min/20MB)
set "CLASHAUTONODE_DATA=%LOCALAPPDATA%\ClashAutoNode-L3\data"
set "PSExecutionPolicyPreference=Bypass"
echo ============================================================
echo  L3 ONE-SHOT controlled run under: %USERNAME%
echo  DataDir: %CLASHAUTONODE_DATA%
echo  HARD RULES:
echo   - Do NOT click switch / apply / auto-select / speedtest.
echo   - The runner starts the app ONCE and performs one read-only
echo     delay sample through the GET-only gateway.
echo   - Budget 10 minutes / 20 MB; 16 MB warning.
echo   - When observation is done, close the app and choose EXIT.
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0l3_run_once.ps1"
echo.
echo Window stays open. Copy the runDir path above if needed.
pause
