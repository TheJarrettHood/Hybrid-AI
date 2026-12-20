@echo off
setlocal
title HybridAI v0.4.1 - Automated Setup

echo Starting HybridAI v0.4.1 setup...
echo.

set "SCRIPT_PATH=%~dp0scripts\setup-hybridai.ps1"

if not exist "%SCRIPT_PATH%" (
    echo [FAIL] Some setup files are missing.
    echo If you opened this from inside the ZIP file, right-click the ZIP, choose
    echo "Extract All", and run CLICK_HERE_TO_INSTALL.bat from the new folder.
    echo Missing file: "%SCRIPT_PATH%"
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%"
set "EXIT_CODE=%ERRORLEVEL%"

echo.
if "%EXIT_CODE%"=="0" (
    echo ============================================================================
    echo   Setup finished. You can close this window.
    echo ============================================================================
) else if "%EXIT_CODE%"=="2" (
    echo ============================================================================
    echo   Setup finished, but some things need fixing. See the [WARN] lines above.
    echo ============================================================================
) else (
    echo ============================================================================
    echo   Setup stopped before it finished. The last messages above say why.
    echo   It is safe to run it again. Anything already installed is skipped.
    echo   Logs: "%USERPROFILE%\HybridAIStack\logs"
    echo ============================================================================
)
echo.
pause
exit /b %EXIT_CODE%
