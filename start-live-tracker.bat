@echo off
setlocal
title IWS Log Tracker - Local Live Watcher
cd /d "%~dp0"

echo Starting IWS Log Tracker (local-only, zero install)...
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0live-server.ps1" -OpenBrowser

if %ERRORLEVEL% NEQ 0 (
    echo.
    echo ==========================================================
    echo  PowerShell live watcher could not start on this laptop.
    echo  Corporate policy may block .bat or PowerShell scripts.
    echo.
    echo  FALLBACK: Double-click "iws-tracker.html" directly!
    echo  It works 100%% offline in Edge or Chrome with no scripts.
    echo ==========================================================
    echo.
    pause
)
