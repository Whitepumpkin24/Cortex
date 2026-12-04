@echo off
setlocal
:: Launches Cortex.ps1 as Administrator (UAC prompt) with no PowerShell/Terminal window.
:: Execution policy bypass applies to this one process only.
:: Sysnative reaches the native system directory when launched by a 32-bit installer.
set "CORTEX_SYSTEM=%SystemRoot%\System32"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "CORTEX_SYSTEM=%SystemRoot%\Sysnative"
set "CORTEX_SCRIPT=%~dp0Cortex.ps1"
"%CORTEX_SYSTEM%\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -WindowStyle Hidden -Command "$sys=[Environment]::SystemDirectory; $hostExe=Join-Path $sys 'conhost.exe'; $psExe=Join-Path $sys 'WindowsPowerShell\v1.0\powershell.exe'; $q=[char]34; $launchArgs='--headless '+$q+$psExe+$q+' -NoProfile -STA -ExecutionPolicy Bypass -File '+$q+$env:CORTEX_SCRIPT+$q; Start-Process -FilePath $hostExe -Verb RunAs -ArgumentList $launchArgs -ErrorAction Stop"
exit /b %errorlevel%
