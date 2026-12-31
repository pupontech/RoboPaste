# Tests for Ctrl+V in File Explorer: the settings, the sign-in entry, and the real helper with a real Explorer window.
# Uses test names only; the real RoboPaste is not touched. An Explorer window opens and Ctrl+V is pressed in it, so leave the
# keyboard and mouse alone while this runs (under a minute). The clipboard is put back at the end (text or files).
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File tests\Paste.Tests.ps1 [-NoKeys]
# -NoKeys: only what needs no window and no keyboard.
param([switch]$NoKeys)
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { 'FAIL  start with -STA (the clipboard needs it)'; exit 1 }
$realRunning = $false
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"
$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
$realRunning = [RoboPaste.Paste]::Tell((Get-WatchName), 0)
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$work = Join-Path ([IO.Path]::GetTempPath()) "RoboPasteKeys-$id"; $user = [Microsoft.Win32.Registry]::CurrentUser
$AppDir = "$work\appdir"; $StartMenuDir = "$work\programs"; $UninstallKey = "Software\RoboPasteTest-$id"; $RunKey = "Software\RoboPasteTest-$id-run"
$MenuKeys = @($MenuKeys | ForEach-Object { $_ -replace 'RIT\.RoboPaste$', "RIT.RoboPasteTest-$id" })
$oldApp = $env:ROBOPASTE_APPDIR; $env:ROBOPASTE_APPDIR = $AppDir; $target = "$AppDir\RoboPaste.ps1"
function Get-Run { $k = $user.OpenSubKey($RunKey); if ($k) { "$($k.GetValue('RoboPaste'))"; $k.Close() } else { '' } }
function Wait-For([scriptblock]$What, [double]$Seconds = 10) { $c = [Diagnostics.Stopwatch]::StartNew(); while ($c.Elapsed.TotalSeconds -lt $Seconds) { if (& $What) { return $true }; Start-Sleep -Milliseconds 25 }; $false }
function Test-Helper { [RoboPaste.Paste]::Tell((Get-WatchName), 0) }
function Get-Ours { @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' or Name='conhost.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($AppDir, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }

Add-Type -AssemblyName System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class Keys {
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint MapVirtualKeyW(uint code, uint kind);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr w, int id, uint mod, uint key);
  [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr w, int id);
  // Only while that window is in front: a key must never end up in somebody's work.
  public static bool Press(IntPtr top, byte with, byte key) {
    if (GetForegroundWindow() != top) return false;
    byte a = (byte)MapVirtualKeyW(with, 0), b = (byte)MapVirtualKeyW(key, 0);     // without the scan code Explorer ignores Ctrl+L and Ctrl+T
    keybd_event(with, a, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(20); keybd_event(key, b, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(20);
    keybd_event(key, b, 2, UIntPtr.Zero); keybd_event(with, a, 2, UIntPtr.Zero); return true;
  }
  // Windows lets a program change the window in front only when the last key was its own. 0xE8 is assigned to nothing.
  public static void Nudge() { keybd_event(0xE8, 0, 0, UIntPtr.Zero); keybd_event(0xE8, 0, 2, UIntPtr.Zero); }
  // Two programs cannot have the same hotkey, so if this works nobody has it.
  public static bool Free() { if (!RegisterHotKey(IntPtr.Zero, 77, 0x4002, 0x56)) return false; UnregisterHotKey(IntPtr.Zero, 77); return true; }
}
'@
function Use-Clipboard([scriptblock]$Action) { for ($n = 1; ; $n++) { try { return (& $Action) } catch { if ($n -ge 30) { throw }; Start-Sleep -Milliseconds 100 } } }
function Set-ClipFiles([string[]]$Paths, [int]$Effect = 5) {
    $d = New-Object Windows.Forms.DataObject; $d.SetData('FileDrop', $Paths); $d.SetData('Preferred DropEffect', (New-Object IO.MemoryStream (, [BitConverter]::GetBytes($Effect))))
    Use-Clipboard { [Windows.Forms.Clipboard]::SetDataObject($d, $true) }
}
function New-Folder([string]$Path) { [void][IO.Directory]::CreateDirectory($Path); $Path }
function Get-Window([string]$Path) { foreach ($x in @((New-Object -ComObject Shell.Application).Windows())) { try { if ("$($x.Document.Folder.Self.Path)" -ieq $Path) { return $x } } catch { } } }
function Set-Front {
    # Explorer in front, with the keyboard in its list of files.
    for ($n = 0; $n -lt 10 -and [RoboPaste.Native]::GetForegroundWindow() -ne $top; $n++) { [Keys]::Nudge(); [RoboPaste.Native]::TakeFront($top, [RoboPaste.Native]::GetForegroundWindow()); [void](Wait-For { [RoboPaste.Native]::GetForegroundWindow() -eq $top } 0.3) }
    if ([RoboPaste.Native]::GetForegroundWindow() -ne $top) { throw 'The Explorer window did not come to the front (is somebody using the PC?)' }
    $window.Document.SelectItem($window.Document.Folder.Self, 0) 2>$null
    if (-not (Wait-For { [RoboPaste.Paste]::View($top) -ne [IntPtr]::Zero } 3)) { $list = [Windows.Automation.AutomationElement]::FromHandle($top).FindFirst('Descendants', (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ClassNameProperty, 'UIItemsView'))); if ($list) { $list.SetFocus() }; if (-not (Wait-For { [RoboPaste.Paste]::View($top) -ne [IntPtr]::Zero } 3)) { throw 'The list of files did not get the keyboard' } }
}
function Get-Box {
    # The question, when it is on the screen.
    $c = New-Object Windows.Automation.AndCondition (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$helper)), (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::IsOffscreenProperty, $false))
    foreach ($candidate in [Windows.Automation.AutomationElement]::RootElement.FindAll('Children', $c)) {
        if (Find-In $candidate 'Windows copy') { return $candidate }
    }
}
function Find-In($Box, [string]$Name) { $Box.FindFirst('Descendants', (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::NameProperty, $Name))) }
function Push-Paste { Set-Front; if (-not (Wait-For { -not [Keys]::Free() } 3)) { throw 'The helper did not take Ctrl+V' }; if (-not [Keys]::Press($top, 0x11, 0x56)) { throw 'Another window came to the front, so no key was pressed' } }
function Push-Button([string]$Name) { $b = (Get-Box).FindFirst('Descendants', (New-Object Windows.Automation.AndCondition (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::NameProperty, $Name)), (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Button)))); $b.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }

$clipText = $null; $clipFiles = $null; $clipEffect = 5; $touched = $false; $window = $null
try {
    # --- settings and sign-in entry ---
    $s = Get-PasteSettings
    Assert 'settings: off, asking, when nothing was chosen' (-not $s.On -and $s.Ask -and $s.Choice -eq 'robopaste')
    Install-Menu
    Assert 'install: Ctrl+V stays off, no sign-in entry, no helper' (-not (Get-Run) -and -not (Test-Helper))
    $s.Ask = $false; $s.Choice = 'windows'; Save-PasteSettings $s; $r = Get-PasteSettings
    Assert 'settings: are kept' (-not $r.On -and -not $r.Ask -and $r.Choice -eq 'windows')
    [IO.File]::WriteAllText("$AppDir\paste.json", '{"On":"yes","Ask":0,"Choice":"format c:"}'); $r = Get-PasteSettings
    Assert 'settings: nonsense counts as not chosen' (-not $r.On -and $r.Ask -and $r.Choice -eq 'robopaste')
    [IO.File]::WriteAllText("$AppDir\paste.json", 'not json'); Assert 'settings: a damaged file counts as not chosen' (-not (Get-PasteSettings).On)
    Assert 'own folder: is recognised, a subfolder is not' ((Test-OwnFolder @('C:\a\b.txt') 'c:\A') -and (Test-OwnFolder @('D:\b.txt') 'D:\') -and -not (Test-OwnFolder @('C:\a\b.txt') 'C:\a\c') -and -not (Test-OwnFolder @('C:\a\b.txt') 'C:\'))
    $k = $user.CreateSubKey($RunKey); $k.SetValue('RoboPaste', '"C:\other\RoboPaste.ps1" -Watch'); $k.Close(); Set-PasteWatch $false
    Assert 'switching off leaves an entry of another copy alone' ((Get-Run) -like '*C:\other*')

    $r = Get-PasteSettings; $r.On = $true; $r.Ask = $true; Save-PasteSettings $r; Set-PasteWatch $true
    Assert 'on: starts at sign-in, with the installed copy' ((Get-Run) -ceq "`"$env:SystemRoot\System32\conhost.exe`" --headless `"$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`" -Watch") (Get-Run)
    Assert 'on: the helper runs' (Wait-For { Test-Helper } 20)
    $first = @(Get-Ours | Where-Object Name -eq 'powershell.exe' | ForEach-Object ProcessId)
    Install-Menu
    Assert 'an update starts the helper again, and one is left' (Wait-For { $now = @(Get-Ours | Where-Object Name -eq 'powershell.exe' | ForEach-Object ProcessId); $now.Count -eq 1 -and $now[0] -notin $first -and (Test-Helper) } 20) "$($first -join ',') -> $((Get-Ours | ForEach-Object ProcessId) -join ',')"

    if ($NoKeys) { 'SKIP  the keyboard tests (-NoKeys)' }
    elseif ($realRunning) { 'SKIP  the keyboard tests: the installed RoboPaste already has Ctrl+V. Switch that off in RoboPaste first.' }
    else {
        $helper = @(Get-Ours | Where-Object Name -eq 'powershell.exe')[0].ProcessId; if (-not $helper) { throw "no helper" }
        "INFO  the helper uses $([int]((Get-Process -Id $helper).PrivateMemorySize64 / 1MB)) MB"
        $old = Use-Clipboard { [Windows.Forms.Clipboard]::GetDataObject() }
        if ($old) { if ($old.GetDataPresent('FileDrop')) { $clipFiles = @($old.GetData('FileDrop')); $e = $old.GetData('Preferred DropEffect'); if ($e -is [IO.Stream]) { $clipEffect = $e.ReadByte() } } elseif ($old.GetDataPresent('UnicodeText')) { $clipText = [string]$old.GetData('UnicodeText') } }
        $touched = $true
        $from = New-Folder "$work\from"; [IO.File]::WriteAllText("$from\one.txt", 'one'); [IO.File]::WriteAllText("$(New-Folder "$from\set")\two.txt", 'two')
        $dest = New-Folder "$work\100% R&D (it's)"
        Use-Clipboard { [Windows.Forms.Clipboard]::SetText('some text') }
        Start-Process explorer.exe "`"$dest`""
        if (-not (Wait-For { $script:window = Get-Window $dest; $script:window } 15)) { throw 'Explorer did not open the test folder' }
        $top = [IntPtr]$window.HWND; Start-Sleep -Milliseconds 500; Set-Front; Start-Sleep -Milliseconds 300
        Assert 'text on the clipboard: Ctrl+V is not taken' ([Keys]::Free())
        Set-ClipFiles "$from\one.txt", "$from\set"
        Assert 'files on the clipboard, Explorer in front: Ctrl+V is taken' (Wait-For { -not [Keys]::Free() } 3)
        Assert 'the folder in front is found' ((Get-ViewFolder $top ([RoboPaste.Paste]::View($top))) -ieq $dest) (Get-ViewFolder $top ([RoboPaste.Paste]::View($top)))

        $clock = [Diagnostics.Stopwatch]::StartNew(); Push-Paste; $clock.Restart()
        $ok = Wait-For { [RoboPaste.Native]::GetForegroundWindow() -ne $top } 5; $ms = $clock.ElapsedMilliseconds; $box = Get-Box
        Assert 'Ctrl+V: the question comes' ($ok -and $box -and (Find-In $box 'Copy 2 items here') -and (Find-In $box $dest)); "INFO  after $ms ms"
        Assert 'the question is in front, so Ctrl+V is free for other programs' (Wait-For { [Keys]::Free() } 2)
        Assert 'nothing was pasted yet' (@(Get-ChildItem -LiteralPath $dest).Count -eq 0)
        Push-Button 'Windows copy'
        Assert 'Windows copy: Windows pastes' (Wait-For { (Test-Path -LiteralPath "$dest\one.txt") -and (Test-Path -LiteralPath "$dest\set\two.txt") } 10)
        Assert 'Windows copy: asked once, no second question, no RoboPaste window' (-not (Wait-For { Get-Box } 1) -and @(Get-Ours | Where-Object { $_.CommandLine -like '* -Dest *' }).Count -eq 0)

        Get-ChildItem -LiteralPath $dest | Remove-Item -Recurse -Force
        Push-Paste; [void](Wait-For { Get-Box } 5); $front = [RoboPaste.Native]::GetForegroundWindow()
        if ($front -eq $top) { throw 'The question is not in front' }; [void][Keys]::Press($front, 0xE8, 0x1B)
        Assert 'Esc: the question goes away and nothing is pasted' ((Wait-For { -not (Get-Box) } 3) -and -not (Wait-For { @(Get-ChildItem -LiteralPath $dest).Count } 1))
        Push-Paste; [void](Wait-For { Get-Box } 5); $box = Get-Box
        (Find-In $box "Remember my choice and don't ask again").GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle(); Push-Button 'RoboPaste'
        Assert 'RoboPaste: it copies' (Wait-For { (Test-Path -LiteralPath "$dest\one.txt") -and (Test-Path -LiteralPath "$dest\set\two.txt") } 20)
        $r = Get-PasteSettings; Assert 'remember: is kept' ($r.On -and -not $r.Ask -and $r.Choice -eq 'robopaste')
        function Close-Robo {
            $owner = New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$helper)
            foreach ($candidate in [Windows.Automation.AutomationElement]::RootElement.FindAll('Children', $owner)) {
                if ($candidate.Current.Name -eq 'Copy finished - RoboPaste') {
                    $candidate.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
                }
            }
            foreach ($x in @(Get-Ours | Where-Object { $_.CommandLine -like '* -Dest *' })) { Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue }
        }
        Start-Sleep -Milliseconds 500; Close-Robo; Get-ChildItem -LiteralPath $dest | Remove-Item -Recurse -Force
        Push-Paste
        Assert 'remembered: RoboPaste copies without a question' ((Wait-For { Test-Path -LiteralPath "$dest\set\two.txt" } 20) -and -not (Get-Box))
        Start-Sleep -Milliseconds 500; Close-Robo

        $window.Document.Folder.ParseName('one.txt').InvokeVerb('copy'); Start-Sleep -Milliseconds 300; Push-Paste     # Explorer's own copy: with only a list of files Windows does not make a second one
        Assert 'pasted where it came from: left to Windows, which makes a copy' (Wait-For { @(Get-ChildItem -LiteralPath $dest -Filter 'one*.txt').Count -eq 2 } 10) "$(Get-ChildItem -LiteralPath $dest)"

        # Windows 11: a second tab in the same window.
        $have = @((New-Object -ComObject Shell.Application).Windows()).Count; Set-Front; [void][Keys]::Press($top, 0x11, 0x54)
        if (Wait-For { @((New-Object -ComObject Shell.Application).Windows()).Count -gt $have } 4) {
            $tab = @((New-Object -ComObject Shell.Application).Windows()) | Where-Object { [IntPtr]$_.HWND -eq $top -and "$($_.Document.Folder.Self.Path)" -ine $dest } | Select-Object -First 1
            $tab.Navigate($from); [void](Wait-For { Get-Window $from } 5); [void](Wait-For { [RoboPaste.Paste]::View($top) -ne [IntPtr]::Zero } 3)
            $seen = Get-ViewFolder $top ([RoboPaste.Paste]::View($top)); Assert 'two tabs: the folder of the tab in front is used' ($seen -ieq $from) $seen
            $tab.Quit(); [void](Wait-For { -not (Get-Window $from) } 5)
        } else { 'SKIP  no tabs in this version of File Explorer' }

        $r.Ask = $false; $r.Choice = 'windows'; Save-PasteSettings $r
        Set-Front; Assert 'Windows remembered: Ctrl+V is never taken' ((Wait-For { [Keys]::Free() } 3) -and [Keys]::Free())
        $r.Ask = $true; Save-PasteSettings $r; Set-ClipFiles "$from\one.txt"; Set-Front; [void](Wait-For { -not [Keys]::Free() } 3)
        [void][Keys]::Press($top, 0x11, 0x4C); $left = Wait-For { [RoboPaste.Paste]::View($top) -eq [IntPtr]::Zero } 3      # Ctrl+L: the address bar
        [void][Keys]::Press($top, 0x11, 0x56)
        Assert 'in the address bar: no question' ($left -and -not (Wait-For { Get-Box } 1))
    }

    $r = Get-PasteSettings; $r.On = $false; Save-PasteSettings $r; Set-PasteWatch $false
    Assert 'off: the helper ends, and does not come back at sign-in' ((Wait-For { @(Get-Ours).Count -eq 0 } 10) -and -not (Get-Run))
    $r.On = $true; Save-PasteSettings $r; Set-PasteWatch $true; [void](Wait-For { Test-Helper } 20)
    Uninstall-Menu
    Assert 'uninstall: helper, sign-in entry and settings are gone' ((Wait-For { @(Get-Ours).Count -eq 0 } 10) -and -not (Get-Run) -and -not (Test-Path -LiteralPath "$AppDir\paste.json"))
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    if ($window) { try { $window.Quit() } catch { } }
    foreach ($p in Get-Ours) { if ($p.ProcessId -ne $PID) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } }
    foreach ($k in @($MenuKeys) + $UninstallKey + $RunKey) { $user.DeleteSubKeyTree($k, $false) }
    $env:ROBOPASTE_APPDIR = $oldApp
    if ($touched) { try { if ($clipFiles) { Set-ClipFiles $clipFiles $clipEffect } elseif ($clipText) { Use-Clipboard { [Windows.Forms.Clipboard]::SetText($clipText) } } else { Use-Clipboard { [Windows.Forms.Clipboard]::Clear() } } } catch { 'NOTE  the clipboard could not be restored' } }
    Start-Sleep -Milliseconds 300; if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
