@echo off
setlocal
title HybridAI v0.4.1 - Publish to GitHub (TheJarrettHood/Hybrid-AI)

echo ============================================================================
echo   PUBLISH HybridAI v0.4.1 ^& GLOBAL AI RULES TO GITHUB
echo   Target Repo: https://github.com/TheJarrettHood/Hybrid-AI (Public)
echo ============================================================================
echo.

set "SCRIPT_PATH=%~dp0scripts\publish-to-github.ps1"

if not exist "%SCRIPT_PATH%" (
    echo [ERROR] Could not find publish script at:
    echo   %SCRIPT_PATH%
    echo Make sure you extracted the entire ZIP file first.
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%"
set "EXIT_CODE=%ERRORLEVEL%"

echo.
pause
exit /b %EXIT_CODE%
