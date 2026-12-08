@echo off
chcp 65001 >nul
title L3 isolated user session - ClashAutoNodeL3
echo ============================================================
echo  L3 isolated user session
echo  Expected identity: VVENHONGFEI2\ClashAutoNodeL3
echo ============================================================
whoami
echo.
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0stageA3_user_prepare.ps1"
echo.
echo ============================================================
echo  Window stays open. Copy the result JSON path above.
echo ============================================================
pause
