@echo off
REM Stop the A.I.byss Suite, Redis included (for Stream Deck or a double click).
REM "start" opens a new visible console even if the caller hides its own window.
REM "cmd /k" keeps that console open, so the result stays readable.
start "aibyss" cmd /k pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0aibyss.ps1" stop -StopRedis
