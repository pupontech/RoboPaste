<#
RoboPaste - a TeraCopy-style copy window on top of Windows' own robocopy.

  Copy files in Explorer (Ctrl+C), right-click the destination folder, "Paste with Robocopy".
  Started with no arguments it opens the same window with pickers and the right-click menu buttons.

RULES
  - Copies only. Never /MIR, /PURGE, /MOV or /MOVE. The ONE thing it ever deletes: after Cancel, the unfinished
    files this same copy had just created (they already show their full size, so they would look complete).
  - A file that already exists and differs is never overwritten without asking first.
  - Looks: our standard design tokens and styles. Colours only through
    Brush.* tokens, never a literal, so light and dark both work.
  - Pure ASCII, Windows PowerShell 5.1, one UI thread + one timer (scanning runs on a C# thread).
#>
param(
    [string]$Dest,            # destination folder; sources come from the clipboard
    [string]$ListFile,        # sources from a UTF-8 text file, one path per line, instead of the clipboard
    [ValidateSet('ask','overwrite','newer','skip')][string]$OnConflict = 'ask',
    [switch]$Install,
    [switch]$Uninstall,
    [ValidateSet('System','Light','Dark')][string]$Theme = 'System',   # System follows the Windows app setting
    [switch]$LibOnly,         # tests: load the functions, open nothing
    [string]$ResultFile,      # tests: write the outcome as JSON and close
    [string]$ShotFile         # tests: save a picture of the window at the end
)
$ScriptVersion = 'v2026-12-22.6'
$Threads = 8                  # files at once; 1 when either side is a hard drive or a USB stick / SD card
$BigFileAverage = 8MB         # average file size from which unbuffered copying (/J) is used
$AppDir = Join-Path $env:LOCALAPPDATA 'RIT-RoboPaste'
$ScriptPath = $PSCommandPath
$MenuKeys = 'Software\Classes\Directory\Background\shell\RIT.RoboPaste',
            'Software\Classes\Directory\shell\RIT.RoboPaste',
            'Software\Classes\Drive\shell\RIT.RoboPaste'

if (-not ('RoboPaste.Scan' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
namespace RoboPaste {
  // Compares every source file with its place in the destination. Used before copying (what is new, what
  // differs) and again afterwards (did everything arrive).
  public class Scan {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FindData {
      public uint Attr; public uint cL, cH, aL, aH, wL, wH; public uint SizeHigh, SizeLow, Tag, Res1;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string Alt;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr FindFirstFileW(string p, out FindData d);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool FindNextFileW(IntPtr h, out FindData d);
    [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr h);
    static readonly IntPtr Bad = new IntPtr(-1);

    public long Files, Bytes, NewFiles, NewBytes, SameFiles, DiffFiles, DiffBytes, NewerFiles, NewerBytes, Links;
    public volatile bool Done, Cancel;
    public string Fatal;
    public readonly List<string> Missing = new List<string>();
    public readonly List<string> Differs = new List<string>();
    public readonly List<string> Unreadable = new List<string>();
    public readonly List<string> DestUnreadable = new List<string>(); // destination side only: what is there is unknown, not empty
    public readonly HashSet<string> Fresh = new HashSet<string>(StringComparer.OrdinalIgnoreCase);  // was not there before
    public HashSet<string> Before;                                    // set after Cancel: Fresh of the first look
    public readonly List<string> Unfinished = new List<string>();     // in Before, there now, and not equal to the source
    string[] src, dst; bool[] isDir;

    public void Start(string[] s, string[] d, bool[] dir) {
      src = s; dst = d; isDir = dir;
      Thread t = new Thread(Run); t.IsBackground = true; t.Start();
    }
    void Run() {
      try {
        for (int i = 0; i < src.Length && !Cancel; i++) {
          if (isDir[i]) Walk(src[i], dst[i], true, src[i].TrimEnd('\\').Length == 2, false);
          else One(src[i], dst[i]);
        }
      } catch (Exception e) { Fatal = e.Message; }
      Done = true;
    }
    static string Long(string p) {
      if (p.StartsWith(@"\\?\")) return p;
      return p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p;
    }
    static string Join(string a, string b) { return a.EndsWith("\\") ? a + b : a + "\\" + b; }
    static bool IsLink(FindData f) { return (f.Attr & 0x400) != 0 && (f.Tag == 0xA0000003 || f.Tag == 0xA000000C); }
    static long Size(FindData f) { return ((long)f.SizeHigh << 32) | f.SizeLow; }
    static long Time(FindData f) { return ((long)f.wH << 32) | f.wL; }

    static bool List(string dir, List<FindData> all, out int err) {
      FindData f; err = 0;
      IntPtr h = FindFirstFileW(Join(Long(dir), "*"), out f);
      if (h == Bad) { err = Marshal.GetLastWin32Error(); return err == 2; }
      do { if (f.Name != "." && f.Name != "..") all.Add(f); } while (FindNextFileW(h, out f));
      int e = Marshal.GetLastWin32Error(); FindClose(h);
      if (e != 18) { err = e; return false; }
      return true;
    }
    void NoDest(string d, int err) { string x = d + "  (Windows error " + err + ")"; Unreadable.Add(x); DestUnreadable.Add(x); }
    // unknown: a folder above d could not be listed, so nothing under it may be called new.
    void Walk(string s, string d, bool look, bool root, bool unknown) {
      if (Cancel) return;
      List<FindData> a = new List<FindData>(); int err;
      if (!List(s, a, out err)) { Unreadable.Add(s + "  (Windows error " + err + ")"); }
      Dictionary<string, FindData> there = null;
      if (look) {
        List<FindData> b = new List<FindData>();
        if (List(d, b, out err)) {
          there = new Dictionary<string, FindData>(StringComparer.OrdinalIgnoreCase);
          foreach (FindData x in b) there[x.Name] = x;
        } else if (err != 2 && err != 3) { unknown = true; NoDest(d, err); }
      }
      foreach (FindData f in a) {
        if (Cancel) return;
        if (IsLink(f)) { Links++; continue; }
        FindData o = new FindData(); bool has = there != null && there.TryGetValue(f.Name, out o);
        if ((f.Attr & 0x10) != 0) {
          if (root && (f.Name.Equals("System Volume Information", StringComparison.OrdinalIgnoreCase) || f.Name.Equals("$RECYCLE.BIN", StringComparison.OrdinalIgnoreCase))) continue;
          Walk(Join(s, f.Name), Join(d, f.Name), has, false, unknown);
        } else Count(f, has, o, Join(d, f.Name), unknown);
      }
    }
    void One(string s, string d) {
      FindData f, o; IntPtr h = FindFirstFileW(Long(s), out f);
      if (h == Bad) { Unreadable.Add(s + "  (Windows error " + Marshal.GetLastWin32Error() + ")"); return; }
      FindClose(h);
      if (IsLink(f)) { Links++; return; }
      h = FindFirstFileW(Long(d), out o); int err = h == Bad ? Marshal.GetLastWin32Error() : 0;
      bool has = h != Bad, unknown = !has && err != 2 && err != 3;
      if (has) FindClose(h); else if (unknown) NoDest(d, err);
      Count(f, has, o, d, unknown);
    }
    void Count(FindData f, bool has, FindData o, string where, bool unknown) {
      long z = Size(f); Files++; Bytes += z;
      if (unknown) return;                                            // neither new nor existing: never in Fresh
      if (!has) { NewFiles++; NewBytes += z; if (Before == null) Fresh.Add(where); if (Missing.Count < 200) Missing.Add(where); return; }
      // Same rule as robocopy /FFT: equal size, and times within two seconds.
      if ((o.Attr & 0x10) == 0 && Size(o) == z && Math.Abs(Time(f) - Time(o)) <= 20000000) { SameFiles++; return; }
      if (Before != null && (o.Attr & 0x10) == 0 && Before.Contains(where)) Unfinished.Add(where);
      DiffFiles++; DiffBytes += z; if (Differs.Count < 200) Differs.Add(where);
      // Same rule as robocopy /XO /XC /FFT: newer only when more than two seconds newer.
      if (Time(f) - Time(o) > 20000000) { NewerFiles++; NewerBytes += z; }
    }
  }
  // What a folder is stored on: network, ssd, hdd, usb or unknown. Only asks Windows; no admin, reads no data.
  public static class Drive {
    [StructLayout(LayoutKind.Sequential)] struct Query { public int Id, Type, Extra; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr p, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(IntPtr h, uint c, ref Query q, int ql, byte[] o, int ol, out int got, IntPtr v);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumePathNameW(string p, System.Text.StringBuilder b, int n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumeNameForVolumeMountPointW(string p, System.Text.StringBuilder b, int n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern uint GetDriveTypeW(string p);
    static byte[] Ask(IntPtr h, int id, int size) {
      Query q = new Query(); q.Id = id; byte[] o = new byte[size]; int got;
      return DeviceIoControl(h, 0x2D1400, ref q, 12, o, size, out got, IntPtr.Zero) && got >= 9 ? o : null;
    }
    public static string Kind(string path) {
      System.Text.StringBuilder root = new System.Text.StringBuilder(1024), vol = new System.Text.StringBuilder(128);
      if (path.StartsWith(@"\\")) return "network";
      if (!GetVolumePathNameW(path, root, 1024)) return "unknown";
      uint type = GetDriveTypeW(root.ToString());
      if (type == 4) return "network";
      if (!GetVolumeNameForVolumeMountPointW(root.ToString(), vol, 128)) return "unknown";
      IntPtr h = CreateFileW(vol.ToString().TrimEnd('\\'), 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
      if (h == new IntPtr(-1)) return "unknown";
      try {
        byte[] d = Ask(h, 0, 1024), s = Ask(h, 7, 12);
        int bus = d == null ? 0 : BitConverter.ToInt32(d, 28);
        bool usb = bus == 7 || bus == 12 || bus == 13, seekKnown = s != null, seeks = seekKnown && s[8] != 0;
        if (type == 2 || (usb && !seekKnown)) return "usb";      // sticks and cards; a USB SSD says "no seeking" and counts as ssd
        if (!seekKnown) return "unknown";
        return seeks ? "hdd" : "ssd";
      } finally { CloseHandle(h); }
    }
  }
  public static class Native {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool DeleteFileW(string p);
    public static bool DeleteFile(string p) {
      string q = p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p;
      for (int i = 0; i < 10; i++) { if (DeleteFileW(q)) return true; Thread.Sleep(200); }
      return false;
    }
    [StructLayout(LayoutKind.Sequential)] struct Io { public ulong a, b, c, Read, Write, d; }
    [DllImport("kernel32.dll")] static extern bool GetProcessIoCounters(IntPtr h, out Io c);
    [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr h);
    [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint f);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetDiskFreeSpaceExW(string p, out ulong free, out ulong total, out ulong all);
    public static long Written(IntPtr h) { Io c; return GetProcessIoCounters(h, out c) ? (long)c.Write : -1; }
    public static bool Suspend(IntPtr h) { return NtSuspendProcess(h) == 0; }
    public static bool Resume(IntPtr h) { return NtResumeProcess(h) == 0; }
    public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001 : 0x80000000); }
    public static long Free(string p) { ulong f, t, a; return GetDiskFreeSpaceExW(p.EndsWith("\\") ? p : p + "\\", out f, out t, out a) ? (long)f : -1; }
  }
}
'@
}

function Get-NormalPath([string]$Path) {
    # "D:\." and "C:\x\." come from the right-click command; roots keep their backslash.
    $p = $Path.Trim().Trim('"')
    if (-not $p) { return '' }
    $p = [IO.Path]::GetFullPath($p)
    if ($p -match '^[A-Za-z]:\\?$') { return $p.Substring(0,2) + '\' }
    $p.TrimEnd('\')
}

function ConvertTo-Arg([string]$Text) {
    if ($Text -match '^[^\s"]+$' -and -not $Text.EndsWith('\')) { return $Text }
    '"' + ($Text -replace '(\\+)$','$1$1') + '"'
}

function Get-Size([double]$Bytes) {
    if ($Bytes -ge 1e9) { '{0:N2} GB' -f ($Bytes/1e9) } elseif ($Bytes -ge 1e6) { '{0:N1} MB' -f ($Bytes/1e6) } else { '{0:N0} KB' -f [Math]::Ceiling($Bytes/1e3) }
}

function Get-Plan([string[]]$Sources, [string]$Destination) {
    # What would be copied where. Error is filled (and nothing should run) when it cannot be done safely.
    $plan = @{ Error=''; Dest=''; Items=@(); Sources=@() }
    try { $to = Get-NormalPath $Destination } catch { $plan.Error = "That destination is not a usable folder: $Destination"; return $plan }
    if (-not $to -or -not [IO.Directory]::Exists($to)) { $plan.Error = "The destination folder cannot be opened: $Destination"; return $plan }
    $plan.Dest = $to
    $seen = @{}; $items = New-Object Collections.ArrayList
    foreach ($raw in $Sources) {
        if (-not $raw -or -not $raw.Trim()) { continue }
        try { $s = Get-NormalPath $raw } catch { $plan.Error = "Not a usable path: $raw"; return $plan }
        $dir = [IO.Directory]::Exists($s)
        if (-not $dir -and -not [IO.File]::Exists($s)) { $plan.Error = "This is no longer there, or cannot be opened: $s"; return $plan }
        $root = $s -match '^[A-Za-z]:\\$'
        $leaf = if ($root) { 'Drive ' + $s.Substring(0,1) } else { [IO.Path]::GetFileName($s) }
        if (-not $leaf) { $plan.Error = "Open the shared folder and pick what is inside it: $s"; return $plan }
        $target = [IO.Path]::Combine($to, $leaf)
        if ($target -ieq $s) { $plan.Error = "`"$leaf`" is already in this folder. Choose a different destination."; return $plan }
        if ($dir -and ($to.TrimEnd('\') + '\').StartsWith($s.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            $plan.Error = "The destination is inside `"$leaf`", the folder being copied. Choose a folder outside it."; return $plan }
        if ($seen.ContainsKey($leaf.ToLowerInvariant())) { $plan.Error = "Two of the items are both called `"$leaf`" and would overwrite each other. Copy them separately."; return $plan }
        if ($dir -and [IO.File]::Exists($target)) { $plan.Error = "The destination already has a FILE called `"$leaf`", so the folder cannot be copied there."; return $plan }
        if (-not $dir -and [IO.Directory]::Exists($target)) { $plan.Error = "The destination already has a FOLDER called `"$leaf`", so the file cannot be copied there."; return $plan }
        $seen[$leaf.ToLowerInvariant()] = 1
        [void]$items.Add([pscustomobject]@{ Source=$s; Target=$target; IsDir=$dir; Root=$root; Leaf=$leaf })
    }
    if ($items.Count -eq 0) { $plan.Error = 'Nothing to copy. Select files or folders in Explorer, press Ctrl+C, then try again.' }
    $plan.Items = $items.ToArray()
    $plan
}

function Select-Threads([hashtable[]]$Sides) {
    # One file at a time as soon as one side is a drive that slows down when it has to jump around.
    $net = (@($Sides | Where-Object { $_.Kind -eq 'network' }).Count -gt 0)
    $names = @{ hdd='a hard drive'; usb='a USB stick or memory card' }
    foreach ($x in $Sides) { if ($names.ContainsKey($x.Kind)) { return @{ Count=1; Network=$net; Why="One file at a time: $($x.Name) is $($names[$x.Kind])" } } }
    @{ Count=$Threads; Network=$net; Why=if ($net) { "$Threads files at a time (network share)" } else { "$Threads files at a time" } }
}
function Get-Sides($Plan) {
    $roots = @{}
    foreach ($p in @($Plan.Items | ForEach-Object Source) + $Plan.Dest) {
        $root = [IO.Path]::GetPathRoot($p); $where = if ($p -eq $Plan.Dest) { $p } else { [IO.Path]::GetDirectoryName($p) }
        if (-not $where) { $where = $p }
        if (-not $roots.ContainsKey($where)) { $roots[$where] = 1; @{ Name=$root.TrimEnd('\'); Kind=[RoboPaste.Drive]::Kind($where) } }
    }
}

function Get-Jobs($Plan, [string]$Mode, [bool]$Unbuffered, [int]$Count = $Threads, [bool]$Network = $false) {
    # One robocopy command line per folder; loose files are grouped by the folder they are in.
    $retry = if ($Network) { '/R:5 /W:5' } else { '/R:2 /W:2' }
    $sw = "/COPY:DAT /DCOPY:DAT /MT:$Count $retry /FFT /XJ /NP /NDL /NJH /NJS /BYTES /FP"
    if ($Unbuffered -and -not $Network) { $sw += ' /J' }
    if ($Mode -eq 'newer') { $sw += ' /XC /XO' } elseif ($Mode -eq 'skip') { $sw += ' /XC /XN /XO' }
    foreach ($i in @($Plan.Items | Where-Object IsDir)) {
        $extra = ''
        if ($i.Root) { $extra = ' /XD "' + $i.Source + 'System Volume Information" "' + $i.Source + '$RECYCLE.BIN"' }
        (ConvertTo-Arg $i.Source) + ' ' + (ConvertTo-Arg $i.Target) + " /E $sw$extra"
    }
    foreach ($g in @($Plan.Items | Where-Object { -not $_.IsDir } | Group-Object { [IO.Path]::GetDirectoryName($_.Source) })) {
        $head = (ConvertTo-Arg $g.Name) + ' ' + (ConvertTo-Arg $Plan.Dest); $names = ''
        foreach ($i in $g.Group) {
            $q = ' "' + $i.Leaf + '"'
            if ($names.Length + $q.Length -gt 20000) { "$head$names $sw"; $names = '' }
            $names += $q
        }
        "$head$names $sw"
    }
}

function New-Scan($Plan, $Before) {
    $s = New-Object RoboPaste.Scan
    if ($null -ne $Before) { $s.Before = $Before }
    $s.Start([string[]]@($Plan.Items | ForEach-Object Source), [string[]]@($Plan.Items | ForEach-Object Target), [bool[]]@($Plan.Items | ForEach-Object IsDir))
    $s
}

function Clear-RootAttributes($Plan) {
    # A drive's root folder is hidden + system, and robocopy gives "Drive X" the same. Only that one folder is changed.
    foreach ($i in @($Plan.Items | Where-Object Root)) {
        try { if ([IO.Directory]::Exists($i.Target)) { [IO.File]::SetAttributes($i.Target, [Enum]::ToObject([IO.FileAttributes], [int][IO.File]::GetAttributes($i.Target) -band -bnot 6)) } } catch { }
    }
}

function Install-Menu {
    [void][IO.Directory]::CreateDirectory($AppDir)
    $target = Join-Path $AppDir 'RoboPaste.ps1'
    if ($ScriptPath -ine $target) { Copy-Item -LiteralPath $ScriptPath -Destination $target -Force }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    foreach ($k in $MenuKeys) {
        $var = if ($k -like '*Background*') { '%V' } else { '%1' }
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($k)
        $key.SetValue('MUIVerb', 'Paste with Robocopy'); $key.SetValue('MultiSelectModel', 'Single'); $key.SetValue('Position', 'Top'); $key.SetValue('Icon', 'shell32.dll,-16763')
        $cmd = $key.CreateSubKey('command')
        $cmd.SetValue('', "`"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$target`" -Dest `"$var\.`"")
        $cmd.Close(); $key.Close()
    }
}
function Uninstall-Menu {
    foreach ($k in $MenuKeys) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($k, $false) }
    $f = Join-Path $AppDir 'RoboPaste.ps1'
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
}
function Test-Menu { $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($MenuKeys[0] + '\command'); if ($k) { $k.Close(); $true } else { $false } }
function Test-MenuCurrent {
    # The menu runs its own copy of this script. True when that copy is this script, or a newer one (never offer to go back).
    $f = Join-Path $AppDir 'RoboPaste.ps1'
    if ($ScriptPath -ieq $f) { return $true }
    if (-not [IO.File]::Exists($f)) { return $false }
    try { $theirs = [IO.File]::ReadAllText($f).Replace("`r`n","`n"); $mine = [IO.File]::ReadAllText($ScriptPath).Replace("`r`n","`n") } catch { return $false }
    if ([string]::Equals($theirs, $mine, [StringComparison]::Ordinal)) { return $true }
    $v = foreach ($t in $theirs, $mine) { if ($t -match '(?m)^\$ScriptVersion = ''v(\d+)-(\d+)-(\d+)\.(\d+)''') { [version]($Matches[1..4] -join '.') } else { [version]'0.0' } }
    $v[0] -gt $v[1]
}

if ($LibOnly) { return }
if ($Install)   { Install-Menu;   'Added "Paste with Robocopy" to the right-click menu.'; return }
if ($Uninstall) { Uninstall-Menu; 'Removed "Paste with Robocopy" from the right-click menu.'; return }

# Sharp on every monitor: must run before WPF loads.
try {
    Add-Type -Namespace RoboPaste -Name Dpi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);'
    [AppContext]::SetSwitch('Switch.System.Windows.DoNotScaleForDpiChanges', $false)
    [void][RoboPaste.Dpi]::SetProcessDpiAwarenessContext([IntPtr](-4))
} catch { }
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RoboPaste" Width="640" SizeToContent="Height" ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" SnapsToDevicePixels="True" AllowDrop="True"
        Background="{DynamicResource Brush.Background}" Foreground="{DynamicResource Brush.Foreground}">
  <Window.TaskbarItemInfo><TaskbarItemInfo x:Name="Task"/></Window.TaskbarItemInfo>
  <Window.Resources>
    <!-- ===================================================================================
         Design tokens. Every colour in this window (and in the parts the script builds in
         code) comes from these keys; nothing else names a colour. Light is the default; the
         "Theme.Dark" dictionary holds the same keys and replaces them at start-up when Windows
         is set to dark apps (or -Theme Dark). Use them only through DynamicResource.
         Success / Warning / Danger / Info describe a step's state, never a verdict.
         =================================================================================== -->
    <SolidColorBrush x:Key="Brush.Background" Color="#F3F5F8"/>
    <SolidColorBrush x:Key="Brush.Surface" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="Brush.SurfaceSunken" Color="#EEF1F5"/>
    <SolidColorBrush x:Key="Brush.SurfaceHover" Color="#E8ECF1"/>
    <SolidColorBrush x:Key="Brush.Foreground" Color="#17202A"/>
    <SolidColorBrush x:Key="Brush.Muted" Color="#566271"/>
    <SolidColorBrush x:Key="Brush.Subtle" Color="#8A95A1"/>
    <SolidColorBrush x:Key="Brush.Border" Color="#DCE2E9"/>
    <SolidColorBrush x:Key="Brush.BorderStrong" Color="#C2CBD5"/>
    <SolidColorBrush x:Key="Brush.Primary" Color="#2457C5"/>
    <SolidColorBrush x:Key="Brush.PrimaryHover" Color="#1C469F"/>
    <SolidColorBrush x:Key="Brush.PrimaryForeground" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="Brush.PrimarySoft" Color="#EDF2FC"/>
    <SolidColorBrush x:Key="Brush.Ring" Color="#2457C5"/>
    <SolidColorBrush x:Key="Brush.DangerSolid" Color="#BF3328"/>
    <SolidColorBrush x:Key="Brush.DangerSolidHover" Color="#9E281F"/>
    <SolidColorBrush x:Key="Brush.DangerForeground" Color="#FFFFFF"/>
    <SolidColorBrush x:Key="Brush.SuccessFg" Color="#1E6B3A"/>
    <SolidColorBrush x:Key="Brush.SuccessBg" Color="#E7F5EC"/>
    <SolidColorBrush x:Key="Brush.SuccessBorder" Color="#8AC69F"/>
    <SolidColorBrush x:Key="Brush.WarningFg" Color="#865700"/>
    <SolidColorBrush x:Key="Brush.WarningBg" Color="#FFF4DE"/>
    <SolidColorBrush x:Key="Brush.WarningBorder" Color="#E3B55B"/>
    <SolidColorBrush x:Key="Brush.DangerFg" Color="#A3241B"/>
    <SolidColorBrush x:Key="Brush.DangerBg" Color="#FCEAE8"/>
    <SolidColorBrush x:Key="Brush.DangerBorder" Color="#E39790"/>
    <SolidColorBrush x:Key="Brush.InfoFg" Color="#1C4E9E"/>
    <SolidColorBrush x:Key="Brush.InfoBg" Color="#EAF1FC"/>
    <SolidColorBrush x:Key="Brush.InfoBorder" Color="#9CBAE9"/>
    <SolidColorBrush x:Key="Brush.ConsoleBg" Color="#0E151D"/>
    <SolidColorBrush x:Key="Brush.ConsoleFg" Color="#D2DBE5"/>
    <SolidColorBrush x:Key="Brush.ConsoleMuted" Color="#7F8C99"/>

    <ResourceDictionary x:Key="Theme.Dark">
      <SolidColorBrush x:Key="Brush.Background" Color="#0F141A"/>
      <SolidColorBrush x:Key="Brush.Surface" Color="#171E27"/>
      <SolidColorBrush x:Key="Brush.SurfaceSunken" Color="#131920"/>
      <SolidColorBrush x:Key="Brush.SurfaceHover" Color="#202935"/>
      <SolidColorBrush x:Key="Brush.Foreground" Color="#E5EAF0"/>
      <SolidColorBrush x:Key="Brush.Muted" Color="#A2ADB9"/>
      <SolidColorBrush x:Key="Brush.Subtle" Color="#6B7682"/>
      <SolidColorBrush x:Key="Brush.Border" Color="#29323D"/>
      <SolidColorBrush x:Key="Brush.BorderStrong" Color="#3A4451"/>
      <SolidColorBrush x:Key="Brush.Primary" Color="#5D8EEF"/>
      <SolidColorBrush x:Key="Brush.PrimaryHover" Color="#7CA4F3"/>
      <SolidColorBrush x:Key="Brush.PrimaryForeground" Color="#0B1220"/>
      <SolidColorBrush x:Key="Brush.PrimarySoft" Color="#17253C"/>
      <SolidColorBrush x:Key="Brush.Ring" Color="#7CA4F3"/>
      <SolidColorBrush x:Key="Brush.DangerSolid" Color="#D6463B"/>
      <SolidColorBrush x:Key="Brush.DangerSolidHover" Color="#E36259"/>
      <SolidColorBrush x:Key="Brush.DangerForeground" Color="#FFFFFF"/>
      <SolidColorBrush x:Key="Brush.SuccessFg" Color="#6FCB95"/>
      <SolidColorBrush x:Key="Brush.SuccessBg" Color="#12261A"/>
      <SolidColorBrush x:Key="Brush.SuccessBorder" Color="#2D6A45"/>
      <SolidColorBrush x:Key="Brush.WarningFg" Color="#F0C26A"/>
      <SolidColorBrush x:Key="Brush.WarningBg" Color="#2A2211"/>
      <SolidColorBrush x:Key="Brush.WarningBorder" Color="#6A521F"/>
      <SolidColorBrush x:Key="Brush.DangerFg" Color="#F08A80"/>
      <SolidColorBrush x:Key="Brush.DangerBg" Color="#2D1513"/>
      <SolidColorBrush x:Key="Brush.DangerBorder" Color="#78342E"/>
      <SolidColorBrush x:Key="Brush.InfoFg" Color="#8FB3F5"/>
      <SolidColorBrush x:Key="Brush.InfoBg" Color="#152238"/>
      <SolidColorBrush x:Key="Brush.InfoBorder" Color="#334F7E"/>
      <SolidColorBrush x:Key="Brush.ConsoleBg" Color="#0A0F14"/>
      <SolidColorBrush x:Key="Brush.ConsoleFg" Color="#D2DBE5"/>
      <SolidColorBrush x:Key="Brush.ConsoleMuted" Color="#6F7C89"/>
      <SolidColorBrush x:Key="{x:Static SystemColors.ControlBrushKey}" Color="#0A0F14"/>
    </ResourceDictionary>

    <!-- Radius and spacing tokens -->
    <CornerRadius x:Key="Radius.Control">6</CornerRadius>
    <CornerRadius x:Key="Radius.Card">10</CornerRadius>
    <Thickness x:Key="Space.Card">16,14,16,14</Thickness>

    <!-- Components -->
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{DynamicResource Brush.Surface}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Brush.Border}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="{StaticResource Radius.Card}"/>
      <Setter Property="Padding" Value="{StaticResource Space.Card}"/>
    </Style>

    <Style x:Key="Text.Heading" TargetType="TextBlock">
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.Foreground}"/>
    </Style>
    <Style x:Key="Text.Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{DynamicResource Brush.Muted}"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style x:Key="Text.Overline" TargetType="TextBlock">
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.Subtle}"/>
    </Style>

    <!-- Buttons: one template, variants differ only in their tokens. -->
    <Style x:Key="Button.Base" TargetType="Button">
      <Setter Property="Foreground" Value="{DynamicResource Brush.Foreground}"/>
      <Setter Property="Background" Value="{DynamicResource Brush.Surface}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Brush.BorderStrong}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border Name="FocusRing" CornerRadius="8" Margin="-3" BorderThickness="2" BorderBrush="{DynamicResource Brush.Ring}" Visibility="Collapsed"/>
              <Border Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                      BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="{StaticResource Radius.Control}"
                      Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="True"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="FocusRing" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="Bd" Property="Opacity" Value="0.85"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="Bd" Property="Opacity" Value="0.45"/>
                <Setter Property="Cursor" Value="Arrow"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="{DynamicResource Brush.SurfaceHover}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Button.Secondary" TargetType="Button" BasedOn="{StaticResource Button.Base}"/>
    <Style x:Key="Button.Primary" TargetType="Button" BasedOn="{StaticResource Button.Base}">
      <Setter Property="Background" Value="{DynamicResource Brush.Primary}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Brush.Primary}"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.PrimaryForeground}"/>
      <Setter Property="Padding" Value="20,9"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="{DynamicResource Brush.PrimaryHover}"/>
          <Setter Property="BorderBrush" Value="{DynamicResource Brush.PrimaryHover}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Button.Danger" TargetType="Button" BasedOn="{StaticResource Button.Base}">
      <Setter Property="Background" Value="{DynamicResource Brush.DangerSolid}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource Brush.DangerSolid}"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.DangerForeground}"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="{DynamicResource Brush.DangerSolidHover}"/>
          <Setter Property="BorderBrush" Value="{DynamicResource Brush.DangerSolidHover}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Button.Ghost" TargetType="Button" BasedOn="{StaticResource Button.Base}">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.Muted}"/>
      <Setter Property="Padding" Value="10,5"/>
      <Setter Property="Margin" Value="0"/>
    </Style>

    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="4"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Background" Value="{DynamicResource Brush.SurfaceSunken}"/>
      <Setter Property="Foreground" Value="{DynamicResource Brush.Primary}"/>
    </Style>
    <Style TargetType="ScrollViewer">
      <Setter Property="Background" Value="Transparent"/>
    </Style>
    <!-- The square where two scrollbars meet takes this system brush; only the console shows both. -->
    <SolidColorBrush x:Key="{x:Static SystemColors.ControlBrushKey}" Color="#0E151D"/>

    <!-- Thin, rounded scrollbars in the token colours (the Windows default stays light in dark mode). -->
    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border Name="T" CornerRadius="4" Margin="2" Background="{DynamicResource Brush.BorderStrong}"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="T" Property="Background" Value="{DynamicResource Brush.Subtle}"/>
              </Trigger>
              <Trigger Property="IsDragging" Value="True">
                <Setter TargetName="T" Property="Background" Value="{DynamicResource Brush.Muted}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Width" Value="10"/>
      <Setter Property="MinWidth" Value="10"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb Style="{StaticResource ScrollThumb}"/>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="10"/>
          <Setter Property="MinHeight" Value="10"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Track Name="PART_Track">
                  <Track.Thumb>
                    <Thumb Style="{StaticResource ScrollThumb}"/>
                  </Track.Thumb>
                </Track>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>
  <StackPanel Margin="16,16,16,10">
    <!-- header -->
    <Border Style="{StaticResource Card}" Padding="18,12" Margin="0,0,0,12">
      <StackPanel>
        <TextBlock FontSize="19" FontWeight="SemiBold" Text="RoboPaste"/>
        <!-- the main option: the right-click menu -->
        <Border x:Name="MenuBox" Margin="0,12,0,0" Padding="16,14" BorderThickness="1" CornerRadius="{StaticResource Radius.Card}">
          <StackPanel>
            <TextBlock x:Name="MenuHead" Style="{StaticResource Text.Heading}" TextWrapping="Wrap"/>
            <TextBlock x:Name="MenuText" Style="{StaticResource Text.Muted}" Margin="0,4,0,12"/>
            <StackPanel Orientation="Horizontal">
              <Button x:Name="BtnMenu" VerticalAlignment="Center"/>
              <Button x:Name="BtnMenuRemove" Style="{StaticResource Button.Secondary}" VerticalAlignment="Center" Visibility="Collapsed" Content="Remove from right-click menu"/>
            </StackPanel>
          </StackPanel>
        </Border>
        <TextBlock x:Name="NowHead" Style="{StaticResource Text.Heading}" Margin="0,18,0,2" Text="Or copy something now"/>
        <Grid Margin="0,8,0,0">
          <Grid.ColumnDefinitions><ColumnDefinition Width="48"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
          <TextBlock Text="From" Style="{StaticResource Text.Muted}" VerticalAlignment="Center"/>
          <TextBlock x:Name="From" Grid.Column="1" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
          <StackPanel x:Name="PickFrom" Grid.Column="2" Orientation="Horizontal" Margin="12,0,-8,8">
            <Button x:Name="BtnFiles" Style="{StaticResource Button.Secondary}" Content="Files..."/><Button x:Name="BtnFolder" Style="{StaticResource Button.Secondary}" Content="Folder..."/>
          </StackPanel>
          <TextBlock Text="To" Grid.Row="1" Style="{StaticResource Text.Muted}" VerticalAlignment="Center"/>
          <TextBlock x:Name="To" Grid.Row="1" Grid.Column="1" TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
          <StackPanel x:Name="PickTo" Grid.Row="1" Grid.Column="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="12,0,-8,0">
            <Button x:Name="BtnDest" Style="{StaticResource Button.Secondary}" Content="Choose..."/>
          </StackPanel>
        </Grid>
      </StackPanel>
    </Border>
    <!-- status -->
    <Border x:Name="StatusCard" Style="{StaticResource Card}" Padding="18,14">
      <StackPanel>
        <TextBlock x:Name="Head" Style="{StaticResource Text.Heading}" TextWrapping="Wrap"/>
        <StackPanel x:Name="Run" Margin="0,12,0,0">
          <ProgressBar x:Name="Bar" Height="8" Maximum="100"/>
          <Grid x:Name="Stats" Margin="0,8,0,0">
            <TextBlock x:Name="Left" FontWeight="SemiBold"/><TextBlock x:Name="Right" HorizontalAlignment="Right"/>
          </Grid>
          <TextBlock x:Name="Now" Style="{StaticResource Text.Muted}" Margin="0,4,0,0" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
        <TextBlock x:Name="Hint" Style="{StaticResource Text.Muted}" Margin="0,4,0,0"/>
      </StackPanel>
    </Border>
    <!-- question about files that already exist -->
    <Border x:Name="Ask" Margin="0,10,0,0" Padding="16,12" BorderThickness="1" CornerRadius="{StaticResource Radius.Card}"
            Background="{DynamicResource Brush.WarningBg}" BorderBrush="{DynamicResource Brush.WarningBorder}">
      <StackPanel>
        <TextBlock x:Name="AskText" TextWrapping="Wrap"/>
        <TextBox x:Name="AskList" Margin="0,8,0,0" MaxHeight="96" IsReadOnly="True" BorderThickness="0" Background="Transparent"
                 Foreground="{DynamicResource Brush.Muted}" FontSize="12" VerticalScrollBarVisibility="Auto"/>
        <WrapPanel Margin="0,12,0,0">
          <Button x:Name="BtnNewer" Style="{StaticResource Button.Secondary}" Content="Replace only older ones"/>
          <Button x:Name="BtnSkip" Style="{StaticResource Button.Secondary}" Content="Keep all existing"/>
          <Button x:Name="BtnOver" Style="{StaticResource Button.Danger}" Content="Replace all"/>
        </WrapPanel>
      </StackPanel>
    </Border>
    <!-- result banner -->
    <Border x:Name="NoteBox" Margin="0,10,0,0" Padding="14,10" BorderThickness="1" CornerRadius="{StaticResource Radius.Card}">
      <TextBlock x:Name="Note" TextWrapping="Wrap"/>
    </Border>
    <Border x:Name="DetailsBox" Margin="0,10,0,0" Padding="12,8,8,10" CornerRadius="{StaticResource Radius.Card}" Background="{DynamicResource Brush.ConsoleBg}">
      <StackPanel>
        <DockPanel Margin="2,0,0,6">
          <Button x:Name="BtnCopyText" DockPanel.Dock="Right" Style="{StaticResource Button.Ghost}" Foreground="{DynamicResource Brush.ConsoleMuted}" Content="Copy"/>
          <TextBlock FontSize="11" FontWeight="SemiBold" Foreground="{DynamicResource Brush.ConsoleMuted}" VerticalAlignment="Center" Text="DETAILS"/>
        </DockPanel>
        <TextBox x:Name="Details" MaxHeight="150" IsReadOnly="True" FontFamily="Consolas" FontSize="12" TextWrapping="Wrap" BorderThickness="0"
                 Background="Transparent" Foreground="{DynamicResource Brush.ConsoleFg}" VerticalScrollBarVisibility="Auto"/>
      </StackPanel>
    </Border>
    <DockPanel Margin="0,14,0,0" LastChildFill="False">
      <Button x:Name="BtnClose" DockPanel.Dock="Right" Style="{StaticResource Button.Secondary}" Margin="8,0,0,0" MinWidth="84" VerticalAlignment="Center" Content="Close"/>
      <Button x:Name="BtnPause" DockPanel.Dock="Right" Style="{StaticResource Button.Secondary}" Margin="8,0,0,0" MinWidth="84" Content="Pause"/>
      <Button x:Name="BtnOpen" DockPanel.Dock="Right" Style="{StaticResource Button.Secondary}" Margin="8,0,0,0" Content="Open folder"/>
      <Button x:Name="BtnStart" DockPanel.Dock="Right" Style="{StaticResource Button.Primary}" Margin="8,0,0,0" MinWidth="110" Content="Copy"/>
    </DockPanel>
    <TextBlock x:Name="Footer" HorizontalAlignment="Center" Margin="0,10,0,0" FontSize="11.5" Foreground="{DynamicResource Brush.Subtle}">
      <Run Text="Brought to you by "/><Hyperlink x:Name="LinkRubinIt" NavigateUri="https://rubinit.net" Foreground="{DynamicResource Brush.Primary}">Rubinit.net</Hyperlink><Run Text=" in conjunction with "/><Hyperlink x:Name="LinkPupontech" NavigateUri="https://pupontech.com" Foreground="{DynamicResource Brush.Primary}">pupontech.com</Hyperlink><Run x:Name="VersionRun"/>
    </TextBlock>
  </StackPanel>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}; foreach ($n in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) { $id = $n.GetAttribute('Name','http://schemas.microsoft.com/winfx/2006/xaml'); if ($id) { $ui[$id] = $win.FindName($id) } }
$win.Title = 'RoboPaste'
$ui.VersionRun.Text = "   $ScriptVersion"
foreach ($l in $ui.LinkRubinIt, $ui.LinkPupontech) { $l.Add_RequestNavigate({ param($o,$e) Start-Process explorer.exe -ArgumentList $e.Uri.AbsoluteUri; $e.Handled = $true }) }
$dark = $Theme -eq 'Dark'
if ($Theme -eq 'System') { try { $dark = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0 } catch { } }
if ($dark) { $d = $win.Resources['Theme.Dark']; foreach ($k in @($d.Keys)) { $win.Resources[$k] = $d[$k] } }
$S = @{ Phase='setup'; Sources=@(); Dest=''; Plan=$null; Scan=$null; Jobs=@(); JobNo=0; Proc=$null; Log=$null; LogPath=''; Tail=''; Base=0L; Cur=0L
        Total=0L; Mode='overwrite'; Errors=[ordered]@{}; Seen=0L; Clock=$null; Rate=New-Object Collections.Queue; KeepDiff=0L; WasCut=$false; Stopped=$false; Exit=0; Outcome=''
        Name=''; Fresh=$null; Count=0; CloseAfter=$false }

function Show-Part([string]$Name, [bool]$On) { $ui[$Name].Visibility = if ($On) { 'Visible' } else { 'Collapsed' } }
function Set-Phase([string]$Phase) {
    $S.Phase = $Phase
    $setup = $Phase -eq 'setup'; $busy = $Phase -in 'scan','copy','paused','check','tidy'
    Show-Part 'PickFrom' $setup; Show-Part 'PickTo' $setup; Show-Part 'MenuBox' $setup; Show-Part 'NowHead' $setup; Show-Part 'StatusCard' (-not $setup); Show-Part 'BtnStart' $setup
    Show-Part 'Run' ($busy -or $Phase -eq 'done'); Show-Part 'Ask' ($Phase -eq 'ask')
    Show-Part 'Hint' ($Phase -in 'copy','paused'); Show-Part 'Stats' $busy; Show-Part 'Now' $busy
    Show-Part 'BtnPause' ($Phase -in 'copy','paused'); Show-Part 'BtnOpen' ($Phase -eq 'done')
    $ui.BtnClose.Content = if ($busy -or $Phase -eq 'ask') { 'Cancel' } else { 'Close' }
    $ui.BtnPause.Content = if ($Phase -eq 'paused') { 'Resume' } else { 'Pause' }
    $ui.BtnClose.IsEnabled = $Phase -ne 'tidy'
    $ui.Bar.IsIndeterminate = $Phase -in 'scan','check','tidy'
    $ui.Task.ProgressState = switch ($Phase) { 'copy' {'Normal'} 'paused' {'Paused'} 'ask' {'Paused'} 'scan' {'Indeterminate'} 'check' {'Indeterminate'} default {'None'} }
    if ($setup) {
        # One main (blue) button at a time: the menu until it is added and up to date, then Copy.
        $added = Test-Menu; $old = $added -and -not (Test-MenuCurrent); $ready = $added -and -not $old
        $ui.MenuHead.Text = if ($old) { 'Update RoboPaste in your right-click menu' } elseif ($added) { 'RoboPaste is in your right-click menu' } else { 'Add RoboPaste to your right-click menu' }
        $ui.MenuText.Text = if ($old) { "The right-click menu still uses an older version of RoboPaste. Update it to use this one ($ScriptVersion)." }
                            elseif ($added) { 'Copy files with Ctrl+C, right-click the destination folder, then choose "Paste with Robocopy". If the menu is short, click "Show more options" first.' }
                            else { 'Do this once. Then copy files with Ctrl+C, right-click the destination folder and choose "Paste with Robocopy".' }
        $ui.BtnMenu.Tag = if ($ready) { 'remove' } else { 'install' }     # what a click does: always what the button says
        $ui.BtnMenu.Content = if ($old) { 'Update right-click menu' } elseif ($added) { 'Remove from right-click menu' } else { 'Add to right-click menu' }
        $ui.BtnMenu.Style = $win.FindResource($(if ($ready) { 'Button.Secondary' } else { 'Button.Primary' }))
        $ui.BtnStart.Style = $win.FindResource($(if ($ready) { 'Button.Primary' } else { 'Button.Secondary' }))
        Show-Part 'BtnMenuRemove' $old
        $tone = if ($old) { 'Warning' } elseif ($added) { 'Success' } else { 'Info' }
        $ui.MenuBox.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, "Brush.${tone}Bg")
        $ui.MenuBox.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, "Brush.${tone}Border")
    }
}
function Set-Note([string]$Text, [ValidateSet('Info','Success','Warning','Danger')][string]$Tone = 'Info') {
    $ui.Note.Text = $Text; Show-Part 'NoteBox' ([bool]$Text)
    $ui.Note.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, "Brush.${Tone}Fg")
    $ui.NoteBox.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, "Brush.${Tone}Bg")
    $ui.NoteBox.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, "Brush.${Tone}Border")
}
function Set-Details([string]$Text) { $ui.Details.Text = $Text; Show-Part 'DetailsBox' ([bool]$Text) }
function Show-Paths {
    $n = @($S.Sources).Count
    $ui.From.Text = if ($n -eq 0) { 'Drop files here, or choose' } elseif ($n -eq 1) { $S.Sources[0] } else { "$n items from " + [IO.Path]::GetDirectoryName($S.Sources[0]) }
    $ui.To.Text = if ($S.Dest) { $S.Dest } else { 'Choose a folder' }
    $ui.From.ToolTip = (@($S.Sources) | Select-Object -First 30) -join "`n"; $ui.To.ToolTip = $S.Dest
    $ui.BtnStart.IsEnabled = $n -gt 0 -and [bool]$S.Dest
}
function Get-Clip($data) {
    $S.WasCut = $false
    try {
        if (-not $data) { $data = [Windows.Forms.Clipboard]::GetDataObject() }
        if (-not $data -or -not $data.GetDataPresent('FileDrop')) { return }
        $e = $data.GetData('Preferred DropEffect')
        if ($e -is [IO.Stream]) { $S.WasCut = ($e.ReadByte() -band 2) -ne 0 }
        $data.GetData('FileDrop')
    } catch { }
}

function Start-Work {
    $S.Plan = Get-Plan $S.Sources $S.Dest
    if ($S.Plan.Error) { Set-Phase 'setup'; Show-Paths; $ui.Head.Text = 'Cannot copy this'; Set-Note $S.Plan.Error 'Danger'; $S.Outcome='refused'; return }
    $S.Dest = $S.Plan.Dest; $S.Errors.Clear(); $S.Stopped=$false; $S.Exit=0
    Show-Paths; Set-Details ''
    Set-Note $(if ($S.WasCut) { 'You used Cut. This tool only copies, so the originals stay where they are.' } else { '' })
    $ui.Head.Text = 'Looking at the files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
    $S.Scan = New-Scan $S.Plan
    Set-Phase 'scan'
}
function Complete-Scan {
    $c = $S.Scan
    if ($c.Fatal) { Stop-Work 'failed' "Could not look through the files: $($c.Fatal)"; return }
    # Files that cannot be seen would count as new: overwritten without asking, and removed again after Cancel.
    if ($c.DestUnreadable.Count -gt 0) { Stop-Work 'failed' 'Part of the destination could not be read, so it is not safe to copy: existing files there might be overwritten without asking. Nothing was copied.' ((@($c.DestUnreadable) | ForEach-Object { "Could not read: $_" }) -join "`n"); return }
    if ($c.DiffFiles -gt 0 -and $OnConflict -eq 'ask') {
        $ui.Head.Text = "$($c.DiffFiles) file(s) already exist and are different"
        $ui.AskText.Text = "In $($c.NewerFiles) of them your copy is newer; in $($c.DiffFiles - $c.NewerFiles) the one at the destination is newer or the same age. What should happen to the existing files? New files are copied either way. If an earlier copy was interrupted, choose Replace all."
        $ui.AskList.Text = (@($c.Differs) | Select-Object -First 100 | ForEach-Object { $_.Substring($S.Dest.TrimEnd('\').Length + 1) }) -join "`n"
        Set-Phase 'ask'; [void]$win.Activate(); return
    }
    Start-Copy $(if ($OnConflict -eq 'ask') { 'overwrite' } else { $OnConflict })
}
function Start-Copy([string]$Mode) {
    $c = $S.Scan; $S.Mode = $Mode; $S.Fresh = $c.Fresh
    $extra = switch ($Mode) { 'overwrite' { $c.DiffBytes } 'newer' { $c.NewerBytes } default { 0 } }
    $S.Total = $c.NewBytes + $extra
    $count = $c.NewFiles + $(switch ($Mode) { 'overwrite' { $c.DiffFiles } 'newer' { $c.NewerFiles } default { 0 } })
    $S.KeepDiff = $(switch ($Mode) { 'overwrite' { 0 } 'newer' { $c.DiffFiles - $c.NewerFiles } default { $c.DiffFiles } })
    $free = [RoboPaste.Native]::Free($S.Dest)
    # New files only: a file that is replaced reuses the room of the one it replaces.
    if ($free -ge 0 -and $c.NewBytes -gt $free) { Stop-Work 'failed' ("Not enough room at the destination: {0} needed, {1} free. Nothing was copied." -f (Get-Size $c.NewBytes),(Get-Size $free)); return }
    $how = Select-Threads @(Get-Sides $S.Plan); $ui.Hint.Text = $how.Why
    $S.Jobs = @(Get-Jobs $S.Plan $Mode ($count -gt 0 -and ($S.Total / $count) -ge $BigFileAverage) $how.Count $how.Network)
    $S.JobNo = 0; $S.Base = 0L; $S.Cur = 0L; $S.Rate.Clear(); $S.Clock = [Diagnostics.Stopwatch]::StartNew()
    $S.LogPath = Join-Path ([IO.Path]::GetTempPath()) ("RoboPaste-" + [guid]::NewGuid().ToString('N') + '.log')
    $S.Count = $count; $S.Name = ''
    $ui.Head.Text = "Copying $('{0:N0}' -f $count) file(s), $(Get-Size $S.Total)"
    [RoboPaste.Native]::KeepAwake($true)
    Set-Phase 'copy'; Start-NextJob
}
function Start-NextJob {
    if ($S.JobNo -ge $S.Jobs.Count) { Start-Check; return }
    $i = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\robocopy.exe'), ($S.Jobs[$S.JobNo] + ' /UNILOG:"' + $S.LogPath + '"')
    $i.UseShellExecute = $false; $i.CreateNoWindow = $true
    try { $S.Proc = [Diagnostics.Process]::Start($i); [void]$S.Proc.Handle } catch { Stop-Work 'failed' "Robocopy did not start: $($_.Exception.Message)"; return }
    $S.JobNo++; $S.Tail = ''
}
function Read-Log {
    if (-not $S.Log) {
        if (-not [IO.File]::Exists($S.LogPath)) { return }
        try { $S.Log = New-Object IO.StreamReader ([IO.File]::Open($S.LogPath,'Open','Read','ReadWrite,Delete')), ([Text.Encoding]::Unicode) } catch { return }
    }
    $lines = ($S.Tail + $S.Log.ReadToEnd()) -split "\r?\n"; $S.Tail = $lines[-1]
    for ($n = 0; $n -lt $lines.Count - 1; $n++) {
        $l = $lines[$n]
        if ($l -match '\(0x[0-9A-Fa-f]{8}\)\s+(.+)$') { if ($S.Errors.Count -lt 200) { $why = if ($n + 1 -lt $lines.Count) { $lines[$n+1].Trim() } else { '' }; $S.Errors[$Matches[1].Trim()] = $why } }
        elseif ($l -match '\t\s*\d+\t(.+?)\s*$') { $S.Name = $Matches[1] }
    }
}
function Close-Log { if ($S.Log) { $S.Log.Dispose(); $S.Log = $null }; if ($S.LogPath -and [IO.File]::Exists($S.LogPath)) { try { [IO.File]::Delete($S.LogPath) } catch { } } }
function Update-Copy {
    $w = [RoboPaste.Native]::Written($S.Proc.Handle); if ($w -gt $S.Cur) { $S.Cur = $w }
    Read-Log
    $done = [Math]::Min($S.Base + $S.Cur, $S.Total); $t = $S.Clock.Elapsed.TotalSeconds
    $S.Rate.Enqueue(@($t,$done)); while ($S.Rate.Count -gt 20) { [void]$S.Rate.Dequeue() }
    $old = $S.Rate.Peek(); $speed = if ($t - $old[0] -gt 0.4) { ($done - $old[1]) / ($t - $old[0]) } else { 0 }
    $pct = if ($S.Total -gt 0) { [Math]::Min(99.9, 100 * $done / $S.Total) } else { 0 }
    $ui.Bar.Value = $pct; $ui.Task.ProgressValue = $pct / 100
    $ui.Left.Text = ('{0:N0}%   {1:' + $(if ($speed -lt 1e7) { 'N1' } else { 'N0' }) + '} MB/s') -f [Math]::Floor($pct), ($speed / 1e6)
    $eta = ''
    if ($speed -gt 1e5 -and $t -gt 2) { $x = [TimeSpan]::FromSeconds(($S.Total - $done) / $speed); $eta = '   ' + $(if ($x.TotalHours -ge 1) { '{0} h {1} min left' -f [Math]::Floor($x.TotalHours), $x.Minutes } elseif ($x.TotalMinutes -ge 1) { '{0} min {1} s left' -f $x.Minutes, $x.Seconds } else { '{0} s left' -f [Math]::Ceiling($x.TotalSeconds) }) }
    $ui.Right.Text = "$(Get-Size $done) of $(Get-Size $S.Total)$eta"
    $ui.Now.Text = $S.Name; $win.Title = '{0:N0}% - RoboPaste' -f [Math]::Floor($pct)
    if ($S.Proc.HasExited) {
        $code = $S.Proc.ExitCode; if ($code -gt $S.Exit) { $S.Exit = $code }
        Read-Log; Close-Log; $S.Base += $S.Cur; $S.Cur = 0L; $S.Proc.Dispose(); $S.Proc = $null
        Start-NextJob
    }
}
function Start-Check {
    $S.Clock.Stop(); [RoboPaste.Native]::KeepAwake($false)
    Clear-RootAttributes $S.Plan
    $ui.Head.Text = 'Checking that everything arrived...'; $ui.Now.Text = ''
    $S.Scan = New-Scan $S.Plan (New-Object 'Collections.Generic.HashSet[string]'); Set-Phase 'check'
}
function Complete-Check {
    $c = $S.Scan; $bad = $c.NewFiles + [Math]::Max(0, $c.DiffFiles - $S.KeepDiff)
    $sec = [Math]::Max(0.1, $S.Clock.Elapsed.TotalSeconds)
    $list = @()
    foreach ($k in $S.Errors.Keys) { $list += "$k`n    $($S.Errors[$k])" }
    foreach ($m in $c.Missing) { $list += "Not there: $m" }
    if ($c.DiffFiles -gt $S.KeepDiff) { foreach ($m in $c.Differs) { $list += "Not the same: $m" } }
    $shut = $c.Unreadable     # both sides: what is in DestUnreadable is in here too
    foreach ($m in $shut) { $list += "Could not open: $m" }
    if ($bad -eq 0 -and $shut.Count -eq 0 -and $S.Exit -lt 8 -and -not $c.Fatal) {
        $speed = if ($S.Total -gt 1e7) { ", $([Math]::Round($S.Total/1e6/$sec)) MB/s" } else { '' }
        $msg = if ($S.Count -eq 0) { 'Nothing needed copying: every file was already there.' } else { "$('{0:N0}' -f $S.Count) file(s), $(Get-Size $S.Total) in $([Math]::Round($sec,1)) s$speed. Every file is there with the right size and date." }
        if ($S.KeepDiff -gt 0) { $msg += " $($S.KeepDiff) existing file(s) were left as they were." }
        if ($c.Links -gt 0) { $msg += " $($c.Links) link(s) or junction(s) were skipped." }
        Stop-Work 'ok' $msg
    } else {
        $retry = ' Paste again to retry (choose Replace all if it asks).'
        $msg = if ($c.Fatal) { "The copying ended, but the check afterwards did not finish, so some files may be missing: $($c.Fatal)$retry" }
               elseif ($bad -gt 0 -and $shut.Count) { "$bad file(s) did not copy, and $($shut.Count) folder(s) or file(s) could not be opened, so anything inside them may be missing too. The rest is there.$retry" }
               elseif ($bad -gt 0) { "$bad file(s) did not copy. The rest is there.$retry" }
               elseif ($shut.Count) { "$($shut.Count) folder(s) or file(s) could not be opened, so anything inside them may be missing. The rest is there.$retry" }
               else { "Robocopy reported a problem (code $($S.Exit)), but every file is there with the right size and date." + $(if ($S.KeepDiff -gt 0) { " $($S.KeepDiff) existing file(s) were left as they were." } else { '' }) }
        Stop-Work 'problems' $msg ($list -join "`n")
    }
}
function Stop-Work([string]$Outcome, [string]$Message, [string]$Details = '') {
    Close-Log; [RoboPaste.Native]::KeepAwake($false)
    $S.Outcome = $Outcome; Set-Phase 'done'; $ui.Bar.Value = if ($Outcome -eq 'ok') { 100 } else { $ui.Bar.Value }
    $ui.Now.Text = ''; $ui.Left.Text=''; $ui.Right.Text=''
    $ui.Head.Text = switch ($Outcome) { 'ok' {'Copy finished'} 'problems' {'Finished, with problems'} 'stopped' {'Copy cancelled'} default {'Copy failed'} }
    $win.Title = $ui.Head.Text + ' - RoboPaste'
    Set-Note $Message $(switch ($Outcome) { 'ok' {'Success'} 'stopped' {'Info'} 'problems' {'Warning'} default {'Danger'} })
    Set-Details $Details
    if ($Outcome -ne 'ok') { $ui.Task.ProgressState='Error'; $ui.Task.ProgressValue=1 }
}
function Stop-Copy {
    if ($S.Scan) { $S.Scan.Cancel = $true }
    if ($S.Proc) {
        # Only the robocopy this window started. Kill works on a paused one too.
        if (-not $S.Proc.HasExited) { try { $S.Proc.Kill(); [void]$S.Proc.WaitForExit(5000) } catch { } }
        $S.Proc.Dispose(); $S.Proc = $null
        $ui.Head.Text = 'Cancelling, removing unfinished files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
        [RoboPaste.Native]::KeepAwake($false); Close-Log
        $S.Scan = New-Scan $S.Plan $S.Fresh; Set-Phase 'tidy'
    } elseif ($S.Phase -eq 'check') { Stop-Work 'stopped' 'The copying itself had finished; only the check afterwards was cancelled.' }
    else { Stop-Work 'stopped' 'Nothing was copied.' }
}

function Complete-Tidy {
    # Only files that did not exist before this copy AND are not equal to their source.
    Clear-RootAttributes $S.Plan
    $left = @(); $gone = 0
    foreach ($f in $S.Scan.Unfinished) { if ([RoboPaste.Native]::DeleteFile($f)) { $gone++ } else { $left += "Unfinished, could not be removed: $f" } }
    $msg = "$($S.Scan.SameFiles) file(s) are at the destination, complete."
    if ($gone) { $msg += " $gone unfinished one(s) were removed." }
    if ($S.Mode -ne 'skip' -and $S.Scan.DiffFiles -gt $S.Scan.Unfinished.Count) { $msg += ' An existing file that was being replaced at that moment may be incomplete: paste again and choose "Replace all".' }
    Stop-Work 'stopped' $msg ($left -join "`n")
    if ($S.CloseAfter) { $win.Close() }
}

$ui.BtnFiles.Add_Click({ $d = New-Object Windows.Forms.OpenFileDialog; $d.Multiselect = $true; $d.Title = 'Files to copy'; if ($d.ShowDialog() -eq 'OK') { $S.Sources = @($d.FileNames); $S.WasCut=$false; Show-Paths } })
$ui.BtnFolder.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = 'Folder to copy'; $d.ShowNewFolderButton = $false; if ($d.ShowDialog() -eq 'OK') { $S.Sources = @($d.SelectedPath); $S.WasCut=$false; Show-Paths } })
$ui.BtnDest.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = 'Copy to this folder'; if ($d.ShowDialog() -eq 'OK') { $S.Dest = $d.SelectedPath; Show-Paths } })
$ui.BtnStart.Add_Click({ Start-Work })
$ui.BtnOver.Add_Click({ Start-Copy 'overwrite' }); $ui.BtnNewer.Add_Click({ Start-Copy 'newer' }); $ui.BtnSkip.Add_Click({ Start-Copy 'skip' })
$ui.BtnPause.Add_Click({
    if (-not $S.Proc) { return }
    if ($S.Phase -eq 'copy') { if ([RoboPaste.Native]::Suspend($S.Proc.Handle)) { [RoboPaste.Native]::KeepAwake($false); $S.Clock.Stop(); Set-Phase 'paused'; $ui.Left.Text = 'Paused' } }
    elseif ([RoboPaste.Native]::Resume($S.Proc.Handle)) { [RoboPaste.Native]::KeepAwake($true); $S.Rate.Clear(); $S.Clock.Start(); Set-Phase 'copy' }
})
$ui.BtnCopyText.Add_Click({ try { [Windows.Forms.Clipboard]::SetText($ui.Note.Text + "`r`n" + $ui.Details.Text) } catch { } })
$ui.BtnOpen.Add_Click({ Start-Process explorer.exe -ArgumentList ('"' + $S.Dest + '"') })
$ui.BtnClose.Add_Click({ if ($S.Phase -in 'scan','ask','copy','paused','check') { Stop-Copy } else { $win.Close() } })
function Update-Menu([string]$Action) {
    try { if ($Action -eq 'remove') { Uninstall-Menu } else { Install-Menu }; Set-Note '' }
    catch { Set-Note "That did not work: $($_.Exception.Message)" 'Danger' }
    Set-Phase 'setup'
}
$ui.BtnMenu.Add_Click({ Update-Menu $ui.BtnMenu.Tag })
$ui.BtnMenuRemove.Add_Click({ Update-Menu 'remove' })
$win.Add_DragOver({ param($o,$e) $e.Effects = if ($S.Phase -eq 'setup' -and $e.Data.GetDataPresent('FileDrop')) { 'Copy' } else { 'None' }; $e.Handled = $true })
$win.Add_Drop({ param($o,$e) if ($S.Phase -eq 'setup') { $S.Sources = @($e.Data.GetData('FileDrop')); $S.WasCut=$false; Show-Paths } })
$win.Add_Closing({ param($o,$e)
    if ($S.Phase -in 'copy','paused') {
        if ([Windows.MessageBox]::Show($win,'A copy is still running. Cancel it?','RoboPaste','YesNo','Question') -eq 'Yes') { $S.CloseAfter = $true; Stop-Copy }
        if ($S.Phase -ne 'done') { $e.Cancel = $true }
    } elseif ($S.Phase -eq 'tidy') { $S.CloseAfter = $true; $e.Cancel = $true
    } elseif ($S.Scan) { $S.Scan.Cancel = $true }
})

$timer = New-Object Windows.Threading.DispatcherTimer; $timer.Interval = [TimeSpan]::FromMilliseconds(200)
$timer.Add_Tick({
    try {
        switch ($S.Phase) {
            'scan'  { $ui.Left.Text = '{0:N0} files, {1}' -f $S.Scan.Files, (Get-Size $S.Scan.Bytes); if ($S.Scan.Done) { Complete-Scan } }
            'copy'  { if ($S.Proc) { Update-Copy } }
            'check' { if ($S.Scan.Done) { Complete-Check } }
            'tidy'  { if ($S.Scan.Done) { Complete-Tidy } }
        }
    } catch { if ($S.Proc -and -not $S.Proc.HasExited) { try { $S.Proc.Kill() } catch { } }; $S.Proc = $null; Stop-Work 'failed' "Something went wrong in this window: $($_.Exception.Message)" $_.ScriptStackTrace }
    if ($ShotFile) {
        $win.UpdateLayout(); $r = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]$win.Content.ActualWidth + 32), ([int]$win.Content.ActualHeight + 26), 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
        $r.Render($win); $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($r))
        $fs = [IO.File]::Create($ShotFile); $enc.Save($fs); $fs.Close()
    }
    if ($ResultFile -and ($S.Phase -in 'done','ask' -or ($S.Phase -eq 'setup' -and $S.Outcome))) {
        $timer.Stop(); @{ outcome=$(if ($S.Phase -eq 'ask') { 'ask' } else { $S.Outcome }); head=$ui.Head.Text; note=$ui.Note.Text; details=$ui.Details.Text; exit=$S.Exit; seconds=$(if ($S.Clock) { $S.Clock.Elapsed.TotalSeconds }); total=$S.Total; written=$S.Base; jobs=$S.Jobs } | ConvertTo-Json | Set-Content -LiteralPath $ResultFile -Encoding UTF8
        $win.Close()
    }
})
$win.Add_ContentRendered({ $timer.Start() })

Set-Note ''; Set-Details ''; $ui.Head.Text = 'What do you want to copy?'
$S.Sources = @(if ($ListFile) { Get-Content -LiteralPath $ListFile -Encoding UTF8 } else { Get-Clip })
if ($Dest) { $S.Dest = $Dest; Start-Work } else { Set-Phase 'setup'; Show-Paths }
[void]$win.ShowDialog()
$timer.Stop(); Close-Log
