# Tests for the updater logic. Builds its own zips and answers, works only in a fresh temp folder.
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Update.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"
$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
function Get-Failure([scriptblock]$Do) { try { [void](& $Do); '' } catch { $_.Exception.Message } }
Add-Type -AssemblyName System.IO.Compression
function New-Zip([string]$Path, $Entries) {
    $file = [IO.File]::Create($Path)
    $zip = New-Object IO.Compression.ZipArchive($file, [IO.Compression.ZipArchiveMode]::Create)
    foreach ($name in $Entries.Keys) { $w = New-Object IO.StreamWriter($zip.CreateEntry($name).Open()); $w.Write([string]$Entries[$name]); $w.Dispose() }
    $zip.Dispose(); $file.Dispose()
}
function Get-Rel([string]$Zip, [string]$Tag = 'v9.1') {
    [pscustomobject]@{ Tag=$Tag; Version=[version]$Tag.Substring(1); Url=''; Sha256=(Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash.ToLowerInvariant(); Size=(Get-Item -LiteralPath $Zip).Length }
}
function Get-Json([hashtable]$Change = @{}) {
    $v = @{ Tag='v9.1'; Name='RoboPaste-v9.1.zip'; Url='https://github.com/pupontech/RoboPaste/releases/download/v9.1/RoboPaste-v9.1.zip'; Digest=('sha256:' + ('ab' * 32)); Size=1234 }
    foreach ($k in $Change.Keys) { $v[$k] = $Change[$k] }
    ConvertTo-Json -Depth 4 @{ tag_name=$v.Tag; assets=@(@{ name=$v.Name; browser_download_url=$v.Url; digest=$v.Digest; size=$v.Size }) }
}
function Wait-Job1($Job) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not ($r = Receive-UpdateJob $Job)) { if ($clock.Elapsed.TotalSeconds -gt 30) { throw 'The job did not finish in 30 seconds' }; Start-Sleep -Milliseconds 20 }
    $r
}
function Get-FreePort { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p }
# Answers one request of a background job with the given status and bytes.
function Invoke-Served([string]$Kind, $Release, [string]$Folder, [int]$Status, [byte[]]$Body) {
    $port = Get-FreePort; $web = New-Object Net.HttpListener; $web.Prefixes.Add("http://localhost:$port/"); $web.Start()
    try {
        $url = "http://localhost:$port/x"
        if ($Release) { $Release.Url = $url }
        $next = $web.BeginGetContext($null, $null)
        $job = Start-UpdateJob $Kind $Release $Folder -Api $url
        if (-not $next.AsyncWaitHandle.WaitOne(20000)) { throw 'No request arrived' }
        $c = $web.EndGetContext($next)
        $script:agent = $c.Request.UserAgent
        $c.Response.StatusCode = $Status; $c.Response.ContentLength64 = $Body.Length
        $c.Response.OutputStream.Write($Body, 0, $Body.Length); $c.Response.Close()
        Wait-Job1 $job
    } finally { $web.Close() }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('RoboPasteUpdate-' + [guid]::NewGuid().ToString('N'))
$culture = [Threading.Thread]::CurrentThread.CurrentCulture
try {
    [void][IO.Directory]::CreateDirectory($work)
    $AppDir = "$work\appdir"

    # --- settings ---
    $s = Get-UpdateSettings
    Assert 'no file gives the defaults' ($s.Check -eq $true -and $s.LastCheck -ceq '' -and $s.Latest -ceq '')
    Save-UpdateSettings $s
    Assert 'saving does not create the app folder' (-not [IO.Directory]::Exists($AppDir))
    [void][IO.Directory]::CreateDirectory($AppDir)
    $s.Check = $false; $s.LastCheck = '2026-01-02T03:04:05.0000000Z'; $s.Latest = 'v0.5'; Save-UpdateSettings $s
    $r = Get-UpdateSettings
    Assert 'settings survive saving' ($r.Check -eq $false -and $r.LastCheck -ceq $s.LastCheck -and $r.Latest -ceq 'v0.5') "$r"
    foreach ($bad in '', '{ not json', '[1,2]', 'null', '"text"', '{"Check":"no","LastCheck":5,"Latest":"<x>"}') {
        [IO.File]::WriteAllText("$AppDir\settings.json", $bad)
        $r = Get-UpdateSettings
        Assert "damaged settings give the defaults: $bad" ($r.Check -eq $true -and $r.LastCheck -ceq '' -and $r.Latest -ceq '') "$r"
    }
    [IO.File]::WriteAllText("$AppDir\settings.json", '{"Check":false}')
    $r = Get-UpdateSettings
    Assert 'a partly filled file keeps what it has' ($r.Check -eq $false -and $r.Latest -ceq '')
    [IO.File]::Delete("$AppDir\settings.json"); [void][IO.Directory]::CreateDirectory("$AppDir\settings.json")
    Assert 'a save that cannot work is silent' ((Get-Failure { Save-UpdateSettings $r }) -eq '')

    # --- due ---
    $now = New-Object datetime(2026, 3, 20, 12, 0, 0, [DateTimeKind]::Utc)
    foreach ($name in 'en-US', 'he-IL', 'de-DE') {
        [Threading.Thread]::CurrentThread.CurrentCulture = New-Object Globalization.CultureInfo($name)
        $wrong = @(foreach ($c in @(
            @($true, '', $true), @($true, 'garbage', $true), @($true, $now.AddDays(-7).ToString('o'), $true), @($true, $now.AddDays(-6.9).ToString('o'), $false),
            @($true, $now.ToString('o'), $false), @($true, $now.AddMinutes(5).ToString('o'), $true), @($true, '2026-03-12T12:00:00Z', $true), @($true, '2026-03-19T12:00:00Z', $false), @($false, '', $false))) {
            if ((Test-UpdateDue ([pscustomobject]@{ Check=$c[0]; LastCheck=$c[1] }) $now) -ne $c[2]) { "$($c[0]) $($c[1])" }
        })
        Assert "due dates are right under $name" ($wrong.Count -eq 0) ($wrong -join '; ')
        Assert "local time counts the same under $name" (-not (Test-UpdateDue ([pscustomobject]@{ Check=$true; LastCheck=$now.ToString('o') }) $now.ToLocalTime()))
    }
    [Threading.Thread]::CurrentThread.CurrentCulture = $culture

    # --- the release answer ---
    $r = ConvertFrom-Release (Get-Json)
    Assert 'a good release is read' ($r.Tag -ceq 'v9.1' -and $r.Version -eq [version]'9.1' -and $r.Sha256 -ceq ('ab' * 32) -and $r.Size -eq 1234 -and $r.Url -like 'https://github.com/*')
    $bad = @{
        'tag with three parts' = @{ Tag='v9.1.2' }; 'tag without v' = @{ Tag='9.1' }; 'tag with a newline' = @{ Tag="v9.1`n" }
        'other asset name' = @{ Name='RoboPaste.zip' }; 'other host' = @{ Url='https://example.com/RoboPaste-v9.1.zip' }
        'look-alike host' = @{ Url='https://github.com.example.com/pupontech/RoboPaste/releases/download/v9.1/RoboPaste-v9.1.zip' }
        'other repository' = @{ Url='https://github.com/someone/RoboPaste/releases/download/v9.1/RoboPaste-v9.1.zip' }
        'dots in the address' = @{ Url='https://github.com/pupontech/RoboPaste/releases/download/v9.1/../../../../../x/RoboPaste-v9.1.zip' }
        'http address' = @{ Url='http://github.com/pupontech/RoboPaste/releases/download/v9.1/RoboPaste-v9.1.zip' }
        'no digest' = @{ Digest=$null }; 'short digest' = @{ Digest='sha256:abcd' }; 'other digest kind' = @{ Digest=('md5:' + ('ab' * 16)) }
        'no size' = @{ Size=0 }; 'huge size' = @{ Size=999999999 } }
    foreach ($k in $bad.Keys) { $why = Get-Failure { ConvertFrom-Release (Get-Json $bad[$k]) }; Assert "refused: $k" ($why -ne '' -and $why.Length -lt 100) $why }
    foreach ($t in 'not json', '{}', '') { Assert "refused: answer '$t'" ((Get-Failure { ConvertFrom-Release $t }) -ne '') }

    $ScriptVersion = 'v0.9'
    Assert 'v0.10 is newer than v0.9' (Test-Newer 'v0.10')
    Assert 'same, older and odd tags are not newer' (-not (Test-Newer 'v0.9') -and -not (Test-Newer 'v0.8') -and -not (Test-Newer '') -and -not (Test-Newer 'latest'))

    # --- the zip ---
    $want = 'RoboPaste/Tool files/RoboPaste.v9.1.ps1'
    $script = "`$ScriptVersion = 'v9.1'`r`n'hello'`r`n"
    $zip = "$work\good.zip"; $out = "$work\out"
    New-Zip $zip @{ 'RoboPaste/README.md'='x'; $want=$script; '../evil.ps1'='x'; 'RoboPaste/Tool files/../../evil2.ps1'='x' }
    $file = Expand-Update $zip (Get-Rel $zip) $out
    Assert 'a good zip gives the script' ($file -ceq "$out\RoboPaste.v9.1.ps1" -and [IO.File]::ReadAllText($file) -ceq $script) $file
    Assert 'nothing else is unpacked, ../ names included' (@(Get-ChildItem $work -Recurse -File -Filter *.ps1).Count -eq 1)
    Remove-Item -LiteralPath $out -Recurse -Force
    function Test-Refused([string]$Name, $Rel, [string]$Zip, [string]$Like) {
        $why = Get-Failure { Expand-Update $Zip $Rel $out }
        Assert "refused: $Name" ($why -like $Like -and @(Get-ChildItem $out -ErrorAction SilentlyContinue).Count -eq 0) $why
    }
    $rel = Get-Rel $zip; $rel.Sha256 = 'ab' * 32; Test-Refused 'wrong hash' $rel $zip '*checksum*'
    $rel = Get-Rel $zip; $rel.Size++; Test-Refused 'wrong size' $rel $zip '*size*'
    $cases = @(
        @('wrong version inside', @{ $want="`$ScriptVersion = 'v9.0'" }, '*not the version*'),
        @('missing entry', @{ 'RoboPaste/README.md'='x' }, '*does not contain*'),
        @('only a ../ entry', @{ '../RoboPaste.v9.1.ps1'=$script }, '*does not contain*'),
        @('broken script', @{ $want="`$ScriptVersion = 'v9.1'`r`nif (" }, '*damaged*'),
        @('script over 5 MB', @{ $want=($script + '#' * 5MB) }, '*too large*'))
    foreach ($c in $cases) { $z = "$work\case.zip"; New-Zip $z $c[1]; Test-Refused $c[0] (Get-Rel $z) $z $c[2] }
    [IO.File]::WriteAllText("$work\text.zip", 'this is no zip'); Test-Refused 'not a zip' (Get-Rel "$work\text.zip") "$work\text.zip" '*zip*'

    # --- background jobs, against a local web server ---
    $utf8 = [Text.Encoding]::UTF8
    $r = Invoke-Served 'check' $null '' 200 $utf8.GetBytes((Get-Json))
    Assert 'check job returns the release' ($r.Ok -and $r.Release.Tag -ceq 'v9.1' -and $r.Release.Version -eq [version]'9.1') $r.Error
    Assert 'the request says only RoboPaste' ($agent -ceq 'RoboPaste') $agent
    $r = Invoke-Served 'check' $null '' 200 $utf8.GetBytes('<html>')
    Assert 'an unreadable answer is reported' (-not $r.Ok -and $r.Error -like '*could not be read*') $r.Error
    foreach ($c in @(@(403, '*limiting*'), @(429, '*limiting*'), @(404, '*No published*'), @(500, '*(500)*'))) {
        $r = Invoke-Served 'check' $null '' $c[0] (New-Object byte[] 0)
        Assert "HTTP $($c[0]) gets its own message" (-not $r.Ok -and $r.Error -like $c[1]) $r.Error
    }
    $r = Invoke-Served 'download' (Get-Rel $zip) $out 200 ([IO.File]::ReadAllBytes($zip))
    Assert 'download job returns the script and keeps no zip' ($r.Ok -and $r.Path -ceq "$out\RoboPaste.v9.1.ps1" -and @(Get-ChildItem $out).Count -eq 1) $r.Error
    Remove-Item -LiteralPath $out -Recurse -Force
    $rel = Get-Rel $zip; $rel.Sha256 = 'ab' * 32
    $r = Invoke-Served 'download' $rel $out 200 ([IO.File]::ReadAllBytes($zip))
    Assert 'a tampered download leaves nothing' (-not $r.Ok -and $r.Error -like '*checksum*' -and @(Get-ChildItem $out).Count -eq 0) $r.Error
    $rel = Get-Rel $zip; $rel.Size = 10
    $r = Invoke-Served 'download' $rel $out 200 ([IO.File]::ReadAllBytes($zip))
    Assert 'a download that is too long is cut off' (-not $r.Ok -and $r.Error -like '*larger*' -and @(Get-ChildItem $out).Count -eq 0) $r.Error

    $job = Start-UpdateJob 'check' -Api "http://127.0.0.1:$(Get-FreePort)/x"
    $r = Wait-Job1 $job
    Assert 'nobody listening reads as offline' (-not $r.Ok -and $r.Error -like '*could not be reached*') $r.Error
    Assert 'asking again gives the same result' ((Receive-UpdateJob $job).Error -ceq $r.Error)

    # A server that accepts and never answers.
    $mute = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $mute.Start()
    try {
        $api = "http://127.0.0.1:$($mute.LocalEndpoint.Port)/x"
        $job = Start-UpdateJob 'check' -Api $api
        Assert 'a running job returns nothing' ($null -eq (Receive-UpdateJob $job))
        $clock = [Diagnostics.Stopwatch]::StartNew(); Stop-UpdateJob $job
        Assert 'stopping does not block' ($clock.Elapsed.TotalSeconds -lt 1) "$($clock.Elapsed.TotalSeconds) s"
        Assert 'a stopped job says so' ((Receive-UpdateJob $job).Error -like '*stopped*')
        $job = Start-UpdateJob 'check' -Api $api; $job.Limit = 0
        Assert 'a job over its time limit is given up' ((Receive-UpdateJob $job).Error -like '*too long*')
    } finally { $mute.Stop() }

    # --- the real GitHub ---
    $r = Wait-Job1 (Start-UpdateJob 'check')
    if (-not $r.Ok -and $r.Error -match 'could not be reached|too long|limiting') { "SKIP  live check: $($r.Error)" }
    else {
        Assert 'live: the latest release is accepted' ($r.Ok -and $r.Release.Tag -match '^v\d+\.\d+$') $r.Error
        if ($r.Ok) {
            $d = Wait-Job1 (Start-UpdateJob 'download' $r.Release "$work\live")
            Assert "live: $($r.Release.Tag) downloads and passes every check" ($d.Ok -and [IO.File]::Exists($d.Path)) $d.Error
        }
    }
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture = $culture
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
