@echo off
rem ---------------------------------------------------------------------------
rem  Launch the Eggy Party (party_pc) PC client.
rem  Double-click this file, or run it from a terminal. All arguments are
rem  forwarded to launch_party_pc.ps1, e.g.:
rem      launch_party_pc.cmd -Action status
rem      launch_party_pc.cmd -Action stop
rem      launch_party_pc.cmd -WaitSeconds 90
rem  The game is started detached: closing this window does NOT close the game.
rem ---------------------------------------------------------------------------
setlocal
set "PS1=%~dp0launch_party_pc.ps1"
if not exist "%PS1%" (
    echo [ERROR] launch_party_pc.ps1 was not found next to this script.
    pause
    exit /b 1
)

where pwsh.exe >nul 2>nul
if errorlevel 1 goto use_windows_powershell
pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
goto done

:use_windows_powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*

:done
if errorlevel 1 pause
endlocal
exit /b 0
