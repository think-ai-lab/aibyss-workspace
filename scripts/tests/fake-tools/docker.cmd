@echo off
set "FAKE_TOOL_ARGS=%*"
pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0fake-tool.ps1" docker
exit /b %ERRORLEVEL%
