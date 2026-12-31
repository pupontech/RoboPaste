# Windows PowerShell 5.1. Uses real hidden copy windows and an isolated settings folder.
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
$oldApp = $env:ROBOPASTE_APPDIR
$work = Join-Path ([IO.Path]::GetTempPath()) ('RoboPasteTransfers-' + [guid]::NewGuid().ToString('N'))
$env:ROBOPASTE_APPDIR = "$work\app"
$source = "$work\from\Set"
$target = "$work\to\Set"
$time = [datetime]::UtcNow.AddHours(-2)
function Assert([string]$Name, [bool]$Ok) {
    if (-not $Ok) { throw "FAIL $Name" }
    "PASS $Name"
}
function Put([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text)
    [IO.File]::SetLastWriteTimeUtc($Path, $time)
}
function Start-Transfer([string]$Options, [string]$Script = $tool.FullName) {
    $argsLine = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -Dest "{1}\to" -ListFile "{1}\list" -ResultFile "{1}\result" {2}' -f $Script,$work,$Options
    Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList $argsLine
}
function Wait-ForQueue($Process) {
    $limit = [datetime]::UtcNow.AddSeconds(30)
    while (-not [IO.File]::Exists("$work\waiting")) {
        if ($Process.HasExited -or [datetime]::UtcNow -ge $limit) { throw 'Transfer did not enter the queue' }
        Start-Sleep -Milliseconds 100
    }
}
function Receive-Transfer($Process) {
    if (-not $Process.WaitForExit(60000)) { $Process.Kill(); throw 'Transfer timed out' }
    if ($Process.ExitCode) { throw "Window failed with $($Process.ExitCode)" }
    $result = [IO.File]::ReadAllText("$work\result") | ConvertFrom-Json
    [IO.File]::Delete("$work\result")
    $result
}
try {
    Put "$work\list" $source
    Put "$source\sub\a.txt" 'incoming'
    Put "$source\sub\a (2).txt" 'also incoming'
    Put "$target\sub\a.txt" 'old'
    Put "$target\sub\a (3).txt" 'unrelated'
    Put "$source\.env" 'secret-free example'
    Put "$target\.env" 'old'
    $id = [RoboPaste.Drive]::Identity($work)
    $queue = [RoboPaste.CopyQueue]::new(@([RoboPaste.Drive]::Resource($id)))
    try {
        Assert 'disk lock acquired' $queue.TryEnter()
        $probe = [RoboPaste.ConnectionCheck]::new(@($work),@($id))
        while (-not $probe.Done) { Start-Sleep -Milliseconds 20 }
        Assert 'expected volume connected' (-not $probe.Missing -and -not $probe.Changed)
        $probe = [RoboPaste.ConnectionCheck]::new(@($work),@('different volume'))
        while (-not $probe.Done) { Start-Sleep -Milliseconds 20 }
        Assert 'different volume refused' ($probe.Changed -eq $work)
        $probe = [RoboPaste.ConnectionCheck]::new(@("$work\absent"),@($id))
        while (-not $probe.Done) { Start-Sleep -Milliseconds 20 }
        Assert 'offline path detected' ($probe.Missing -eq "$work\absent")
        $code = [IO.File]::ReadAllText($tool.FullName)
        $hook = "Set-Phase 'queued'"
        [IO.File]::WriteAllText("$work\queue.ps1", $code.Replace($hook, $hook + "; [IO.File]::WriteAllText('$work\waiting','1')"))
        $process = Start-Transfer '-Cut -OnConflict both -Verify -Restartable' "$work\queue.ps1"
        Wait-ForQueue $process
        Assert 'second process queues before touching files' (-not [IO.File]::Exists("$target\sub\a (2).txt"))
    } finally { $queue.Dispose() }
    $r = Receive-Transfer $process
    Assert "verified move and restartable mode $($r | ConvertTo-Json -Compress)" ($r.outcome -eq 'ok' -and $r.note -match 'SHA-256' -and $r.jobs[0] -match ' /Z\b' -and -not [IO.Directory]::Exists($source))
    Assert 'keep both respects incoming and existing names' ([IO.File]::ReadAllText("$target\sub\a (4).txt") -eq 'incoming' -and [IO.File]::ReadAllText("$target\sub\a.txt") -eq 'old' -and [IO.File]::ReadAllText("$target\sub\a (3).txt") -eq 'unrelated')
    Assert 'extensionless dot file numbered' ([IO.File]::Exists("$target\.env (2)"))
    Put "$source\late.txt" 'incoming'
    $r = Receive-Transfer (Start-Transfer '-ClipboardSequence 4294967295 -Cut')
    Assert 'stale Ctrl+V request stops before any move' ($r.outcome -eq 'stopped' -and $r.note -match 'clipboard changed' -and [IO.File]::Exists("$source\late.txt"))
    $hook = 'function Start-Copy([string]$Mode) {'
    $late = $code.Replace($hook, $hook + [Environment]::NewLine + "    [IO.File]::WriteAllText('$target\late.txt', 'someone else')")
    [IO.File]::WriteAllText("$work\late.ps1", $late)
    $r = Receive-Transfer (Start-Transfer '-Cut' "$work\late.ps1")
    Assert 'an unapproved conflict after scanning preserves both files' ($r.outcome -eq 'problems' -and [IO.File]::ReadAllText("$source\late.txt") -eq 'incoming' -and [IO.File]::ReadAllText("$target\late.txt") -eq 'someone else')
    [IO.File]::Delete("$source\late.txt")
    Put "$source\sub\bad.txt" 'abcd'
    Put "$target\sub\bad.txt" 'efgh'
    Put "$source\sub\good.txt" 'copied once'
    $r = Receive-Transfer (Start-Transfer '-Verify -Cut')
    Assert "checksum failure blocks move $($r | ConvertTo-Json -Compress)" ($r.outcome -eq 'problems' -and $r.details -match 'SHA-256 mismatch' -and [IO.File]::Exists("$source\sub\good.txt") -and [IO.File]::Exists("$source\sub\bad.txt"))
    # Exercise the same handler as a confirmed retry without a modal dialog.
    $hook = '    if ($ResultFile -and ($S.Phase'
    $retry = '    if ($S.Phase -eq "done" -and $S.RetryCount -and -not $S.Retrying) { $S.Retrying = $true; Enter-Queue; return }'
    [IO.File]::WriteAllText("$work\retry.ps1", $code.Replace($hook, $retry + [Environment]::NewLine + $hook))
    $r = Receive-Transfer (Start-Transfer '-Verify -Cut' "$work\retry.ps1")
    Assert "only the mismatch is retried $($r | ConvertTo-Json -Compress)" ($r.outcome -eq 'ok' -and @($r.jobs).Count -eq 1 -and $r.jobs[0] -match 'bad.txt.* /IS' -and $r.jobs[0] -notmatch 'good.txt' -and [IO.File]::ReadAllText("$target\sub\bad.txt") -eq 'abcd' -and -not [IO.Directory]::Exists($source))
    # Simulate an offline drive for the first probe after a failed job. The next
    # probe checks the real volume, and the window must run the interrupted job again.
    Put "$source\reconnected.txt" 'recover'
    $disconnect = @'
        if (-not $S.Simulated) {
            $S.Simulated = $true
            $code = 8
            $partial = Join-Path $S.Dest 'Set\reconnected.txt'
            [IO.File]::WriteAllText($partial, 'part')
            [IO.File]::SetLastWriteTimeUtc($partial, [datetime]::new(1980, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
        }
'@
    $probeOnce = @'
        if (-not $S.Disconnected) {
            $S.Probe = @{ Done=$true; Missing='offline' }
            return
        }
'@
    $hook = '        $code = $S.Proc.ExitCode'
    $simulation = $code.Replace($hook, $hook + [Environment]::NewLine + $disconnect)
    $hook = '        # Probe the volume/share'
    $simulation = $simulation.Replace($hook, $probeOnce + [Environment]::NewLine + $hook)
    [IO.File]::WriteAllText("$work\reconnect.ps1", $simulation)
    $r = Receive-Transfer (Start-Transfer '-Restartable -Verify' "$work\reconnect.ps1")
    Assert "reconnection reruns interrupted job $($r | ConvertTo-Json -Compress)" ($simulation.Contains($disconnect) -and $r.outcome -eq 'ok' -and [IO.File]::ReadAllText("$target\reconnected.txt") -eq 'recover')

    # A real file sharing violation. Release the source lock only when the
    # retry button would appear, then check that a deliberate skip is preserved.
    Put "$source\sub\busy.txt" 'temporarily locked'
    Put "$source\sub\skip.txt" 'keep me at source'
    Put "$target\sub\skip.txt" 'leave this alone'
    $hook = '    if ($ResultFile -and ($S.Phase'
    $release = $retry.Replace('$S.Retrying = $true', '$script:busy.Dispose(); $S.Retrying = $true')
    $simulation = $code.Replace($hook, $release + [Environment]::NewLine + $hook)
    $hook = 'function Start-Work {'
    $simulation = $simulation.Replace($hook, $hook + [Environment]::NewLine + "    `$script:busy = [IO.File]::Open('$source\sub\busy.txt','Open','Read','None')")
    [IO.File]::WriteAllText("$work\busy.ps1", $simulation)
    $r = Receive-Transfer (Start-Transfer '-OnConflict skip -Cut' "$work\busy.ps1")
    Assert "retry a locked file and respect skips $($r | ConvertTo-Json -Compress)" ($r.outcome -eq 'ok' -and $r.jobs[0] -match 'busy.txt' -and $r.jobs[0] -notmatch 'skip.txt' -and [IO.File]::Exists("$source\sub\skip.txt") -and [IO.File]::ReadAllText("$target\sub\skip.txt") -eq 'leave this alone' -and [IO.File]::ReadAllText("$target\sub\busy.txt") -eq 'temporarily locked')
    # A successful write alone cannot prove the target is still correct.
    Put "$work\check\test.txt" 'original'
    Put "$work\list" "$work\check"
    $hook = 'function Start-Check {'
    $change = '[IO.File]::AppendAllText("$PSScriptRoot\to\check\test.txt", " changed")'
    [IO.File]::WriteAllText("$work\check.ps1", $code.Replace($hook, $hook + [Environment]::NewLine + $change))
    $r = Receive-Transfer (Start-Transfer '' "$work\check.ps1")
    Assert 'a fresh copy still checks for a changed target' ($r.outcome -eq 'problems' -and $r.details -match 'test.txt')
    if ([RoboPaste.Drive]::Kind($work) -in 'ssd','hdd' -and [RoboPaste.Drive]::ExactTimes($work)) {
        Assert 'fresh local batch used the direct worker' (@($r.jobs).Count -eq 0 -and $r.written -eq 8)

        # Create a conflict while the other process waits for the disk.
        Put "$work\waiting.txt" 'incoming'
        Put "$work\list" "$work\waiting.txt"
        [IO.File]::Delete("$work\waiting")
        $queue = [RoboPaste.CopyQueue]::new(@([RoboPaste.Drive]::Resource($id)))
        try {
            Assert 'volume locked for early paste' $queue.TryEnter()
            $process = Start-Transfer '' "$work\queue.ps1"
            Wait-ForQueue $process
            Assert 'early paste waits without creating a target' (-not [IO.File]::Exists("$work\to\waiting.txt"))
            Put "$work\to\waiting.txt" 'a different file'
        } finally { $queue.Dispose() }
        $r = Receive-Transfer $process
        Assert 'queued paste asks about a new conflict' ($r.outcome -eq 'ask' -and [IO.File]::ReadAllText("$work\to\waiting.txt") -eq 'a different file')

        # A fresh file above the old 8 MiB cutoff should bypass Robocopy.
        $big = "$work\large.bin"
        [IO.File]::WriteAllBytes($big, [byte[]]::new(9MB))
        Put "$work\list" $big
        $guard = $code.Replace('function Start-Robocopy {', "function Start-Robocopy { throw 'unexpected fallback'")
        [IO.File]::WriteAllText("$work\large.ps1", $guard)
        $r = Receive-Transfer (Start-Transfer '-Verify' "$work\large.ps1")
        Assert 'large new file uses the direct worker and passes SHA-256' ($r.outcome -eq 'ok' -and $r.note -match 'SHA-256' -and $r.written -eq 9MB -and !$r.jobs)
        Put "$work\streams.txt" 'main'
        Set-Content -LiteralPath "$work\streams.txt" -Stream extra -Value 'more'
        Put "$work\list" "$work\streams.txt"
        $r = Receive-Transfer (Start-Transfer '')
        Assert 'deferred Robocopy job preserves alternate streams' ($r.outcome -eq 'ok' -and $r.jobs.Count -eq 1 -and (Get-Content "$work\to\streams.txt" -Stream extra) -eq 'more')
    }

    # A hosted window should use settings as of paste time and honor the
    # clipboard generation, even though the helper loaded the window earlier.
    $savedScript = $ScriptPath
    $ScriptPath = "$work\hosted.ps1"
    $hook = '$PendingPaste.Ready.Set()'
    $configure = '$ListFile = "$PSScriptRoot\list"; $ResultFile = "$PSScriptRoot\result"; '
    [IO.File]::WriteAllText($ScriptPath, $code.Replace($hook, $configure + $hook))
    Put "$work\fresh\test.txt" 'verified'
    Put "$work\list" "$work\fresh"
    foreach ($sequence in 4294967295, 0) {
        $window = New-PasteWindow
        try {
            Assert 'hosted window is ready' $window.Request.Ready.Wait(20000)
            Assert 'no result before a paste request' (-not [IO.File]::Exists("$work\result"))
            Put "$work\app\transfer.json" ('{"Verify":' + $(if ($sequence) { 'false' } else { 'true' }) + '}')
            Assert 'paste request accepted' (Send-PasteRequest $window "$work\to" $sequence)
            Assert 'a second paste must use a separate window' (-not (Send-PasteRequest $window "$work\to" 0))
            if (-not $window.Handle.AsyncWaitHandle.WaitOne(30000)) { $window.Shell.Stop(); throw 'Hosted window timed out' }
        } finally { Close-PasteWindow $window }
        $result = [IO.File]::ReadAllText("$work\result") | ConvertFrom-Json
        [IO.File]::Delete("$work\result")
        if ($sequence) {
            Assert 'stale hosted paste is refused' ($result.outcome -eq 'stopped' -and -not [IO.Directory]::Exists("$work\to\fresh"))
        } else {
            Assert 'hosted paste still verifies the files' ($result.outcome -eq 'ok' -and $result.note -match 'SHA-256' -and [IO.File]::ReadAllText("$work\to\fresh\test.txt") -eq 'verified')
        }
    }
    $ScriptPath = $savedScript
    'All passed'
} finally {
    $env:ROBOPASTE_APPDIR = $oldApp
    if ([IO.Directory]::Exists($work) -and [IO.Path]::GetDirectoryName($work) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($work) -match '^RoboPasteTransfers-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
