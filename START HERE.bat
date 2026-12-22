@echo off
setlocal EnableExtensions DisableDelayedExpansion
rem Opens RoboPaste. No administrator password needed.
rem Runs the newest "RoboPaste.vYYYY-MM-DD.N.ps1": latest date, then highest N.
set "NEWEST="
set "BESTKEY=0"
for /f "delims=" %%F in ('dir /b /a-d "%~dp0Tool files\RoboPaste.v*.ps1" 2^>nul ^| findstr /r /i /x "RoboPaste\.v[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\.[0-9][0-9]*\.ps1"') do call :consider "%%F"
if not defined NEWEST (
    echo.
    echo   RoboPaste is still inside the zip file.
    echo   Right-click the zip, choose "Extract All", then open START HERE in the new folder.
    echo.
    pause
    exit /b 1
)
set "TARGET=%~dp0Tool files\%NEWEST%"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%TARGET%" %*
exit /b

:consider
rem Pad N with zeros so that .10 sorts after .9.
for /f "tokens=2,3 delims=." %%A in ("%~1") do (
    set "DATEPART=%%A"
    set "REV=0000000000%%B"
)
set "KEY=%DATEPART%.%REV:~-10%"
if "%KEY%" gtr "%BESTKEY%" (
    set "BESTKEY=%KEY%"
    set "NEWEST=%~1"
)
exit /b
