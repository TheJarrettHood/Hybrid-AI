@echo off
setlocal
title HybridAI v0.4.0 - Automated Setup

echo ============================================================================
echo   HybridAI v0.4.0 - AUTOMATED WINDOWS 11 INSTALLER
echo   Tier 1: Qwen3.5 4B  ^|  Tier 2: Ternary Bonsai 2.5 27B
echo   Tier 3: Gemini Pro OR Claude (selectable during setup)
echo   Requirement: Discrete GPU with 16 GB+ Dedicated VRAM
echo   Global Rules Auto-Sync: https://github.com/TheJarrettHood/Hybrid-AI
echo ============================================================================
echo.
echo Starting PowerShell setup with ExecutionPolicy Bypass...
echo (This window will stay open when finished so you can review all output.)
echo.

set "SCRIPT_PATH=%~dp0scripts\setup-hybridai.ps1"

if not exist "%SCRIPT_PATH%" (
    echo [ERROR] Could not find setup script at:
    echo   %SCRIPT_PATH%
    echo Make sure you extracted the entire ZIP file before running this launcher.
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%"
set "EXIT_CODE=%ERRORLEVEL%"

echo.
if "%EXIT_CODE%"=="0" (
    echo ============================================================================
    echo   HybridAI v0.4.0 completed. You may now close this window.
    echo ============================================================================
) else (
    echo ============================================================================
    echo   HybridAI v0.4.0 stopped with exit code %EXIT_CODE%. Review messages above.
    echo ============================================================================
)
echo.
pause
exit /b %EXIT_CODE%
