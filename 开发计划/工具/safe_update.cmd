@echo off
rem OneDragon safe update launcher (wrapper for safe_update.ps1).
rem Keep this file ASCII-only: cmd.exe mis-reads non-ASCII text in batch files.
rem Usage: double-click (or desktop shortcut) = update safely, then start OneDragon.
rem        safe_update.cmd -DryRun          = rehearsal, changes nothing, does not start.
setlocal
set "SCRIPT_DIR=%~dp0"
for %%I in ("%SCRIPT_DIR%..\..") do set "REPO_ROOT=%%~fI"
title OneDragon safe update
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%safe_update.ps1" %*
if errorlevel 1 if "%~1"=="" (
    echo safe_update.ps1 failed. Starting OneDragon directly...
    start "" /d "%REPO_ROOT%" "%REPO_ROOT%\OneDragon-RuntimeLauncher.exe"
)
endlocal
