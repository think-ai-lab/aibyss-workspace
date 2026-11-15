@echo off
rem Runs a child pwsh of the script tests on a UTF-8 console (see Invoke-ChildScript in _harness.ps1).
rem chcp is called by its full path because some tests empty PATH.
rem The command line arrives in an environment variable and is read with delayed expansion, because cmd
rem parses batch arguments again and would split them at special characters in a path.
"%SystemRoot%\System32\chcp.com" 65001 >nul
setlocal EnableDelayedExpansion
!AIBYSS_CHILD_COMMAND!
exit /b !ERRORLEVEL!
