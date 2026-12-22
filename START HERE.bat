@echo off
setlocal EnableExtensions DisableDelayedExpansion
rem Opens RoboPaste. No administrator password needed.
rem Runs the newest "RoboPaste.vX.Y.ps1": highest X, then highest Y.
set "NEWEST="
set "RULE="
set "MARKED="
set "BESTKEY=0"
for /f "delims=" %%F in ('dir /b /a-d "%~dp0Tool files\RoboPaste.v*.ps1" 2^>nul ^| findstr /r /i /x "RoboPaste\.v[0-9][0-9]*\.[0-9][0-9]*\.ps1"') do call :consider "%%F"
if not defined NEWEST (
    echo.
    echo   RoboPaste is still inside the zip file.
    echo   Right-click the zip, choose "Extract All", then open START HERE in the new folder.
    echo.
    pause
    exit /b 1
)
set "TARGET=%~dp0Tool files\%NEWEST%"
set "PSEXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
echo Starting RoboPaste...

rem A company policy can stop the script before its first line runs, and then nothing at all would appear. Ask first.
set "CHECK="
set "WHY="
if exist "%PSEXE%" for /f "usebackq delims=" %%R in (`%PSEXE% -NoProfile -ExecutionPolicy Bypass -Command "$web = 0; if (Get-Item -LiteralPath $env:TARGET -Stream Zone.Identifier -ErrorAction SilentlyContinue) { $web = 1 }; 'check', $ExecutionContext.SessionState.LanguageMode, (Get-ExecutionPolicy -Scope MachinePolicy), (Get-ExecutionPolicy -Scope UserPolicy), $web -join ' '" 2^>nul`) do set "CHECK=%%R"
for /f "tokens=1-5" %%A in ("%CHECK%") do if "%%A"=="check" call :judge %%B %%C %%D %%E
if not defined RULE set "WHY=Windows PowerShell is missing or blocked on this PC."
if defined WHY goto :blocked
rem conhost --headless: no console window next to RoboPaste. It fills in anything between percent signs, so the path is a relative one.
start "" /d "%~dp0." "%SystemRoot%\System32\conhost.exe" --headless "%PSEXE%" -NoProfile -ExecutionPolicy Bypass -STA -File "Tool files\%NEWEST%" %*
exit /b

:blocked
echo.
echo   RoboPaste cannot start here.
echo   %WHY%
if defined MARKED (
    echo   Right-click the zip you downloaded, choose Properties, tick Unblock and click OK.
    echo   Then extract it again and open START HERE in the new folder.
) else (
    echo   Ask whoever manages this PC to allow it. An antivirus program can cause this too.
)
echo.
pause
exit /b 1

:judge
rem Gets: language mode, policy for the PC, policy for the user (the PC one wins), 1 when Windows marked the script as downloaded.
set "RULE=%~2"
if /i "%RULE%"=="Undefined" set "RULE=%~3"
if /i not "%~1"=="FullLanguage" set "WHY=This PC only allows approved scripts (PowerShell language mode: %~1)."
if /i "%RULE%"=="Restricted" set "WHY=A company policy on this PC blocks PowerShell scripts (%RULE%)."
if /i "%RULE%"=="AllSigned" set "WHY=A company policy on this PC blocks PowerShell scripts without a signature (%RULE%)."
if defined WHY exit /b
if not "%~4"=="1" exit /b
if /i "%RULE%"=="RemoteSigned" set "MARKED=1"
if /i "%RULE%"=="Unrestricted" set "MARKED=1"
if defined MARKED set "WHY=A policy on this PC blocks scripts that were downloaded from the internet (%RULE%)."
exit /b

:consider
rem Pad both numbers with zeros so that 0.10 sorts after 0.9.
for /f "tokens=2,3 delims=." %%A in ("%~1") do (
    set "MAJOR=%%A"
    set "REV=0000000000%%B"
)
set "MAJOR=0000000000%MAJOR:~1%"
set "KEY=%MAJOR:~-10%.%REV:~-10%"
if "%KEY%" gtr "%BESTKEY%" (
    set "BESTKEY=%KEY%"
    set "NEWEST=%~1"
)
exit /b
