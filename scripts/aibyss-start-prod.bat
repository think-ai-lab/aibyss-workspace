@echo off
REM Start the A.I.byss Suite in prod mode (for Stream Deck or a double click).
REM "start" opens a new visible console even if the caller hides its own window.
REM "cmd /k" keeps that console open, so a red failure list stays readable.
start "aibyss" cmd /k pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0aibyss.ps1" start prod -Irodori
