# Tests for the scan and the robocopy command lines. No Pester, opens no window, works only in a fresh temp folder.
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\RoboPaste.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"

$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
Assert 'Busy source identified' ([RoboPaste.DiskActivity]::Describe('C:', 'D:', 98, 44, $false) -like '*source C:*')
Assert 'Busy destination identified' ([RoboPaste.DiskActivity]::Describe('C:', 'D:', 32, 97, $false) -like '*destination D:*')
Assert 'Two busy disks are ambiguous' ([RoboPaste.DiskActivity]::Describe('C:', 'D:', 95, 99, $false) -like 'Both drives busy*')
Assert 'Low activity does not imply a bottleneck' ([RoboPaste.DiskActivity]::Describe('C:', 'D:', 65, 10, $false) -like 'No clear*')
Assert 'Partitions on one disk share a bottleneck' ([RoboPaste.DiskActivity]::Describe('C:', 'D:', 99, 99, $true) -like '*shared disk C: and D:*')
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
function New-Item1([string]$From, [string]$To, [bool]$IsDir, [bool]$Root = $false) { [pscustomobject]@{ Source=$From; Target=$To; IsDir=$IsDir; Root=$Root; Leaf=[IO.Path]::GetFileName($To) } }
function Invoke-Jobs($Plan, [string]$How, [bool]$Dst = $false) {
    foreach ($job in @(Get-Jobs $Plan $How $false 1 $false $Dst)) {
        $p = Start-Process robocopy.exe -ArgumentList $job -Wait -PassThru -WindowStyle Hidden
        if ($p.ExitCode -ge 8) { throw "robocopy exit code $($p.ExitCode): $job" }
    }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('RoboPasteTests-' + [guid]::NewGuid().ToString('N'))
$denied = @()
try {
    $base = [datetime]::SpecifyKind([datetime]'2024-01-02T03:04:06', 'Utc')

    # --- Bug 1: "newer" replaces only what is more than 2 seconds newer, and the scan predicts exactly that ---
    $from = "$work\b1\src\Set"; $to = "$work\b1\dst"
    # name, source age against the destination in seconds, sizes differ, expected to be replaced
    $cases = @(
        @('same-age.txt',        0,     $true,  $false), @('newer.txt',         3600,  $true,  $true),
        @('older.txt',           -3600, $true,  $false), @('newer-samesize.txt', 3600, $false, $true),
        @('plus1s.txt',          1,     $true,  $false), @('plus2s.txt',        2,     $true,  $false),
        @('plus3s.txt',          3,     $true,  $true),  @('minus1s.txt',       -1,    $true,  $false),
        @('identical.txt',       0,     $false, $false))
    foreach ($c in $cases) {
        New-File "$to\Set\$($c[0])" 'DEST' $base
        New-File "$from\$($c[0])" $(if ($c[2]) { 'SOURCE-LONGER' } else { 'SRC!' }) $base.AddSeconds($c[1])
    }
    New-File "$from\brand-new.txt" 'SOURCE-LONGER' $base
    $plan = Get-Plan @($from) $to
    Assert 'newer: plan has no error' (-not $plan.Error) $plan.Error
    $scan = Wait-Scan (New-Scan $plan)
    $wantFiles = @($cases | Where-Object { $_[3] }).Count
    $wantBytes = 0; $cases | Where-Object { $_[3] } | ForEach-Object { $wantBytes += (Get-Item -LiteralPath "$from\$($_[0])").Length }
    Assert "newer: scan reports NewerFiles = $wantFiles" ($scan.NewerFiles -eq $wantFiles) $scan.NewerFiles
    Assert "newer: scan reports NewerBytes = $wantBytes" ($scan.NewerBytes -eq $wantBytes) $scan.NewerBytes
    Assert 'newer: scan reports one new file, in Fresh' ($scan.NewFiles -eq 1 -and $scan.Fresh.Contains("$to\Set\brand-new.txt")) "$($scan.NewFiles)"
    Assert 'newer: readable destination gives no DestUnreadable' ($null -ne $scan.DestUnreadable -and $scan.DestUnreadable.Count -eq 0)
    Invoke-Jobs $plan 'newer'
    foreach ($c in $cases) {
        $replaced = [IO.File]::ReadAllText("$to\Set\$($c[0])") -ne 'DEST'
        Assert "newer: robocopy $(if ($c[3]) { 'replaces' } else { 'keeps' }) $($c[0])" ($replaced -eq $c[3])
    }
    Assert 'newer: robocopy copies the new file' ([IO.File]::Exists("$to\Set\brand-new.txt"))

    # --- Bug 2: a destination that cannot be listed is unknown, not empty ---
    $from = "$work\b2\src\Set"; $to = "$work\b2\dst"
    New-File "$from\sub\there.txt" 'SOURCE' $base;      New-File "$to\Set\sub\there.txt" 'DESTINATION' $base
    New-File "$from\sub\deep\there.txt" 'SOURCE' $base; New-File "$to\Set\sub\deep\there.txt" 'DESTINATION' $base
    New-File "$from\open\new.txt" 'SOURCE' $base
    $locked = "$to\Set\sub"; $denied += $locked
    [void](icacls.exe $locked /deny "${env:USERNAME}:(RD)"); if ($LASTEXITCODE) { throw 'icacls /deny failed' }
    $scan = Wait-Scan (New-Scan (Get-Plan @($from) $to))
    Assert 'unlistable folder: is in DestUnreadable, with the error number' (@($scan.DestUnreadable) -contains "$locked  (Windows error 5)") (@($scan.DestUnreadable) -join '; ')
    Assert 'unlistable folder: is still in Unreadable' (@($scan.Unreadable) -contains "$locked  (Windows error 5)")
    Assert 'unlistable folder: existing file is not in Fresh' (-not $scan.Fresh.Contains("$locked\there.txt"))
    Assert 'unlistable folder: existing file one level deeper is not in Fresh' (-not $scan.Fresh.Contains("$locked\deep\there.txt"))
    Assert 'unlistable folder: really new file elsewhere is in Fresh' ($scan.Fresh.Count -eq 1 -and $scan.Fresh.Contains("$to\Set\open\new.txt")) (@($scan.Fresh) -join '; ')
    Assert 'unlistable folder: every file is counted in Files' ($scan.Files -eq 3) $scan.Files

    $locked = "$work\b2one\dst"; $denied += $locked
    New-File "$work\b2one\src\there.txt" 'SOURCE' $base; New-File "$locked\there.txt" 'DESTINATION' $base
    [void](icacls.exe $locked /deny "${env:USERNAME}:(RD)"); if ($LASTEXITCODE) { throw 'icacls /deny failed' }
    $scan = Wait-Scan (New-Scan @{ Dest=$locked; Items=@(New-Item1 "$work\b2one\src\there.txt" "$locked\there.txt" $false) })
    Assert 'single file, unreadable destination: is in DestUnreadable' (@($scan.DestUnreadable) -contains "$locked\there.txt  (Windows error 5)") (@($scan.DestUnreadable) -join '; ')
    Assert 'single file, unreadable destination: is not in Fresh' ($scan.Fresh.Count -eq 0)
    $scan = Wait-Scan (New-Scan @{ Dest=$work; Items=@(New-Item1 "$work\b2one\src\there.txt" "$work\nothing.txt" $false) })
    Assert 'single file, not there yet: is new' ($scan.Fresh.Contains("$work\nothing.txt") -and $scan.NewFiles -eq 1 -and $scan.DestUnreadable.Count -eq 0)

    # --- Bug 3: a whole drive ---
    $target = "$work\b3\Drive X"
    New-File "$target\hidden.txt" 'x' $base; [IO.File]::SetAttributes("$target\hidden.txt", 'Hidden, System')
    [void][IO.Directory]::CreateDirectory("$target\hiddendir"); [IO.File]::SetAttributes("$target\hiddendir", 'Hidden')
    [void][IO.Directory]::CreateDirectory("$work\b3\Folder"); [IO.File]::SetAttributes("$work\b3\Folder", 'Hidden')
    [IO.File]::SetAttributes($target, 'Hidden, System, NotContentIndexed')
    $plan = @{ Error=''; Dest="$work\b3"; Items=@((New-Item1 'X:\' $target $true $true), (New-Item1 'X:\Folder' "$work\b3\Folder" $true), (New-Item1 'Y:\' "$work\b3\Drive Y" $true $true)) }
    $job = @(Get-Jobs $plan 'overwrite' $false)[0]
    Assert 'drive: job has no /A-:' ($job -notmatch '/A-:') $job
    Assert 'drive: job keeps the /XD exclusions' ($job.Contains('/XD "X:\System Volume Information" "X:\$RECYCLE.BIN"')) $job
    Clear-RootAttributes $plan
    $bits = [int][IO.File]::GetAttributes($target)
    Assert 'drive: target folder is no longer hidden or system' (($bits -band 6) -eq 0) $bits
    Assert 'drive: its other attributes stay' (($bits -band 0x2000) -ne 0) $bits
    Assert 'drive: hidden file inside stays hidden and system' (([int][IO.File]::GetAttributes("$target\hidden.txt") -band 6) -eq 6)
    Assert 'drive: hidden folder inside stays hidden' (([int][IO.File]::GetAttributes("$target\hiddendir") -band 2) -eq 2)
    Assert 'drive: an ordinary hidden folder in the plan stays hidden' (([int][IO.File]::GetAttributes("$work\b3\Folder") -band 2) -eq 2)

    # --- switches per mode ---
    $plan = @{ Error=''; Dest='C:\To'; Items=@((New-Item1 'C:\From\Set' 'C:\To\Set' $true), (New-Item1 'C:\From\a.txt' 'C:\To\a.txt' $false)) }
    foreach ($m in @('overwrite',''), @('newer','/XC /XO'), @('skip','/XC /XN /XO')) {
        $jobs = @(Get-Jobs $plan $m[0] $false)
        Assert "$($m[0]): one job for the folder, one for the loose file" ($jobs.Count -eq 2) $jobs.Count
        Assert "$($m[0]): only folder jobs change destination folder attributes" ($jobs[0] -match '/DCOPY:DAT' -and $jobs[1] -match '/NODCOPY' -and $jobs[1] -notmatch '/DCOPY:')
        foreach ($job in $jobs) {
            $got = @([regex]::Matches($job, '/X[CNO]\b') | ForEach-Object Value | Sort-Object) -join ' '
            Assert "$($m[0]): exclusion switches are '$($m[1])'" ($got -eq $m[1]) $got
            Assert "$($m[0]): never mirrors, purges or moves" ($job -notmatch '/(MIR|PURGE|MOVE?)\b' -and $job -match '/COPY:DAT ' -and $job -match '/FFT') $job
        }
    }

    # --- exact file times only where every drive keeps them ---
    $restart = @(Get-Jobs $plan 'overwrite' $false 1 $false $false $true)
    Assert 'restartable: /Z and still /FFT (exFAT rounds file times)' (@($restart | Where-Object { $_ -match ' /Z(\s|$)' -and $_ -match ' /FFT ' }).Count -eq 2) ($restart -join ' | ')
    $exact = @(Get-Jobs $plan 'overwrite' $false 1 $false $false $true $true)
    Assert 'restartable on NTFS: /Z without /FFT' (@($exact | Where-Object { $_ -match ' /Z(\s|$)' -and $_ -notmatch '/FFT' }).Count -eq 2) ($exact -join ' | ')
    Assert 'exact file times on this NTFS temp folder' ([RoboPaste.Drive]::ExactTimes($work))
    Assert 'no exact file times assumed for a share' (-not [RoboPaste.Drive]::ExactTimes('\\server\share\folder'))
    $from = "$work\ex\from"; $to = "$work\ex\to"
    New-File "$from\a.bin" 'same length' $base; New-File "$to\a.bin" 'same length' $base.AddMilliseconds(5)
    $one = @{ Items=@(New-Item1 $from $to $true) }
    foreach ($case in @($false, 0, 1), @($true, 1, 0)) {
        $tr = [RoboPaste.Transfer]::new(); $tr.LocalResume = $true; $tr.ExactTime = $case[0]
        $scan = Wait-Scan (New-Scan $one $null $false $false $tr)
        Assert "5 ms apart, exact=$($case[0]): $($case[1]) differ, $($case[2]) same" ($scan.DiffFiles -eq $case[1] -and $scan.SameFiles -eq $case[2]) "$($scan.DiffFiles)/$($scan.SameFiles)"
    }

    # --- a mapped drive root is a share path during the transfer ---
    $share = "$work\rootshare"; $got = "$work\rootgot\Drive Z"
    New-File "$share\keep.txt" 'k' $base; New-File "$share\`$RECYCLE.BIN\junk.txt" 'j' $base; New-File "$share\System Volume Information\x.dat" 'x' $base
    foreach ($case in @($true, 1), @($false, 3)) {
        $scan = Wait-Scan (New-Scan @{ Items=@(New-Item1 $share $got $true $case[0]) } $null)
        Assert "whole drive by share path, root=$($case[0]): $($case[1]) file(s) to copy" ($scan.NewFiles -eq $case[1]) $scan.NewFiles
    }

    # --- extra room needed when existing files are replaced ---
    $from = "$work\grow\src\Set"; $to = "$work\grow\dst"
    # name, source size, destination size, source age against the destination in seconds
    foreach ($c in @('newer-bigger.txt',100,40,3600), @('newer-smaller.txt',10,50,3600), @('older-bigger.txt',70,50,-3600), @('same.txt',30,30,0)) {
        New-File "$from\$($c[0])" ('s' * $c[1]) $base.AddSeconds($c[3]); New-File "$to\Set\$($c[0])" ('d' * $c[2]) $base
    }
    New-File "$from\new.txt" ('s' * 500) $base
    $scan = Wait-Scan (New-Scan (Get-Plan @($from) $to))
    Assert 'room: DiffGrow = 60 + 0 + 20' ($scan.DiffGrow -eq 80) $scan.DiffGrow
    Assert 'room: NewerGrow = 60 + 0' ($scan.NewerGrow -eq 60) $scan.NewerGrow
    Assert 'room: new files are in NewBytes only' ($scan.NewBytes -eq 500) $scan.NewBytes

    # --- a folder against a file of the same name, below the top level ---
    $from = "$work\clash\src\Set"; $to = "$work\clash\dst"
    New-File "$from\sub\thing\deep\in.txt" 'SOURCE' $base; New-File "$to\Set\sub\thing" 'A FILE' $base
    New-File "$from\sub\name" 'SOURCE' $base;              New-File "$to\Set\sub\name\kept.txt" 'KEPT' $base
    New-File "$from\sub\ok.txt" 'SOURCE' $base
    $want = @("$to\Set\sub\name  (a folder is in the way of this file)", "$to\Set\sub\thing  (a file is in the way of this folder)")
    $plan = Get-Plan @($from) $to; $before = New-Object 'Collections.Generic.HashSet[string]'
    foreach ($x in 'name','thing','thing\deep\in.txt') { [void]$before.Add("$to\Set\sub\$x") }
    foreach ($dst in $false, $true) {
        $scan = Wait-Scan (New-Scan $plan $null $dst); $t = "clash (Dst $dst)"
        Assert "${t}: both kinds are in Clashes" ((@($scan.Clashes | Sort-Object) -join '|') -eq ($want -join '|')) (@($scan.Clashes) -join '; ')
        Assert "${t}: only the ordinary new file is in Fresh and Missing" ($scan.Fresh.Count -eq 1 -and $scan.Fresh.Contains("$to\Set\sub\ok.txt") -and $scan.Missing.Count -eq 1) (@($scan.Fresh) -join '; ')
        Assert "${t}: nothing unreadable or different" ($scan.DestUnreadable.Count -eq 0 -and $scan.Unreadable.Count -eq 0 -and $scan.Differs.Count -eq 0)
        Assert "${t}: clashing items are in no count" ($scan.Files -eq 1 -and $scan.Bytes -eq 6 -and $scan.NewFiles -eq 1 -and $scan.DiffFiles -eq 0 -and $scan.SameFiles -eq 0) "$($scan.Files) $($scan.NewFiles) $($scan.DiffFiles) $($scan.SameFiles)"
        $scan = Wait-Scan (New-Scan $plan $before $dst)
        Assert "${t}: after Cancel nothing clashing is up for removal" ($scan.Unfinished.Count -eq 0 -and $scan.Clashes.Count -eq 2) (@($scan.Unfinished) -join '; ')
    }
    $scan = Wait-Scan (New-Scan @{ Dest="$to\Set\sub"; Items=@(New-Item1 "$from\sub\name" "$to\Set\sub\name" $false) })
    Assert 'clash, single file: is in Clashes and nowhere else' ($scan.Clashes.Count -eq 1 -and $scan.Clashes[0] -eq $want[0] -and $scan.Files -eq 0 -and $scan.DiffFiles -eq 0 -and $scan.Fresh.Count -eq 0) (@($scan.Clashes) -join '; ')

    # --- /DST: the scan predicts exactly what robocopy replaces, file by file, in every mode ---
    $plan = @{ Error=''; Dest='C:\To'; Items=@((New-Item1 'C:\From\Set' 'C:\To\Set' $true), (New-Item1 'C:\From\a.txt' 'C:\To\a.txt' $false)) }
    foreach ($m in 'overwrite','newer','skip') {
        Assert "${m}: /DST in every job when asked" (@(Get-Jobs $plan $m $false 1 $false $true | Where-Object { $_ -match ' /DST(\s|$)' }).Count -eq 2)
        Assert "${m}: no /DST otherwise" (@(Get-Jobs $plan $m $false 1 $false | Where-Object { $_ -match '/DST' }).Count -eq 0)
    }
    $ages = @(0) + @(foreach ($x in 1, 2, 3, 1800, 3597, 3598, 3600, 3602, 3603, 3605, 7200) { $x; -$x })
    foreach ($dst in $true, $false) { foreach ($m in 'overwrite','newer','skip') {
        $from = "$work\dst-$m-$dst\src"; $to = "$work\dst-$m-$dst\dst"; $wrong = @(); $sum = @{ Same=0; Diff=0; Newer=0; Replaced=0 }
        $names = foreach ($a in $ages) { foreach ($big in $true, $false) {
            $n = "$a-$big.txt"; $n; New-File "$to\Set\$n" 'DEST' $base; New-File "$from\Set\$n" $(if ($big) { 'SOURCE-LONGER' } else { 'SRC!' }) $base.AddSeconds($a) } }
        $plan = Get-Plan @("$from\Set") $to; $all = Wait-Scan (New-Scan $plan $null $dst)
        $expect = @{}     # per file, from a scan of that file alone
        foreach ($n in $names) {
            $one = Wait-Scan (New-Scan @{ Dest="$to\Set"; Items=@(New-Item1 "$from\Set\$n" "$to\Set\$n" $false) } $null $dst)
            $expect[$n] = switch ($m) { 'overwrite' { $one.DiffFiles -eq 1 } 'newer' { $one.NewerFiles -eq 1 } default { $false } }
            $sum.Same += $one.SameFiles; $sum.Diff += $one.DiffFiles; $sum.Newer += $one.NewerFiles
        }
        Invoke-Jobs $plan $m $dst
        foreach ($n in $names) {
            $replaced = [IO.File]::ReadAllText("$to\Set\$n") -ne 'DEST'; if ($replaced) { $sum.Replaced++ }
            if ($replaced -ne $expect[$n]) { $wrong += "$n replaced=$replaced" }
        }
        $t = "Dst $dst, $m"; $count = switch ($m) { 'overwrite' { $all.DiffFiles } 'newer' { $all.NewerFiles } default { 0 } }
        Assert "${t}: robocopy replaces exactly the predicted files, of $($names.Count)" ($wrong.Count -eq 0) ($wrong -join '; ')
        Assert "${t}: and as many as the scan counted ($count)" ($sum.Replaced -eq $count) $sum.Replaced
        Assert "${t}: folder scan and single-file scans agree" ($all.SameFiles -eq $sum.Same -and $all.DiffFiles -eq $sum.Diff -and $all.NewerFiles -eq $sum.Newer) "$($all.SameFiles) $($all.DiffFiles) $($all.NewerFiles)"
        # Equal times: 0, 1, 2 s either way (5 ages); with /DST also 3598, 3600, 3602 s either way (6 more).
        Assert "${t}: same = $(if ($dst) { 11 } else { 5 })" ($all.SameFiles -eq $(if ($dst) { 11 } else { 5 })) $all.SameFiles
    } }
    # An unfinished file has full size and the time "now": one hour after its source it must not pass as complete.
    New-File "$work\cut\src\a.txt" 'SRC!' $base; New-File "$work\cut\dst\a.txt" 'HALF' $base.AddSeconds(3600)
    $before = New-Object 'Collections.Generic.HashSet[string]'; [void]$before.Add("$work\cut\dst\a.txt")
    $scan = Wait-Scan (New-Scan (Get-Plan @("$work\cut\src\a.txt") "$work\cut\dst") $before $true)
    Assert 'Dst, after Cancel: a file this copy created, one hour off, is unfinished' ($scan.Unfinished.Count -eq 1 -and $scan.SameFiles -eq 0) "$($scan.Unfinished.Count) $($scan.SameFiles)"
    [IO.File]::SetLastWriteTimeUtc("$work\cut\dst\a.txt", $base.AddSeconds(2))
    $scan = Wait-Scan (New-Scan (Get-Plan @("$work\cut\src\a.txt") "$work\cut\dst") $before $true)
    Assert 'Dst, after Cancel: a file this copy finished is left alone' ($scan.Unfinished.Count -eq 0 -and $scan.SameFiles -eq 1) "$($scan.Unfinished.Count) $($scan.SameFiles)"

    # --- FAT detection (no FAT volume to test a true answer with) ---
    Assert 'IsFat: temp folder, network path and nonsense are not FAT' (-not [RoboPaste.Drive]::IsFat($work) -and -not [RoboPaste.Drive]::IsFat('\\server\share\x') -and -not [RoboPaste.Drive]::IsFat('?:\x'))
    $sides = @(Get-Sides (Get-Plan @("$work\cut\src\a.txt") "$work\cut\dst"))
    Assert 'Get-Sides: every side has Name, Kind and a true/false Fat' ($sides.Count -eq 2 -and @($sides | Where-Object { $_.Name -and $_.Kind -and $_.Fat -is [bool] -and -not $_.Fat }).Count -eq 2)

    # --- threads and write cache: slow destination only vs slow source ---
    $hddDest = Select-Threads @(@{Name='C:';Kind='ssd';Dest=$false}, @{Name='D:';Kind='hdd';Dest=$true})
    Assert 'Select-Threads: HDD destination only takes 2 files and keeps the write cache' ($hddDest.Count -eq 2 -and $hddDest.SlowDest) ($hddDest | ConvertTo-Json -Compress)
    $hddSrc = Select-Threads @(@{Name='D:';Kind='hdd';Dest=$false}, @{Name='C:';Kind='ssd';Dest=$true})
    Assert 'Select-Threads: HDD source stays at one file and keeps /J' ($hddSrc.Count -eq 1 -and -not $hddSrc.SlowDest) ($hddSrc | ConvertTo-Json -Compress)
    $hddBoth = Select-Threads @(@{Name='D:';Kind='hdd';Dest=$false}, @{Name='E:';Kind='hdd';Dest=$true})
    Assert 'Select-Threads: HDD on both sides stays at one file and drops /J' ($hddBoth.Count -eq 1 -and $hddBoth.SlowDest) ($hddBoth | ConvertTo-Json -Compress)
    $usbDest = Select-Threads @(@{Name='C:';Kind='ssd';Dest=$false}, @{Name='F:';Kind='usb';Dest=$true}, @{Name='Y:';Kind='network';Dest=$false})
    Assert 'Select-Threads: USB destination only takes 2 files, network stays on' ($usbDest.Count -eq 2 -and $usbDest.SlowDest -and $usbDest.Network) ($usbDest | ConvertTo-Json -Compress)
    $sides = @(@{Name='C:';Kind='ssd';Dest=$false}, @{Name='D:';Kind='hdd';Dest=$true})
    Assert 'small writes: batch size and average size limits' ((Select-Threads $sides 31 1MB).Count -eq 2 -and
        (Select-Threads $sides 32 32MB).Count -eq 4 -and (Select-Threads $sides 32 (32MB+1)).Count -eq 2)
    $sides[1].Kind = 'usb'; $sides[0].Kind = 'network'
    $how = Select-Threads $sides 200 3MB
    Assert 'small network to USB writes retain network retries and caching' ($how.Count -eq 4 -and $how.Network -and $how.SlowDest)
    $sides[0].Kind = 'hdd'
    Assert 'small batches never raise source HDD concurrency' ((Select-Threads $sides 200 3MB).Count -eq 1)

    # Run a fresh batch independently of the UI and the machine's drive type.
    $inDir = "$work\batch\in"; $outDir = "$work\batch\out"
    [void][IO.Directory]::CreateDirectory($outDir)
    [void][IO.Directory]::CreateDirectory("$inDir\empty")
    New-File "$inDir\sub\one" 'new data' $base
    New-File "$inDir\two" '' $base
    [IO.Directory]::SetLastWriteTimeUtc($inDir,$base)
    $plan = Get-Plan @($inDir) $outDir
    $rules = [RoboPaste.Transfer]::new()
    $rules.Mode = 'skip'
    $scan = Wait-Scan (New-Scan $plan $null -Transfer $rules -PrepareCopy $true)
    $rules.Moving = $true
    Assert 'no direct dispatch for moves' ($null -eq $scan.StartDirect(4))
    $rules.Moving = $false; $rules.LocalResume = $true
    Assert 'no direct dispatch for restartable copies' ($null -eq $scan.StartDirect(4))
    $rules.LocalResume = $false; $rules.Mode = 'overwrite'
    Assert 'no direct dispatch for overwrite' ($null -eq $scan.StartDirect(4))
    $rules.Mode = 'skip'
    $scan.Batch.Paused = $true
    $batch = $scan.StartDirect(4)
    Assert 'dispatch consumes a fresh batch once' ($batch -and $null -eq $scan.StartDirect(4))
    $batch.CancelAndWait()
    Assert 'cancel while paused leaves the destination empty' (-not [IO.Directory]::Exists("$outDir\in"))
    $batch = (Wait-Scan (New-Scan $plan $null -PrepareCopy $true)).Batch
    $batch.Start(4); [void](Wait-Scan $batch)
    Assert 'direct copy preserves empty folders, data, lengths and times' (-not $batch.Error -and -not $batch.Fallback -and
        [IO.Directory]::Exists("$outDir\in\empty") -and [IO.File]::ReadAllText("$outDir\in\sub\one") -eq 'new data' -and
        [IO.File]::Exists("$outDir\in\two") -and $batch.Written -eq 8 -and
        [IO.Directory]::GetLastWriteTimeUtc("$outDir\in") -eq $base -and [IO.File]::GetLastWriteTimeUtc("$outDir\in\sub\one") -eq $base) $batch.Error
    Assert 'existing tree goes through robocopy' ($null -eq (Wait-Scan (New-Scan $plan $null -PrepareCopy $true)).Batch)
    $plan = Get-Plan @("$inDir\two") $outDir
    $batch = (Wait-Scan (New-Scan $plan $null -PrepareCopy $true)).Batch
    New-File "$outDir\two" 'late arrival' $base
    $batch.Start(2); [void](Wait-Scan $batch)
    Assert 'late arrival is preserved and reported' ($batch.Error -and [IO.File]::ReadAllText("$outDir\two") -eq 'late arrival')
    $plan = Get-Plan @("$inDir\sub\one") $outDir
    Set-Content -LiteralPath "$inDir\sub\one" -Stream extra -Value 'data'
    $batch = (Wait-Scan (New-Scan $plan $null -PrepareCopy $true)).Batch
    $batch.Start(2); [void](Wait-Scan $batch)
    Assert 'alternate stream defers the batch before creating files' ($batch.Fallback -and -not [IO.File]::Exists("$outDir\one"))
    $jPlan = Get-Plan @("$work\cut\src\a.txt") "$work\cut\dst"
    Assert 'Get-Jobs: /J only when unbuffered is asked' ((@(Get-Jobs $jPlan 'overwrite' $true 2)[0] -match ' /J\b') -and (@(Get-Jobs $jPlan 'overwrite' $false 2)[0] -notmatch ' /J\b'))
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    foreach ($d in $denied) { if ([IO.Directory]::Exists($d)) { [void](icacls.exe $d /remove:d $env:USERNAME) } }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
