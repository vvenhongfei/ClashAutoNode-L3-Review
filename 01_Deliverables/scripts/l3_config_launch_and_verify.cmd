@echo off
chcp 65001 >nul
title L3 CONFIG-ONLY launch (no switch / no speedtest)
set "CLASHAUTONODE_DATA=%LOCALAPPDATA%\ClashAutoNode-L3\data"
set "PSExecutionPolicyPreference=Bypass"
echo  CLASHAUTONODE_DATA=%CLASHAUTONODE_DATA%
echo  PSExecutionPolicyPreference=Bypass (process-only, no registry change)
echo ============================================================
echo  CONFIG-ONLY launch under: %USERNAME%
echo  CLASHAUTONODE_DATA=%CLASHAUTONODE_DATA%
echo  Do NOT click switch / apply / auto-select / speedtest.
echo  Enter Secret, save, then close and choose EXIT.
echo ============================================================
echo.
start "" /wait "C:\ProgramData\ClashAutoNode-L3\bin\ClashAutoNode-v2.6.11.0.exe"
echo.
echo [launcher] EXE exited. Running A3 verification (Secret DPAPI)...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0stageA3_user_prepare.ps1"
echo.
pause
