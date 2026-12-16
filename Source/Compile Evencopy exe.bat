@echo off
:: Auto-run as admin
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting admin privileges...
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

echo Running ps2exe compiler...

powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -Command ^
"Invoke-ps2exe -inputFile '%~dp0Evencopy.ps1' ^
-outputFile '%~dp0Evencopy.exe' ^
-iconFile '%~dp0icon.ico' ^
-title 'Evencopy' ^
-description 'Exact 1:1 folder backup' ^
-product 'Evencopy' ^
-company 'Onemast' ^
-copyright '(c) 2026 Onemast' ^
-version '1.0.0.0' ^
-noConsole -STA -DPIAware -noOutput"

echo.
echo Done. Press any key to exit.
pause >nul