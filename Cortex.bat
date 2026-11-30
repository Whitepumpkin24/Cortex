@echo off
:: Launches Cortex.ps1 as Administrator (UAC prompt) with no PowerShell/Terminal window.
:: Execution policy bypass applies to this one process only.
powershell.exe -NoProfile -WindowStyle Hidden -Command "Start-Process conhost.exe -Verb RunAs -ArgumentList '--headless powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File \"%~dp0Cortex.ps1\"'"
exit /b