@echo off
rem Start the OneDragon game-recognition MCP server (http://127.0.0.1:23001/mcp).
rem Keep this window open while Claude needs to see the game. Close it to stop.
rem Keep this file ASCII-only: cmd.exe mis-reads non-ASCII text in batch files.
setlocal
set "SCRIPT_DIR=%~dp0"
for %%I in ("%SCRIPT_DIR%..\..") do set "REPO_ROOT=%%~fI"
cd /d "%REPO_ROOT%"
set "PYTHONPATH=src"
title OneDragon MCP server :23001
"%USERPROFILE%\.local\bin\uv.exe" run --no-sync python -m zzz_od.backend.entry.server
pause
endlocal
