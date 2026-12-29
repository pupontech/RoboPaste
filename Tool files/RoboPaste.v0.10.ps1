<#
RoboPaste - a TeraCopy-style copy window on top of Windows' own robocopy.

  Copy files in Explorer (Ctrl+C), right-click the destination folder, "Paste with Robocopy".
  Can also offer itself on Ctrl+V (off until switched on): then a hidden helper (-Watch) runs from sign-in and asks
  "RoboPaste or Windows copy?".
  Started with no arguments it opens the same window with pickers and the install and update buttons.

RULES
  - Goes online for one thing: asking GitHub for the latest release, once a week when a window opens (can be switched
    off) or on a click. Sends nothing about the PC or the user. An update is only installed after a click.
  - Robocopy only ever copies. Never /MIR, /PURGE, /MOV or /MOVE. This script deletes in two cases only:
    1. After Cancel, the unfinished files this same copy had just created (they already show their full size,
       so they would look complete).
    2. After Cut (Ctrl+X): the originals, one cut folder at a time, and only once the copy of that folder has finished
       without a problem and the check afterwards found every file in it. Each original is compared with its copy once more right before it goes, and
       stays when the two differ or when both paths turn out to lead to the same folder.
  - A file that already exists and differs is never overwritten without asking first.
  - The Ctrl+V helper has no keyboard hook. It holds the hotkey Ctrl+V only while File Explorer or the desktop is in
    front and files are on the clipboard, so it never sees any other key. In doubt Windows does the paste.
  - Looks: our standard design tokens and styles. Colours only through
    Brush.* tokens, never a literal, so light and dark both work.
  - Pure ASCII, Windows PowerShell 5.1, one UI thread + one timer (scanning runs on a C# thread).
#>
param(
    [string]$Dest,            # destination folder; sources come from the clipboard
    [string]$ListFile,        # sources from a UTF-8 text file, one path per line, instead of the clipboard
    [ValidateSet('ask','overwrite','newer','skip','both')][string]$OnConflict = 'ask',
    [switch]$Verify,
    [switch]$Restartable,
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Ask,             # with -Uninstall: ask first, then say it is done (the "Installed apps" button)
    [ValidateSet('System','Light','Dark')][string]$Theme = 'System',   # System follows the Windows app setting
    [switch]$Watch,           # the Ctrl+V helper: no window of its own until there is something to ask
    [switch]$LibOnly,         # tests: load the functions, open nothing
    [switch]$Cut,             # tests: treat the sources as cut (Ctrl+X), so this is a move
    [string]$ResultFile,      # tests: write the outcome as JSON and close
    [string]$ShotFile         # tests: save a picture of the window at the end
)
function Show-StartError($Err) {
    # The console is hidden, so without this a failure before the window opens looks as if nothing happened.
    # Has to work when Windows blocks Add-Type, WPF and .NET calls: each way of telling the user falls back to the next.
    $say = if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') { 'This PC only allows approved scripts, so RoboPaste cannot run here. Ask whoever manages this PC to allow it.' } else { 'RoboPaste ran into a problem and has to stop.' }
    $why = "$($Err.Exception.Message)"; $log = "$env:TEMP\RoboPaste-error.log"
    try { Add-Content -LiteralPath $log -Encoding UTF8 -ErrorAction Stop -Value ("$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $ScriptVersion line $($Err.InvocationInfo.ScriptLineNumber): $say $why" -replace '\s+', ' ') } catch { $log = '' }
    $text = "$say`n`nTechnical detail: $why" + $(if ($log) { "`n`nThis was also written to:`n$log" } else { '' })
    try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop; [void][System.Windows.Forms.MessageBox]::Show((New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }), $text, 'RoboPaste', 'OK', 'Error'); return } catch { }
    try { [void](New-Object -ComObject WScript.Shell -ErrorAction Stop).Popup($text, 0, 'RoboPaste', 0x40010); return } catch { }
    if ($log) { try { Start-Process notepad.exe -ArgumentList "`"$log`"" } catch { } }
}
# Any error that stops the script ends up here. Tests get the plain error instead of a box.
trap { if ($LibOnly -or $ResultFile) { break }; Show-StartError $_; exit 1 }

$ScriptVersion = 'v0.10'
$Threads = 8                  # files at once; 1 when either side is a hard drive or a USB stick / SD card
$BigFileAverage = 8MB         # average file size from which unbuffered copying (/J) is used
$AppDir = if ($env:ROBOPASTE_APPDIR) { $env:ROBOPASTE_APPDIR } else { Join-Path $env:LOCALAPPDATA 'RIT-RoboPaste' }   # the variable is for tests
$ScriptPath = $PSCommandPath
$MenuKeys = 'Software\Classes\Directory\Background\shell\RIT.RoboPaste',
            'Software\Classes\Directory\shell\RIT.RoboPaste',
            'Software\Classes\Drive\shell\RIT.RoboPaste'
$StartMenuDir = [Environment]::GetFolderPath('Programs')
$RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run'                        # the Ctrl+V helper, only while that is switched on
$UninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\RoboPaste'   # the entry in "Installed apps"

if (-not ('RoboPaste.Scan' -as [type])) {
$Code = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.IO;
using System.Security.Cryptography;
namespace RoboPaste {
  // Keep the decisions for the entire operation. A count of skipped files is not
  // enough to tell a deliberately skipped file from a failed replacement.
  public class Transfer {
    public string Mode;
    public bool Verify;
    public readonly Dictionary<string,bool> Conflicts = new Dictionary<string,bool>(StringComparer.OrdinalIgnoreCase);
    public readonly Dictionary<string,string> Copies = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public readonly HashSet<string> Repair = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    public bool Skip(string path) {
      bool newer;
      return Conflicts.TryGetValue(path, out newer) && (Mode == "skip" || (Mode == "newer" && !newer));
    }
  }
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
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr FindFirstFileExW(string p, int level, out FindData d, int op, IntPtr filter, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool FindNextFileW(IntPtr h, out FindData d);
    [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool DeleteFileW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool RemoveDirectoryW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern uint GetFileAttributesW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool SetFileAttributesW(string p, uint a);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr p, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    static readonly IntPtr Bad = new IntPtr(-1);
    const uint None = 0xFFFFFFFF;

    public long Files, Bytes, NewFiles, NewBytes, SameFiles, DiffFiles, DiffBytes, NewerFiles, NewerBytes, Links;
    public long DiffGrow, NewerGrow;                                  // extra room needed when those files are replaced
    public volatile bool Done, Cancel;
    public Transfer Transfer;
    public long Checked;
    public volatile string Current;
    public readonly Dictionary<string,string> Failed = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public readonly List<string> Problems = new List<string>();
    public bool Dst;                                                  // set before Start: robocopy gets /DST too
    public string Fatal;
    public readonly List<string> Missing = new List<string>();
    public readonly List<string> Differs = new List<string>();
    public readonly List<string> Unreadable = new List<string>();
    public readonly List<string> DestUnreadable = new List<string>(); // destination side only: what is there is unknown, not empty
    public readonly List<string> Clashes = new List<string>();        // folder against file of the same name; in no other list or count
    public readonly HashSet<string> Fresh = new HashSet<string>(StringComparer.OrdinalIgnoreCase);  // was not there before
    public HashSet<string> Before;                                    // set after Cancel: Fresh of the first look
    public readonly List<string> Unfinished = new List<string>();     // in Before, there now, and not equal to the source
    // A move (Cut): set Remove before Start, and only after a copy that was checked. Every source file that has an
    // equal file at the destination is deleted, then every source folder that is empty by then.
    public bool Remove;
    public long Removed, Stayed;                                      // Stayed: should have gone, but could not be removed
    public readonly List<string> NotRemoved = new List<string>();
    public long[] ItemDiff, ItemNewer;                                // DiffFiles and NewerFiles of each item by itself
    string probeS, probeD; bool probeOk;
    string[] src, dst; bool[] isDir;

    public void Start(string[] s, string[] d, bool[] dir) {
      src = s; dst = d; isDir = dir; ItemDiff = new long[s.Length]; ItemNewer = new long[s.Length];
      Thread t = new Thread(Run); t.IsBackground = true; t.Start();
    }
    void Run() {
      try {
        for (int i = 0; i < src.Length && !Cancel; i++) {
          long diff = DiffFiles, newer = NewerFiles;
          if (isDir[i]) Walk(src[i], dst[i], true, src[i].TrimEnd('\\').Length == 2, false);
          else One(src[i], dst[i]);
          ItemDiff[i] = DiffFiles - diff; ItemNewer[i] = NewerFiles - newer;
        }
      } catch (Exception e) { Fatal = e.Message; }
      Done = true;
    }
    static string Long(string p) {
      if (p.StartsWith(@"\\?\")) return p;
      return p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p;
    }
    static string Join(string a, string b) { return a.EndsWith("\\") ? a + b : a + "\\" + b; }
    // Is s really another folder than d? Two different paths can lead to one folder (a mapped drive and its share, a
    // link, subst), and then the "copy" at the destination IS the original. So: put a file in s, see if d shows it.
    // The file removes itself when it is closed. False as well when this cannot be tried.
    bool TwoPlaces(string s, string d) {
      if (s == probeS && d == probeD) return probeOk;
      probeS = s; probeD = d; probeOk = false;
      string n = ".robopaste-" + Guid.NewGuid().ToString("N") + ".tmp";
      IntPtr h = CreateFileW(Join(Long(s), n), 0x40010000, 7, IntPtr.Zero, 1, 0x04000102, IntPtr.Zero);
      if (h == Bad) { Left(s, Marshal.GetLastWin32Error()); return false; }
      bool gone = GetFileAttributesW(Join(Long(d), n)) == None; int err = Marshal.GetLastWin32Error();
      CloseHandle(h);
      if (!gone) { if (NotRemoved.Count < 200) NotRemoved.Add(s + "  (the same folder as the destination, left alone)"); return false; }
      if (err != 2 && err != 3) { Left(s, err); return false; }
      probeOk = true; return true;
    }
    void Left(string what, int err) { Stayed++; if (NotRemoved.Count < 200) NotRemoved.Add(what + "  (Windows error " + err + ")"); }
    // Read-only files and folders are moved by Explorer too. The mark is put back when removing still fails.
    static int Take(string p, bool dir) {
      if (dir ? RemoveDirectoryW(p) : DeleteFileW(p)) return 0;
      int err = Marshal.GetLastWin32Error(); uint a = GetFileAttributesW(p);
      if (err != 5 || a == None || (a & 1) == 0 || !SetFileAttributesW(p, (a & ~1u) == 0 ? 0x80 : a & ~1u)) return err;
      if (dir ? RemoveDirectoryW(p) : DeleteFileW(p)) return 0;
      err = Marshal.GetLastWin32Error(); SetFileAttributesW(p, a); return err;
    }
    void Drop(string from) { int err = Take(Long(from), false); if (err == 0) Removed++; else Left(from, err); }
    static bool IsLink(FindData f) { return (f.Attr & 0x400) != 0 && (f.Tag == 0xA0000003 || f.Tag == 0xA000000C); }
    static long Size(FindData f) { return ((long)f.SizeHigh << 32) | f.SizeLow; }
    static long Time(FindData f) { return ((long)f.wH << 32) | f.wL; }

    static bool List(string dir, List<FindData> all, out int err) {
      FindData f; err = 0; string q = Join(Long(dir), "*");
      // 1 = no short (8.3) names, 2 = many entries per round trip: both make a big folder list faster, most of all on a
      // network share. A file system that does not know this way of asking gets the plain one.
      IntPtr h = FindFirstFileExW(q, 1, out f, 0, IntPtr.Zero, 2);
      if (h == Bad) { err = Marshal.GetLastWin32Error(); if (err == 1 || err == 50 || err == 87 || err == 124) { h = FindFirstFileW(q, out f); if (h == Bad) err = Marshal.GetLastWin32Error(); } }
      if (h == Bad) return err == 2;
      err = 0;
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
      bool take = Remove && there != null && !root && TwoPlaces(s, d);
      foreach (FindData f in a) {
        if (Cancel) return;
        if (IsLink(f)) { Links++; continue; }
        FindData o = new FindData(); bool has = there != null && there.TryGetValue(f.Name, out o);
        if ((f.Attr & 0x10) != 0) {
          if (root && (f.Name.Equals("System Volume Information", StringComparison.OrdinalIgnoreCase) || f.Name.Equals("$RECYCLE.BIN", StringComparison.OrdinalIgnoreCase))) continue;
          if (has && (o.Attr & 0x10) == 0) { Clashes.Add(Join(d, f.Name) + "  (a file is in the way of this folder)"); continue; }
          Walk(Join(s, f.Name), Join(d, f.Name), has, false, unknown);
        } else Count(f, has, o, Join(d, f.Name), unknown, Join(s, f.Name), take);
      }
      // Only a folder that is empty by now goes: Windows refuses any other (error 145), and that is no fault.
      if (take && !Cancel) { err = Take(Long(s), true); if (err != 0 && err != 145) Left(s, err); }
    }
    void One(string s, string d) {
      FindData f, o; IntPtr h = FindFirstFileW(Long(s), out f);
      if (h == Bad) { Unreadable.Add(s + "  (Windows error " + Marshal.GetLastWin32Error() + ")"); return; }
      FindClose(h);
      if (IsLink(f)) { Links++; return; }
      h = FindFirstFileW(Long(d), out o); int err = h == Bad ? Marshal.GetLastWin32Error() : 0;
      bool has = h != Bad, unknown = !has && err != 2 && err != 3;
      if (has) FindClose(h); else if (unknown) NoDest(d, err);
      string sp = System.IO.Path.GetDirectoryName(s), dp = System.IO.Path.GetDirectoryName(d);
      Count(f, has, o, d, unknown, s, Remove && has && sp != null && dp != null && TwoPlaces(sp, dp));
    }
    // Open with extended paths just like the directory walk. Do not read through
    // a writer while checking a file. Check cancellation between blocks.
    byte[] block;
    byte[] Digest(string path) {
      var h = new Microsoft.Win32.SafeHandles.SafeFileHandle(CreateFileW(Long(path), 0x80000000, 1, IntPtr.Zero, 3, 0x08000000, IntPtr.Zero), true);
      if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
      using (h)
      using (var stream = new FileStream(h, FileAccess.Read))
      using (var sha = SHA256.Create()) {
        if (block == null) block = new byte[1024 * 1024];
        int n;
        while (!Cancel && (n = stream.Read(block, 0, block.Length)) > 0) sha.TransformBlock(block, 0, n, block, 0);
        sha.TransformFinalBlock(block, 0, 0);
        return sha.Hash;
      }
    }
    bool VerifyPair(string from, string where) {
      Current = where;
      try {
        if (BitConverter.ToString(Digest(from)) == BitConverter.ToString(Digest(where)) && !Cancel) { Checked++; return true; }
        if (!Cancel) Problems.Add("SHA-256 mismatch: " + where);
      } catch (Exception e) { Problems.Add("Cannot verify " + where + " (" + e.Message + ")"); }
      return false;
    }
    delegate uint Progress(long total, long done, long size, long copied, uint index, uint reason, IntPtr src, IntPtr dst, IntPtr data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CopyFileExW(string source, string target, Progress progress, IntPtr data, IntPtr cancel, uint flags);
    string CopyBeside(string from, string where) {
      int dot = where.LastIndexOf('.');
      if (dot <= where.LastIndexOf('\\') + 1) dot = where.Length;
      for (int i = 2; !Cancel; i++) {
        string name = where.Insert(dot, " (" + i + ")");
        // COPY_FILE_FAIL_IF_EXISTS also protects a name created after the scan.
        if (GetFileAttributesW(Long(name)) != None || Before.Contains(name) || Transfer.Conflicts.ContainsKey(name)) continue;
        Current = name;
        if (CopyFileExW(Long(from), Long(name), delegate { return Cancel ? 1u : 0u; }, IntPtr.Zero, IntPtr.Zero, 1)) {
          Transfer.Copies[where] = name;
          return name;
        }
        int err = Marshal.GetLastWin32Error();
        if (err == 80 || err == 183) continue;
        Problems.Add(name + " (" + new System.ComponentModel.Win32Exception(err).Message + ")");
        break;
      }
      return null;
    }
    void Count(FindData f, bool has, FindData o, string where, bool unknown, string from, bool take) {
      if (has && (o.Attr & 0x10) != 0) { Clashes.Add(where + "  (a folder is in the way of this file)"); return; }
      long z = Size(f); Files++; Bytes += z;
      if (unknown) return;                                            // neither new nor existing: never in Fresh
      string original = where;
      bool checking = Transfer != null && (Before != null || Remove);
      if (checking && Transfer.Skip(where)) { if (Remove) DiffFiles++; return; }
      if (checking && Transfer.Mode == "both" && Transfer.Conflicts.ContainsKey(where)) {
        string other;
        if (!Transfer.Copies.TryGetValue(where, out other) && !Remove) other = CopyBeside(from, where);
        if (other == null) { Failed[original] = from; DiffFiles++; return; }
        where = other;
        IntPtr h = FindFirstFileW(Long(where), out o);
        has = h != Bad;
        if (has) FindClose(h);
      }
      if (!has) { NewFiles++; NewBytes += z; if (Before == null) Fresh.Add(where); if (Missing.Count < 200) Missing.Add(where); if (checking) Failed[original] = from; return; }
      bool ours = Before != null && Before.Contains(where);
      // Same rule as robocopy /FFT: times within two seconds are equal. With /DST also one hour apart, give or take
      // two seconds, either way. Not for files this copy created: an unfinished one has full size and the time "now",
      // so for a source saved an hour ago it would pass as complete.
      long late = Time(f) - Time(o), off = Math.Abs(late);
      bool sameTime = off <= 20000000 || (Dst && !ours && Math.Abs(off - 36000000000) <= 20000000);
      if (IsLink(o) || (o.Attr & 0x10) != 0) { Clashes.Add(where + " (not a regular file)"); return; }
      if (Size(o) == z && sameTime) {
        if (checking && Transfer.Verify && !VerifyPair(from, where)) {
          Failed[original] = from; Transfer.Repair.Add(original); DiffFiles++; return;
        }
        SameFiles++; if (take && !Cancel) Drop(from); return;
      }
      if (checking) Failed[original] = from;
      else if (Transfer != null) Transfer.Conflicts[where] = !sameTime && late > 0;
      if (ours) Unfinished.Add(where);
      long grow = Math.Max(0, z - Size(o));
      DiffFiles++; DiffBytes += z; DiffGrow += grow; if (Differs.Count < 200) Differs.Add(where);
      // Same rule as robocopy /XO /XC: newer only when the time is not equal and later.
      if (!sameTime && late > 0) { NewerFiles++; NewerBytes += z; NewerGrow += grow; }
    }
  }
  // What a folder is stored on: network, ssd, hdd, usb or unknown. Only asks Windows; no admin, reads no data.
  // Counter discovery can block. Only publish text to the dispatcher, never wait on it.
  public sealed class DiskActivity {
    public volatile string Text = "Measuring drive activity...";
    public volatile bool Stop;
    public DiskActivity(string source, string target) {
      ThreadPool.QueueUserWorkItem(delegate {
        Thread.Sleep(500);
        if (Stop) return;
        try { Measure(source, target); }
        catch { Text = "Drive activity unavailable"; }
      });
    }
    static string Instance(string[] names, string drive) {
      foreach (string name in names)
        foreach (string part in name.Split(' '))
          if (drive.Equals(part, StringComparison.OrdinalIgnoreCase)) return name;
      return null;
    }
    public static string Describe(string source, string target, int read, int write, bool shared) {
      if (shared) {
        string drives = source == target ? source : source + " and " + target;
        return (read >= 90 ? "Likely bottleneck: shared disk " : "Shared disk ") + drives + " (" + read + "% active)";
      }
      if (read >= 90 && read - write >= 15) return "Likely bottleneck: source " + source + " (" + read + "% active)";
      if (write >= 90 && write - read >= 15) return "Likely bottleneck: destination " + target + " (" + write + "% active)";
      return (read >= 90 && write >= 90 ? "Both drives busy" : "No clear drive bottleneck") +
        "  |  " + source + " " + read + "% active, " + target + " " + write + "% active";
    }
    static int Active(System.Diagnostics.PerformanceCounter idle) {
      return Math.Max(0, Math.Min(100, (int)Math.Round(100 - idle.NextValue())));
    }
    void Measure(string source, string target) {
      string a = Drive.Letter(source), b = Drive.Letter(target);
      if (a == null || b == null) { Text = "Drive activity unavailable for this path"; return; }
      string[] names = new System.Diagnostics.PerformanceCounterCategory("PhysicalDisk").GetInstanceNames();
      string src = Instance(names, a), dst = Instance(names, b);
      if (src == null || dst == null) { Text = "Drive activity unavailable"; return; }
      using (var first = new System.Diagnostics.PerformanceCounter("PhysicalDisk", "% Idle Time", src, true))
      using (var second = src == dst ? null : new System.Diagnostics.PerformanceCounter("PhysicalDisk", "% Idle Time", dst, true)) {
        first.NextValue();
        if (second != null) second.NextValue();
        while (!Stop) {
          Thread.Sleep(1500);
          if (Stop) return;
          int busy = Active(first);
          Text = Describe(a, b, busy, second == null ? busy : Active(second), second == null);
        }
      }
    }
  }
  public static class Drive {
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)] static extern int WNetGetConnectionW(string local, System.Text.StringBuilder remote, ref int size);
    public static string Mount(string path) {
      string root = Path.GetPathRoot(path);
      var b = new System.Text.StringBuilder(1024);
      if (path.StartsWith(@"\\") || GetDriveTypeW(root) == 4 || !GetVolumePathNameW(path, b, b.Capacity)) return root;
      return b.ToString();
    }
    public static string Identity(string path) {
      string root = Path.GetPathRoot(path);
      if (path.StartsWith(@"\\")) return root.TrimEnd('\\').ToUpperInvariant();
      var b = new System.Text.StringBuilder(1024);
      if (GetDriveTypeW(root) == 4) {
        int size = b.Capacity;
        return WNetGetConnectionW(root.Substring(0, 2), b, ref size) == 0 ? b.ToString().TrimEnd('\\').ToUpperInvariant() : null;
      }
      if (!GetVolumePathNameW(path, b, b.Capacity)) return null;
      var vol = new System.Text.StringBuilder(128);
      return GetVolumeNameForVolumeMountPointW(b.ToString(), vol, vol.Capacity) ? vol.ToString() : null;
    }
    public static string Resource(string identity) {
      if (!identity.StartsWith(@"\\?\Volume", StringComparison.OrdinalIgnoreCase)) return identity;
      IntPtr h = CreateFileW(identity.TrimEnd('\\'), 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
      if (h == new IntPtr(-1)) return identity;
      try {
        // IOCTL_STORAGE_GET_DEVICE_NUMBER: partitions on one disk share the device number.
        Query q = new Query(); byte[] result = new byte[12]; int got;
        if (DeviceIoControl(h, 0x2D1080, ref q, 0, result, result.Length, out got, IntPtr.Zero) && got == 12)
          return "disk-" + BitConverter.ToUInt32(result, 0) + "-" + BitConverter.ToUInt32(result, 4);
        return identity;
      } finally { CloseHandle(h); }
    }
    [StructLayout(LayoutKind.Sequential)] struct Query { public int Id, Type, Extra; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr p, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(IntPtr h, uint c, ref Query q, int ql, byte[] o, int ol, out int got, IntPtr v);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumePathNameW(string p, System.Text.StringBuilder b, int n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumeNameForVolumeMountPointW(string p, System.Text.StringBuilder b, int n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern uint GetDriveTypeW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumeInformationW(string p, IntPtr name, int nl, IntPtr serial, IntPtr max, IntPtr flags, System.Text.StringBuilder fs, int fl);
    // FAT and FAT32 keep local time, so after a clock change every file there looks one hour off. exFAT and NTFS do not.
    public static bool IsFat(string path) {
      System.Text.StringBuilder root = new System.Text.StringBuilder(1024), fs = new System.Text.StringBuilder(64);
      if (path.StartsWith(@"\\") || !GetVolumePathNameW(path, root, 1024) || GetDriveTypeW(root.ToString()) == 4) return false;
      if (!GetVolumeInformationW(root.ToString(), IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, fs, 64)) return false;
      string n = fs.ToString().ToUpperInvariant(); return n == "FAT" || n == "FAT32";
    }
    static byte[] Ask(IntPtr h, int id, int size) {
      Query q = new Query(); q.Id = id; byte[] o = new byte[size]; int got;
      return DeviceIoControl(h, 0x2D1400, ref q, 12, o, size, out got, IntPtr.Zero) && got >= 9 ? o : null;
    }
    public static string Letter(string path) {
      var root = new System.Text.StringBuilder(1024);
      if (path.StartsWith(@"\\") || !GetVolumePathNameW(path, root, 1024) || root.Length != 3 ||
          GetDriveTypeW(root.ToString()) == 4) return null;
      return root.ToString(0, 2).ToUpperInvariant();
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
  // One lock per physical device or network share. Never wait on the UI thread,
  // and never hold a subset of the locks while another paste is ahead of us.
  public sealed class CopyQueue : IDisposable {
    readonly List<Mutex> locks = new List<Mutex>();
    int held;
    public CopyQueue(string[] resources) {
      var unique = new SortedSet<string>(resources, StringComparer.OrdinalIgnoreCase);
      using (var sha = SHA256.Create()) {
        foreach (string r in unique) {
          string key = BitConverter.ToString(sha.ComputeHash(System.Text.Encoding.UTF8.GetBytes(r.ToUpperInvariant())));
          locks.Add(new Mutex(false, @"Local\RoboPaste-" + key));
        }
      }
    }
    public bool TryEnter() {
      while (held < locks.Count) {
        try { if (!locks[held].WaitOne(0)) { Release(); return false; } }
        catch (AbandonedMutexException) { } // previous window closed unexpectedly
        held++;
      }
      return true;
    }
    void Release() { while (held > 0) locks[--held].ReleaseMutex(); }
    public void Dispose() { Release(); foreach (Mutex m in locks) m.Dispose(); locks.Clear(); }
  }
  public sealed class ConnectionCheck {
    public volatile bool Done;
    public string Missing, Changed;
    public ConnectionCheck(string[] paths, string[] identities) {
      ThreadPool.QueueUserWorkItem(delegate {
        try {
          for (int i = 0; i < paths.Length; i++) {
            string p = paths[i];
            if (!Directory.Exists(p)) { Missing = p; break; }
            if (String.IsNullOrEmpty(identities[i]) || !String.Equals(Drive.Identity(p), identities[i], StringComparison.OrdinalIgnoreCase)) { Changed = p; break; }
          }
        } catch (Exception e) { Changed = e.Message; }
        finally { Done = true; }
      });
    }
  }
  public static class Native {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool DeleteFileW(string p);
    static string Long(string p) { return p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p; }
    public static bool DeleteFile(string p) {
      string q = Long(p);
      for (int i = 0; i < 10; i++) { if (DeleteFileW(q)) return true; Thread.Sleep(200); }
      return false;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool MoveFileExW(string from, string to, uint flags);
    // Cut and paste on one drive: a rename, nothing is copied. Fails (and changes nothing) when the name is taken at
    // the destination or when that is another drive; no flags, so Windows never copies or replaces here.
    public static bool Rename(string from, string to) {
      return MoveFileExW(Long(from), Long(to), 0);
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

    // Windows ends every process in this job when the last handle to the job closes. Only this process has one, so
    // the robocopy it started goes away with it, also when it is killed.
    [StructLayout(LayoutKind.Sequential)] struct JobLimits {
      public long ProcTime, JobTime; public uint Flags; public UIntPtr MinSet, MaxSet; public uint Active; public UIntPtr Affinity; public uint Priority, Sched;
      public Io Used; public UIntPtr ProcMem, JobMem, PeakProc, PeakJob;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr security, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int kind, ref JobLimits l, int size);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    static readonly object JobLock = new object();
    static IntPtr job;                                                // never closed on purpose
    public static bool KillWithMe(IntPtr processHandle) {
      try {
        lock (JobLock) {
          if (job == IntPtr.Zero) {
            IntPtr j = CreateJobObjectW(IntPtr.Zero, null); if (j == IntPtr.Zero) return false;
            JobLimits l = new JobLimits(); l.Flags = 0x2000;          // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(j, 9, ref l, Marshal.SizeOf(typeof(JobLimits)))) { CloseHandle(j); return false; }
            job = j;
          }
          return AssignProcessToJobObject(job, processHandle);
        }
      } catch { return false; }
    }

    // The command line of the process that started this one, exactly as it was given. '' when it cannot be read.
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int kind, IntPtr b, int size, out int got);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    public static string ParentCommand() {
      const int Room = 70000;                                         // the longest command line is 32767 characters
      IntPtr b = IntPtr.Zero, h = IntPtr.Zero; int got;
      try {
        b = Marshal.AllocHGlobal(Room);
        if (NtQueryInformationProcess(GetCurrentProcess(), 0, b, 6 * IntPtr.Size, out got) != 0) return "";
        h = OpenProcess(0x1000, false, Marshal.ReadIntPtr(b, 5 * IntPtr.Size).ToInt32());
        if (h == IntPtr.Zero || NtQueryInformationProcess(h, 60, b, Room, out got) != 0) return "";
        return Marshal.PtrToStringUni(Marshal.ReadIntPtr(b, IntPtr.Size), (ushort)Marshal.ReadInt16(b) / 2);
      } catch { return ""; }
      finally { if (h != IntPtr.Zero) CloseHandle(h); if (b != IntPtr.Zero) Marshal.FreeHGlobal(b); }
    }

    // Started through conhost, Windows does not see our window as the answer to the click and leaves the keyboard focus where
    // it was. Takes it over from the window that was in front at the start, but not when the user has gone elsewhere since.
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr w);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, IntPtr pid);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool on);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    public static void TakeFront(IntPtr mine, IntPtr from) {
      IntPtr now = GetForegroundWindow();
      if (now == mine || (now != from && IsWindow(from))) return;
      uint me = GetCurrentThreadId(), other = now == IntPtr.Zero ? 0 : GetWindowThreadProcessId(now, IntPtr.Zero);
      bool on = other != 0 && other != me && AttachThreadInput(me, other, true);
      SetForegroundWindow(mine);
      if (on) AttachThreadInput(me, other, false);
    }
  }
  // The Ctrl+V helper. No keyboard hook: a hotkey, held only while it is wanted.
  public static class Paste {
    delegate void WinEvent(IntPtr hook, uint e, IntPtr w, int obj, int child, uint thread, uint time);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr m, WinEvent f, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] static extern bool AddClipboardFormatListener(IntPtr w);
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr w, int id, uint mod, uint key);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr w, int id);
    [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr w, uint m, IntPtr a, IntPtr b);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr w, System.Text.StringBuilder b, int n);
    [DllImport("user32.dll")] static extern IntPtr GetParent(IntPtr w);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, IntPtr pid);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern bool IsClipboardFormatAvailable(uint f);
    [DllImport("user32.dll")] static extern bool OpenClipboard(IntPtr w);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("user32.dll")] static extern IntPtr GetClipboardData(uint f);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint RegisterClipboardFormatW(string n);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr h);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern uint DragQueryFileW(IntPtr h, uint i, System.Text.StringBuilder b, uint n);
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct Pt { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct Mon { public int Size; public Rect All, Work; public uint Flags; }
    [StructLayout(LayoutKind.Sequential)] struct Gui { public int Size, Flags; public IntPtr Active, Focus, Capture, Menu, Move, Caret; public Rect C; }
    [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref Gui g);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr w, out Rect r);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Pt p);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(Pt p, uint f);
    [DllImport("user32.dll")] static extern bool GetMonitorInfoW(IntPtr m, ref Mon i);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr w, IntPtr after, int x, int y, int cx, int cy, uint f);
    [StructLayout(LayoutKind.Sequential)] struct Mouse { public int X, Y; public uint Data, Flags, Time; public IntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)] struct Key { public ushort Vk, Scan; public uint Flags, Time; public IntPtr Extra; }
    [StructLayout(LayoutKind.Explicit)] struct Both { [FieldOffset(0)] public Mouse M; [FieldOffset(0)] public Key K; }
    [StructLayout(LayoutKind.Sequential)] struct Input { public uint Type; public Both U; }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, Input[] i, int size);

    public const int Look = 0x8001, Settings = 0x8002;                // messages to the helper: something changed; read the settings again
    static WinEvent keep; static bool armed;                          // keep: Windows holds a pointer to it
    public static void Listen(IntPtr me) {
      AddClipboardFormatListener(me);
      keep = delegate { PostMessageW(me, Look, IntPtr.Zero, IntPtr.Zero); };
      SetWinEventHook(3, 3, IntPtr.Zero, keep, 0, 0, 0);              // another window came to the front
    }
    public static bool Arm(IntPtr me, bool want) {
      if (want && !armed) armed = RegisterHotKey(me, 1, 0x4002, 0x56);   // Ctrl + V, once per press
      else if (!want && armed) { UnregisterHotKey(me, 1); armed = false; }
      return armed;
    }
    // The helper is found by the name of its window, which nobody sees. false: none is running.
    public static bool Tell(string name, int message) {
      IntPtr w = FindWindowExW(new IntPtr(-3), IntPtr.Zero, null, name);
      return w != IntPtr.Zero && (message == 0 || PostMessageW(w, (uint)message, IntPtr.Zero, IntPtr.Zero));
    }
    static string Class(IntPtr w) { System.Text.StringBuilder b = new System.Text.StringBuilder(256); GetClassNameW(w, b, 256); return b.ToString(); }
    public static bool IsDesktop(IntPtr w) { string c = Class(w); return c == "Progman" || c == "WorkerW"; }
    public static bool IsExplorer(IntPtr w) { return w != IntPtr.Zero && (Class(w) == "CabinetWClass" || IsDesktop(w)); }
    public static bool HasFiles() { return IsClipboardFormatAvailable(15); }
    // The list of files that has the keyboard, or zero: in the address bar, the search box, the folder tree or while a name
    // is being typed, Ctrl+V means something else.
    public static IntPtr View(IntPtr top) {
      Gui g = new Gui(); g.Size = Marshal.SizeOf(typeof(Gui));
      if (!GetGUIThreadInfo(GetWindowThreadProcessId(top, IntPtr.Zero), ref g)) return IntPtr.Zero;
      IntPtr w = g.Focus; string c = Class(w);
      if (c != "DirectUIHWND" && c != "SysListView32" && c != "SHELLDLL_DefView") return IntPtr.Zero;
      for (int i = 0; i < 8 && w != IntPtr.Zero; i++) { if (Class(w) == "SHELLDLL_DefView") return w; w = GetParent(w); }
      return IntPtr.Zero;
    }
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("6D5140C1-7436-11CE-8034-00AA006009FA")] interface IServices {
      [PreserveSig] int QueryService(ref Guid service, ref Guid kind, [MarshalAs(UnmanagedType.Interface)] out object o);
    }
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E2-0000-0000-C000-000000000046")] interface IBrowser {
      void GetWindow(out IntPtr w); void a(); void b(); void c(); void d(); void e(); void f(); void g(); void h(); void i(); void j(); void k();
      [PreserveSig] int QueryActiveShellView([MarshalAs(UnmanagedType.Interface)] out object view);
    }
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E3-0000-0000-C000-000000000046")] interface IView { void GetWindow(out IntPtr w); }
    // The list of files that belongs to one entry of Shell.Application.Windows(). Every tab is an entry, so this tells tabs apart.
    public static IntPtr ViewOf(object window) {
      try {
        Guid top = new Guid("4C96BE40-915C-11CF-99D3-00AA004AE837"), kind = typeof(IBrowser).GUID; object b, v; IntPtr w;
        if (((IServices)window).QueryService(ref top, ref kind, out b) != 0 || ((IBrowser)b).QueryActiveShellView(out v) != 0) return IntPtr.Zero;
        ((IView)v).GetWindow(out w); return w;
      } catch { return IntPtr.Zero; }
    }
    // What is on the clipboard; null when it cannot be read.
    public static string[] Files(IntPtr me, out bool cut) {
      cut = false; bool open = false;
      for (int i = 0; i < 5 && !(open = OpenClipboard(me)); i++) Thread.Sleep(20);
      if (!open) return null;
      try {
        IntPtr h = GetClipboardData(15); if (h == IntPtr.Zero) return null;
        string[] all = new string[DragQueryFileW(h, 0xFFFFFFFF, null, 0)];
        for (uint i = 0; i < all.Length; i++) { uint n = DragQueryFileW(h, i, null, 0) + 1; System.Text.StringBuilder b = new System.Text.StringBuilder((int)n); DragQueryFileW(h, i, b, n); all[i] = b.ToString(); }
        IntPtr e = GetClipboardData(RegisterClipboardFormatW("Preferred DropEffect"));
        if (e != IntPtr.Zero) { IntPtr p = GlobalLock(e); if (p != IntPtr.Zero) { cut = (Marshal.ReadByte(p) & 2) != 0; GlobalUnlock(e); } }
        return all;
      } finally { CloseClipboard(); }
    }
    static Input Press(ushort vk, ushort scan, bool up) { Input i = new Input(); i.Type = 1; i.U.K.Vk = vk; i.U.K.Scan = scan; i.U.K.Flags = up ? 2u : 0u; return i; }
    // Gives the keystroke back to Windows, in that window and no other. The hotkey must be off, or it would come straight back here.
    public static bool Send(IntPtr me, IntPtr to) {
      Arm(me, false);
      if (GetForegroundWindow() != to) SetForegroundWindow(to);
      for (int i = 0; i < 100 && GetForegroundWindow() != to; i++) Thread.Sleep(10);
      if (GetForegroundWindow() != to) return false;
      bool held = (GetAsyncKeyState(0x11) & 0x8000) != 0; List<Input> k = new List<Input>();
      k.Add(Press(0x56, 0x2F, true));                                 // its first press went to the hotkey
      if (!held) k.Add(Press(0x11, 0x1D, false));
      k.Add(Press(0x56, 0x2F, false)); k.Add(Press(0x56, 0x2F, true));
      if (!held) k.Add(Press(0x11, 0x1D, true));
      return SendInput((uint)k.Count, k.ToArray(), Marshal.SizeOf(typeof(Input))) == k.Count;
    }
    public static void MayTakeFront(int pid) { AllowSetForegroundWindow(pid); }
    // In the middle of that window (for the desktop: of the screen with the mouse), and always completely on the screen.
    public static void Center(IntPtr w, IntPtr over) {
      Rect a, b; Pt p; Mon m = new Mon(); m.Size = Marshal.SizeOf(typeof(Mon)); bool desk = IsDesktop(over);
      if (!GetWindowRect(w, out a) || !GetWindowRect(over, out b)) return;
      if (desk) GetCursorPos(out p); else { p.X = (b.L + b.R) / 2; p.Y = (b.T + b.B) / 2; }
      if (!GetMonitorInfoW(MonitorFromPoint(p, 2), ref m)) return;
      if (desk) { p.X = (m.Work.L + m.Work.R) / 2; p.Y = (m.Work.T + m.Work.B) / 2; }
      int wide = a.R - a.L, high = a.B - a.T;
      SetWindowPos(w, IntPtr.Zero, Math.Max(m.Work.L, Math.Min(m.Work.R - wide, p.X - wide / 2)), Math.Max(m.Work.T, Math.Min(m.Work.B - high, p.Y - high / 2)), 0, 0, 0x15);
    }
  }
  public static class Dpi {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  }
}
'@
# Compiling takes most of a second, so the result is kept in $AppDir under a name that changes with the code. It is
# loaded from memory, which leaves the file free to be deleted. Whatever goes wrong here, the plain compile below still works.
# Not for tests (unless they chose the folder themselves) and not when uninstalling: neither should leave files behind.
if (-not $LibOnly -and -not $Uninstall -and ($env:ROBOPASTE_APPDIR -or -not $ResultFile)) {
    $tmp = ''
    try {
        $sha = New-Object Security.Cryptography.SHA256CryptoServiceProvider
        $dll = Join-Path $AppDir ('RoboPaste.' + [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Code)), 0, 8).Replace('-','').ToLowerInvariant() + '.dll')
        if ([IO.File]::Exists($dll)) { try { [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll)) } catch { } }
        if (-not ('RoboPaste.Scan' -as [type])) {
            [void][IO.Directory]::CreateDirectory($AppDir)
            $tmp = Join-Path $AppDir ('RoboPaste.build-' + [guid]::NewGuid().ToString('N') + '.dll')
            Add-Type -TypeDefinition $Code -OutputAssembly $tmp -ErrorAction Stop
            [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($tmp))
            if ([IO.File]::Exists($dll)) { [IO.File]::Delete($dll) }  # it did not load
            [IO.File]::Move($tmp, $dll)                               # fails when another window was first: fine
            foreach ($f in [IO.Directory]::GetFiles($AppDir, 'RoboPaste.*.dll')) {
                # A fresh build-* file belongs to a window that is starting right now.
                if ($f -ine $dll -and ($f -notlike '*\RoboPaste.build-*' -or [IO.File]::GetLastWriteTimeUtc($f) -lt [datetime]::UtcNow.AddHours(-1))) { try { [IO.File]::Delete($f) } catch { } }
            }
        }
    } catch { }
    if ($tmp) { try { [IO.File]::Delete($tmp) } catch { } }
}
if (-not ('RoboPaste.Scan' -as [type])) { Add-Type -TypeDefinition $Code -ErrorAction Stop }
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
        [void]$items.Add([pscustomobject]@{ Source=$s; Target=$target; IsDir=$dir; Root=$root; Leaf=$leaf; Keep=0L; State='' })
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
        if (-not $roots.ContainsKey($where)) { $roots[$where] = 1; @{ Name=$root.TrimEnd('\'); Kind=[RoboPaste.Drive]::Kind($where); Fat=[RoboPaste.Drive]::IsFat($where) } }
    }
}

function Get-Jobs($Plan, [string]$Mode, [bool]$Unbuffered, [int]$Count = $Threads, [bool]$Network = $false, [bool]$Dst = $false, [bool]$Resume = $false) {
    # One robocopy command line per folder; loose files are grouped by the folder they are in.
    $retry = if ($Network) { '/R:5 /W:5' } else { '/R:2 /W:2' }
    $sw = "/COPY:DAT /DCOPY:DAT /MT:$Count $retry /FFT /XJ /NP /NDL /NJH /NJS /BYTES /FP"
    if ($Resume) { $sw += ' /Z' }
    elseif ($Unbuffered -and -not $Network) { $sw += ' /J' }
    if ($Dst) { $sw += ' /DST' }      # the scan must run with Dst too, or the two disagree
    if ($Mode -eq 'newer') { $sw += ' /XC /XO' } elseif ($Mode -in 'skip','both') { $sw += ' /XC /XN /XO' }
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

function Get-Steps($Plan, [bool]$Cut) {
    # What is copied, checked and (after Cut) removed together. A copy is one step. A move takes every folder by itself, so
    # that a finished one is really moved when the rest is cancelled; the loose files are the last step.
    $sets = New-Object Collections.ArrayList
    $dirs = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in $Plan.Items) { if ($i.IsDir) { [void]$dirs.Add($i.Source) } }
    # Search results can hold a folder and something inside it. Removing the one would take the other away before it is copied.
    $nested = $false
    foreach ($i in $Plan.Items) { $up = [IO.Path]::GetDirectoryName($i.Source); while ($up -and -not $nested) { $nested = $dirs.Contains($up); $up = [IO.Path]::GetDirectoryName($up) } }
    if (-not $Cut -or $nested) { [void]$sets.Add($Plan.Items) } else {
        foreach ($i in $Plan.Items) { if ($i.IsDir) { [void]$sets.Add(@($i)) } }
        $loose = @($Plan.Items | Where-Object { -not $_.IsDir }); if ($loose.Count) { [void]$sets.Add($loose) }
    }
    foreach ($s in $sets) { @{ Plan=@{ Items=@($s); Dest=$Plan.Dest }; End=0; Exit=0 } }
}

function New-Scan($Plan, $Before, [bool]$Dst = $false, [bool]$Remove = $false, $Transfer = $null) {
    $s = New-Object RoboPaste.Scan; $s.Dst = $Dst; $s.Remove = $Remove
    $s.Transfer = $Transfer
    if ($null -ne $Before) { $s.Before = $Before }
    $s.Start([string[]]@($Plan.Items | ForEach-Object Source), [string[]]@($Plan.Items | ForEach-Object Target), [bool[]]@($Plan.Items | ForEach-Object IsDir))
    $s
}

function Get-Endpoints($Plan) {
    $paths = @($Plan.Dest) + @($Plan.Items | ForEach-Object {
        if ($_.IsDir) { $_.Source } else { [IO.Path]::GetDirectoryName($_.Source) }
    })
    foreach ($path in ($paths | Sort-Object -Unique)) {
        $id = [RoboPaste.Drive]::Identity($path)
        $resource = if ($id) { [RoboPaste.Drive]::Resource($id) } else { [IO.Path]::GetPathRoot($path) }
        [pscustomobject]@{ Path=$path; Mount=[RoboPaste.Drive]::Mount($path); Identity=$id; Resource=$resource }
    }
}
function Get-RetryJobs($Step, $Transfer, [bool]$Dst, [bool]$Resume) {
    # Keep relative destinations even when several subfolders have a file of the same name.
    foreach ($entry in $Step.Retry.GetEnumerator()) {
        $target = $entry.Key
        if ($Transfer.Skip($target)) { continue }
        if ($Transfer.Mode -eq 'both' -and $Transfer.Conflicts.ContainsKey($target)) {
            # CopyBeside chooses another free name during the check.
            [void]$Transfer.Copies.Remove($target)
            continue
        }
        $file = @{ Source=$entry.Value; Leaf=[IO.Path]::GetFileName($target); IsDir=$false }
        $plan = @{ Items=@($file); Dest=[IO.Path]::GetDirectoryName($target) }
        $job = Get-Jobs $plan 'overwrite' $false 1 $false $Dst $Resume
        # An explicitly confirmed retry must also repair equal-size, equal-date corruption.
        if ($Transfer.Repair.Contains($target)) { $job += ' /IS' }
        $job
    }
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
    # Written next to it and then swapped in, so an interrupted copy never leaves half a script behind.
    $tmp = "$target.$PID.tmp"; $old = "$target.$PID.old.tmp"     # own names: two windows can install at once
    try {
        if ($ScriptPath -ine $target) { Copy-Item -LiteralPath $ScriptPath -Destination $tmp -Force -ErrorAction Stop }
        # A window running the installed copy removed it and is adding it again: put back what it kept.
        elseif (-not [IO.File]::Exists($target) -and $script:RemovedCopy) { [IO.File]::WriteAllBytes($tmp, $script:RemovedCopy) }
        if ([IO.File]::Exists($tmp)) {
            [IO.File]::SetAttributes($tmp, 'Normal')     # a read-only source would block the next update
            if ([IO.File]::Exists($target)) { [IO.File]::SetAttributes($target, 'Normal'); [IO.File]::Replace($tmp, $target, $old) }
            else { [IO.File]::Move($tmp, $target) }
        }
    } finally {
        # Windows can fail half-way through a swap, with the old script already moved aside: put that one back.
        if (-not [IO.File]::Exists($target) -and [IO.File]::Exists($old)) { try { [IO.File]::Move($old, $target) } catch { } }
        if ([IO.File]::Exists($target)) { foreach ($f in $tmp, $old) { try { [IO.File]::Delete($f) } catch { } } }
    }
    if (-not [IO.File]::Exists($target)) { throw 'The RoboPaste script is missing. Open START HERE from a downloaded copy.' }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # conhost --headless gives PowerShell a console without a window. -WindowStyle Hidden only hides one that has already flashed up.
    $con = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $run = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`""
    $icon = Join-Path $env:SystemRoot 'System32\shell32.dll,-16763'
    foreach ($k in $MenuKeys) {
        $var = if ($k -like '*Background*') { '%V' } else { '%1' }
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($k)
        $key.SetValue('MUIVerb', 'Paste with Robocopy'); $key.SetValue('Position', 'Top'); $key.SetValue('Icon', 'shell32.dll,-16763')
        # Single = only shown with exactly one item selected. In the empty space of a folder nothing is, so there it hides
        # the entry altogether. Versions up to v0.3 set it there too, so take it out as well.
        if ($k -like '*Background*') { $key.DeleteValue('MultiSelectModel', $false) } else { $key.SetValue('MultiSelectModel', 'Single') }
        $cmd = $key.CreateSubKey('command')
        $cmd.SetValue('', "`"$con`" $run -Dest `"$var\.`"")
        $cmd.Close(); $key.Close()
    }
    # A PC that blocks COM gets no Start menu entry; everything else still works there.
    try {
        [void][IO.Directory]::CreateDirectory($StartMenuDir)
        $link = (New-Object -ComObject WScript.Shell -ErrorAction Stop).CreateShortcut((Join-Path $StartMenuDir 'RoboPaste.lnk'))
        $link.TargetPath = $con; $link.Arguments = $run; $link.IconLocation = $icon; $link.WorkingDirectory = $env:USERPROFILE
        $link.Save()
    } catch { }
    $size = 0; foreach ($f in [IO.Directory]::GetFiles($AppDir, 'RoboPaste*')) { $size += (New-Object IO.FileInfo $f).Length }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($UninstallKey)
    $values = @{ DisplayName='RoboPaste'; DisplayVersion=$ScriptVersion.TrimStart('v'); Publisher='Rubin IT and pupontech'; DisplayIcon=$icon
                 InstallLocation=$AppDir; URLInfoAbout='https://github.com/pupontech/RoboPaste'; UninstallString="`"$con`" $run -Uninstall -Ask"
                 NoModify=1; NoRepair=1; EstimatedSize=[int][Math]::Ceiling($size / 1KB) }
    foreach ($n in $values.Keys) { $key.SetValue($n, $values[$n]) }      # an int is stored as a DWORD
    $key.Close()
    if ((Get-PasteSettings).On) { try { Set-PasteWatch $true } catch { } }     # after an update: the helper has to run the new version
}
function Start-InstalledCopy {
    # Opens the installed copy again, the same way its Start menu shortcut does, with no arguments.
    $target = Join-Path $AppDir 'RoboPaste.ps1'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $con = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $run = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`""
    Start-Process $con -ArgumentList $run -WorkingDirectory $env:USERPROFILE
}
function Show-Box([string]$Text, [string]$Buttons, [string]$Icon) {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    # Button2 = "No" is what Enter picks. The owner keeps the box in front: there is no window behind it.
    "$([System.Windows.Forms.MessageBox]::Show((New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }), $Text, 'RoboPaste', $Buttons, $Icon, $(if ($Buttons -eq 'YesNo') { 'Button2' } else { 'Button1' })))"
}
function Get-PasteSettings {
    # On: offer RoboPaste on Ctrl+V. Ask: every time; otherwise Choice is what happens without asking. In a file of its own,
    # so that a window that saves its update settings later on does not put an old answer back.
    $s = [pscustomobject]@{ On=$false; Ask=$true; Choice='robopaste' }
    try {
        $j = [IO.File]::ReadAllText((Join-Path $AppDir 'paste.json')) | ConvertFrom-Json
        if ($j.On -is [bool]) { $s.On = $j.On }
        if ($j.Ask -is [bool]) { $s.Ask = $j.Ask }
        if ($j.Choice -in 'robopaste','windows') { $s.Choice = [string]$j.Choice }
    } catch { }
    $s
}
function Save-PasteSettings($s) {
    [IO.File]::WriteAllText((Join-Path $AppDir 'paste.json'), (ConvertTo-Json ([ordered]@{ On=[bool]$s.On; Ask=[bool]$s.Ask; Choice=[string]$s.Choice })))
    [void][RoboPaste.Paste]::Tell((Get-WatchName), [RoboPaste.Paste]::Settings)
}
function Get-WatchName { "RoboPaste.Watch $AppDir" }
function Set-PasteWatch([bool]$On) {
    $target = Join-Path $AppDir 'RoboPaste.ps1'; $user = [Microsoft.Win32.Registry]::CurrentUser
    $key = if ($On) { $user.CreateSubKey($RunKey) } else { $user.OpenSubKey($RunKey, $true) }     # switching off makes nothing
    try {
        if ($On) {
            $con = Join-Path $env:SystemRoot 'System32\conhost.exe'; $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $run = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`" -Watch"
            $key.SetValue('RoboPaste', "`"$con`" $run")
            Start-Process $con -ArgumentList $run -WorkingDirectory $env:SystemRoot      # it takes the place of one that is running
        } else {
            # Only an entry that is ours.
            if ($key -and "$($key.GetValue('RoboPaste'))".IndexOf("`"$target`"", [StringComparison]::OrdinalIgnoreCase) -ge 0) { $key.DeleteValue('RoboPaste', $false) }
            [void][RoboPaste.Paste]::Tell((Get-WatchName), 0x10)
        }
    } finally { if ($key) { $key.Close() } }
}
function Get-ViewFolder([IntPtr]$Top, [IntPtr]$View) {
    # The folder that list of files shows, or '' when it is not a real folder (This PC, a library, a zip).
    if ([RoboPaste.Paste]::IsDesktop($Top)) { return [Environment]::GetFolderPath('DesktopDirectory') }
    foreach ($w in @((New-Object -ComObject Shell.Application).Windows())) {
        if ($w -and [RoboPaste.Paste]::ViewOf($w) -eq $View) { $p = "$($w.Document.Folder.Self.Path)"; if ([IO.Directory]::Exists($p)) { return $p }; return '' }
    }
    ''
}
function Test-OwnFolder([string[]]$Files, [string]$Folder) {
    # Pasted where they came from: Windows makes a "- Copy", RoboPaste cannot.
    foreach ($f in $Files) { if ("$([IO.Path]::GetDirectoryName($f))".TrimEnd('\') -ieq $Folder.TrimEnd('\')) { return $true } }
    $false
}
function Uninstall-Menu {
    Set-PasteWatch $false
    foreach ($k in $MenuKeys) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($k, $false) }
    if ($StartMenuDir) { $link = Join-Path $StartMenuDir 'RoboPaste.lnk'; if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link -Force -ErrorAction Stop } }
    $target = Join-Path $AppDir 'RoboPaste.ps1'
    if ($ScriptPath -ieq $target -and [IO.File]::Exists($target)) { $script:RemovedCopy = [IO.File]::ReadAllBytes($target) }
    # Only files RoboPaste made itself, by name.
    foreach ($f in @($target, (Join-Path $AppDir 'settings.json'), (Join-Path $AppDir 'paste.json'), (Join-Path $AppDir 'transfer.json')) + @(if ([IO.Directory]::Exists($AppDir)) { [IO.Directory]::GetFiles($AppDir, 'RoboPaste.ps1.*.tmp') })) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction Stop } }
    # The compiled code, then the folder itself, but only when nothing else is in it.
    try {
        foreach ($d in [IO.Directory]::GetFiles($AppDir, 'RoboPaste.*.dll')) { if ($d -like '*.dll') { try { [IO.File]::Delete($d) } catch { } } }
        [IO.Directory]::Delete($AppDir)
    } catch { }
    # Last, so that after a failure above the "Installed apps" entry is still there to try again.
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($UninstallKey, $false)
}
function Get-RealDest([string]$Given, [string]$Parent) {
    # conhost fills in %NAME% in its command line, so a folder really called "%TEMP%" arrives as another path. The right-click
    # command itself still has the real name. Used only when it explains exactly what arrived, and that folder exists.
    if ($Parent -notmatch '^"?[^"]*\\conhost\.exe"? --headless ' -or $Parent -notmatch ' -Dest "([^"]*%[^"]*)"') { return $Given }
    $real = $Matches[1]
    if ($real -ine $Given -and [Environment]::ExpandEnvironmentVariables($real) -ieq $Given -and [IO.Directory]::Exists($real)) { $real } else { $Given }
}
function Test-Menu { $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($MenuKeys[0] + '\command'); if ($k) { $k.Close(); $true } else { $false } }
function Test-MenuCurrent {
    # The menu runs its own copy of this script. True when that copy is this script, or a newer one (never offer to go back). Versions from before v0.1 had a date for a number and count as older.
    $f = Join-Path $AppDir 'RoboPaste.ps1'
    if ($ScriptPath -ieq $f) { return $true }
    if (-not [IO.File]::Exists($f)) { return $false }
    try { $theirs = [IO.File]::ReadAllText($f).Replace("`r`n","`n"); $mine = [IO.File]::ReadAllText($ScriptPath).Replace("`r`n","`n") } catch { return $false }
    if ([string]::Equals($theirs, $mine, [StringComparison]::Ordinal)) { return $true }
    $v = foreach ($t in $theirs, $mine) { if ($t -match '(?m)^\$ScriptVersion = ''v(\d+)\.(\d+)''') { [version]"$($Matches[1]).$($Matches[2])" } else { [version]'0.0' } }
    $v[0] -gt $v[1]
}

$UpdateApi = 'https://api.github.com/repos/pupontech/RoboPaste/releases/latest'
$UpdateDays = 7

function Get-UpdateSettings {
    $s = [pscustomobject]@{ Check=$true; LastCheck=''; Latest='' }
    try {
        $j = [IO.File]::ReadAllText((Join-Path $AppDir 'settings.json')) | ConvertFrom-Json
        if ($j.Check -is [bool]) { $s.Check = $j.Check }
        if ($j.LastCheck -is [string]) { $s.LastCheck = $j.LastCheck }
        if ($j.Latest -is [string] -and $j.Latest -match '^v[0-9]+\.[0-9]+\z') { $s.Latest = $j.Latest }
    } catch { }
    $s
}
function Save-UpdateSettings($s) {
    # No folder means not installed: nothing is remembered, and nothing is left behind.
    try {
        if ([IO.Directory]::Exists($AppDir)) { [IO.File]::WriteAllText((Join-Path $AppDir 'settings.json'), (ConvertTo-Json ([ordered]@{ Check=[bool]$s.Check; LastCheck=[string]$s.LastCheck; Latest=[string]$s.Latest }))) }
    } catch { }
}
function Test-UpdateDue($s, [datetime]$Now) {
    if (-not $s.Check) { return $false }
    $last = [datetime]::MinValue
    if (-not [datetime]::TryParse([string]$s.LastCheck, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal', [ref]$last)) { return $true }
    $age = $Now.ToUniversalTime() - $last
    $age.Ticks -lt 0 -or $age.TotalDays -ge $UpdateDays
}

function ConvertFrom-Release([string]$Json) {
    try { $r = $Json | ConvertFrom-Json } catch { throw 'GitHub sent an answer that could not be read.' }
    $tag = [string]$r.tag_name
    if ($tag -cnotmatch '^v[0-9]{1,9}\.[0-9]{1,9}\z') { throw 'The latest release has no usable version number.' }
    $name = "RoboPaste-$tag.zip"
    $assets = @($r.assets | Where-Object { $_.name -ceq $name })
    if ($assets.Count -ne 1) { throw "The latest release has no file called $name." }
    $a = $assets[0]
    # The whole address, not only its start: "..\" further on would lead somewhere else.
    if ([string]$a.browser_download_url -cne "https://github.com/pupontech/RoboPaste/releases/download/$tag/$name") { throw 'The download address of the update is not the expected one.' }
    if ([string]$a.digest -notmatch '^sha256:([0-9a-f]{64})\z') { throw 'The latest release has no checksum, so it cannot be verified.' }
    $hash = $Matches[1].ToLowerInvariant()
    $size = $a.size -as [long]
    if ($size -le 0 -or $size -gt 20MB) { throw 'The size of the update is not believable.' }
    [pscustomobject]@{ Tag=$tag; Version=[version]$tag.Substring(1); Url=[string]$a.browser_download_url; Sha256=$hash; Size=$size }
}
function Test-Newer([string]$Tag) {
    if ($Tag -notmatch '^v[0-9]{1,9}\.[0-9]{1,9}\z') { return $false }
    [version]$Tag.Substring(1) -gt [version]$ScriptVersion.Substring(1)
}

function Expand-Update([string]$Zip, $Release, [string]$Folder) {
    $tag = [string]$Release.Tag
    if ($tag -cnotmatch '^v[0-9]{1,9}\.[0-9]{1,9}\z') { throw 'The update has no usable version number.' }
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    try { $info = New-Object IO.FileInfo $Zip; $length = $info.Length } catch { throw 'The downloaded update cannot be read.' }
    if ($length -ne $Release.Size) { throw 'The download is incomplete or has the wrong size.' }
    # Read once, so that what is unpacked is exactly what was checked.
    $bytes = [IO.File]::ReadAllBytes($info.FullName)
    $sha = New-Object Security.Cryptography.SHA256CryptoServiceProvider
    if ([BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') -ine $Release.Sha256) { throw 'The download does not match its checksum.' }
    $want = "RoboPaste/Tool files/RoboPaste.$tag.ps1"; $max = 5MB
    $data = New-Object IO.MemoryStream
    try {
        $archive = New-Object IO.Compression.ZipArchive((New-Object IO.MemoryStream(,$bytes)), [IO.Compression.ZipArchiveMode]::Read)
        $found = @($archive.Entries | Where-Object { $_.FullName -ceq $want })
        if ($found.Count -eq 1 -and $found[0].Length -le $max) {
            $in = $found[0].Open(); $chunk = New-Object byte[] 65536
            # Counted while reading: the size written in the zip is only a claim.
            while ($data.Length -le $max -and ($n = $in.Read($chunk, 0, $chunk.Length)) -gt 0) { $data.Write($chunk, 0, $n) }
            $in.Dispose()
        }
        $archive.Dispose()
    } catch { throw 'The downloaded update is not a readable zip file.' }
    if ($found.Count -ne 1) { throw 'The update does not contain the RoboPaste script.' }
    if ($found[0].Length -gt $max -or $data.Length -gt $max) { throw 'The script in the update is too large.' }
    $data.Position = 0
    $text = (New-Object IO.StreamReader($data, [Text.Encoding]::UTF8)).ReadToEnd()
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'The script in the update is damaged.' }
    if ($text -cnotmatch ('(?m)^\$ScriptVersion = ''' + [regex]::Escape($tag) + '''')) { throw 'The script in the update is not the version the release says it is.' }
    [void][IO.Directory]::CreateDirectory($Folder)
    $file = Join-Path $Folder "RoboPaste.$tag.ps1"
    try { [IO.File]::WriteAllBytes($file, $data.ToArray()) } catch { try { [IO.File]::Delete($file) } catch { }; throw 'The update could not be saved.' }
    $file
}

function Invoke-UpdateWorker([string]$Kind, $Release, [string]$Folder, [string]$Api) {
    # Runs in the background runspace of Start-UpdateJob.
    $ErrorActionPreference = 'Stop'
    $zip = ''; $req = $null; $res = $null; $out = $null
    try {
        # 0 lets Windows choose, which includes TLS 1.2; adding to it would switch the others off.
        if ([int][Net.ServicePointManager]::SecurityProtocol) { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 }
        $url = if ($Kind -eq 'check') { $Api } else { $Release.Url }
        $req = [Net.WebRequest]::Create($url)
        $req.UserAgent = 'RoboPaste'
        $req.Proxy = [Net.WebRequest]::GetSystemWebProxy(); $req.Proxy.Credentials = [Net.CredentialCache]::DefaultCredentials
        $req.Timeout = 15000; $req.ReadWriteTimeout = 30000
        $res = $req.GetResponse()
        if ($Kind -eq 'check') {
            $reader = New-Object IO.StreamReader($res.GetResponseStream(), [Text.Encoding]::UTF8)
            $json = $reader.ReadToEnd()
            $out = [pscustomobject]@{ Ok=$true; Error=''; Release=(ConvertFrom-Release $json); Path='' }
        } else {
            [void][IO.Directory]::CreateDirectory($Folder)
            $zip = Join-Path $Folder ('RoboPaste.download-' + [guid]::NewGuid().ToString('N') + '.zip')
            $to = [IO.File]::Create($zip)
            try {
                $from = $res.GetResponseStream(); $chunk = New-Object byte[] 65536; $total = 0
                while ($true) {
                    try { $n = $from.Read($chunk, 0, $chunk.Length) } catch { throw 'The download was interrupted. Check the internet connection.' }
                    if ($n -le 0) { break }
                    $total += $n
                    if ($total -gt $Release.Size) { throw 'The download is larger than the release says.' }
                    $to.Write($chunk, 0, $n)
                }
            } finally { $to.Dispose() }
            $out = [pscustomobject]@{ Ok=$true; Error=''; Release=$Release; Path=(Expand-Update $zip $Release $Folder) }
        }
    } catch {
        $e = $_.Exception
        while ($e -isnot [Net.WebException] -and $e.InnerException) { $e = $e.InnerException }
        $why = if ($e -is [Net.WebException]) {
            $code = if ($e.Response) { [int]$e.Response.StatusCode } else { 0 }
            if ($code -eq 403 -or $code -eq 429) { 'GitHub is limiting requests right now. Try again in an hour.' }
            elseif ($code -eq 404) { 'No published update was found on GitHub.' }
            elseif ($code -eq 407) { 'The proxy server asked for a sign-in, so GitHub could not be reached.' }
            elseif ($code) { "GitHub answered with an error ($code). Try again later." }
            elseif ($e.Status -eq 'Timeout') { 'GitHub took too long to answer. Try again later.' }
            elseif ($e.Status -eq 'TrustFailure' -or $e.Status -eq 'SecureChannelFailure') { 'A secure connection to GitHub could not be made.' }
            else { 'GitHub could not be reached. Check the internet connection.' }
        } elseif ($e -is [Management.Automation.RuntimeException]) { $e.Message } else { "The update failed: $($e.Message)" }
        $out = [pscustomobject]@{ Ok=$false; Error=$why; Release=$Release; Path='' }
    } finally {
        if ($req) { try { $req.Abort() } catch { } }
        if ($res) { try { $res.Close() } catch { } }
        if ($zip) { try { [IO.File]::Delete($zip) } catch { } }
    }
    $out
}

$UpdateAbandoned = New-Object Collections.ArrayList
function Start-UpdateJob([ValidateSet('check','download')][string]$Kind, $Release, [string]$Folder, [string]$Api = $UpdateApi) {
    foreach ($old in @($UpdateAbandoned)) { if ($old.Handle.IsCompleted) { $old.Shell.Runspace.Dispose(); $old.Shell.Dispose(); $UpdateAbandoned.Remove($old) } }
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in 'ConvertFrom-Release', 'Expand-Update', 'Invoke-UpdateWorker') {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($name, (Get-Command $name -CommandType Function).Definition)))
    }
    $rs = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss); $rs.Open()
    $ps = [Management.Automation.PowerShell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddCommand('Invoke-UpdateWorker').AddArgument($Kind).AddArgument($Release).AddArgument($Folder).AddArgument($Api)
    # The request has its own timeouts; this limit also covers a lookup or a slow trickle that they miss.
    @{ Shell=$ps; Handle=$ps.BeginInvoke(); Release=$Release; Clock=[Diagnostics.Stopwatch]::StartNew(); Limit=$(if ($Kind -eq 'check') { 30 } else { 300 }); Result=$null }
}
function Stop-UpdateJob($job) {
    if ($job.Result) { return }
    $job.Result = [pscustomobject]@{ Ok=$false; Error='The update was stopped.'; Release=$job.Release; Path='' }
    # Waiting or disposing here would block until the network gives up, so that is left to the next Start-UpdateJob.
    [void]$job.Shell.BeginStop($null, $null)
    [void]$UpdateAbandoned.Add($job)
}
function Receive-UpdateJob($job) {
    if ($job.Result) { return $job.Result }
    if (-not $job.Handle.IsCompleted) {
        if ($job.Clock.Elapsed.TotalSeconds -lt $job.Limit) { return $null }
        Stop-UpdateJob $job
        $job.Result.Error = 'GitHub took too long to answer. Try again later.'
        return $job.Result
    }
    try { $job.Result = @($job.Shell.EndInvoke($job.Handle))[-1] } catch { }
    if (-not $job.Result) { $job.Result = [pscustomobject]@{ Ok=$false; Error='The update failed.'; Release=$job.Release; Path='' } }
    $job.Shell.Runspace.Dispose(); $job.Shell.Dispose()
    $job.Result
}

if ($LibOnly) { return }
if ($Install)   { Install-Menu;   'RoboPaste is installed: "Paste with Robocopy" is in the right-click menu.'; return }
if ($Uninstall) {
    if ($Ask -and (Show-Box 'Remove RoboPaste from this PC?' 'YesNo' 'Question') -ne 'Yes') { return }
    Uninstall-Menu
    if ($Ask) { [void](Show-Box 'RoboPaste was removed from this PC.' 'OK' 'Information') }
    'RoboPaste was removed from this PC.'; return }
$front = [RoboPaste.Native]::GetForegroundWindow()     # the window the click came from, see TakeFront

# Sharp on every monitor: must run before WPF loads.
try {
    [AppContext]::SetSwitch('Switch.System.Windows.DoNotScaleForDpiChanges', $false)
    [void][RoboPaste.Dpi]::SetProcessDpiAwarenessContext([IntPtr](-4))
} catch { }
# The trap at the top is for start-up. While it is active, any small error in a button or timer handler would break out of
# the handler and close the window. A nested pipeline does not have that, so as soon as the window is up its messages run in one.
Add-Type -AssemblyName WindowsBase
[void][Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Loaded, [Action]{
    if (-not $win -or -not $win.IsVisible) { return }
    [void][powershell]::Create('CurrentRunspace').AddScript({
        $winLoop = New-Object Windows.Threading.DispatcherFrame
        $win.Add_Closed({ $winLoop.Continue = $false })
        [Windows.Threading.Dispatcher]::PushFrame($winLoop)
    }).Invoke()
})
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
        <TextBlock FontSize="19" FontWeight="SemiBold"><Run Text="RoboPaste"/><Run x:Name="HeadVersion" FontSize="13" FontWeight="Normal" Foreground="{DynamicResource Brush.Subtle}"/></TextBlock>
        <!-- the main option: the right-click menu -->
        <Border x:Name="MenuBox" Margin="0,12,0,0" Padding="16,14" BorderThickness="1" CornerRadius="{StaticResource Radius.Card}">
          <StackPanel>
            <TextBlock x:Name="MenuHead" Style="{StaticResource Text.Heading}" TextWrapping="Wrap"/>
            <TextBlock x:Name="MenuText" Style="{StaticResource Text.Muted}" Margin="0,4,0,12"/>
            <StackPanel Orientation="Horizontal">
              <Button x:Name="BtnMenu" VerticalAlignment="Center"/>
              <Button x:Name="BtnMenuRemove" Style="{StaticResource Button.Secondary}" VerticalAlignment="Center" Visibility="Collapsed" Content="Uninstall"/>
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
    <Expander x:Name="Advanced" Header="Advanced options" Foreground="{DynamicResource Brush.Foreground}" Margin="4,0,4,12">
      <StackPanel Margin="22,6,0,0">
        <CheckBox x:Name="Verify" Foreground="{DynamicResource Brush.Foreground}" Content="Verify file contents with SHA-256 (reads both copies)"/>
        <CheckBox x:Name="Resume" Foreground="{DynamicResource Brush.Foreground}" Margin="0,6,0,0" Content="Use restartable copying on local drives (can be slower)"/>
      </StackPanel>
    </Expander>
    <!-- Ctrl+V -->
    <Border x:Name="PasteCard" Style="{StaticResource Card}" Padding="18,10" Margin="0,0,0,12" Visibility="Collapsed">
      <StackPanel>
        <CheckBox x:Name="PasteOn" Foreground="{DynamicResource Brush.Foreground}" Content="Offer RoboPaste when I press Ctrl+V in File Explorer"/>
        <StackPanel x:Name="PasteMode" Margin="22,6,0,0">
          <RadioButton x:Name="PasteAsk" GroupName="PasteMode" Foreground="{DynamicResource Brush.Foreground}" Content="Ask every time"/>
          <RadioButton x:Name="PasteRobo" GroupName="PasteMode" Margin="0,4,0,0" Foreground="{DynamicResource Brush.Foreground}" Content="Always use RoboPaste"/>
          <RadioButton x:Name="PasteWindows" GroupName="PasteMode" Margin="0,4,0,0" Foreground="{DynamicResource Brush.Foreground}" Content="Always use Windows copy"/>
        </StackPanel>
        <TextBlock x:Name="PasteText" Style="{StaticResource Text.Muted}" Margin="22,6,0,0"/>
      </StackPanel>
    </Border>
    <!-- updates -->
    <Border x:Name="UpdateCard" Style="{StaticResource Card}" Padding="18,10" Margin="0,0,0,12" Visibility="Collapsed">
      <DockPanel>
        <Button x:Name="BtnUpdate" DockPanel.Dock="Right" Style="{StaticResource Button.Secondary}" Margin="12,0,-8,0" VerticalAlignment="Center" Content="Check for updates"/>
        <StackPanel VerticalAlignment="Center">
          <TextBlock x:Name="UpdateText" TextWrapping="Wrap"/>
          <CheckBox x:Name="UpdateWeekly" Margin="0,6,0,0" Foreground="{DynamicResource Brush.Muted}" Content="Check for updates once a week"/>
        </StackPanel>
      </DockPanel>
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
          <TextBlock x:Name="Bottleneck" Margin="0,4,0,0" FontWeight="SemiBold" ToolTip="Estimated from physical disk active time, including activity from other apps."/>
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
          <Button x:Name="BtnBoth" Style="{StaticResource Button.Secondary}" Content="Keep both" ToolTip="Add a number to the incoming file name."/>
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
      <Button x:Name="BtnRetry" DockPanel.Dock="Right" Style="{StaticResource Button.Primary}" Margin="8,0,0,0" Content="Retry failed files"/>
      <Button x:Name="BtnStart" DockPanel.Dock="Right" Style="{StaticResource Button.Primary}" Margin="8,0,0,0" MinWidth="110" Content="Copy"/>
    </DockPanel>
    <TextBlock x:Name="Footer" HorizontalAlignment="Center" Margin="0,10,0,0" FontSize="11.5" Foreground="{DynamicResource Brush.Subtle}">
      <Run Text="Brought to you by "/><Hyperlink x:Name="LinkRubinIt" NavigateUri="https://rubinit.net" Foreground="{DynamicResource Brush.Primary}">Rubinit.net</Hyperlink><Run Text=" in conjunction with "/><Hyperlink x:Name="LinkPupontech" NavigateUri="https://pupontech.com" Foreground="{DynamicResource Brush.Primary}">pupontech.com</Hyperlink><Run x:Name="VersionRun"/>
    </TextBlock>
  </StackPanel>
</Window>
'@
if ($Watch) {
    # The question box: the same window with other contents, so it has the same colours and buttons. Made once and then
    # only hidden, so that it is there at once.
    $xaml.DocumentElement.RemoveChild($xaml.DocumentElement.SelectSingleNode('*[local-name()="Window.TaskbarItemInfo"]')) | Out-Null
    $body = $xaml.DocumentElement.SelectSingleNode('*[local-name()="StackPanel"]')
    $body.InnerXml = @'
<StackPanel xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Margin="4,2,4,6">
  <TextBlock x:Name="Head" Style="{StaticResource Text.Heading}" TextTrimming="CharacterEllipsis"/>
  <TextBlock x:Name="Folder" Foreground="{DynamicResource Brush.Muted}" Margin="0,4,0,16" TextTrimming="CharacterEllipsis"/>
  <StackPanel Orientation="Horizontal">
    <Button x:Name="Robo" Style="{StaticResource Button.Primary}" MinWidth="130" Content="_RoboPaste" IsDefault="True"/>
    <Button x:Name="Windows" Style="{StaticResource Button.Secondary}" MinWidth="130" Content="_Windows copy"/>
  </StackPanel>
  <CheckBox x:Name="Keep" Margin="0,16,0,0" Foreground="{DynamicResource Brush.Foreground}" Content="Re_member my choice and don't ask again"/>
  <TextBlock Style="{StaticResource Text.Muted}" FontSize="12" Margin="20,3,0,0" Text="To change it later, open RoboPaste from the Start menu."/>
</StackPanel>
'@
    foreach ($a in @{ Width='430'; ResizeMode='NoResize'; WindowStartupLocation='Manual'; AllowDrop='False'; Topmost='True'; ShowInTaskbar='False'; ShowActivated='False'; Left='-20000'; Top='-20000' }.GetEnumerator()) { $xaml.DocumentElement.SetAttribute($a.Key, $a.Value) }
    $box = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
    $ui = @{}; foreach ($n in 'Head','Folder','Robo','Windows','Keep') { $ui[$n] = $box.FindName($n) }
    $light = @{}; foreach ($k in @($box.Resources['Theme.Dark'].Keys)) { $light[$k] = $box.Resources[$k] }
    $W = @{ Set=Get-PasteSettings; Top=[IntPtr]::Zero; Dest=''; Dark=$false; Quit=$false }

    function Update-Hotkey {
        $want = $W.Set.On -and ($W.Set.Ask -or $W.Set.Choice -eq 'robopaste')
        [void][RoboPaste.Paste]::Arm($me, ($want -and [RoboPaste.Paste]::HasFiles() -and [RoboPaste.Paste]::IsExplorer([RoboPaste.Native]::GetForegroundWindow())))
    }
    # The hotkey comes back a moment after the keystroke was handed on, not before Windows has taken it.
    $again = New-Object Windows.Threading.DispatcherTimer; $again.Interval = [TimeSpan]::FromMilliseconds(300)
    $again.Add_Tick({ $again.Stop(); Update-Hotkey })
    function Send-ToWindows([IntPtr]$To) { try { [void][RoboPaste.Paste]::Send($me, $To) } finally { $again.Stop(); $again.Start() } }
    function Start-Robo {
        $i = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'), "-NoProfile -ExecutionPolicy Bypass -STA -File `"$ScriptPath`" -Dest `"$($W.Dest)\.`""
        $i.UseShellExecute = $false; $i.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($i); [RoboPaste.Paste]::MayTakeFront($p.Id); $p.Dispose()
    }
    function Show-Question([int]$Count, [bool]$Cut) {
        $ui.Head.Text = "$(if ($Cut) { 'Move' } else { 'Copy' }) $(if ($Count -eq 1) { '1 item' } else { '{0:N0} items' -f $Count }) here"
        $ui.Folder.Text = $W.Dest; $ui.Folder.ToolTip = $W.Dest; $ui.Keep.IsChecked = $false
        $dark = $Theme -eq 'Dark'
        if ($Theme -eq 'System') { try { $dark = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0 } catch { } }
        if ($dark -ne $W.Dark) { $W.Dark = $dark; foreach ($k in $light.Keys) { $box.Resources[$k] = if ($dark) { $box.Resources['Theme.Dark'][$k] } else { $light[$k] } } }
        [RoboPaste.Paste]::Center($boxHandle, $W.Top); $box.Show(); [void]$box.Activate(); [void]$ui.Robo.Focus()
        [RoboPaste.Native]::TakeFront($boxHandle, $W.Top)
    }
    function Complete-Question([string]$Choice) {
        if ($ui.Keep.IsChecked) { $W.Set.Ask = $false; $W.Set.Choice = $Choice; try { Save-PasteSettings $W.Set } catch { } }
        $box.Hide()
        if ($Choice -eq 'robopaste') { Start-Robo } else { Send-ToWindows $W.Top }
    }
    function Receive-Hotkey {
        if ($box.IsVisible) { [void]$box.Activate(); return }
        $top = [RoboPaste.Native]::GetForegroundWindow(); $dest = ''; $cut = $false; $files = $null
        try {
            if ([RoboPaste.Paste]::IsExplorer($top) -and [RoboPaste.Paste]::HasFiles() -and [IO.File]::Exists($ScriptPath)) {
                $view = [RoboPaste.Paste]::View($top)
                if ($view -ne [IntPtr]::Zero) { $dest = Get-ViewFolder $top $view }
                if ($dest) { $files = [RoboPaste.Paste]::Files($me, [ref]$cut) }
            }
        } catch { $dest = '' }
        if (-not $dest -or -not $files -or (Test-OwnFolder $files $dest)) { Send-ToWindows $top; return }
        $W.Top = $top; $W.Dest = $dest
        if ($W.Set.Ask) { Show-Question $files.Count $cut } else { Start-Robo }
    }
    $ui.Robo.Add_Click({ Complete-Question 'robopaste' }); $ui.Windows.Add_Click({ Complete-Question 'windows' })
    $box.Add_PreviewKeyDown({ param($o,$e) if ($e.Key -eq 'Escape') { $e.Handled = $true; $box.Hide() } })
    $box.Add_Closing({ param($o,$e) if (-not $W.Quit) { $e.Cancel = $true; $box.Hide() } })
    # Once off the screen, so that the first real question is as quick as the next.
    $box.Show(); $box.Hide(); $box.ShowActivated = $true; $boxHandle = (New-Object Windows.Interop.WindowInteropHelper $box).Handle

    [void][RoboPaste.Paste]::Tell((Get-WatchName), 0x10)     # one is enough: the newest stays
    $p = New-Object Windows.Interop.HwndSourceParameters (Get-WatchName); $p.ParentWindow = [IntPtr](-3); $p.WindowStyle = 0
    $source = New-Object Windows.Interop.HwndSource $p; $me = $source.Handle
    $source.AddHook([Windows.Interop.HwndSourceHook]{
        param($h, $m, $a, $b, $handled)
        try {
            switch ($m) {
                0x312  { Receive-Hotkey }                                             # WM_HOTKEY
                0x31D  { Update-Hotkey }                                              # WM_CLIPBOARDUPDATE
                0x8001 { Update-Hotkey }
                0x8002 { $W.Set = Get-PasteSettings; Update-Hotkey }
                0x10   { [void][RoboPaste.Paste]::Arm($me, $false); $W.Quit = $true; $watchLoop.Continue = $false }   # WM_CLOSE
            }
        } catch { }
        [IntPtr]::Zero
    })
    [RoboPaste.Paste]::Listen($me); Update-Hotkey
    $watchLoop = New-Object Windows.Threading.DispatcherFrame
    [void][powershell]::Create('CurrentRunspace').AddScript({ [Windows.Threading.Dispatcher]::PushFrame($watchLoop) }).Invoke()     # nested: see the trap above
    $source.Dispose(); $box.Close()
    return
}
$win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}; foreach ($n in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) { $id = $n.GetAttribute('Name','http://schemas.microsoft.com/winfx/2006/xaml'); if ($id) { $ui[$id] = $win.FindName($id) } }
$win.Title = 'RoboPaste'
$ui.VersionRun.Text = "   $ScriptVersion"; $ui.HeadVersion.Text = "  $ScriptVersion"
foreach ($l in $ui.LinkRubinIt, $ui.LinkPupontech) { $l.Add_RequestNavigate({ param($o,$e) Start-Process explorer.exe -ArgumentList $e.Uri.AbsoluteUri; $e.Handled = $true }) }
$dark = $Theme -eq 'Dark'
if ($Theme -eq 'System') { try { $dark = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0 } catch { } }
if ($dark) { $d = $win.Resources['Theme.Dark']; foreach ($k in @($d.Keys)) { $win.Resources[$k] = $d[$k] } }
$S = @{ Phase='setup'; Sources=@(); Dest=''; Plan=$null; Scan=$null; Jobs=@(); JobNo=0; Proc=$null; Log=$null; LogPath=''; Tail=''; Base=0L; Cur=0L
        Total=0L; Mode='overwrite'; Errors=[ordered]@{}; Seen=0L; Clock=$null; Rate=New-Object Collections.Queue; KeepDiff=0L; WasCut=$false; Stopped=$false; Exit=0; Outcome=''
        Name=''; Fresh=$null; Count=0; CloseAfter=$false; Sides=@(); Dst=$false; Renamed=0; Removed=0L; ClipFirst=''; ClipBusy=$false
        All=@(); Steps=@(); StepNo=0; Failed=0; Bad=0L; Shut=0; Links=0L; Kept=0L; Stayed=0L; Fatal=''; List=@(); NotGone=@(); MoveHead='' }
$transferFile = Join-Path $AppDir 'transfer.json'
if (-not $ResultFile -or $env:ROBOPASTE_APPDIR) {
    try {
        $prefs = [IO.File]::ReadAllText($transferFile) | ConvertFrom-Json
        $ui.Verify.IsChecked = $prefs.Verify -eq $true
        $ui.Resume.IsChecked = $prefs.Resume -eq $true
    } catch { }
}
if ($Verify) { $ui.Verify.IsChecked = $true }
if ($Restartable) { $ui.Resume.IsChecked = $true }
$saveTransfer = {
    try {
        [void][IO.Directory]::CreateDirectory($AppDir)
        [IO.File]::WriteAllText($transferFile, (ConvertTo-Json @{Verify=$ui.Verify.IsChecked; Resume=$ui.Resume.IsChecked}))
    } catch { Set-Note 'These options apply to this window, but could not be saved.' 'Warning' }
}
$ui.Verify.Add_Click($saveTransfer); $ui.Resume.Add_Click($saveTransfer)
function Get-Verb { if ($S.WasCut) { 'Move' } else { 'Copy' } }

function Show-Part([string]$Name, [bool]$On) { $ui[$Name].Visibility = if ($On) { 'Visible' } else { 'Collapsed' } }
function Set-Phase([string]$Phase) {
    $S.Phase = $Phase
    Show-Part 'Bottleneck' ($Phase -eq 'copy')
    if ($Phase -ne 'copy' -and $S.Activity) { $S.Activity.Stop = $true; $S.Activity = $null }
    $setup = $Phase -eq 'setup'; $busy = $Phase -in 'scan','copy','paused','check','tidy','clear','queued','connect'
    Show-Part 'Advanced' $setup
    Show-Part 'BtnRetry' ($Phase -eq 'done' -and $S.Outcome -eq 'problems' -and $S.RetryCount -gt 0)
    Show-Part 'PickFrom' $setup; Show-Part 'PickTo' $setup; Show-Part 'MenuBox' $setup; Show-Part 'NowHead' $setup; Show-Part 'StatusCard' (-not $setup); Show-Part 'BtnStart' $setup
    Show-Part 'Run' ($busy -or $Phase -eq 'done'); Show-Part 'Ask' ($Phase -eq 'ask')
    Show-Part 'Hint' ($Phase -in 'copy','paused'); Show-Part 'Stats' $busy; Show-Part 'Now' $busy
    Show-Part 'BtnPause' ($Phase -in 'copy','paused'); Show-Part 'BtnOpen' ($Phase -eq 'done')
    $ui.BtnClose.Content = if ($busy -or $Phase -eq 'ask') { 'Cancel' } else { 'Close' }
    $ui.BtnPause.Content = if ($Phase -eq 'paused') { 'Resume' } else { 'Pause' }
    $ui.BtnClose.IsEnabled = $Phase -ne 'tidy'
    $between = $Phase -in 'check','clear' -and $S.StepNo -lt $S.Steps.Count - 1      # a move with more to copy: keep the percentage
    $ui.Bar.IsIndeterminate = $Phase -in 'scan','check','tidy','clear','queued','connect' -and -not $between
    $ui.Task.ProgressState = if ($between) { 'Normal' } else { switch ($Phase) { 'copy' {'Normal'} 'paused' {'Paused'} 'ask' {'Paused'} 'scan' {'Indeterminate'} 'check' {'Indeterminate'} 'clear' {'Indeterminate'} default {'None'} } }
    if ($setup) {
        # One main (blue) button at a time: the menu until it is added and up to date, then Copy.
        $added = Test-Menu; $old = $added -and -not (Test-MenuCurrent); $ready = $added -and -not $old
        $ui.MenuHead.Text = if ($old) { 'Update the installed RoboPaste' } elseif ($added) { 'RoboPaste is installed' } else { 'Install RoboPaste on this PC' }
        $ui.MenuText.Text = if ($old) { "An older version is installed. Update it to this one ($ScriptVersion)." }
                            elseif ($added) { 'Copy (Ctrl+C) or cut (Ctrl+X) files, right-click the destination folder or the empty space inside it, then choose "Paste with Robocopy". If the menu is short, click "Show more options" first.' }
                            else { 'Do this once. It adds "Paste with Robocopy" to the right-click menu of folders, and RoboPaste to the Start menu. You can delete the downloaded folder afterwards.' }
        $ui.BtnMenu.Tag = if ($ready) { 'remove' } else { 'install' }     # what a click does: always what the button says
        $ui.BtnMenu.Content = if ($old) { 'Update' } elseif ($added) { 'Uninstall' } else { 'Install' }
        $ui.BtnMenu.Style = $win.FindResource($(if ($ready) { 'Button.Secondary' } else { 'Button.Primary' }))
        $ui.BtnStart.Style = $win.FindResource($(if ($ready) { 'Button.Primary' } else { 'Button.Secondary' }))
        Show-Part 'BtnMenuRemove' $old
        $tone = if ($old) { 'Warning' } elseif ($added) { 'Success' } else { 'Info' }
        $ui.MenuBox.SetResourceReference([Windows.Controls.Border]::BackgroundProperty, "Brush.${tone}Bg")
        $ui.MenuBox.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty, "Brush.${tone}Border")
    }
    Show-Paste; Show-Update
}
# ---- Ctrl+V ----
$P = @{ Busy=$false }
function Show-Paste {
    # Only for an installed and current RoboPaste: the helper runs that copy.
    $on = $S.Phase -eq 'setup' -and (Test-Menu) -and (Test-MenuCurrent); Show-Part 'PasteCard' $on; if (-not $on) { return }
    $set = Get-PasteSettings; $P.Busy = $true
    $ui.PasteOn.IsChecked = $set.On; $ui.PasteAsk.IsChecked = $set.Ask
    $ui.PasteRobo.IsChecked = -not $set.Ask -and $set.Choice -ne 'windows'
    $ui.PasteWindows.IsChecked = -not $set.Ask -and $set.Choice -eq 'windows'
    $P.Busy = $false
    Show-Part 'PasteMode' $set.On
    $ui.PasteText.Text = if (-not $set.On) { 'Starts a small helper when you sign in to Windows.' }
                         elseif ($set.Ask) { 'A small box asks: RoboPaste or Windows copy.' }
                         elseif ($set.Choice -eq 'windows') { 'Ctrl+V always uses Windows copy.' }
                         else { 'Ctrl+V always uses RoboPaste.' }
}
function Set-Paste([string]$Mode = '') {
    # A tick or a choice was changed by the user. Mode is the choice just clicked, if any.
    if ($P.Busy) { return }
    try {
        $set = Get-PasteSettings; $was = $set.On; $set.On = [bool]$ui.PasteOn.IsChecked
        if ($Mode) { $set.Ask = $Mode -eq 'ask'; if ($Mode -ne 'ask') { $set.Choice = $Mode } }
        Save-PasteSettings $set; if ($set.On -ne $was) { Set-PasteWatch $set.On }
    } catch { Set-Note "That did not work: $($_.Exception.Message)" 'Danger' }
    Show-Paste
}
# ---- updates: $U.Step is '' (nothing going on), check, download or install ----
$U = @{ Step=''; Job=$null; Asked=$false; Release=$null; Folder=''; Proc=$null; Text=''; Done=$false; Go=$false; Settings=Get-UpdateSettings }
function Show-Update {
    # Only for an installed RoboPaste: that is the copy an update replaces. After a paste only when there is something to say.
    $new = -not $U.Done -and (Test-Newer $U.Settings.Latest); $setup = $S.Phase -eq 'setup'
    Show-Part 'UpdateCard' ((Test-Menu) -and ($setup -or ($S.Phase -eq 'done' -and ($new -or $U.Asked))))
    Show-Part 'UpdateWeekly' $setup
    $ui.UpdateCard.Margin = if ($setup) { '0' } else { '0,0,0,12' }
    $ui.UpdateWeekly.IsChecked = $U.Settings.Check
    $ui.UpdateText.Text = if ($U.Step -eq 'check') { 'Asking GitHub for the latest version...' }
                          elseif ($U.Step) { "Installing $($U.Settings.Latest)..." }
                          elseif ($U.Text) { $U.Text }
                          elseif ($new) { "RoboPaste $($U.Settings.Latest) is available. This is $ScriptVersion." }
                          elseif ($U.Settings.LastCheck) { "RoboPaste $ScriptVersion was the latest version at the last check." }
                          else { "This is RoboPaste $ScriptVersion." }
    $ui.BtnUpdate.Content = if ($new) { "Update to $($U.Settings.Latest)" } else { 'Check for updates' }
    $ui.BtnUpdate.IsEnabled = -not $U.Step; Show-Part 'BtnUpdate' (-not $U.Done)
    $ui.BtnMenu.IsEnabled = $ui.BtnMenuRemove.IsEnabled = $U.Step -notin 'download','install'
}
function Start-Update([string]$Step, [bool]$Asked) {
    # Asked: by a click. The weekly check says nothing when it fails and tries again the next time a window opens.
    $U.Asked = $Asked; $U.Text = ''; if ($Step -eq 'check') { Clear-OldUpdates }
    try {
        if ($Step -eq 'download') {
            $U.Folder = Join-Path ([IO.Path]::GetTempPath()) ('RoboPaste-update-' + [guid]::NewGuid().ToString('N'))
            $U.Job = Start-UpdateJob 'download' $U.Release $U.Folder
        } else { $U.Job = Start-UpdateJob 'check' }
        $U.Step = $Step
    } catch { Stop-Update "That did not work: $($_.Exception.Message)" }
    Show-Update
}
function Clear-OldUpdates {
    # Left when a window was closed during an update. A day old, so never one that is still being installed.
    try { foreach ($d in [IO.Directory]::GetDirectories([IO.Path]::GetTempPath(), 'RoboPaste-update-*')) { if ([IO.Directory]::GetLastWriteTimeUtc($d) -lt [datetime]::UtcNow.AddDays(-1)) { [IO.Directory]::Delete($d, $true) } } } catch { }
}
function Stop-Update([string]$Text) {
    $U.Step = ''; $U.Job = $null; $U.Proc = $null; $U.Text = if ($U.Asked) { $Text } else { '' }
    if ($U.Folder) { try { [IO.Directory]::Delete($U.Folder, $true) } catch { }; $U.Folder = '' }
    Show-Update
}
function Update-Update {
    if ($U.Step -eq 'install') {
        if (-not $U.Proc.HasExited) { return }
        # Judged by what is installed now, not by the exit code alone.
        $ok = $false; try { $ok = $U.Proc.ExitCode -eq 0 -and [IO.File]::ReadAllText((Join-Path $AppDir 'RoboPaste.ps1')).Contains("`$ScriptVersion = '$($U.Release.Tag)'") } catch { }
        $U.Done = $ok; $tag = $U.Release.Tag
        # Installed: hand over to the new version by replacing this window with it.
        if ($ok) {
            Stop-Update ''
            try { Start-InstalledCopy; $win.Close(); return } catch { }
        }
        Stop-Update $(if ($ok) { "RoboPaste $tag is installed. Open RoboPaste again to use it." } else { 'The update could not be installed. The version you have still works.' })
        return
    }
    $r = Receive-UpdateJob $U.Job; if (-not $r) { return }
    if (-not $r.Ok) { Stop-Update $r.Error; return }
    # Uninstalled in the meantime, here or in Windows Settings: an update must not bring it back.
    if (-not (Test-Menu)) { $U.Go = $false; Stop-Update ''; return }
    if ($U.Step -eq 'check') {
        $U.Release = $r.Release; $U.Settings.Latest = $r.Release.Tag; $U.Settings.LastCheck = [datetime]::UtcNow.ToString('o'); Save-UpdateSettings $U.Settings
        if ($U.Go -and (Test-Newer $r.Release.Tag)) { $U.Go = $false; Start-Update 'download' $true; return }
        Stop-Update $(if (Test-Newer $r.Release.Tag) { '' } else { "RoboPaste $ScriptVersion is the latest version." })
        return
    }
    # The new version installs itself, so it can also change what installing means.
    $a = '-NoProfile -ExecutionPolicy Bypass -STA -File ' + (ConvertTo-Arg $r.Path) + ' -Install'
    try {
        $U.Proc = Start-Process (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $a -WindowStyle Hidden -PassThru
        [void]$U.Proc.Handle; $U.Step = 'install'     # without the handle there is no exit code later
    } catch { Stop-Update "The update could not be started: $($_.Exception.Message)" }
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
    $ui.BtnStart.Content = Get-Verb
    if ($S.Phase -eq 'setup') { Set-Note $(if ($S.WasCut) { 'These were cut (Ctrl+X), so they will be moved: each folder is removed from the old place once all of it has arrived and been checked.' } else { '' }) }
}
function Get-Clip($data) {
    # Another program can hold the clipboard for a moment. That must not look like an empty one, so try for some seconds.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $S.WasCut = $false; $S.ClipBusy = $false
        try {
            $d = if ($data) { $data } else { [Windows.Forms.Clipboard]::GetDataObject() }
            if (-not $d -or -not $d.GetDataPresent('FileDrop')) { return }
            $e = $d.GetData('Preferred DropEffect')
            if ($e -is [IO.Stream]) { $S.WasCut = ($e.ReadByte() -band 2) -ne 0 }
            $files = $d.GetData('FileDrop')
            if ($files) { $S.ClipFirst = "$(@($files)[0])"; return $files }
        } catch { }
        $S.WasCut = $false; $S.ClipBusy = $true
        if ($data -or $clock.Elapsed.TotalSeconds -gt 6) { return }
        Start-Sleep -Milliseconds 100
    }
}
function Clear-CutClipboard {
    # After a move the clipboard still names files that are gone. Only when it still holds what this move took.
    if (-not $S.ClipFirst) { return }
    try {
        $d = [Windows.Forms.Clipboard]::GetDataObject()
        if ($d -and $d.GetDataPresent('FileDrop') -and "$(@($d.GetData('FileDrop'))[0])" -eq $S.ClipFirst) { [Windows.Forms.Clipboard]::Clear() }
    } catch { }
    $S.ClipFirst = ''
}
function Update-CutClipboard {
    # A move that ended early: the clipboard names items that are gone, so pasting again would be refused. Leave what still has to move.
    if (-not $S.ClipFirst) { return }
    $rest = [string[]]@($S.All | Where-Object { $_.State -ne 'moved' -and ([IO.Directory]::Exists($_.Source) -or [IO.File]::Exists($_.Source)) } | ForEach-Object Source)
    if (-not $rest.Count) { Clear-CutClipboard; return }
    try {
        $d = [Windows.Forms.Clipboard]::GetDataObject()
        if ($d -and $d.GetDataPresent('FileDrop') -and "$(@($d.GetData('FileDrop'))[0])" -eq $S.ClipFirst) {
            $n = New-Object Windows.Forms.DataObject; $n.SetData('FileDrop', $rest)
            $n.SetData('Preferred DropEffect', (New-Object IO.MemoryStream (, [BitConverter]::GetBytes(2))))     # 2 = cut
            [Windows.Forms.Clipboard]::SetDataObject($n, $true)
        }
    } catch { }
    $S.ClipFirst = ''
}
function Get-MoveCount { @($S.All | Where-Object { $_.State -eq 'moved' }).Count }
function Get-MoveNote {
    # One sentence for a move that ended early. Which ones is in the details, see Get-MoveList.
    if (-not $S.WasCut) { return '' }
    $n = Get-MoveCount
    if ($n) { " $n of $($S.All.Count) item(s) were moved completely, see the list below. The rest can be pasted again." }
    elseif (@($S.All | Where-Object { $_.State -eq 'part' }).Count) { '' } else { ' The originals were not removed.' }
}
function Get-MoveList {
    if (-not $S.WasCut -or -not @($S.All | Where-Object { $_.State -in 'moved','part' }).Count) { return '' }
    $parts = foreach ($x in @(@('Moved:', @('moved')), @('At the destination, but some originals are still in the old place:', @('part')), @('Not moved, the originals are still in the old place:', @('')))) {
        $names = @($S.All | Where-Object { $_.State -in $x[1] } | ForEach-Object { '    ' + $_.Leaf })
        if ($names.Count) { (@($x[0]) + @($names | Select-Object -First 200) + $(if ($names.Count -gt 200) { "    ...and $($names.Count - 200) more" })) -join "`n" }
    }
    @($parts) -join "`n`n"
}
function Move-Whole($Plan) {
    # Cut and paste on one drive: Windows only renames, so nothing has to be copied. Only for items whose name is
    # still free at the destination; what is left over is copied, checked and then removed like any other move.
    $rest = New-Object Collections.ArrayList
    foreach ($i in $Plan.Items) { if ([RoboPaste.Native]::Rename($i.Source, $i.Target)) { $S.Renamed++; $i.State = 'moved' } else { [void]$rest.Add($i) } }
    $Plan.Items = $rest.ToArray()
}

function Start-Work {
    $S.Plan = Get-Plan $S.Sources $S.Dest
    if ($S.ClipBusy -and -not @($S.Sources).Count) { $S.Plan.Error = 'Another program is using the clipboard, so the copied files could not be read. Nothing was copied. Close this window and paste again.' }
    if ($S.Plan.Error) { Set-Phase 'setup'; Show-Paths; $ui.Head.Text = "Cannot $((Get-Verb).ToLower()) this"; Set-Note $S.Plan.Error 'Danger'; $S.Outcome='refused'; return }
    # A whole drive cannot be cut in Explorer, and emptying one is never what a paste should do.
    if ($S.WasCut -and @($S.Plan.Items | Where-Object Root).Count) { $S.WasCut = $false }
    $S.Dest = $S.Plan.Dest; $S.Errors.Clear(); $S.Stopped=$false; $S.Exit=0; $S.Renamed=0; $S.Removed=0L
    $S.All = @($S.Plan.Items); $S.Steps=@(); $S.StepNo=0; $S.Failed=0; $S.Bad=0L; $S.Shut=0; $S.Links=0L; $S.Kept=0L; $S.Stayed=0L; $S.Fatal=''; $S.List=@(); $S.NotGone=@()
    $S.Transfer = [RoboPaste.Transfer]::new(); $S.Transfer.Verify = [bool]$ui.Verify.IsChecked
    $S.RetryCount = 0; $S.Verified = 0L; $S.Retrying = $false
    Show-Paths; Set-Details ''
    Set-Note $(if ($S.WasCut) { 'You used Cut: each folder is removed from the old place once all of it has arrived and been checked.' } else { '' })
    $S.Endpoints = @(Get-Endpoints $S.Plan)
    Enter-Queue
}
function Enter-Queue {
    $S.Queue = [RoboPaste.CopyQueue]::new([string[]]$S.Endpoints.Resource)
    if ($S.Queue.TryEnter()) { Start-QueuedWork; return }
    $ui.Head.Text = 'Queued behind another transfer'
    $ui.Left.Text = 'Waiting for a shared disk or network folder'; $ui.Right.Text=''; $ui.Now.Text=''
    Set-Phase 'queued'
}
function Start-QueuedWork {
    if ($S.Phase -eq 'queued' -or $S.Retrying) {
        foreach ($endpoint in $S.Endpoints) {
            if ($endpoint.Identity -and [RoboPaste.Drive]::Identity($endpoint.Path) -ne $endpoint.Identity) {
                Stop-Work 'failed' "The drive or share changed while waiting. Check this path and paste again: $($endpoint.Path)"
                return
            }
        }
    }
    if ($S.Retrying) { Start-Retry; return }
    if ($S.Phase -eq 'queued') {
        $S.Plan = Get-Plan $S.Sources $S.Dest
        if ($S.Plan.Error) { Stop-Work 'failed' $S.Plan.Error; return }
        $S.All = @($S.Plan.Items)
    }
    if ($S.WasCut) {
        Move-Whole $S.Plan
        if ($S.Plan.Items.Count -eq 0) { Clear-CutClipboard; Stop-Work 'ok' "$($S.Renamed) item(s) moved. Same drive, so nothing had to be copied."; return }
    }
    $ui.Head.Text = 'Looking at the files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
    # FAT and FAT32 store local time, so their dates can be an hour off after the clocks change.
    $S.Sides = @(Get-Sides $S.Plan); $S.Dst = @($S.Sides | Where-Object { $_.Fat }).Count -gt 0
    $S.Resume = $ui.Resume.IsChecked -or @($S.Sides | Where-Object { $_.Kind -in 'network','usb' }).Count -gt 0
    $S.Scan = New-Scan $S.Plan $null $S.Dst $false $S.Transfer
    Set-Phase 'scan'
}
function Complete-Scan {
    $c = $S.Scan
    if ($c.Fatal) { Stop-Work 'failed' "Could not look through the files: $($c.Fatal)"; return }
    # Files that cannot be seen would count as new: overwritten without asking, and removed again after Cancel.
    if ($c.DestUnreadable.Count -gt 0) { Stop-Work 'failed' 'Part of the destination could not be read, so it is not safe to copy: existing files there might be overwritten without asking. Nothing was copied.' ((@($c.DestUnreadable) | ForEach-Object { "Could not read: $_" }) -join "`n"); return }
    if ($c.Clashes.Count -gt 0) { Stop-Work 'failed' 'Some items at the destination have the same name but are a different kind: a file where a folder has to go, or the other way round. Nothing was copied. Rename or remove them, then paste again.' (@($c.Clashes) -join "`n"); return }
    if ($c.DiffFiles -gt 0 -and $OnConflict -eq 'ask') {
        $ui.Head.Text = "$($c.DiffFiles) file(s) already exist and are different"
        $ui.AskText.Text = "In $($c.NewerFiles) of them your copy is newer; in $($c.DiffFiles - $c.NewerFiles) the one at the destination is newer or the same age. What should happen to the existing files? New files are copied either way. If an earlier copy was interrupted, choose Replace all."
        $ui.AskList.Text = (@($c.Differs) | Select-Object -First 100 | ForEach-Object { $_.Substring($S.Dest.TrimEnd('\').Length + 1) }) -join "`n"
        Set-Phase 'ask'; [void]$win.Activate(); return
    }
    Start-Copy $(if ($OnConflict -eq 'ask') { 'overwrite' } else { $OnConflict })
}
function Start-Copy([string]$Mode) {
    $made = 0
    $c = $S.Scan; $S.Mode = $Mode; $S.Fresh = $c.Fresh
    $S.Transfer.Mode = $Mode
    $extra = switch ($Mode) { 'overwrite' { $c.DiffBytes } 'both' { $c.DiffBytes } 'newer' { $c.NewerBytes } default { 0 } }
    $S.Total = $c.NewBytes + $extra
    $S.KeepDiff = $(switch ($Mode) { 'overwrite' { 0 } 'both' { 0 } 'newer' { $c.DiffFiles - $c.NewerFiles } default { $c.DiffFiles } })
    $count = $c.NewFiles + $c.DiffFiles - $S.KeepDiff
    $free = [RoboPaste.Native]::Free($S.Dest)
    # New files in full. A file that is replaced reuses the room of the old one, so only what it grows by counts.
    $need = $c.NewBytes + $(switch ($Mode) { 'overwrite' { $c.DiffGrow } 'both' { $c.DiffBytes } 'newer' { $c.NewerGrow } default { 0 } })
    if ($free -ge 0 -and $need -gt $free) { Stop-Work 'failed' ("Not enough room at the destination: {0} needed, {1} free. Nothing was copied." -f (Get-Size $need),(Get-Size $free)); return }
    $how = Select-Threads $S.Sides; $ui.Hint.Text = $how.Why
    $S.Steps = @(Get-Steps $S.Plan $S.WasCut); $S.StepNo = 0
    $S.Jobs = @(foreach ($step in $S.Steps) {
        $jobs = @(Get-Jobs $step.Plan $Mode ($count -gt 0 -and ($S.Total / $count) -ge $BigFileAverage) $how.Count $how.Network $S.Dst $S.Resume)
        $made += $jobs.Count; $step.End = $made; $jobs
    })
    $S.JobNo = 0; $S.Base = 0L; $S.Cur = 0L; $S.Rate.Clear(); $S.Clock = [Diagnostics.Stopwatch]::StartNew()
    $S.LogPath = Join-Path ([IO.Path]::GetTempPath()) ("RoboPaste-" + [guid]::NewGuid().ToString('N') + '.log')
    $S.Count = $count; $S.Name = ''
    $ui.Head.Text = $S.MoveHead = "$(if ($S.WasCut) { 'Moving' } else { 'Copying' }) $('{0:N0}' -f $count) file(s), $(Get-Size $S.Total)"
    [RoboPaste.Native]::KeepAwake($true)
    Set-Phase 'copy'; Start-NextJob
}
function Start-Retry {
    $S.Steps = @($S.Steps | Where-Object { $null -ne $_.Retry })
    # A previous run's new files no longer belong to this run's Cancel cleanup.
    $S.Fresh = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $made = 0
    $S.Total = 0L
    $S.Jobs = @(foreach ($step in $S.Steps) {
        foreach ($file in $step.Retry.GetEnumerator()) {
            if (-not [IO.File]::Exists($file.Key)) { [void]$S.Fresh.Add($file.Key) }
            try { $S.Total += [IO.FileInfo]::new($file.Value).Length } catch { }
        }
        $jobs = @(Get-RetryJobs $step $S.Transfer $S.Dst $S.Resume)
        $made += $jobs.Count; $step.End = $made; $step.Exit = [int]$step.Unresolved; $step.Retry = $null
        $jobs
    })
    $S.JobNo = 0; $S.StepNo = 0; $S.Base = 0L; $S.Cur = 0L
    $S.Errors.Clear(); $S.List = @(); $S.Bad = 0L; $S.Shut = 0; $S.Fatal = ''; $S.Failed = 0; $S.Exit = 0
    $S.Count = $S.RetryCount; $S.RetryCount = 0; $S.Verified = 0L
    $S.Clock.Restart(); $S.Rate.Clear()
    $ui.Head.Text = $S.MoveHead = "Retrying $($S.Count) failed file(s)"
    $ui.Bar.Value = 0; $ui.Hint.Text = 'Checking the affected folders again after retrying'
    [RoboPaste.Native]::KeepAwake($true)
    Set-Phase 'copy'; Start-NextJob
}
function Start-DriveActivity {
    if ($S.Activity) { $S.Activity.Stop = $true }
    # Get-Jobs starts each command with the source and target, quoted when needed.
    $paths = [regex]::Matches($S.Jobs[$S.JobNo - 1], '"[^"]*"|\S+')
    $source = $paths[0].Value.Trim('"') -replace '\\\\$', '\'
    $target = $paths[1].Value.Trim('"') -replace '\\\\$', '\'
    $S.Activity = [RoboPaste.DiskActivity]::new($source, $target)
    $ui.Bottleneck.Text = $S.Activity.Text
}
function Start-NextJob {
    if ($S.JobNo -ge $S.Steps[$S.StepNo].End) { Start-Check; return }
    $i = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\robocopy.exe'), ($S.Jobs[$S.JobNo] + ' /UNILOG:"' + $S.LogPath + '"')
    $i.UseShellExecute = $false; $i.CreateNoWindow = $true
    try { $S.Proc = [Diagnostics.Process]::Start($i); [void]$S.Proc.Handle } catch { Stop-Work 'failed' "Robocopy did not start: $($_.Exception.Message)$(Get-MoveNote)"; return }
    [void][RoboPaste.Native]::KillWithMe($S.Proc.Handle)     # never leave robocopy running on its own when this window dies
    $S.JobNo++; $S.Tail = ''
    Start-DriveActivity
}
function Read-Log {
    if (-not $S.Log) {
        if (-not [IO.File]::Exists($S.LogPath)) { return }
        try { $S.Log = New-Object IO.StreamReader ([IO.File]::Open($S.LogPath,'Open','Read','ReadWrite,Delete')), ([Text.Encoding]::Unicode) } catch { return }
    }
    $text = $S.Tail + $S.Log.ReadToEnd(); if (-not $text) { return }
    $lines = $text -split "\r?\n"; $S.Tail = $lines[-1]
    # With many small files this is thousands of lines per tick. Only the newest name is ever shown, so without an error
    # in this piece the last few lines are enough.
    $n = if ($text.Contains('(0x')) { 0 } else { [Math]::Max(0, $lines.Count - 51) }
    for (; $n -lt $lines.Count - 1; $n++) {
        $l = $lines[$n]
        if ($l -match '\(0x[0-9A-Fa-f]{8}\)\s+(.+)$') { if ($S.Errors.Count -lt 200) { $why = if ($n + 1 -lt $lines.Count) { $lines[$n+1].Trim() } else { '' }; $S.Errors[$Matches[1].Trim()] = $why } }
        elseif ($l -match '\t\s*\d+\t(.+?)\s*$') { $S.Name = $Matches[1] }
    }
}
function Close-Log { if ($S.Log) { $S.Log.Dispose(); $S.Log = $null }; if ($S.LogPath -and [IO.File]::Exists($S.LogPath)) { try { [IO.File]::Delete($S.LogPath) } catch { } } }
function Update-Copy {
    $ui.Bottleneck.Text = $S.Activity.Text
    Read-Log
    # Everything robocopy wrote, and that includes its own log: with many small files the log is a good part of it.
    $w = [RoboPaste.Native]::Written($S.Proc.Handle); if ($w -ge 0 -and $S.Log) { $w -= $S.Log.BaseStream.Length }
    if ($w -gt $S.Cur) { $S.Cur = $w }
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
        $code = $S.Proc.ExitCode
        Read-Log; Close-Log; $S.Base += $S.Cur; $S.Cur = 0L; $S.Proc.Dispose(); $S.Proc = $null
        if ($code -ge 8) {
            $S.PendingExit = $code; $S.Disconnected = $false; $S.Probe = $null
            $S.NextProbe = [datetime]::MinValue
            $ui.Head.Text = 'Checking the connection...'
            Set-Phase 'connect'; Update-Connection
        } else { Complete-Job $code }
    }
}
function Complete-Job([int]$Code) {
    $S.Exit = [Math]::Max([int]$S.Exit, $Code)
    $step = $S.Steps[$S.StepNo]; $step.Exit = [Math]::Max([int]$step.Exit, $Code)
    Start-NextJob
}
function Update-Connection {
    if (-not $S.Probe) {
        if ([datetime]::UtcNow -lt $S.NextProbe) { return }
        # Probe the volume/share, not a file or folder which may simply have been removed.
        $paths = @($S.Endpoints | Where-Object Identity | Sort-Object Mount -Unique)
        $S.Probe = [RoboPaste.ConnectionCheck]::new([string[]]@($paths | ForEach-Object Mount), [string[]]@($paths | ForEach-Object Identity))
        return
    }
    if (-not $S.Probe.Done) { return }
    if ($S.Probe.Changed) {
        Stop-Work 'failed' "The original drive or share could not be confirmed at $($S.Probe.Changed). Check it before pasting again."
        return
    }
    if ($S.Probe.Missing) {
        $ui.Head.Text = 'Waiting for the drive or network share'
        $ui.Now.Text = $S.Probe.Missing; $ui.Left.Text = 'Will retry automatically when reconnected'; $ui.Right.Text = ''
        $S.Disconnected = $true; $S.Probe = $null; $S.NextProbe = [datetime]::UtcNow.AddSeconds(3)
        return
    }
    $S.Probe = $null; $ui.Head.Text = $S.MoveHead; Set-Phase 'copy'
    if ($S.Disconnected) {
        $S.JobNo--; $S.Rate.Clear(); Start-NextJob
    } else { Complete-Job $S.PendingExit }
}
function Test-Quick {
    # Most folders are looked through at once. Waiting that moment here saves a move of many small folders a tick for each.
    for ($n = 0; $n -lt 10 -and -not $S.Scan.Done; $n++) { Start-Sleep -Milliseconds 5 }
    $S.Scan.Done
}
function Get-StepName { $i = $S.Steps[$S.StepNo].Plan.Items; if ($S.Steps.Count -gt 1 -and $i.Count -eq 1) { "`"$($i[0].Leaf)`"" } else { '' } }
function Start-Check {
    if ($S.Activity) { $S.Activity.Stop = $true; $S.Activity = $null }
    $S.Clock.Stop(); $plan = $S.Steps[$S.StepNo].Plan
    Clear-RootAttributes $plan
    $name = Get-StepName
    $ui.Head.Text = if ($name) { "Checking that $name arrived..." } else { 'Checking that everything arrived...' }; $ui.Now.Text = ''
    if ($S.Transfer.Verify) { $ui.Head.Text = 'Verifying file contents with SHA-256...' }
    if ($S.Mode -eq 'both') { $ui.Head.Text = 'Saving numbered copies and checking files...'; $S.Clock.Start() }
    $ui.Right.Text = ''
    $S.Scan = New-Scan $plan $S.Fresh $S.Dst $false $S.Transfer
    if (Test-Quick) { Complete-Check } else { Set-Phase 'check' }
}
function Complete-Check {
    $S.Clock.Stop()
    $c = $S.Scan; $step = $S.Steps[$S.StepNo]
    $S.Verified += $c.Checked
    if ($step.Unresolved) { $S.Exit = [Math]::Max([int]$S.Exit, [int]$step.Unresolved) }
    $bad = $c.NewFiles + $c.DiffFiles + $c.Clashes.Count
    foreach ($m in $c.Missing) { $S.List += "Not there: $m" }
    foreach ($m in $c.Differs) { $S.List += "Not the same: $m" }
    $S.List += @($c.Problems) + @($c.Clashes)
    foreach ($m in $c.Unreadable) { $S.List += "Could not open: $m" }     # both sides: what is in DestUnreadable is in here too
    $S.Bad += $bad; $S.Shut += $c.Unreadable.Count; $S.Links += $c.Links; if ($c.Fatal) { $S.Fatal = $c.Fatal }
    if ($bad -eq 0 -and $c.Unreadable.Count -eq 0 -and $step.Exit -lt 8 -and -not $c.Fatal) {
        if ($S.WasCut) { Start-Clear; return }
    } else {
        $S.Failed++; $step.Retry = $c.Failed; $S.RetryCount += $c.Failed.Count
        if ($step.Exit -ge 8 -and -not $c.Failed.Count) { $step.Unresolved = $step.Exit }
    }
    Start-NextStep
}
function Start-Clear {
    # A move. This step was copied without a problem and the check found every file in it, so its originals can go.
    $plan = $S.Steps[$S.StepNo].Plan; $name = Get-StepName
    $ui.Head.Text = if ($name) { "Removing $name from the old place..." } else { 'Removing the originals...' }; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
    foreach ($i in $plan.Items) { $i.State = 'part' }      # until it is known that all of it is gone
    $S.Scan = New-Scan $plan $null $S.Dst $true $S.Transfer
    if (Test-Quick) { Complete-Clear } else { Set-Phase 'clear' }
}
function Complete-Clear {
    $c = $S.Scan; $S.Removed += $c.Removed; $S.Stayed += $c.Stayed
    $S.Kept += $c.NewFiles + $c.DiffFiles      # no equal file at the destination (any more): never touched
    $S.NotGone += @($c.NotRemoved | ForEach-Object { "Still in the old place: $_" }) + @($c.Unreadable | ForEach-Object { "Could not open: $_" })
    if ($c.Fatal) { $S.NotGone += "Removing stopped: $($c.Fatal)" }
    $S.NotGone += @($c.Problems) + @($c.Clashes)
    if ($c.Stayed -eq 0 -and $c.NotRemoved.Count -eq 0 -and $c.Unreadable.Count -eq 0 -and -not $c.Fatal -and -not $c.Problems.Count -and -not $c.Clashes.Count) { foreach ($i in $S.Steps[$S.StepNo].Plan.Items) { $i.State = 'moved' } }
    Start-NextStep
}
function Start-NextStep {
    $S.StepNo++
    if ($S.StepNo -ge $S.Steps.Count) { Complete-Work; return }
    Set-Note "You used Cut: $(Get-MoveCount) of $($S.All.Count) item(s) moved so far. Each folder is removed from the old place once all of it has arrived and been checked."
    $ui.Head.Text = $S.MoveHead; $S.Clock.Start(); Set-Phase 'copy'; Start-NextJob
}
function Complete-Work {
    $sec = [Math]::Max(0.1, $S.Clock.Elapsed.TotalSeconds)
    $keep = if ($S.KeepDiff -gt 0) { " $($S.KeepDiff) existing file(s) were left as they were." } else { '' }
    if ($S.Failed) {
        $list = @(foreach ($k in $S.Errors.Keys) { "$k`n    $($S.Errors[$k])" }) + $S.List + $S.NotGone
        $retry = if ($S.RetryCount) { " Use Retry failed files for $($S.RetryCount) file(s)." } else { ' Check the details and paste again to retry.' }
        $msg = if ($S.Fatal) { "The copying ended, but the check afterwards did not finish, so some files may be missing: $($S.Fatal)$retry" }
               elseif ($S.Bad -gt 0 -and $S.Shut) { "$($S.Bad) file(s) did not copy, and $($S.Shut) folder(s) or file(s) could not be opened, so anything inside them may be missing too. The rest is there.$retry" }
               elseif ($S.Bad -gt 0) { "$($S.Bad) file(s) could not be copied or verified.$retry" }
               elseif ($S.Shut) { "$($S.Shut) folder(s) or file(s) could not be opened, so anything inside them may be missing. The rest is there.$retry" }
               else { "Robocopy reported a problem (code $($S.Exit)), but every file is there with the right size and date.$keep" }
        if ($S.WasCut) { $msg += if (@($S.All | Where-Object State).Count) { Get-MoveNote } else { ' Because of that nothing was removed: the originals are all still in the old place.' } }
        Stop-Work 'problems' $msg ($list -join "`n"); return
    }
    $speed = if ($S.Total -gt 1e7) { ", $([Math]::Round($S.Total/1e6/$sec)) MB/s" } else { '' }
    $msg = if ($S.Count -eq 0) { 'Nothing needed copying: every file was already there.' } else { "$('{0:N0}' -f $S.Count) file(s), $(Get-Size $S.Total) in $([Math]::Round($sec,1)) s$speed. Every file is there with the right size and date." }
    if ($S.Retrying) { $msg = "Retried $($S.Count) file(s). The affected folders passed the check." }
    if ($S.Transfer.Copies.Count) { $msg += " Saved $($S.Transfer.Copies.Count) file(s) with numbered names." }
    if ($S.Transfer.Verify) { $msg += " Verified $($S.Verified) file(s) with SHA-256." }
    $msg += $keep
    if ($S.Links -gt 0) { $msg += " $($S.Links) link(s) or junction(s) were skipped." }
    if (-not $S.WasCut) { Stop-Work 'ok' $msg; return }
    if ($S.Renamed) { $msg = "$($S.Renamed) item(s) moved directly. " + $msg }
    if ($S.NotGone.Count) {
        Stop-Work 'problems' "$msg $('{0:N0}' -f $S.Removed) original(s) were removed. Some originals were left in place. See the details before removing anything." ($S.NotGone -join "`n"); return
    }
    $msg += if ($S.Kept -eq 0 -and $S.Links -eq 0) { ' The originals were removed.' } else { " $('{0:N0}' -f $S.Removed) original(s) were removed." }
    if ($S.Kept -gt 0) { $msg += " $($S.Kept) stay in the old place, because the file at the destination is a different one." }
    if ($S.Links -gt 0) { $msg += ' The skipped links stay in the old place too.' }
    Clear-CutClipboard; Stop-Work 'ok' $msg
}
function Stop-Work([string]$Outcome, [string]$Message, [string]$Details = '') {
    if ($S.Queue) { $S.Queue.Dispose(); $S.Queue = $null }
    Close-Log; [RoboPaste.Native]::KeepAwake($false)
    $S.Outcome = $Outcome; Set-Phase 'done'; $ui.Bar.Value = if ($Outcome -eq 'ok') { 100 } else { $ui.Bar.Value }
    $ui.Now.Text = ''; $ui.Left.Text=''; $ui.Right.Text=''
    if ($Outcome -ne 'ok') { $moves = Get-MoveList; if ($moves) { $Details = (@($moves, $Details) | Where-Object { $_ }) -join "`n`n"; Update-CutClipboard } }
    $v = Get-Verb
    $ui.Head.Text = switch ($Outcome) { 'ok' {"$v finished"} 'problems' {'Finished, with problems'} 'stopped' {"$v cancelled"} default {"$v failed"} }
    $win.Title = $ui.Head.Text + ' - RoboPaste'
    Set-Note $Message $(switch ($Outcome) { 'ok' {'Success'} 'stopped' {'Info'} 'problems' {'Warning'} default {'Danger'} })
    Set-Details $Details
    if ($Outcome -ne 'ok') { $ui.Task.ProgressState='Error'; $ui.Task.ProgressValue=1 }
}
function Stop-Copy {
    if ($S.Phase -eq 'connect') { Stop-Work 'stopped' ('Stopped waiting. There may be partial files at the destination. Paste again to resume.' + (Get-MoveNote)); return }
    if ($S.Phase -eq 'queued') { Stop-Work 'stopped' 'Removed from the queue.'; return }
    if ($S.Scan) { $S.Scan.Cancel = $true }
    if ($S.Proc) {
        # Only the robocopy this window started. Kill works on a paused one too.
        if (-not $S.Proc.HasExited) { try { $S.Proc.Kill(); [void]$S.Proc.WaitForExit(5000) } catch { } }
        $S.Proc.Dispose(); $S.Proc = $null
        $ui.Head.Text = 'Cancelling, removing unfinished files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
        [RoboPaste.Native]::KeepAwake($false); Close-Log
        # Not the folders that are already moved: what is at the destination is all there is of them.
        $S.Scan = New-Scan @{ Items=@($S.Plan.Items | Where-Object { -not $_.State }) } $S.Fresh $S.Dst; Set-Phase 'tidy'
    } elseif ($S.Phase -eq 'check' -and $S.Mode -eq 'both') {
        # The worker can still be writing a numbered file. Wait for CopyFileEx
        # to acknowledge cancellation before releasing this disk to another window.
        $ui.Head.Text = 'Cancelling numbered copies...'
        $ui.BtnClose.IsEnabled = $false
    } elseif ($S.Phase -eq 'check') {
        $name = Get-StepName
        Stop-Work 'stopped' ($(if ($name) { "Cancelled while $name was being checked. The copying of it had finished." } else { 'The copying itself had finished; only the check afterwards was cancelled.' }) + (Get-MoveNote))
    } elseif ($S.Phase -eq 'clear') {
        # It stops at the next file. Then see what is really gone: it can have been the last one.
        $clock = [Diagnostics.Stopwatch]::StartNew(); while (-not $S.Scan.Done -and $clock.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
        $S.Removed += $S.Scan.Removed; $name = Get-StepName
        if ($S.Scan.Done) { foreach ($i in $S.Steps[$S.StepNo].Plan.Items) { if (-not [IO.Directory]::Exists($i.Source) -and -not [IO.File]::Exists($i.Source)) { $i.State = 'moved' } } }
        Stop-Work 'stopped' ("$(if ($name) { "Every file of $name" } else { 'Every file' }) is at the destination. Removing the originals was stopped part-way: $('{0:N0}' -f $S.Removed) were removed, the rest are still in the old place." + (Get-MoveNote))
    }
    else { Stop-Work 'stopped' ('Nothing was copied.' + $(if ($S.Renamed) { Get-MoveNote })) }
}

function Complete-Tidy {
    # Only files that did not exist before this copy AND are not equal to their source.
    Clear-RootAttributes $S.Plan
    $left = @(); $gone = 0
    foreach ($f in $S.Scan.Unfinished) { if ([RoboPaste.Native]::DeleteFile($f)) { $gone++ } else { $left += "Unfinished, could not be removed: $f" } }
    $some = $S.WasCut -and (Get-MoveCount)
    $msg = if ($some) { (Get-MoveNote).Trim() + $(if ($S.Scan.SameFiles) { " $($S.Scan.SameFiles) file(s) of the rest are at the destination already." }) } else { "$($S.Scan.SameFiles) file(s) are at the destination, complete." }
    if ($gone) { $msg += " $gone unfinished one(s) were removed." }
    if ($S.Mode -ne 'skip' -and $S.Scan.DiffFiles -gt $S.Scan.Unfinished.Count) { $msg += ' An existing file that was being replaced at that moment may be incomplete: paste again and choose "Replace all".' }
    if (-not $some) { $msg += Get-MoveNote }
    Stop-Work 'stopped' $msg ($left -join "`n")
    if ($S.CloseAfter) { $win.Close() }
}

$ui.BtnFiles.Add_Click({ $d = New-Object Windows.Forms.OpenFileDialog; $d.Multiselect = $true; $d.Title = 'Files to copy'; if ($d.ShowDialog() -eq 'OK') { $S.Sources = @($d.FileNames); $S.WasCut=$false; Show-Paths } })
$ui.BtnFolder.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = 'Folder to copy'; $d.ShowNewFolderButton = $false; if ($d.ShowDialog() -eq 'OK') { $S.Sources = @($d.SelectedPath); $S.WasCut=$false; Show-Paths } })
$ui.BtnDest.Add_Click({ $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = 'Copy to this folder'; if ($d.ShowDialog() -eq 'OK') { $S.Dest = $d.SelectedPath; Show-Paths } })
$ui.BtnStart.Add_Click({ Start-Work })
$ui.BtnBoth.Add_Click({ Start-Copy 'both' })
$ui.BtnRetry.Add_Click({
    if ([Windows.MessageBox]::Show($win, "Retry $($S.RetryCount) failed file(s)? Existing copies at those paths may be replaced. Files you chose to keep will be left alone.", 'RoboPaste', 'YesNo', 'Question', 'No') -ne 'Yes') { return }
    $S.Retrying = $true; $S.Outcome = ''; Set-Note ''; Set-Details ''; Enter-Queue
})
$ui.BtnOver.Add_Click({ Start-Copy 'overwrite' }); $ui.BtnNewer.Add_Click({ Start-Copy 'newer' }); $ui.BtnSkip.Add_Click({ Start-Copy 'skip' })
$ui.BtnPause.Add_Click({
    if (-not $S.Proc) { return }
    if ($S.Phase -eq 'copy') { if ([RoboPaste.Native]::Suspend($S.Proc.Handle)) { [RoboPaste.Native]::KeepAwake($false); $S.Clock.Stop(); Set-Phase 'paused'; $ui.Left.Text = 'Paused' } }
    elseif ([RoboPaste.Native]::Resume($S.Proc.Handle)) { [RoboPaste.Native]::KeepAwake($true); $S.Rate.Clear(); $S.Clock.Start(); Set-Phase 'copy'; Start-DriveActivity }
})
$ui.BtnCopyText.Add_Click({ try { [Windows.Forms.Clipboard]::SetText($ui.Note.Text + "`r`n" + $ui.Details.Text) } catch { } })
$ui.BtnOpen.Add_Click({ Start-Process explorer.exe -ArgumentList ('"' + $S.Dest + '"') })
$ui.BtnClose.Add_Click({ if ($S.Phase -in 'scan','ask','copy','paused','check','clear','queued','connect') { Stop-Copy } else { $win.Close() } })
function Update-Menu([string]$Action) {
    try { if ($Action -eq 'remove') { Uninstall-Menu; $U.Go = $false; $U.Settings = Get-UpdateSettings } else { Install-Menu }; Set-Note '' }
    catch { Set-Note "That did not work: $($_.Exception.Message)" 'Danger' }
    Set-Phase 'setup'
}
$ui.BtnMenu.Add_Click({ Update-Menu $ui.BtnMenu.Tag })
$ui.BtnMenuRemove.Add_Click({ Update-Menu 'remove' })
# What a week-old check said may be out of date, so an update always starts with a fresh one.
$ui.BtnUpdate.Add_Click({ $U.Go = Test-Newer $U.Settings.Latest; Start-Update 'check' $true })
$keep = { if ($U.Settings.Check -ne [bool]$ui.UpdateWeekly.IsChecked) { $U.Settings.Check = [bool]$ui.UpdateWeekly.IsChecked; Save-UpdateSettings $U.Settings } }
$ui.UpdateWeekly.Add_Checked($keep); $ui.UpdateWeekly.Add_Unchecked($keep)     # not Click: screen readers toggle without one
$ui.PasteOn.Add_Checked({ Set-Paste }); $ui.PasteOn.Add_Unchecked({ Set-Paste })
$ui.PasteAsk.Add_Checked({ Set-Paste 'ask' }); $ui.PasteRobo.Add_Checked({ Set-Paste 'robopaste' }); $ui.PasteWindows.Add_Checked({ Set-Paste 'windows' })
$win.Add_DragOver({ param($o,$e) $e.Effects = if ($S.Phase -eq 'setup' -and $e.Data.GetDataPresent('FileDrop')) { 'Copy' } else { 'None' }; $e.Handled = $true })
$win.Add_Drop({ param($o,$e) if ($S.Phase -eq 'setup') { $S.Sources = @($e.Data.GetData('FileDrop')); $S.WasCut=$false; Show-Paths } })
$win.Add_Closing({ param($o,$e)
    if ($S.Phase -in 'copy','paused' -or ($S.Phase -eq 'check' -and $S.Mode -eq 'both') -or ($S.Phase -in 'check','clear' -and $S.StepNo -lt $S.Steps.Count - 1)) {
        # The copy goes on while the question is open and can be over by the time it is answered.
        $yes = [Windows.MessageBox]::Show($win,'A copy is still running. Cancel it?','RoboPaste','YesNo','Question') -eq 'Yes'
        if ($yes -and $S.Phase -ne 'done') { $S.CloseAfter = $true; Stop-Copy }
        if (-not $yes -or $S.Phase -ne 'done') { $e.Cancel = $true }
    } elseif ($S.Phase -eq 'tidy') { $S.CloseAfter = $true; $e.Cancel = $true
    } elseif ($S.Scan) { $S.Scan.Cancel = $true }
})

$timer = New-Object Windows.Threading.DispatcherTimer; $timer.Interval = [TimeSpan]::FromMilliseconds(200)
$timer.Add_Tick({
    try {
        switch ($S.Phase) {
            'queued' { if ($S.Queue.TryEnter()) { Start-QueuedWork } }
            'connect' { Update-Connection }
            'scan'  { $ui.Left.Text = '{0:N0} files, {1}' -f $S.Scan.Files, (Get-Size $S.Scan.Bytes); if ($S.Scan.Done) { Complete-Scan } }
            'copy'  { if ($S.Proc) { Update-Copy } }
            'check' {
                $ui.Left.Text = "$($S.Scan.Files) file(s)"; $ui.Now.Text = $S.Scan.Current
                if ($S.Scan.Done) {
                    if ($S.Scan.Cancel) {
                        Stop-Work 'stopped' ("Stopped while saving or checking numbered copies. Completed files remain at the destination." + (Get-MoveNote))
                        if ($S.CloseAfter) { $win.Close() }
                    } else { Complete-Check }
                }
            }
            'tidy'  { if ($S.Scan.Done) { Complete-Tidy } }
            'clear' { $ui.Left.Text = '{0:N0} removed' -f ($S.Removed + $S.Scan.Removed); if ($S.Scan.Done) { Complete-Clear } }
        }
    } catch { if ($S.Proc -and -not $S.Proc.HasExited) { try { $S.Proc.Kill() } catch { } }; $S.Proc = $null; Stop-Work 'failed' "Something went wrong in this window: $($_.Exception.Message)" $_.ScriptStackTrace }
    if ($U.Step) { try { Update-Update } catch { Stop-Update "The update did not work: $($_.Exception.Message)" } }
    if ($ShotFile) {
        $win.UpdateLayout(); $r = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]$win.Content.ActualWidth + 32), ([int]$win.Content.ActualHeight + 26), 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
        $r.Render($win); $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($r))
        $fs = [IO.File]::Create($ShotFile); $enc.Save($fs); $fs.Close()
    }
    if ($ResultFile -and ($S.Phase -in 'done','ask' -or ($S.Phase -eq 'setup' -and $S.Outcome))) {
        $timer.Stop(); @{ outcome=$(if ($S.Phase -eq 'ask') { 'ask' } else { $S.Outcome }); head=$ui.Head.Text; note=$ui.Note.Text; details=$ui.Details.Text; exit=$S.Exit; seconds=$(if ($S.Clock) { $S.Clock.Elapsed.TotalSeconds }); total=$S.Total; written=$S.Base; jobs=$S.Jobs; renamed=$S.Renamed; removed=$S.Removed } | ConvertTo-Json | Set-Content -LiteralPath $ResultFile -Encoding UTF8
        $win.Close()
    }
})
function Get-Sources {
    $S.Sources = @(if ($ListFile) { Get-Content -LiteralPath $ListFile -Encoding UTF8 } else { Get-Clip })
    if ($Cut) { $S.WasCut = $true }
}
function Start-Paste {
    # Reading the clipboard and looking at the drives can take seconds (a busy clipboard, a slow share, a sleeping disk),
    # so it waits until the window is on screen. Cancelled or closed by then: nothing may start, a cut would move files.
    try {
        if ($S.Phase -ne 'scan' -or -not $win.IsVisible) { return }
        Get-Sources
        if ($S.Phase -ne 'scan' -or -not $win.IsVisible) { return }
        Start-Work
    } catch { Stop-Work 'failed' "Something went wrong in this window: $($_.Exception.Message)" $_.ScriptStackTrace }
}
$win.Add_ContentRendered({
    [RoboPaste.Native]::TakeFront((New-Object Windows.Interop.WindowInteropHelper $win).Handle, $front)
    # Below Render and Input, so the first picture is out before this keeps the window busy.
    [void]$win.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{
        if ($Dest) { Start-Paste }
        $timer.Start()
        if (-not $ResultFile -and (Test-Menu) -and (Test-UpdateDue $U.Settings ([datetime]::UtcNow))) { Start-Update 'check' $false }
    })
})

Set-Note ''; Set-Details ''; $ui.Head.Text = 'What do you want to copy?'
if ($Dest) {
    $S.Dest = Get-RealDest $Dest ([RoboPaste.Native]::ParentCommand())
    $ui.To.Text = $S.Dest; $ui.Head.Text = 'Looking at the files...'; Set-Phase 'scan'     # Start-Paste does the rest
} else {
    Get-Sources
    # Opened from a newer download while an older copy is in the right-click menu: replace that copy straight away.
    $updated = $false
    if (-not $ResultFile -and (Test-Menu) -and -not (Test-MenuCurrent)) { try { Install-Menu; $updated = $true } catch { } }
    Set-Phase 'setup'; Show-Paths
    # Switched on, but the helper is not there any more.
    if (-not $ResultFile -and (Test-Menu) -and (Get-PasteSettings).On -and -not [RoboPaste.Paste]::Tell((Get-WatchName), 0)) { try { Set-PasteWatch $true } catch { } }
    if ($updated) { Set-Note ("The installed RoboPaste was updated to this version ($ScriptVersion)." + $(if ($S.WasCut) { ' The files on the clipboard were cut, so they will be moved.' } else { '' })) 'Success' }
}
[void]$win.ShowDialog()
$timer.Stop(); Close-Log
if ($S.Queue) { $S.Queue.Dispose() }
# PowerShell would wait for a request that is still under way before it ends.
if ($U.Job -or @($UpdateAbandoned | Where-Object { -not $_.Handle.IsCompleted }).Count) {
    if ($U.Step -eq 'download') { try { [IO.Directory]::Delete($U.Folder, $true) } catch { } }
    [Environment]::Exit(0)
}
