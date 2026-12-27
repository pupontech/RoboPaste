# Tests that the right-click entry really works: installs under test names, puts files on the clipboard as Explorer does,
# asks the shell for its own menu of the target and invokes our entry, so Windows fills in %V / %1 and starts the command.
# RoboPaste windows open for a moment. The real RoboPaste entries and folder are not touched. The clipboard is used:
# its text (or file list) is put back at the end, so do not copy anything while this runs (about a minute).
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File tests\RightClick.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { 'FAIL  start with -STA (the clipboard needs it)'; exit 1 }

$id = [guid]::NewGuid().ToString('N').Substring(0, 8); $label = "RoboPaste test $id"
$work = Join-Path ([IO.Path]::GetTempPath()) "RoboPasteClick-$id"
$oldApp = $env:ROBOPASTE_APPDIR
$env:ROBOPASTE_APPDIR = "$work\appdir"     # inherited by what the menu starts, so it never touches the real folder
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"
$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}

$AppDir = "$work\appdir"
$realKeys = @($MenuKeys)
$RunKey = "Software\RoboPasteTest-$id-run"
$MenuKeys = @($MenuKeys | ForEach-Object { $_ -replace 'RIT\.RoboPaste$', "RIT.RoboPasteTest-$id" })
if (@($MenuKeys | Where-Object { $_ -notlike "*RIT.RoboPasteTest-$id" }).Count) { 'FAIL  test names were not set'; exit 1 }
if (Get-Variable StartMenuDir -ErrorAction SilentlyContinue) { $StartMenuDir = "$work\startmenu"; [void][IO.Directory]::CreateDirectory($StartMenuDir) }
$testUninstall = $null
if (Get-Variable UninstallKey -ErrorAction SilentlyContinue) {
    $testUninstall = "$UninstallKey" -replace '[^\\]+$', "RIT.RoboPasteTest-$id"
    if ($testUninstall -notlike "*\RIT.RoboPasteTest-$id") { 'FAIL  test uninstall key was not set'; exit 1 }
    $UninstallKey = $testUninstall
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class RightClick {
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E6-0000-0000-C000-000000000046")] interface IFolder {
    void Parse(IntPtr h, IntPtr b, [MarshalAs(UnmanagedType.LPWStr)] string n, IntPtr e, out IntPtr p, IntPtr a);
    void EnumObjects(IntPtr h, int f, out IntPtr e);
    void BindToObject(IntPtr p, IntPtr b, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
    void BindToStorage(IntPtr p, IntPtr b, ref Guid r, out IntPtr o);
    [PreserveSig] int CompareIDs(IntPtr l, IntPtr a, IntPtr b);
    void CreateViewObject(IntPtr h, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
    void GetAttributesOf(uint n, IntPtr p, ref uint f);
    void GetUIObjectOf(IntPtr h, uint n, [MarshalAs(UnmanagedType.LPArray)] IntPtr[] p, ref Guid r, IntPtr x, [MarshalAs(UnmanagedType.Interface)] out object o);
  }
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E4-0000-0000-C000-000000000046")] interface IMenu {
    [PreserveSig] int QueryContextMenu(IntPtr m, uint i, uint first, uint last, uint flags);
    [PreserveSig] int InvokeCommand(ref Info i);
  }
  [StructLayout(LayoutKind.Sequential)] struct Info {   // CMINVOKECOMMANDINFOEX
    public int cbSize; public uint fMask; public IntPtr hwnd, lpVerb;
    [MarshalAs(UnmanagedType.LPStr)] public string lpParameters, lpDirectory;
    public int nShow, dwHotKey; public IntPtr hIcon;
    [MarshalAs(UnmanagedType.LPStr)] public string lpTitle;
    public IntPtr lpVerbW;
    [MarshalAs(UnmanagedType.LPWStr)] public string lpParametersW, lpDirectoryW, lpTitleW;
    public int x, y;
  }
  [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)] static extern void SHParseDisplayName(string n, IntPtr b, out IntPtr p, uint a, out uint o);
  [DllImport("shell32.dll", PreserveSig = false)] static extern void SHBindToObject(IntPtr f, IntPtr p, IntPtr b, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
  [DllImport("shell32.dll", PreserveSig = false)] static extern void SHBindToParent(IntPtr p, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o, out IntPtr child);
  [DllImport("user32.dll")] static extern IntPtr CreatePopupMenu();
  [DllImport("user32.dll")] static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] static extern uint GetMenuItemID(IntPtr m, int i);
  [DllImport("user32.dll")] static extern bool DestroyMenu(IntPtr m);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetMenuStringW(IntPtr m, uint i, StringBuilder s, int n, uint f);
  // background: the menu for the empty space inside 'path'. Otherwise the menu of 'path' itself (a folder or a drive).
  public static void Invoke(string path, bool background, string label) {
    IntPtr pidl, child; uint x; object folder, menu;
    Guid sf = new Guid("000214E6-0000-0000-C000-000000000046"), cm = new Guid("000214E4-0000-0000-C000-000000000046");
    SHParseDisplayName(path, IntPtr.Zero, out pidl, 0, out x);
    IntPtr m = CreatePopupMenu();
    try {
      if (background) { SHBindToObject(IntPtr.Zero, pidl, IntPtr.Zero, ref sf, out folder); ((IFolder)folder).CreateViewObject(IntPtr.Zero, ref cm, out menu); }
      else { SHBindToParent(pidl, ref sf, out folder, out child); ((IFolder)folder).GetUIObjectOf(IntPtr.Zero, 1, new IntPtr[] { child }, ref cm, IntPtr.Zero, out menu); }
      IMenu c = (IMenu)menu; Marshal.ThrowExceptionForHR(Math.Min(0, c.QueryContextMenu(m, 0, 1, 0x7fff, 0)));
      for (int i = 0; i < GetMenuItemCount(m); i++) {
        StringBuilder s = new StringBuilder(260); GetMenuStringW(m, (uint)i, s, 260, 0x400);
        if (s.ToString() != label) continue;
        Info info = new Info(); info.cbSize = Marshal.SizeOf(typeof(Info));
        info.fMask = 0x4000 | 0x100;   // CMIC_MASK_UNICODE | CMIC_MASK_NOASYNC
        info.lpVerb = info.lpVerbW = (IntPtr)(int)(GetMenuItemID(m, i) - 1); info.nShow = 1;
        info.lpDirectory = info.lpDirectoryW = background ? path : System.IO.Path.GetDirectoryName(path);
        Marshal.ThrowExceptionForHR(c.InvokeCommand(ref info)); return;
      }
      throw new InvalidOperationException("the entry is not in the menu");
    } finally { DestroyMenu(m); Marshal.FreeCoTaskMem(pidl); }
  }
}
public static class Windows32 {
  delegate bool Each(IntPtr h, IntPtr p);
  [DllImport("user32.dll")] static extern bool EnumWindows(Each f, IntPtr p);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint id);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
  // The visible window of this process whose title ends in "RoboPaste"; its handle and title.
  public static IntPtr Find(int process, out string title) {
    IntPtr found = IntPtr.Zero; string text = "";
    EnumWindows(delegate(IntPtr h, IntPtr p) {
      uint id; GetWindowThreadProcessId(h, out id);
      if (id != process || !IsWindowVisible(h)) return true;
      StringBuilder s = new StringBuilder(300); GetWindowTextW(h, s, 300);
      if (!s.ToString().EndsWith("RoboPaste")) return true;
      found = h; text = s.ToString(); return false;
    }, IntPtr.Zero);
    title = text; return found;
  }
  [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
  public static void Close(IntPtr h) { PostMessageW(h, 0x10, IntPtr.Zero, IntPtr.Zero); }   // WM_CLOSE
}
'@

function Use-Clipboard([scriptblock]$Action) {
    # Another program can hold the clipboard for a moment.
    for ($n = 1; ; $n++) { try { return (& $Action) } catch { if ($n -ge 30) { throw }; Start-Sleep -Milliseconds 100 } }
}
function Set-ClipFiles([string[]]$Paths, [int]$Effect) {   # as Explorer does: 5 = copy, 2 = cut
    $d = New-Object Windows.Forms.DataObject
    $d.SetData('FileDrop', $Paths)
    $d.SetData('Preferred DropEffect', (New-Object IO.MemoryStream (, [BitConverter]::GetBytes($Effect))))
    Use-Clipboard { [Windows.Forms.Clipboard]::SetDataObject($d, $true) }
}
# Every process started by the test install has the test folder in its command line.
function Get-Ours {
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' or Name='conhost.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($AppDir, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
}
function Stop-Ours { foreach ($p in Get-Ours) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } }
function Wait-Gone([int]$Seconds = 15) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-Ours).Count) { if ($clock.Elapsed.TotalSeconds -gt $Seconds) { return $false }; Start-Sleep -Milliseconds 100 }
    $true
}
function Get-Content64([string]$Root) {
    # relative path -> content, for every file under $Root
    $r = @{}
    if ([IO.Directory]::Exists($Root)) { foreach ($f in [IO.Directory]::GetFiles($Root, '*', 'AllDirectories')) { $r[$f.Substring($Root.TrimEnd('\').Length + 1)] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f)) } }
    $r
}
function Get-Difference($Want, $Have) {
    @(foreach ($k in $Want.Keys) { if (-not $Have.ContainsKey($k)) { "missing $k" } elseif ($Have[$k] -cne $Want[$k]) { "differs $k" } }
      foreach ($k in $Have.Keys) { if (-not $Want.ContainsKey($k)) { "unexpected $k" } }) -join '; '
}
# One right-click paste. $Target is what is clicked, $Holds the folder where the files then really are.
function Test-Click([string]$Name, [string]$Target, [bool]$Background, [string]$Holds, [switch]$Move) {
    $src = "$work\src\" + [guid]::NewGuid().ToString('N').Substring(0, 8)
    [void][IO.Directory]::CreateDirectory("$src\a folder\inner")
    [IO.File]::WriteAllText("$src\loose file.txt", "loose $([guid]::NewGuid())")
    [IO.File]::WriteAllText("$src\a folder\one.txt", "one $([guid]::NewGuid())")
    [IO.File]::WriteAllText("$src\a folder\inner\two.txt", "two $([guid]::NewGuid())")
    $want = Get-Content64 $src
    Set-ClipFiles @("$src\loose file.txt", "$src\a folder") $(if ($Move) { 2 } else { 5 })
    $serial = [Windows32]::GetClipboardSequenceNumber()
    try { [RightClick]::Invoke($Target, $Background, $label) }
    catch { $script:failed++; "FAIL  $Name  (could not invoke through COM: $($_.Exception.GetBaseException().Message))"; return }

    $verb = if ($Move) { 'Move' } else { 'Copy' }
    $clock = [Diagnostics.Stopwatch]::StartNew(); $window = [IntPtr]::Zero; $title = ''; $seen = @()
    while ($clock.Elapsed.TotalSeconds -lt 90) {      # a busy PC can need half a minute to open a window
        $ours = @(Get-Ours)
        if ($ours.Count) { $seen = $ours } elseif ($seen.Count -or $clock.Elapsed.TotalSeconds -gt 10) { break }
        foreach ($p in @($ours | Where-Object Name -eq 'powershell.exe')) { $window = [Windows32]::Find($p.ProcessId, [ref]$title) }
        if ($title -match '(finished|failed|cancelled|with problems) - RoboPaste$') { break }
        # Back at the start screen means refused: no need to wait any longer.
        if ($window -ne [IntPtr]::Zero -and $title -ceq 'RoboPaste' -and $clock.Elapsed.TotalSeconds -gt 40) { break }
        Start-Sleep -Milliseconds 200
    }
    $says = ''
    if ($window -ne [IntPtr]::Zero -and $title -cnotmatch 'finished - ') {
        try {
            Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
            $says = @([Windows.Automation.AutomationElement]::FromHandle($window).FindAll('Descendants', (New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ControlTypeProperty), ([Windows.Automation.ControlType]::Text))) | ForEach-Object { $_.Current.Name }) -join ' / '
        } catch { $says = "unreadable: $($_.Exception.Message)" }
        $says += $(if ([Windows32]::GetClipboardSequenceNumber() -ne $serial) { ' [the clipboard was changed by another program]' } else { ' [clipboard unchanged]' })
    }
    $state = "$(if ($ours.Count) { 'still running' } else { 'ended' }) after $([int]$clock.Elapsed.TotalSeconds) s"
    $command = "$(@($seen | Where-Object Name -eq 'powershell.exe')[0].CommandLine)" -replace '^.* -Dest ', '-Dest '
    $got = Get-Difference $want (Get-Content64 $Holds)
    Assert "$Name`: window says '$verb finished'" ($title -ceq "$verb finished - RoboPaste") "title '$title', $state, window: $says, started: $(if ($seen.Count) { $command } else { 'nothing' })"
    Assert "$Name`: the files are there, same content" (-not $got) $got
    $left = Get-Content64 $src
    if ($Move) { Assert "$Name`: the originals are gone" ($left.Count -eq 0) ($left.Keys -join ', ') }
    else { Assert "$Name`: the originals are still there" (-not (Get-Difference $want $left)) }
    # Files that are not ours mean something else was on the clipboard: keep the folder, they may have been moved there.
    if ($got -match 'unexpected') { $script:keep = $true }

    if ($window -ne [IntPtr]::Zero) { [Windows32]::Close($window) }
    $closed = Wait-Gone 10
    if (-not $closed) { Stop-Ours; [void](Wait-Gone 5) }
    if ($window -ne [IntPtr]::Zero -and -not $closed) { $script:failed++; "FAIL  $Name`: the window did not close on WM_CLOSE" }
}

$user = [Microsoft.Win32.Registry]::CurrentUser
function Set-Label { foreach ($k in $MenuKeys) { $x = $user.OpenSubKey($k, $true); $x.SetValue('MUIVerb', $label); $x.Close() } }
function Get-Real {
    $v = foreach ($k in $realKeys) { foreach ($s in '', '\command') { $x = $user.OpenSubKey("$k$s"); if ($x) { foreach ($n in $x.GetValueNames()) { "$k$s|$n|$($x.GetValue($n))" }; $x.Close() } } }
    # Not the compiled DLL: the really installed RoboPaste may be used while this runs.
    $f = Join-Path $env:LOCALAPPDATA 'RIT-RoboPaste\RoboPaste.ps1'
    if ([IO.File]::Exists($f)) { $v = @($v) + [IO.File]::GetLastWriteTimeUtc($f).Ticks }
    @($v) -join "`n"
}
function New-Folder([string]$Path) { [void][IO.Directory]::CreateDirectory($Path); $Path }

$clock0 = [Diagnostics.Stopwatch]::StartNew(); $keep = $false; $letter = ''
$realBefore = Get-Real
$clipText = $null; $clipFiles = $null; $clipEffect = $null
$old = Use-Clipboard { [Windows.Forms.Clipboard]::GetDataObject() }
if ($old) {
    if ($old.GetDataPresent('FileDrop')) { $clipFiles = @($old.GetData('FileDrop')); $e = $old.GetData('Preferred DropEffect'); if ($e -is [IO.Stream]) { $clipEffect = $e.ReadByte() } }
    elseif ($old.GetDataPresent('UnicodeText')) { $clipText = [string]$old.GetData('UnicodeText') }
}
try {
    Install-Menu; Set-Label

    # First make sure that what the menu starts gets our environment: without it RoboPaste would use the real folder.
    $probe = New-Folder "$work\probe"
    $k = $user.OpenSubKey($MenuKeys[0] + '\command', $true); $k.SetValue('', "cmd.exe /c set ROBOPASTE_APPDIR>`"$work\env.txt`""); $k.Close()
    [RightClick]::Invoke($probe, $true, $label)
    for ($n = 0; $n -lt 50 -and -not ((Test-Path -LiteralPath "$work\env.txt") -and (Get-Item -LiteralPath "$work\env.txt").Length); $n++) { Start-Sleep -Milliseconds 100 }
    $inherited = "$(Get-Content -LiteralPath "$work\env.txt" -ErrorAction SilentlyContinue)"
    if ($inherited -ne "ROBOPASTE_APPDIR=$AppDir") { throw "What the menu starts does not get the test folder, so nothing was pasted (got '$inherited')" }
    Install-Menu; Set-Label

    $d = New-Folder "$work\empty space"
    Test-Click 'empty space of a folder' $d $true $d
    Assert 'what the menu started used the test folder for its compiled code' (@([IO.Directory]::GetFiles($AppDir, 'RoboPaste.*.dll')).Count -gt 0)
    $d = New-Folder "$work\clicked folder"
    Test-Click 'right-click on a folder' $d $false $d

    $back = New-Folder "$work\drive"
    $taken = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name[0] }) + @(subst.exe | ForEach-Object { $_[0] })
    $free = [char[]]'ZYXUTSRQPONMLKJ' | Where-Object { $taken -notcontains $_ -and -not (Test-Path "HKCU:\Network\$_") } | Select-Object -First 1
    if (-not $free) { throw 'No free drive letter for subst' }
    subst.exe "$free`:" $back; if ($LASTEXITCODE) { throw "subst $free`: failed" }
    $letter = "$free`:"
    Test-Click "drive root ($letter)" "$letter\" $false $back

    $d = New-Folder "$work\cut here"
    Test-Click 'cut, empty space of a folder' $d $true $d -Move

    $hebrew = -join [char[]](0x05E9, 0x05DC, 0x05D5, 0x05DD, 0x20, 0x05E2, 0x05D5, 0x05DC, 0x05DD)
    $names = [ordered]@{ 'spaces' = 'a name with  spaces'; '& and (1)' = 'R&D & more (1)'; '%TEMP%' = '%TEMP%'; '!' = 'wow! !x!'; "'" = "it's Bob's"; 'Hebrew letters' = $hebrew }
    $n = 0
    foreach ($what in $names.Keys) {
        $n++
        $d = New-Folder "$work\bg$n\$($names[$what])"; Test-Click "name with $what, empty space" $d $true $d
        $d = New-Folder "$work\on$n\$($names[$what])"; Test-Click "name with $what, on the folder" $d $false $d
    }
    Assert 'the real RoboPaste entries and script were not touched' ((Get-Real) -ceq $realBefore)
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    Stop-Ours; [void](Wait-Gone 5)
    if ($letter) { subst.exe $letter /d }
    foreach ($k in $MenuKeys) { $user.DeleteSubKeyTree($k, $false) }
    if ($testUninstall) { $user.DeleteSubKeyTree($testUninstall, $false) }
    $env:ROBOPASTE_APPDIR = $oldApp
    try {
        if ($clipFiles) { Set-ClipFiles $clipFiles $(if ($null -ne $clipEffect) { $clipEffect } else { 5 }) }
        elseif ($clipText) { Use-Clipboard { [Windows.Forms.Clipboard]::SetText($clipText) } }
        else { Use-Clipboard { [Windows.Forms.Clipboard]::Clear() } }
    } catch { "NOTE  the clipboard could not be restored: $($_.Exception.Message)" }
    if ($keep) { "NOTE  unexpected files arrived, so this folder was kept: $work" }
    elseif (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
"$([int]$clock0.Elapsed.TotalSeconds) seconds"
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
