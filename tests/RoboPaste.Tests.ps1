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
function Invoke-Jobs($Plan, [string]$How) {
    foreach ($job in @(Get-Jobs $Plan $How $false 1)) {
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
        foreach ($job in $jobs) {
            $got = @([regex]::Matches($job, '/X[CNO]\b') | ForEach-Object Value | Sort-Object) -join ' '
            Assert "$($m[0]): exclusion switches are '$($m[1])'" ($got -eq $m[1]) $got
            Assert "$($m[0]): never mirrors, purges or moves" ($job -notmatch '/(MIR|PURGE|MOVE?)\b' -and $job -match '/COPY:DAT /DCOPY:DAT' -and $job -match '/FFT') $job
        }
    }
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    foreach ($d in $denied) { if ([IO.Directory]::Exists($d)) { [void](icacls.exe $d /remove:d $env:USERNAME) } }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
