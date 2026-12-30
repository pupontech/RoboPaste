# Integration checks for interrupted copies. Optional SMB tests use an isolated
# drive letter and two disposable subfolders on a local administrative share.
param([switch]$TestMapping, [string]$OtherDrive)
$tool = (Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
. $tool -LibOnly
$ErrorActionPreference = 'Stop'
$id = 'RoboPasteRecovery-' + [guid]::NewGuid().ToString('N')
$work = Join-Path ([IO.Path]::GetTempPath()) $id
$targetRoot = if ($OtherDrive) { Join-Path $OtherDrive $id } else { $work }
$oldApp = $env:ROBOPASTE_APPDIR
$env:ROBOPASTE_APPDIR = "$work\app"
function Assert([string]$Label, [bool]$Pass) {
    if (!$Pass) { throw "FAIL $Label" }
    Write-Host "PASS $Label"
}
function New-Folder($Path) { [void][IO.Directory]::CreateDirectory($Path) }
function Start-TestCopy($Name,$From,$To,$Options) {
    [IO.File]::WriteAllText("$work\$Name.list",$From)
    $argsLine = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -ListFile "{1}\{2}.list" -Dest "{3}" -ResultFile "{1}\{2}.json" {4}' -f $tool,$work,$Name,$To,$Options
    Start-Process powershell.exe -ArgumentList $argsLine -WindowStyle Hidden -PassThru
}
function Receive-TestCopy($Process,$Name) {
    if (!$Process.WaitForExit(180000)) { $Process.Kill(); throw "Timeout in $Name" }
    $r = [IO.File]::ReadAllText("$work\$Name.json") | ConvertFrom-Json
    Write-Host "$Name - $($r.outcome) $($r.note) written=$($r.written) reused=$($r.reused)"
    $r
}
function Test-LocalRecovery {
    $from = "$work\from\Set"
    $to = "$targetRoot\to\Set"
    New-Folder $from
    New-Folder $to
    $bytes = New-Object byte[] 8MB
    [Random]::new(421).NextBytes($bytes)
    $stamp = [datetime]::UtcNow.AddHours(-3)
    foreach ($leaf in 'preallocated.bin','truncated.bin','damaged.bin','fresh.bin') {
        [IO.File]::WriteAllBytes("$from\$leaf",$bytes)
        [IO.File]::SetLastWriteTimeUtc("$from\$leaf",$stamp)
        if ($leaf -eq 'fresh.bin') { continue }
        $f = [IO.File]::Create("$to\$leaf")
        try {
            $f.Write($bytes,0,4MB)
            if ($leaf -ne 'truncated.bin') { $f.SetLength(8MB) }
            if ($leaf -eq 'damaged.bin') { $f.Position = 2MB; $f.WriteByte($bytes[2MB] -bxor 1) }
        } finally { $f.Dispose() }
        # Full-length partials less than two seconds apart used to pass /FFT.
        [IO.File]::SetLastWriteTimeUtc("$to\$leaf",$stamp.AddSeconds(1))
        if ($leaf -eq 'truncated.bin') {
            [IO.File]::SetAttributes("$from\$leaf", 'NotContentIndexed')
            [IO.File]::SetAttributes("$to\$leaf", 'NotContentIndexed')
        }
    }
    $r = Receive-TestCopy (Start-TestCopy 'skip' $from "$targetRoot\to" '-OnConflict skip -Restartable') 'skip'
    Assert 'skip policy prevents resuming' ($r.outcome -eq 'ok' -and !$r.reused -and (Get-Item -LiteralPath "$to\truncated.bin").Length -eq 4MB)
    $r = Receive-TestCopy (Start-TestCopy 'ask' $from "$targetRoot\to" '-Restartable') 'ask'
    Assert 'partial files require an overwrite decision' ($r.outcome -eq 'ask')
    $r = Receive-TestCopy (Start-TestCopy 'resume' $from "$targetRoot\to" '-Restartable -OnConflict overwrite -Verify -Cut') 'resume'
    Assert 'only matching prefixes reused' ($r.outcome -eq 'ok' -and $r.reused -eq 10MB -and $r.written -ge 14MB -and $r.written -lt 15MB)
    Assert 'verified move completed' ($r.removed -eq 4 -and ![IO.Directory]::Exists($from))
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $expected = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')
        foreach ($leaf in 'preallocated.bin','truncated.bin','damaged.bin','fresh.bin') {
            Assert "correct $leaf" ((Get-FileHash -LiteralPath "$to\$leaf").Hash -eq $expected)
        }
    } finally { $sha.Dispose() }
}
function Connect-TestShare($Path) {
    if ([IO.DriveInfo]::GetDrives().Name -contains "$letter\") { throw "$letter is in use" }
    $net.MapNetworkDrive($letter,$Path,$false)
    $script:connected = $Path
    Assert "mapped $letter" ([RoboPaste.Drive]::Identity("$letter\") -eq $Path)
}
function Disconnect-TestShare {
    if ($connected -and [RoboPaste.Drive]::Identity("$letter\") -eq $connected) {
        $net.RemoveNetworkDrive($letter,$true,$false)
        $script:connected = $null
    }
}
function Test-Swap($Name,$Options,[bool]$Replace,[bool]$WaitOffline,[bool]$ReturnOriginal) {
    $from = "$work\$Name.input"
    $first = "$targetRoot\$Name"
    $other = "$targetRoot\$Name-other"
    New-Folder $first
    New-Folder $other
    [IO.File]::WriteAllText($from,'new test data')
    if ($Replace) { [IO.File]::WriteAllText("$other\$Name.input",'unrelated') }
    $lock = [IO.File]::Open($from,'Open','Read','None')
    $proc = $null
    try {
        Connect-TestShare "$unc\$Name"
        $proc = Start-TestCopy $Name $from "$letter\." "-Cut $Options"
        $limit = [datetime]::UtcNow.AddSeconds(50)
        do {
            $child = Get-CimInstance Win32_Process -Filter "Name='Robocopy.exe' and ParentProcessId=$($proc.Id)"
            if ($child -or $proc.HasExited) { break }
            Start-Sleep -Milliseconds 100
        } while ([datetime]::UtcNow -lt $limit)
        Assert 'Robocopy running with original UNC path' ($child -and $child.CommandLine.IndexOf("$unc\$Name",[StringComparison]::OrdinalIgnoreCase) -ge 0)
        Start-Sleep -Milliseconds 300
        Disconnect-TestShare
        if ($WaitOffline) {
            $lock.Dispose()
            $limit = [datetime]::UtcNow.AddSeconds(45)
            while ((Get-Process -Id $child.ProcessId -ErrorAction SilentlyContinue) -and [datetime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 200 }
            Start-Sleep -Seconds 2
            Assert 'waiting after drive loss' (!$proc.HasExited)
        }
        if ($ReturnOriginal) { Connect-TestShare "$unc\$Name" } else { Connect-TestShare "$unc\$Name-other" }
        $lock.Dispose()
        $r = Receive-TestCopy $proc $Name
        if ($ReturnOriginal) {
            Assert 'same mapping restored and move completed' ($r.outcome -eq 'ok' -and ![IO.File]::Exists($from) -and [IO.File]::ReadAllText("$first\$Name.input") -ceq 'new test data')
        } else {
            Assert 'wrong mapping refused and original retained' ($r.outcome -eq 'failed' -and $r.removed -eq 0 -and [IO.File]::ReadAllText($from) -ceq 'new test data')
        }
        Assert 'replacement share untouched' ($(if ($Replace) { [IO.File]::ReadAllText("$other\$Name.input") -ceq 'unrelated' } else { ![IO.File]::Exists("$other\$Name.input") }))
    } finally {
        $lock.Dispose()
        if ($proc -and !$proc.HasExited) { $proc.Kill(); $proc.WaitForExit() }
        Disconnect-TestShare
    }
}
try {
    New-Folder $work
    New-Folder $targetRoot
    Test-LocalRecovery
    if ($TestMapping) {
        $unc = '\\localhost\' + $targetRoot.Substring(0,1) + '$' + $targetRoot.Substring(2)
        Assert 'local SMB test folder available' ([IO.Directory]::Exists($unc))
        $net = New-Object -ComObject WScript.Network
        $free = [char[]]'QPONMLKJIHGF' | Where-Object { [IO.DriveInfo]::GetDrives().Name -notcontains ("{0}:\" -f $_) -and !(Test-Path "HKCU:\Network\$_") } | Select-Object -First 1
        if (!$free) { throw 'No unused letter' }
        $letter = "$free" + ':'
        Test-Swap 'fast' '-Verify' $false $false $false
        Test-Swap 'existing' '' $true $false $false
        Test-Swap 'changed' '' $true $true $false
        Test-Swap 'reconnected' '-Verify' $false $true $true
    }
} finally {
    $env:ROBOPASTE_APPDIR = $oldApp
    foreach ($path in @($work,$targetRoot) | Sort-Object -Unique) {
        if ([IO.Directory]::Exists($path) -and (Resolve-Path -LiteralPath $path).ProviderPath -eq $path -and [IO.Path]::GetFileName($path) -ceq $id) {
            Remove-Item -LiteralPath $path -Recurse -Force
        }
    }
}
