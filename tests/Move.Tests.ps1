# Tests for Cut (a move): the originals go only when their copy is there, checked, and really somewhere else.
# No Pester. Works only in fresh temp folders. The window tests open RoboPaste for a moment.
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Move.Tests.ps1 [-Other D:\]
# -Other: a folder on another drive than the temp folder, for a move that has to copy. Found by itself when left out.
param([string]$Other)
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"

$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
function Wait-Scan($Scan) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $Scan.Done) { if ($clock.Elapsed.TotalSeconds -gt 30) { throw 'The scan did not finish in 30 seconds' }; Start-Sleep -Milliseconds 20 }
    if ($Scan.Fatal) { throw "Scan failed: $($Scan.Fatal)" }
    $Scan
}
function New-File([string]$Path, [string]$Text, [datetime]$Time) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text); [IO.File]::SetLastWriteTimeUtc($Path, $Time)
}
function Get-Files([string]$Dir) { if ([IO.Directory]::Exists($Dir)) { @([IO.Directory]::GetFiles($Dir, '*', 'AllDirectories')) } else { @() } }
function Copy-Plan($Plan) {
    foreach ($job in @(Get-Jobs $Plan 'overwrite' $false 1 $false $false)) {
        $p = Start-Process robocopy.exe -ArgumentList $job -Wait -PassThru -WindowStyle Hidden
        if ($p.ExitCode -ge 8) { throw "robocopy exit code $($p.ExitCode): $job" }
    }
}
# Runs the real window, as the right-click menu does, and gives back what it reported.
function Invoke-Window([string[]]$Sources, [string]$To, [string]$How = 'ask', [switch]$NoCut, [string]$Script = $tool.FullName) {
    $list = Join-Path $work ('list-' + [guid]::NewGuid().ToString('N') + '.txt'); $res = "$list.json"
    [IO.File]::WriteAllLines($list, $Sources)
    $a = "-NoProfile -ExecutionPolicy Bypass -STA -File `"$Script`" -Dest `"$To`" -ListFile `"$list`" -OnConflict $How -ResultFile `"$res`"" + $(if (-not $NoCut) { ' -Cut' } else { '' })
    $p = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $a -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(120000)) { $p.Kill(); throw 'The window did not finish in 2 minutes' }
    if (-not (Test-Path -LiteralPath $res)) { throw 'The window wrote no result' }
    Get-Content -LiteralPath $res -Raw | ConvertFrom-Json
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('RoboPasteMove-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$far = ''
if (-not $Other) {
    $mine = [IO.Path]::GetPathRoot($work)
    $Other = [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name -ne $mine } | ForEach-Object Name | Select-Object -First 1
}
if ($Other) { $far = Join-Path $Other ('RoboPasteMove-' + [guid]::NewGuid().ToString('N')); try { [void][IO.Directory]::CreateDirectory($far) } catch { $far = '' } }
try {
    $base = [datetime]::SpecifyKind([datetime]'2024-01-02T03:04:06', 'Utc')

    # --- The removing pass on its own: what has an equal copy goes, everything else stays ---
    $from = "$work\m1\src\Set"; $to = "$work\m1\dst"
    New-File "$from\a.txt" 'AAAA' $base; New-File "$from\sub\b.txt" 'BBBB' $base; New-File "$from\sub\deep\c.txt" 'CCCC' $base
    New-File "$from\ro.txt" 'READONLY' $base; [IO.File]::SetAttributes("$from\ro.txt", 'ReadOnly')
    [void][IO.Directory]::CreateDirectory("$from\empty")
    [void][IO.Directory]::CreateDirectory($to)
    $plan = Get-Plan @($from) $to
    Copy-Plan $plan
    # After the copy: one original changes, one copy changes, one new original appears.
    New-File "$from\changed-here.txt" 'ONE' $base;   New-File "$to\Set\changed-here.txt" 'ONE' $base;  New-File "$from\changed-here.txt" 'ONE-EDITED' $base.AddHours(1)
    New-File "$from\changed-there.txt" 'TWO' $base;  New-File "$to\Set\changed-there.txt" 'TWO!' $base.AddHours(1)
    New-File "$from\keep\late.txt" 'LATE' $base
    $scan = Wait-Scan (New-Scan $plan $null $false $true)
    Assert 'remove: the four files with an equal copy are gone' ($scan.Removed -eq 4 -and -not (Test-Path "$from\a.txt") -and -not (Test-Path "$from\sub") -and -not (Test-Path "$from\ro.txt")) "$($scan.Removed)"
    Assert 'remove: the empty folder is gone' (-not (Test-Path "$from\empty"))
    Assert 'remove: an original that changed after the copy stays' ([IO.File]::ReadAllText("$from\changed-here.txt") -eq 'ONE-EDITED')
    Assert 'remove: an original whose copy is different stays' ([IO.File]::ReadAllText("$from\changed-there.txt") -eq 'TWO')
    Assert 'remove: an original without a copy stays, and so does its folder' ([IO.File]::Exists("$from\keep\late.txt"))
    Assert 'remove: three files reported as staying, none as failed' (($scan.NewFiles + $scan.DiffFiles) -eq 3 -and $scan.Stayed -eq 0 -and $scan.NotRemoved.Count -eq 0) "$($scan.NewFiles) $($scan.DiffFiles) $($scan.Stayed)"
    Assert 'remove: every copy is still at the destination' ((Get-Files "$to\Set").Count -eq 6) "$((Get-Files "$to\Set").Count)"
    Assert 'remove: the read-only copy is still read-only' (([IO.File]::GetAttributes("$to\Set\ro.txt") -band 1) -eq 1)
    Assert 'remove: no test file is left behind in either place' (@(Get-ChildItem -LiteralPath "$work\m1" -Recurse -Force -Filter '.robopaste-*').Count -eq 0)

    $from = "$work\m2\src\Set"; $to = "$work\m2\dst"
    New-File "$from\a.txt" 'AAAA' $base; New-File "$from\sub\b.txt" 'BBBB' $base; [void][IO.Directory]::CreateDirectory($to)
    $plan = Get-Plan @($from) $to; Copy-Plan $plan
    $scan = Wait-Scan (New-Scan $plan $null $false $true)
    Assert 'remove: when everything has a copy the whole original folder is gone' ($scan.Removed -eq 2 -and -not (Test-Path $from) -and (Test-Path "$work\m2\src"))
    $scan = Wait-Scan (New-Scan (Get-Plan @("$to\Set") "$work\m2\src") $null $false $false)
    Assert 'a scan without Remove never removes' ($scan.Removed -eq 0 -and (Get-Files "$to\Set").Count -eq 2)

    # Loose files
    $from = "$work\m3\src"; $to = "$work\m3\dst"
    New-File "$from\one.txt" 'ONE' $base; New-File "$from\two.txt" 'TWO' $base; New-File "$from\not-picked.txt" 'NO' $base; [void][IO.Directory]::CreateDirectory($to)
    $plan = Get-Plan @("$from\one.txt", "$from\two.txt") $to; Copy-Plan $plan
    [IO.File]::WriteAllText("$to\two.txt", 'TWO-OTHER')
    $scan = Wait-Scan (New-Scan $plan $null $false $true)
    Assert 'remove, loose files: the one with an equal copy goes, the other stays' ($scan.Removed -eq 1 -and -not (Test-Path "$from\one.txt") -and (Test-Path "$from\two.txt"))
    Assert 'remove, loose files: a file that was not picked is not touched, the folder stays' ([IO.File]::Exists("$from\not-picked.txt"))

    # --- Both paths lead to the same folder: the "copy" is the original, so nothing may go ---
    $real = "$work\m4\real"; $alias = "$work\m4\alias"
    New-File "$real\Set\a.txt" 'AAAA' $base; New-File "$real\Set\sub\b.txt" 'BBBB' $base; New-File "$real\loose.txt" 'LLLL' $base
    [void](cmd.exe /c mklink /J "$alias" "$real"); if (-not (Test-Path "$alias\loose.txt")) { throw 'mklink /J failed' }
    $scan = Wait-Scan (New-Scan (Get-Plan @("$real\Set") $alias) $null $false $true)
    Assert 'same folder by another path: the scan calls every file equal' ($scan.SameFiles -eq 2)
    Assert 'same folder by another path: nothing is removed' ($scan.Removed -eq 0 -and (Get-Files "$real\Set").Count -eq 2) "$($scan.Removed)"
    Assert 'same folder by another path: it says so' (@($scan.NotRemoved | Where-Object { $_ -like '*same folder as the destination*' }).Count -ge 1) (@($scan.NotRemoved) -join '; ')
    $scan = Wait-Scan (New-Scan (Get-Plan @("$real\loose.txt") $alias) $null $false $true)
    Assert 'same folder by another path, loose file: nothing is removed' ($scan.Removed -eq 0 -and [IO.File]::Exists("$real\loose.txt"))
    Assert 'a selected junction cannot be renamed or traversed' ([bool](Get-Plan @($alias) "$work\m1\dst").Error)
    if ([IO.DriveInfo]::GetDrives().Name -notcontains 'B:\' -and -not (subst.exe | Where-Object { $_ -like 'B:*' })) {
        & subst.exe B: $real | Out-Null
        if ($LASTEXITCODE) { throw 'Could not create the test drive' }
        try {
            $scan = Wait-Scan (New-Scan (Get-Plan @("$real\Set") 'B:\') $null $false $true)
            Assert 'same folder through a subst drive: nothing is removed' ($scan.Removed -eq 0 -and (Get-Files "$real\Set").Count -eq 2) "$($scan.Removed)"
        } finally { if (subst.exe | Where-Object { $_ -eq "B:\: => $real" }) { & subst.exe B: /d | Out-Null } }
    } else { 'SKIP  subst test: drive B: is in use' }
    [IO.Directory]::Delete($alias)      # the junction only

    # --- A folder that cannot be written to: nothing goes, and it is reported ---
    $from = "$work\m5\src\Set"; $to = "$work\m5\dst"
    New-File "$from\a.txt" 'AAAA' $base; [void][IO.Directory]::CreateDirectory($to)
    $plan = Get-Plan @($from) $to; Copy-Plan $plan
    [void](icacls.exe $from /deny "${env:USERNAME}:(WD,DC)"); if ($LASTEXITCODE) { throw 'icacls /deny failed' }
    try { $scan = Wait-Scan (New-Scan $plan $null $false $true) } finally { [void](icacls.exe $from /remove:d $env:USERNAME) }
    Assert 'no right to change the original folder: nothing is removed, and it is reported' ($scan.Removed -eq 0 -and $scan.Stayed -ge 1 -and [IO.File]::Exists("$from\a.txt")) "$($scan.Removed) $($scan.Stayed)"

    # --- Rename (same drive) ---
    New-File "$work\m6\src\Set\a.txt" 'AAAA' $base; New-File "$work\m6\src\taken.txt" 'MINE' $base; New-File "$work\m6\dst\taken.txt" 'THEIRS' $base
    Assert 'rename: a folder goes to a free name on the same drive' ([RoboPaste.Native]::Rename("$work\m6\src\Set", "$work\m6\dst\Set") -and [IO.File]::Exists("$work\m6\dst\Set\a.txt") -and -not (Test-Path "$work\m6\src\Set"))
    Assert 'rename: refuses a name that is taken, and changes nothing' (-not [RoboPaste.Native]::Rename("$work\m6\src\taken.txt", "$work\m6\dst\taken.txt") -and [IO.File]::ReadAllText("$work\m6\dst\taken.txt") -eq 'THEIRS' -and [IO.File]::Exists("$work\m6\src\taken.txt"))
    if ($far) {
        Assert 'rename: refuses another drive, and changes nothing' (-not [RoboPaste.Native]::Rename("$work\m6\src\taken.txt", "$far\taken.txt") -and -not (Test-Path "$far\taken.txt") -and [IO.File]::Exists("$work\m6\src\taken.txt"))
    } else { 'SKIP  rename to another drive: no second drive found' }

    # --- The real window ---
    $env:ROBOPASTE_APPDIR = "$work\appdir"
    # Same drive, free name: renamed, nothing copied.
    New-File "$work\w1\src\Set\a.txt" 'AAAA' $base; New-File "$work\w1\src\Set\sub\b.txt" 'BBBB' $base; New-File "$work\w1\src\loose.txt" 'LLLL' $base; [void][IO.Directory]::CreateDirectory("$work\w1\dst")
    $r = Invoke-Window @("$work\w1\src\Set", "$work\w1\src\loose.txt") "$work\w1\dst"
    Assert 'window, same drive: finished as a move, two items renamed, no robocopy' ($r.outcome -eq 'ok' -and $r.head -eq 'Move finished' -and $r.renamed -eq 2 -and @($r.jobs).Count -eq 0) "$($r.outcome) | $($r.head) | $($r.renamed) | $($r.note)"
    Assert 'window, same drive: files are at the destination and gone from the old place' ((Get-Files "$work\w1\dst").Count -eq 3 -and (Get-Files "$work\w1\src").Count -eq 0 -and -not (Test-Path "$work\w1\src\Set"))

    # Same drive, folder already exists there: copied into it, then the originals removed. One file differs: asked first.
    New-File "$work\w2\src\Set\a.txt" 'AAAA' $base; New-File "$work\w2\src\Set\sub\b.txt" 'BBBB' $base; New-File "$work\w2\src\Set\clash.txt" 'MINE-NEWER' $base.AddHours(1)
    New-File "$work\w2\dst\Set\clash.txt" 'THEIRS' $base; New-File "$work\w2\dst\Set\other.txt" 'OTHER' $base
    $r = Invoke-Window @("$work\w2\src\Set") "$work\w2\dst"
    Assert 'window, merge: a differing file is asked about first, nothing moved yet' ($r.outcome -eq 'ask' -and (Get-Files "$work\w2\src\Set").Count -eq 3 -and [IO.File]::ReadAllText("$work\w2\dst\Set\clash.txt") -eq 'THEIRS') "$($r.outcome)"
    $r = Invoke-Window @("$work\w2\src\Set") "$work\w2\dst" 'skip'
    Assert 'window, merge keeping existing: ok, two originals removed' ($r.outcome -eq 'ok' -and $r.removed -eq 2 -and $r.renamed -eq 0) "$($r.outcome) | $($r.removed) | $($r.note)"
    Assert 'window, merge keeping existing: the kept file is untouched and its original stays' ([IO.File]::ReadAllText("$work\w2\dst\Set\clash.txt") -eq 'THEIRS' -and [IO.File]::ReadAllText("$work\w2\src\Set\clash.txt") -eq 'MINE-NEWER' -and (Get-Files "$work\w2\src\Set").Count -eq 1)
    Assert 'window, merge keeping existing: the note says one stays' ($r.note -like '*1 stay in the old place*') $r.note
    $r = Invoke-Window @("$work\w2\src\Set") "$work\w2\dst" 'overwrite'
    Assert 'window, merge replacing: the last original is moved and the folder is gone' ($r.outcome -eq 'ok' -and $r.removed -eq 1 -and -not (Test-Path "$work\w2\src\Set") -and [IO.File]::ReadAllText("$work\w2\dst\Set\clash.txt") -eq 'MINE-NEWER' -and (Get-Files "$work\w2\dst\Set").Count -eq 4) "$($r.outcome) | $($r.removed) | $($r.note)"

    New-File "$work\mixed\src\free.txt" 'new' $base
    New-File "$work\mixed\src\busy.txt" 'newer' $base
    New-File "$work\mixed\dst\busy.txt" 'old' $base
    $mixed = @("$work\mixed\src\free.txt", "$work\mixed\src\busy.txt")
    $r = Invoke-Window $mixed "$work\mixed\dst"
    Assert 'a mixed selection waits for approval before renaming anything' ($r.outcome -eq 'ask' -and [IO.File]::Exists($mixed[0]) -and ![IO.File]::Exists("$work\mixed\dst\free.txt")) $r.note
    $r = Invoke-Window $mixed "$work\mixed\dst" 'overwrite'
    Assert 'mixed move renames the free item and copies only the conflict' ($r.outcome -eq 'ok' -and $r.renamed -eq 1 -and $r.total -eq 5 -and $r.removed -eq 1 -and [IO.File]::Exists("$work\mixed\dst\free.txt")) $r.note

    # Without Cut the same paste is a copy.
    New-File "$work\w3\src\Set\a.txt" 'AAAA' $base; [void][IO.Directory]::CreateDirectory("$work\w3\dst")
    $r = Invoke-Window @("$work\w3\src\Set") "$work\w3\dst" -NoCut
    Assert 'window, copy: the original stays' ($r.outcome -eq 'ok' -and $r.head -eq 'Copy finished' -and $r.removed -eq 0 -and $r.renamed -eq 0 -and [IO.File]::Exists("$work\w3\src\Set\a.txt") -and [IO.File]::Exists("$work\w3\dst\Set\a.txt")) "$($r.outcome) | $($r.head)"

    New-File "$work\collision\src\Set\a.txt" 'mine' $base
    New-File "$work\collision\dst\Set\a.txt" 'kept' $base
    New-File "$work\collision\src\Set\b.txt" 'new' $base
    $r = Invoke-Window @("$work\collision\src\Set") "$work\collision\dst"
    Assert 'default move: a size and timestamp collision blocks removal for the whole folder' ($r.outcome -eq 'problems' -and $r.details -match 'Content mismatch|SHA-256 mismatch' -and (Get-Files "$work\collision\src\Set").Count -eq 2 -and [IO.File]::ReadAllText("$work\collision\dst\Set\a.txt") -eq 'kept') "$($r.note) $($r.details)"

    # Refused: nothing happens to the originals.
    New-File "$work\w4\src\Set\a.txt" 'AAAA' $base
    $r = Invoke-Window @("$work\w4\src\Set") "$work\w4\src"
    Assert 'window, pasted into its own folder: refused, original untouched' ($r.outcome -eq 'refused' -and [IO.File]::Exists("$work\w4\src\Set\a.txt")) "$($r.outcome)"

    # The window opens before the paste starts. Cancelled or closed in between: nothing may be moved any more.
    $text = [IO.File]::ReadAllText($tool.FullName); $hook = '    # Below Render and Input, so the first picture'
    if (-not $text.Contains($hook)) { throw "The script no longer has the line: $hook" }
    foreach ($do in 'Stop-Copy', '$win.Close()') {
        $n = if ($do -eq 'Stop-Copy') { 'cancelled' } else { 'closed' }; $early = "$work\$n.ps1"
        New-File "$work\w7\$n\Set\a.txt" 'AAAA' $base; [void][IO.Directory]::CreateDirectory("$work\w7\dst-$n"); [IO.File]::WriteAllLines("$work\$n.txt", [string[]]"$work\w7\$n\Set")
        [IO.File]::WriteAllText($early, $text.Replace($hook, "    [IO.File]::WriteAllText('$work\$n.seen', `$S.Phase); $do`n$hook"))
        $p = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$early`" -Dest `"$work\w7\dst-$n`" -ListFile `"$work\$n.txt`" -Cut -ResultFile `"$work\$n.json`"" -WindowStyle Hidden -PassThru
        if (-not $p.WaitForExit(60000)) { $p.Kill(); throw "The window that was $n early did not end" }
        Assert "window, $n before the paste starts: the window was up first, and nothing is moved" ([IO.File]::ReadAllText("$work\$n.seen") -eq 'scan' -and [IO.File]::Exists("$work\w7\$n\Set\a.txt") -and (Get-Files "$work\w7\dst-$n").Count -eq 0)
    }

    # Several folders: each one is moved by itself. The folders exist at the destination already, so nothing can just be renamed.
    function New-Set([string]$Name) { foreach ($x in 'A','B','C') { New-File "$work\$Name\src\$x\1.txt" "$x-one" $base; New-File "$work\$Name\src\$x\sub\2.txt" "$x-two" $base; [void][IO.Directory]::CreateDirectory("$work\$Name\dst\$x") }; New-File "$work\$Name\src\loose.txt" 'LLLL' $base; New-File "$work\$Name\dst\loose.txt" 'LLLL' $base; foreach ($x in 'A','B','C','loose.txt') { "$work\$Name\src\$x" } }
    $from = New-Set 's1'; $r = Invoke-Window $from "$work\s1\dst"
    Assert 'folders one by one: all moved, one message, no list' ($r.outcome -eq 'ok' -and $r.removed -eq 7 -and @($r.jobs).Count -eq 4 -and -not $r.details -and (Get-Files "$work\s1\dst").Count -eq 7 -and @(Get-ChildItem "$work\s1\src").Count -eq 0) "$($r.outcome) | $($r.removed) | $($r.note) | $($r.details)"

    $from = New-Set 's2'; $lock = [IO.File]::Open("$work\s2\src\B\1.txt", 'Open', 'ReadWrite', 'None')
    try { $r = Invoke-Window $from "$work\s2\dst" } finally { $lock.Dispose() }
    Assert 'one folder has a problem: that one keeps all its originals' ($r.outcome -eq 'problems' -and (Get-Files "$work\s2\src\B").Count -eq 2) "$($r.outcome) | $($r.note)"
    Assert 'one folder has a problem: the others are moved' (-not (Test-Path "$work\s2\src\A") -and -not (Test-Path "$work\s2\src\C") -and -not (Test-Path "$work\s2\src\loose.txt") -and (Get-Files "$work\s2\dst\A").Count -eq 2 -and (Get-Files "$work\s2\dst\C").Count -eq 2)
    Assert 'one folder has a problem: the window says which' ($r.note -like '*3 of 4 item(s) were moved*' -and $r.details -match '(?s)^Moved:\s+A\s+C\s+loose\.txt\s+Not moved[^\n]*\n\s+B\s') "$($r.note) | $($r.details)"

    # Cancel at a given moment, as a click would do it.
    function New-Early([string]$Name, [string]$Line, [string]$Do) { if (-not $text.Contains($Line)) { throw "The script no longer has the line: $Line" }; [IO.File]::WriteAllText("$work\$Name.ps1", $text.Replace($Line, "$Line`n$Do")); "$work\$Name.ps1" }
    $from = New-Set 's3'; $r = Invoke-Window $from "$work\s3\dst" -Script (New-Early 's3' '    $S.JobNo++; $S.Tail = ''''' '    if ($S.StepNo -eq 1) { Stop-Copy }')
    Assert 'cancelled in the second folder: the first is moved' ($r.outcome -eq 'stopped' -and -not (Test-Path "$work\s3\src\A") -and (Get-Files "$work\s3\dst\A").Count -eq 2) "$($r.outcome) | $($r.note)"
    Assert 'cancelled in the second folder: the others keep every original' ((Get-Files "$work\s3\src\B").Count -eq 2 -and (Get-Files "$work\s3\src\C").Count -eq 2 -and (Test-Path "$work\s3\src\loose.txt") -and (Get-Files "$work\s3\dst\C").Count -eq 0)
    Assert 'cancelled in the second folder: the window says which' ($r.note -like '*1 of 4 item(s) were moved*' -and $r.details -match '(?s)^Moved:\s+A\s+Not moved[^\n]*\n\s+B\s+C\s+loose\.txt\s*$') "$($r.note) | $($r.details)"
    $r = Invoke-Window @($from | Select-Object -Skip 1) "$work\s3\dst" 'overwrite'
    Assert 'cancelled, then the rest pasted again: everything is moved' ($r.outcome -eq 'ok' -and @(Get-ChildItem "$work\s3\src").Count -eq 0 -and (Get-Files "$work\s3\dst").Count -eq 7) "$($r.outcome) | $($r.note)"

    $from = New-Set 'foreign'
    $edit = '    if ($S.StepNo -eq 1) { [IO.File]::WriteAllText((Join-Path $S.Dest "A\1.txt"), "new edit"); [IO.File]::WriteAllText((Join-Path $S.Dest "C\1.txt"), "other program"); Stop-Copy; return }'
    $r = Invoke-Window $from "$work\foreign\dst" -Script (New-Early 'foreign' '    $S.JobNo++; $S.Tail = ''''' $edit)
    Assert 'cancel leaves a finished edit and a file created before its job began alone' ($r.outcome -eq 'stopped' -and [IO.File]::ReadAllText("$work\foreign\dst\A\1.txt") -eq 'new edit' -and [IO.File]::ReadAllText("$work\foreign\dst\C\1.txt") -eq 'other program') $r.note

    foreach ($at in 'check','clear') {
        $from = New-Set "s4$at"; $what = if ($at -eq 'check') { 'Complete-Check' } else { 'Complete-Clear' }
        $r = Invoke-Window $from "$work\s4$at\dst" -Script (New-Early "s4$at" "function $what {" "    if (`$S.StepNo -eq 1) { `$S.Phase = '$at'; Stop-Copy; return }")
        $gone = if ($at -eq 'check') { 1 } else { 2 }
        Assert "cancelled in the ${at} of the second folder: every file still exists, $gone moved" ($r.outcome -eq 'stopped' -and $r.note -like "*$gone of 4 item(s) were moved*" -and (Get-Files "$work\s4$at\dst\B").Count -eq 2 -and (Get-Files "$work\s4$at\src\C").Count -eq 2 -and (Test-Path "$work\s4$at\src\B") -eq ($at -eq 'check')) "$($r.note) | $($r.details)"
    }

    # Kept files are counted per folder: one kept in A must not hide one that is missing in B.
    $from = New-Set 's5'; New-File "$work\s5\dst\A\1.txt" 'THEIRS' $base; $lock = [IO.File]::Open("$work\s5\src\B\1.txt", 'Open', 'ReadWrite', 'None')
    try { $r = Invoke-Window $from "$work\s5\dst" 'skip' } finally { $lock.Dispose() }
    Assert 'keep existing, a problem in another folder: the kept original and that folder stay, the rest is moved' ($r.outcome -eq 'problems' -and [IO.File]::ReadAllText("$work\s5\src\A\1.txt") -eq 'A-one' -and [IO.File]::ReadAllText("$work\s5\dst\A\1.txt") -eq 'THEIRS' -and (Get-Files "$work\s5\src\B").Count -eq 2 -and -not (Test-Path "$work\s5\src\C")) "$($r.outcome) | $($r.note) | $($r.details)"

    Assert 'a partially moved folder is not listed as fully moved' ($r.details -match '(?s)some originals are still in the old place:\s+A\s') $r.details

    # A folder and something inside it, as in search results: both have to be copied before anything goes.
    New-File "$work\nested\src\A\sub\x" 'abc' $base
    [void][IO.Directory]::CreateDirectory("$work\nested\dst")
    $r = Invoke-Window @("$work\nested\src\A", "$work\nested\src\A\sub") "$work\nested\dst"
    Assert 'nested move to free names checks both copies before clearing once' ($r.outcome -eq 'ok' -and $r.renamed -eq 0 -and $r.removed -eq 1 -and [IO.File]::Exists("$work\nested\dst\A\sub\x") -and [IO.File]::Exists("$work\nested\dst\sub\x")) "$($r.note) $($r.details)"
    $from = New-Set 's6'; [void][IO.Directory]::CreateDirectory("$work\s6\dst\sub"); $r = Invoke-Window @("$work\s6\src\A", "$work\s6\src\A\sub") "$work\s6\dst"
    Assert 'a folder and one inside it: both arrive' ([IO.File]::Exists("$work\s6\dst\A\sub\2.txt") -and [IO.File]::Exists("$work\s6\dst\sub\2.txt")) "$($r.outcome) | $($r.note) | $($r.details)"

    # What is left on the clipboard after a move that ended early. With a stand-in: the real clipboard belongs to the user.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition 'using System.Windows.Forms; public static class FakeClip { public static IDataObject Now; public static uint GetClipboardSequenceNumber() { return 42; } public static void SetDataObject(object d, bool k) { Now = (IDataObject)d; } public static void Clear() { Now = null; } }'
    $m = [regex]::Match($text, '(?s)function Clear-CutClipboard \{.*?\n\}\r?\nfunction Update-CutClipboard \{.*?\n\}'); if (-not $m.Success) { throw 'The clipboard functions were not found' }
    . ([scriptblock]::Create($m.Value.Replace('[Windows.Forms.Clipboard]', '[FakeClip]').Replace('[RoboPaste.Native]', '[FakeClip]')))
    $here = "$work\s6\src\B", "$work\s6\src\C"
    $S = @{ ClipSequence=42; All=@([pscustomobject]@{ State='moved'; Source='X:\gone' }) + @($here | ForEach-Object { [pscustomobject]@{ State=''; Source=$_ } }) }
    $d = New-Object Windows.Forms.DataObject; $d.SetData('FileDrop', [string[]](@('X:\gone') + $here)); [FakeClip]::Now = $d; Update-CutClipboard
    Assert 'clipboard: only what is left, and still cut' ((@([FakeClip]::Now.GetData('FileDrop')) -join '|') -eq ($here -join '|') -and [FakeClip]::Now.GetData('Preferred DropEffect').ReadByte() -eq 2)
    $d = New-Object Windows.Forms.DataObject; $d.SetData('FileDrop', [string[]]@('X:\gone','X:\other')); [FakeClip]::Now = $d
    $S.ClipSequence = 41; Update-CutClipboard
    $S.ClipSequence = 41; Clear-CutClipboard
    Assert 'clipboard: a newer selection sharing its first path is left alone' ([object]::ReferenceEquals($d, [FakeClip]::Now))

    if ($far) {
        # Another drive: copied by robocopy, checked, then removed.
        New-File "$work\w5\src\Set\a.txt" 'AAAA' $base; New-File "$work\w5\src\Set\sub\b.txt" 'BBBB' $base; New-File "$work\w5\src\loose.txt" 'LLLL' $base
        [void][IO.Directory]::CreateDirectory("$work\w5\src\Set\empty")
        New-File "$work\w5\src\Set\ro.txt" 'READONLY' $base; [IO.File]::SetAttributes("$work\w5\src\Set\ro.txt", 'ReadOnly,Hidden')
        $r = Invoke-Window @("$work\w5\src\Set", "$work\w5\src\loose.txt") $far
        Assert 'window, other drive: finished as a move, copied by robocopy, four originals removed' ($r.outcome -eq 'ok' -and $r.head -eq 'Move finished' -and $r.renamed -eq 0 -and $r.removed -eq 4 -and @($r.jobs).Count -eq 2) "$($r.outcome) | $($r.head) | $($r.removed) | $($r.note)"
        Assert 'window, other drive: everything is there, with the same content and date' ((Get-Files "$far").Count -eq 4 -and [IO.File]::ReadAllText("$far\Set\sub\b.txt") -eq 'BBBB' -and [IO.File]::GetLastWriteTimeUtc("$far\Set\a.txt") -eq $base -and [IO.Directory]::Exists("$far\Set\empty"))
        Assert 'window, other drive: the old place is empty, its parent folder stays' ((Get-Files "$work\w5\src").Count -eq 0 -and -not (Test-Path "$work\w5\src\Set") -and (Test-Path "$work\w5\src"))
        Assert 'window, other drive: the note says the originals were removed' ($r.note -like '*The originals were removed.') $r.note
        # A file that robocopy cannot read: reported, and then nothing at all is removed.
        New-File "$work\w6\src\Set\ok.txt" 'FINE' $base; New-File "$work\w6\src\Set\locked.txt" 'LOCKED' $base
        $lock = [IO.File]::Open("$work\w6\src\Set\locked.txt", 'Open', 'ReadWrite', 'None')
        try { $r = Invoke-Window @("$work\w6\src\Set") $far } finally { $lock.Dispose() }
        Assert 'window, other drive, one file fails: problems, and no original is removed' ($r.outcome -eq 'problems' -and $r.removed -eq 0 -and (Get-Files "$work\w6\src\Set").Count -eq 2 -and $r.note -like '*nothing was removed*') "$($r.outcome) | $($r.removed) | $($r.note)"
    } else { 'SKIP  moves to another drive: no second drive found (give one with -Other)' }
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    if ([IO.Directory]::Exists("$work\m4\alias")) { try { [IO.Directory]::Delete("$work\m4\alias") } catch { } }
    if (Test-Path -LiteralPath $work) { Get-ChildItem -LiteralPath $work -Recurse -Force -File | ForEach-Object { $_.Attributes = 'Normal' }; Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
    if ($far -and (Test-Path -LiteralPath $far)) { Get-ChildItem -LiteralPath $far -Recurse -Force -File | ForEach-Object { $_.Attributes = 'Normal' }; Remove-Item -LiteralPath $far -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
