@echo off
rem Opens RoboPaste. No administrator password needed.
set "TARGET="
for /f "delims=" %%F in ('dir /b /o-n "%~dp0Tool files\RoboPaste.v*.ps1" 2^>nul') do (
    if not defined TARGET set "TARGET=%~dp0Tool files\%%F"
)
if not defined TARGET (
    echo.
    echo   RoboPaste is still inside the zip file.
    echo   Right-click the zip, choose "Extract All", then open START HERE in the new folder.
    echo.
    pause
    exit /b 1
)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%TARGET%" %*
