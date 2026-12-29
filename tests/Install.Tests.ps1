# Tests for the per-user install: script copy, right-click keys, Start menu shortcut, "Installed apps" entry, removal.
# Everything goes to a temp folder and test key names; the real RoboPaste is not touched. No window, no message box.
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Install.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"
$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$work = Join-Path ([IO.Path]::GetTempPath()) "RoboPasteInstall-$id"
$user = [Microsoft.Win32.Registry]::CurrentUser
$AppDir = "$work\appdir"; $StartMenuDir = "$work\programs"; $UninstallKey = "Software\RoboPasteTest-$id"
$RunKey = "Software\RoboPasteTest-$id-run"
$MenuKeys = @($MenuKeys | ForEach-Object { $_ -replace 'RIT\.RoboPaste$', "RIT.RoboPasteTest-$id" })
if (@($MenuKeys | Where-Object { $_ -notlike "*RIT.RoboPasteTest-$id" }).Count) { 'FAIL  test names were not set'; exit 1 }
$target = "$AppDir\RoboPaste.ps1"; $lnk = "$StartMenuDir\RoboPaste.lnk"
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"; $con = "$env:SystemRoot\System32\conhost.exe"
$run = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`""
$oldApp = $env:ROBOPASTE_APPDIR; $started = @()
function Get-Value([string]$Key, [string]$Name) { $k = $user.OpenSubKey($Key); if ($k) { $k.GetValue($Name); $k.Close() } }
function Get-Link { (New-Object -ComObject WScript.Shell).CreateShortcut($lnk) }
function Get-Names { @(Get-ChildItem -LiteralPath $AppDir -Force -ErrorAction SilentlyContinue | ForEach-Object Name | Sort-Object) -join ', ' }
function Test-Gone { @(@($MenuKeys) + $UninstallKey | Where-Object { $user.OpenSubKey($_) }).Count -eq 0 -and -not (Test-Path -LiteralPath $lnk) }
function Test-Same([string]$A, [string]$B) { [IO.File]::ReadAllText($A) -ceq [IO.File]::ReadAllText($B) }
try {
    [void][IO.Directory]::CreateDirectory($work); $env:ROBOPASTE_APPDIR = $AppDir

    # --- install ---
    Install-Menu
    Assert 'install: script and icon are copied, no temp file is left' ((Test-Same $target $tool.FullName) -and (Get-Names) -eq 'RoboPaste.ico, RoboPaste.ps1') (Get-Names)
    $ico = [IO.File]::ReadAllBytes("$AppDir\RoboPaste.ico")
    Assert 'install: icon is a multi-size ICO' ($ico.Length -gt 10000 -and [BitConverter]::ToUInt16($ico, 2) -eq 1 -and [BitConverter]::ToUInt16($ico, 4) -eq 9) "$($ico.Length) bytes, $([BitConverter]::ToUInt16($ico, 4)) images"
    Assert 'install: three menu keys' (@($MenuKeys | Where-Object { Get-Value "$_\command" '' }).Count -eq 3)
    Assert 'menu command is unchanged' ((Get-Value "$($MenuKeys[1])\command" '') -ceq "`"$con`" $run -Dest `"%1\.`"")
    Assert 'menu icon is RoboPaste' ((Get-Value $MenuKeys[1] 'Icon') -ieq "$AppDir\RoboPaste.ico") (Get-Value $MenuKeys[1] 'Icon')
    $l = Get-Link
    Assert 'shortcut: target' ($l.TargetPath -ieq $con) $l.TargetPath
    Assert 'shortcut: arguments, without -Dest' ($l.Arguments -ceq $run) $l.Arguments
    Assert 'shortcut: icon' ($l.IconLocation -ieq "$AppDir\RoboPaste.ico,0") $l.IconLocation
    Assert 'shortcut: working folder is not the app folder, which could then not be removed' ($l.WorkingDirectory -ieq $env:USERPROFILE) $l.WorkingDirectory
    $ran = & { function Start-Process { param($FilePath, $ArgumentList, $WorkingDirectory) "$FilePath|$ArgumentList|$WorkingDirectory" }; Start-InstalledCopy }
    Assert 'restart after an update opens the installed copy like the shortcut' ($ran -ceq "$con|$run|$($env:USERPROFILE)") $ran
    $want = [ordered]@{ DisplayName='RoboPaste'; DisplayVersion=$ScriptVersion.Substring(1); Publisher='Rubin IT and pupontech'
        DisplayIcon="$AppDir\RoboPaste.ico"; InstallLocation=$AppDir; URLInfoAbout='https://github.com/pupontech/RoboPaste'
        UninstallString="`"$con`" $run -Uninstall -Ask"; NoModify=1; NoRepair=1; EstimatedSize=[int][Math]::Ceiling((@(Get-ChildItem -LiteralPath $AppDir -Filter 'RoboPaste*' | Measure-Object Length -Sum)[0].Sum) / 1KB) }
    foreach ($n in $want.Keys) { $v = Get-Value $UninstallKey $n; Assert "Installed apps: $n" ($v -ceq $want[$n]) "$v" }
    $k = $user.OpenSubKey($UninstallKey)
    Assert 'Installed apps: the numbers are DWORDs' (@('NoModify','NoRepair','EstimatedSize' | Where-Object { "$($k.GetValueKind($_))" -ne 'DWord' }).Count -eq 0)
    $k.Close()

    # --- again ---
    Install-Menu
    Assert 'repeat install: same files, same shortcut, same entry' ((Get-Names) -eq 'RoboPaste.ico, RoboPaste.ps1' -and (Get-Link).Arguments -ceq $run -and (Get-Value $UninstallKey 'DisplayName') -eq 'RoboPaste') (Get-Names)

    # --- from what v0.3 left: old read-only copy, old DLL, Single in empty space, no shortcut, no entry ---
    Uninstall-Menu
    [void][IO.Directory]::CreateDirectory($AppDir)
    [IO.File]::WriteAllText($target, "`$ScriptVersion = 'v0.3'"); [IO.File]::SetAttributes($target, 'ReadOnly')
    [IO.File]::WriteAllText("$AppDir\RoboPaste.0123456789abcdef.dll", 'old'); [IO.File]::WriteAllText("$target.99999.tmp", 'half a cop')
    foreach ($key in $MenuKeys) { $x = $user.CreateSubKey($key); $x.SetValue('MultiSelectModel', 'Single'); $c = $x.CreateSubKey('command'); $c.SetValue('', 'old'); $c.Close(); $x.Close() }
    Assert 'upgrade: the old copy does not count as current' (-not (Test-MenuCurrent))
    Install-Menu
    Assert 'upgrade: new script, temp file gone' ((Test-Same $target $tool.FullName) -and -not (Test-Path -Path "$target.$PID*.tmp")) (Get-Names)
    Assert 'upgrade: menu repaired' ((Get-Value $MenuKeys[0] 'MultiSelectModel') -eq $null -and (Get-Value "$($MenuKeys[0])\command" '') -ne 'old')
    Assert 'upgrade: shortcut and entry added' ((Test-Path -LiteralPath $lnk) -and (Get-Value $UninstallKey 'DisplayVersion') -eq $ScriptVersion.Substring(1))

    # --- the shortcut alone fails ---
    Uninstall-Menu
    $keep = $StartMenuDir; $StartMenuDir = "$work\a-file"; [IO.File]::WriteAllText($StartMenuDir, 'not a folder')
    Install-Menu
    Assert 'no shortcut possible: everything else is installed' ((Test-Menu) -and (Test-Path -LiteralPath $target) -and (Get-Value $UninstallKey 'DisplayName') -eq 'RoboPaste')
    $StartMenuDir = $keep

    # --- remove, with files of someone else in the folder ---
    Install-Menu
    foreach ($f in 'settings.json','RoboPaste.0123456789abcdef.dll','notes.txt','other.dll','RoboPaste.x.dll_bak') { [IO.File]::WriteAllText("$AppDir\$f", 'x') }
    [void][IO.Directory]::CreateDirectory("$AppDir\sub"); [IO.File]::WriteAllText("$AppDir\sub\settings.json", 'x')
    [IO.File]::WriteAllText("$StartMenuDir\Other.lnk", 'x')
    Uninstall-Menu
    Assert 'remove: keys and shortcut are gone' (Test-Gone)
    Assert 'remove: other files stay' ((Get-Names) -eq 'notes.txt, other.dll, RoboPaste.x.dll_bak, sub' -and (Test-Path -LiteralPath "$AppDir\sub\settings.json") -and (Test-Path -LiteralPath "$StartMenuDir\Other.lnk")) (Get-Names)
    Remove-Item -LiteralPath $AppDir -Recurse -Force
    Uninstall-Menu
    Assert 'remove when nothing is installed: no error' (Test-Gone)

    # --- the installed script itself. A copy of the tool that only knows the test names, with the boxes replaced ---
    $text = [IO.File]::ReadAllText($tool.FullName)
    $patched = $text.Replace('RIT.RoboPaste', "RIT.RoboPasteTest-$id").Replace('Software\Microsoft\Windows\CurrentVersion\Uninstall\RoboPaste', $UninstallKey)
    $patched = $patched.Replace("[Environment]::GetFolderPath('Programs')", "'$($StartMenuDir.Replace("'","''"))'")
    $stub = "function Show-Box(`$Text) { Add-Content -LiteralPath '$work\boxes.txt' `$Text; if (`$env:ROBOPASTE_TEST_ANSWER) { `$env:ROBOPASTE_TEST_ANSWER } else { 'No' } }`r`nfunction Show-BoxUnused("
    $hold = "if (`$env:ROBOPASTE_TEST_HOLD) { [IO.File]::WriteAllText(`$env:ROBOPASTE_TEST_HOLD, 'up'); Start-Sleep 60 }`r`nif (`$LibOnly) { return }"
    $patched = $patched.Replace('function Show-Box(', $stub).Replace('if ($LibOnly) { return }', $hold)
    if ($patched -match 'RIT\.RoboPaste''|CurrentVersion\\Uninstall|GetFolderPath\(''Programs' -or -not $patched.Contains('Show-BoxUnused') -or -not $patched.Contains('ROBOPASTE_TEST_HOLD')) { throw 'The test copy was not prepared, so it will not be run' }
    [IO.File]::WriteAllText("$work\patched.ps1", $patched); $ScriptPath = "$work\patched.ps1"
    function Start-Installed([string]$Arguments, [string]$Folder = "$env:SystemRoot\System32") {      # where "Installed apps" starts it
        $p = Start-Process $con $Arguments -PassThru -WorkingDirectory $Folder; [void]$p.Handle
        if (-not $p.WaitForExit(30000)) { $p.Kill(); throw 'The installed script did not end' }
    }
    function Get-Boxes { if (Test-Path -LiteralPath "$work\boxes.txt") { @(Get-Content -LiteralPath "$work\boxes.txt") -join ' / '; Remove-Item -LiteralPath "$work\boxes.txt" } else { '' } }

    Install-Menu
    Start-Installed "$run -Uninstall"
    Assert 'installed script, -Uninstall: removes itself and everything, silently' ((Test-Gone) -and -not (Test-Path -LiteralPath $AppDir) -and (Get-Boxes) -eq '') (Get-Names)

    Install-Menu
    $cmd = (Get-Value $UninstallKey 'UninstallString') -replace '^"[^"]+" ', ''
    $env:ROBOPASTE_TEST_ANSWER = 'No'; Start-Installed $cmd; $asked = Get-Boxes
    Assert 'Uninstall button, No: asks once and changes nothing' ($asked -ceq 'Remove RoboPaste from this PC?' -and (Test-Menu) -and (Test-Path -LiteralPath $target) -and (Test-Path -LiteralPath $lnk)) $asked
    $env:ROBOPASTE_TEST_ANSWER = 'Yes'; Start-Installed $cmd; $asked = Get-Boxes
    Assert 'Uninstall button, Yes: asks, removes all, says so' ($asked -ceq 'Remove RoboPaste from this PC? / RoboPaste was removed from this PC.' -and (Test-Gone) -and -not (Test-Path -LiteralPath $AppDir)) "$asked | $(Get-Names)"

    # --- an update while a window from the installed copy is open (the hold line stands in for the window) ---
    Install-Menu
    $env:ROBOPASTE_TEST_HOLD = "$work\up.txt"
    $p = Start-Process $ps "-NoProfile -ExecutionPolicy Bypass -STA -File `"$target`"" -WorkingDirectory $AppDir -WindowStyle Hidden -PassThru; $started += $p
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath "$work\up.txt")) { if ($p.HasExited -or $clock.Elapsed.TotalSeconds -gt 30) { throw 'The installed script did not start' }; Start-Sleep -Milliseconds 100 }
    $env:ROBOPASTE_TEST_HOLD = $null
    [IO.File]::WriteAllText("$work\newer.ps1", "$patched`r`n# newer"); $ScriptPath = "$work\newer.ps1"
    Install-Menu
    Assert 'update with a window open: the copy is replaced' ((Test-Same $target $ScriptPath) -and -not (Test-Path -Path "$target.$PID*.tmp") -and -not $p.HasExited)
    Stop-Process -Id $p.Id -Force; [void]$p.WaitForExit(5000)

    # --- a window running the installed copy: remove, then add again, then remove ---
    $ScriptPath = $target
    Uninstall-Menu
    Assert 'removed by that window: nothing is left' ((Test-Gone) -and -not (Test-Path -LiteralPath $AppDir)) (Get-Names)
    Install-Menu
    Assert 'added again by that same window: the script is back' ((Test-Path -LiteralPath $target) -and (Test-Same $target "$work\newer.ps1") -and (Test-Menu) -and (Test-Path -LiteralPath $lnk))
    # Started from the Start menu, the processes sit in the folder, and Windows does not remove a folder in use.
    Start-Installed "$run -Uninstall" $AppDir
    Assert 'removed from inside its own folder: only the empty folder can stay' ((Test-Gone) -and (Get-Names) -eq '') (Get-Names)
    Install-Menu; Uninstall-Menu
    Assert 'full uninstall leaves nothing' ((Test-Gone) -and -not (Test-Path -LiteralPath $AppDir) -and @(Get-ChildItem -LiteralPath $StartMenuDir -Filter 'RoboPaste*').Count -eq 0)
    # A window of the installed copy, after RoboPaste was uninstalled somewhere else: no script to install from.
    $was = $ScriptPath; $ScriptPath = $target; $script:RemovedCopy = $null; $said = ''
    try { Install-Menu } catch { $said = $_.Exception.Message } finally { $ScriptPath = $was }
    Assert 'install without a script to copy: an error, and no menu entry that leads nowhere' ($said -like '*script is missing*' -and -not (Test-Menu)) $said
    Uninstall-Menu
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    $env:ROBOPASTE_APPDIR = $oldApp; $env:ROBOPASTE_TEST_ANSWER = $null; $env:ROBOPASTE_TEST_HOLD = $null
    foreach ($p in $started) { if (-not $p.HasExited) { $p.Kill(); [void]$p.WaitForExit(5000) } }
    foreach ($k in @($MenuKeys) + $UninstallKey) { $user.DeleteSubKeyTree($k, $false) }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
