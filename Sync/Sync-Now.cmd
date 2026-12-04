@echo off
node "%~dp0pull.mjs" --force
echo.
node "%~dp0pull.mjs" --status
echo.
pause
