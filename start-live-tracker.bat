@echo off
setlocal
title IWS Log Tracker - Local Live Watcher
cd /d "%~dp0"

echo Starting IWS Log Tracker (local-only, zero install)...
echo Local API: http://localhost:48721/
echo Live UI:   https://petermagdy95.github.io/kipio-test/
echo (No log data is ever uploaded - your browser reads localhost directly.)
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0live-server.ps1" -OpenBrowser

if %ERRORLEVEL% NEQ 0 (
    echo.
    echo ==========================================================
    echo  PowerShell live watcher could not start on this laptop.
    echo  Corporate policy may block .bat or PowerShell scripts.
    echo.
    echo  FALLBACK OPTIONS:
    echo   1. Open https://petermagdy95.github.io/kipio-test/ and
    echo      click "Watch Files (Auto)" (zero scripts needed).
    echo   2. Or double-click "iws-tracker.html" offline.
    echo ==========================================================
    echo.
    pause
)
