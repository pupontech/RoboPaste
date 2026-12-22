# Tests for starting up: the compiled-code cache, start-up errors, and robocopy ending together with the window.
# No Pester, no window, no registry; works only in a fresh temp folder (ROBOPASTE_APPDIR points the script there).
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Startup.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"

$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
function Start-Script([string]$File, [string]$More = '') { Start-Process $ps "-NoProfile -ExecutionPolicy Bypass -STA -File `"$File`" $More" -WindowStyle Hidden -PassThru }
function Get-Dlls { @(Get-ChildItem -LiteralPath $app -Filter 'RoboPaste.*.dll' -ErrorAction SilentlyContinue) }
function Get-Started {
    # One launch of the copy that stops where the window would start. Gives the name of the assembly each class came from.
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out }
    $p = Start-Script $copy; [void]$p.Handle
    if (-not $p.WaitForExit(60000)) { $p.Kill(); throw 'The script did not end in 60 seconds' }
    if ($p.ExitCode -or -not (Test-Path -LiteralPath $out)) { throw "The script ended with code $($p.ExitCode)" }
    @(Get-Content -LiteralPath $out)
}
function Test-Alive([int]$Id) { [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue) }

$work = Join-Path ([IO.Path]::GetTempPath()) ('RoboPasteTests-' + [guid]::NewGuid().ToString('N'))
$app = "$work\app"; $copy = "$work\copy.ps1"; $out = "$work\out.txt"; $real = Join-Path $env:LOCALAPPDATA 'RIT-RoboPaste'
$realBefore = @(Get-ChildItem -LiteralPath $real -ErrorAction SilentlyContinue | ForEach-Object Name) -join '|'
$oldApp = $env:ROBOPASTE_APPDIR; $started = @()
try {
    [void][IO.Directory]::CreateDirectory($work); $env:ROBOPASTE_APPDIR = $app
    $text = [IO.File]::ReadAllText($tool.FullName); $stop = 'if ($LibOnly) { return }'
    if (-not $text.Contains($stop)) { throw "The script no longer has the line: $stop" }
    $probe = "foreach (`$t in 'Scan','Drive','Native','Dpi') { Add-Content -LiteralPath '$out' ((`"RoboPaste.`$t`" -as [type]).Assembly.GetName().Name) }; return"
    [IO.File]::WriteAllText($copy, $text.Replace($stop, $probe))

    # --- the cache ---
    $first = Get-Started; $dll = Get-Dlls
    Assert 'first launch: leaves one DLL, named after the code' ($dll.Count -eq 1 -and $dll[0].Name -match '^RoboPaste\.[0-9a-f]{16}\.dll$') ($dll.Name -join ', ')
    Assert 'first launch: all four classes come from it' ($first.Count -eq 4 -and @($first | Where-Object { $_ -notlike 'RoboPaste.build-*' }).Count -eq 0) ($first -join ', ')
    $stamp = $dll[0].LastWriteTimeUtc
    $second = Get-Started; $dll = Get-Dlls
    Assert 'second launch: all four classes come from the same DLL' (($second -join ',') -eq ($first -join ',')) ($second -join ', ')
    Assert 'second launch: does not write it again' ($dll.Count -eq 1 -and $dll[0].LastWriteTimeUtc -eq $stamp)

    [IO.File]::WriteAllText($dll[0].FullName, 'not a DLL')
    $third = Get-Started; $now = Get-Dlls
    Assert 'corrupt DLL: the script still starts' ($third.Count -eq 4) ($third -join ', ')
    Assert 'corrupt DLL: is replaced by a good one' ($now.Count -eq 1 -and $now[0].Length -gt 1000 -and (((Get-Started) -join ',') -eq ($third -join ',')))

    [IO.File]::WriteAllText("$app\RoboPaste.0123456789abcdef.dll", 'old'); [IO.File]::WriteAllText("$app\RoboPaste.build-other.dll", 'busy'); Remove-Item -LiteralPath $now[0].FullName
    [void](Get-Started); $names = (Get-Dlls | ForEach-Object Name) -join ', '
    Assert 'new code: DLLs of other versions are removed' ($names -notmatch '0123456789abcdef') $names
    Assert 'new code: a DLL another window is building stays' ($names -match 'build-other') $names

    Remove-Item -LiteralPath $app -Recurse -Force; [IO.File]::WriteAllText($app, 'a file where the folder should be')
    $none = Get-Started
    Assert 'folder cannot be made: the script still starts' ($none.Count -eq 4 -and $none[0] -notlike 'RoboPaste.build-*') ($none -join ', ')
    Remove-Item -LiteralPath $app -Force

    $both = @((Start-Script $copy), (Start-Script $copy)); foreach ($p in $both) { [void]$p.Handle; if (-not $p.WaitForExit(60000)) { $p.Kill() } }
    Assert 'two at once: both start, one DLL is left' ($both[0].ExitCode -eq 0 -and $both[1].ExitCode -eq 0 -and (Get-Dlls).Count -eq 1) "$($both[0].ExitCode) $($both[1].ExitCode) $((Get-Dlls).Count)"
    Remove-Item -LiteralPath $app -Recurse -Force

    # --- an error while starting, in a test run: no box, a non-zero exit code ---
    [IO.File]::WriteAllText($copy, $text.Replace($stop, "throw 'injected'"))
    $p = Start-Script $copy "-ResultFile `"$work\r.json`""; [void]$p.Handle; $ended = $p.WaitForExit(60000); if (-not $ended) { $p.Kill() }
    Assert 'error with -ResultFile: ends by itself with a non-zero code' ($ended -and $p.ExitCode -ne 0) "$ended $($p.ExitCode)"
    Assert 'error with -ResultFile: nothing else is left' (-not (Test-Path -LiteralPath "$work\r.json"))

    # --- robocopy ends with this process ---
    $child = "$work\child.ps1"; $ids = "$work\ids.txt"
    [IO.File]::WriteAllText($child, @"
. '$($tool.FullName.Replace("'","''"))' -LibOnly
function Start-Ping { `$i = New-Object Diagnostics.ProcessStartInfo "`$env:SystemRoot\System32\PING.EXE", '-n 60 127.0.0.1'; `$i.UseShellExecute = `$false; `$i.CreateNoWindow = `$true; [Diagnostics.Process]::Start(`$i) }
`$a = Start-Ping; `$b = Start-Ping; `$c = Start-Ping
`$r = @([RoboPaste.Native]::KillWithMe(`$a.Handle), [RoboPaste.Native]::KillWithMe(`$b.Handle), [RoboPaste.Native]::KillWithMe([IntPtr]::Zero))
`$r += [RoboPaste.Native]::Suspend(`$b.Handle); Start-Sleep -Milliseconds 300; `$b.Refresh(); `$r += @(`$b.Threads | Where-Object { `$_.ThreadState -ne 'Wait' -or `$_.WaitReason -ne 'Suspended' }).Count -eq 0
`$r += [RoboPaste.Native]::Resume(`$b.Handle);  Start-Sleep -Milliseconds 300; `$b.Refresh(); `$r += @(`$b.Threads | Where-Object { `$_.ThreadState -eq 'Wait' -and `$_.WaitReason -eq 'Suspended' }).Count -eq 0
`$b.Kill(); `$r += `$b.WaitForExit(5000)
[IO.File]::WriteAllText('$ids.tmp', "`$(`$a.Id) `$(`$c.Id) `$(`$r -join ' ')"); [IO.File]::Move('$ids.tmp', '$ids')
Start-Sleep 60
"@)
    foreach ($bits in 'System32','SysWOW64') {
        $exe = "$env:SystemRoot\$bits\WindowsPowerShell\v1.0\powershell.exe"; if (-not (Test-Path -LiteralPath $exe)) { continue }
        if (Test-Path -LiteralPath $ids) { Remove-Item -LiteralPath $ids }
        $p = Start-Process $exe "-NoProfile -ExecutionPolicy Bypass -File `"$child`"" -WindowStyle Hidden -PassThru; $started += $p.Id
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath $ids)) { if ($p.HasExited -or $clock.Elapsed.TotalSeconds -gt 40) { throw "$bits`: the child script did not get far enough" }; Start-Sleep -Milliseconds 100 }
        $w = [IO.File]::ReadAllText($ids) -split ' '; $inJob = [int]$w[0]; $free = [int]$w[1]; $started += $inJob, $free
        Assert "$bits`: KillWithMe accepts a process, more than once" ($w[2] -eq 'True' -and $w[3] -eq 'True') "$w"
        Assert "$bits`: KillWithMe says False for a bad handle" ($w[4] -eq 'False') "$w"
        Assert "$bits`: pause and resume work inside the job" (($w[5..8] -join ' ') -eq 'True True True True') "$w"
        Assert "$bits`: Kill works inside the job" ($w[9] -eq 'True') "$w"
        Assert "$bits`: the process is running before the kill" (Test-Alive $inJob)
        Stop-Process -Id $p.Id -Force; [void]$p.WaitForExit(5000)
        for ($n = 0; $n -lt 30 -and (Test-Alive $inJob); $n++) { Start-Sleep -Milliseconds 100 }
        Assert "$bits`: it is gone after its parent is killed" (-not (Test-Alive $inJob))
        Assert "$bits`: one that was not given to the job stays (so the test proves something)" (Test-Alive $free)
        Stop-Process -Id $free -Force -ErrorAction SilentlyContinue
    }

    # --- conhost fills in %NAME%: a folder really called %OS% must not turn into the folder next to it ---
    $odd = "$work\%OS%"; $decoy = "$work\$env:OS"; $dest = "$work\dest.ps1"; $got = "$work\got.txt"
    foreach ($d in $odd, $decoy) { [void][IO.Directory]::CreateDirectory($d) }
    [IO.File]::WriteAllText($dest, "param([string]`$Dest)`r`n`$given = `$Dest; . '$($tool.FullName.Replace("'","''"))' -LibOnly`r`n[IO.File]::WriteAllText('$got.tmp', `"`$given|`$(Get-RealDest `$given ([RoboPaste.Native]::ParentCommand()))`"); [IO.File]::Move('$got.tmp', '$got')")
    foreach ($bits in 'System32','SysWOW64') {
        $exe = "$env:SystemRoot\$bits\WindowsPowerShell\v1.0\powershell.exe"; if (-not (Test-Path -LiteralPath $exe)) { continue }
        foreach ($d in $odd, $decoy) {
            if (Test-Path -LiteralPath $got) { Remove-Item -LiteralPath $got }
            $p = Start-Process "$env:SystemRoot\System32\conhost.exe" "--headless `"$exe`" -NoProfile -ExecutionPolicy Bypass -File `"$dest`" -Dest `"$d\.`"" -PassThru; [void]$p.Handle
            if (-not $p.WaitForExit(60000)) { $p.Kill(); throw "$bits`: the script started through conhost did not end" }
            $w = [IO.File]::ReadAllText($got) -split '\|'
            Assert "$bits`: conhost changes the path as expected ($([IO.Path]::GetFileName($d)))" ($w[0] -ieq "$decoy\.") $w[0]
            Assert "$bits`: the right folder is used ($([IO.Path]::GetFileName($d)))" ($w[1] -ieq "$d\.") $w[1]
        }
    }
    . $tool.FullName -LibOnly
    $con = '"C:\WINDOWS\System32\conhost.exe" --headless "C:\p\powershell.exe" -File "C:\x\RoboPaste.ps1" -Dest'
    Assert 'no conhost in front: the given folder stays' ((Get-RealDest "$decoy\." "powershell.exe -Dest `"$odd\.`"") -eq "$decoy\.")
    Assert 'no command line to read: the given folder stays' ((Get-RealDest "$decoy\." '') -eq "$decoy\.")
    Assert 'the command line does not explain what arrived: the given folder stays' ((Get-RealDest 'C:\other\.' "$con `"$odd\.`"") -eq 'C:\other\.')
    Assert 'the real name is not a folder: the given folder stays' ((Get-RealDest "$work\gone $env:OS\." "$con `"$work\gone %OS%\.`"") -eq "$work\gone $env:OS\.")
    Assert 'conhost with that folder: the real name is used' ((Get-RealDest "$decoy\." "$con `"$odd\.`"") -eq "$odd\.")

    $realAfter = @(Get-ChildItem -LiteralPath $real -ErrorAction SilentlyContinue | ForEach-Object Name) -join '|'
    Assert 'the real RoboPaste folder was not touched' ($realAfter -eq $realBefore) $realAfter
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    $env:ROBOPASTE_APPDIR = $oldApp
    foreach ($id in $started) { Get-Process -Id $id -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -in 'powershell','PING' } | Stop-Process -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
