<#
RoboPaste uses CopyFileEx for eligible local copies and Robocopy for other transfers.

  Copy files in Explorer (Ctrl+C), right-click the destination folder, "Paste with Robocopy".
  Can also offer itself on Ctrl+V (off until switched on): then a hidden helper (-Watch) runs from sign-in and asks
  "RoboPaste or Windows copy?".
  Started with no arguments it opens the same window with pickers and the install and update buttons.

RULES
  - Goes online for one thing: asking GitHub for the latest release, once a week when a window opens (can be switched
    off) or on a click. Sends nothing about the PC or the user. An update is only installed after a click.
  - Robocopy only ever copies. Never /MIR, /PURGE, /MOV or /MOVE. Only remove originals after Cut (Ctrl+X),
    one folder at a time, after a successful copy and check. Compare contents again before removal.
    Cancel leaves destination files alone because another program may have created or edited them.
  - A file that already exists and differs is never overwritten without asking first.
  - The Ctrl+V helper has no keyboard hook. It holds the hotkey Ctrl+V only while File Explorer or the desktop is in
    front and files are on the clipboard, so it never sees any other key. In doubt Windows does the paste.
  - Use Brush.* resources for both light and dark themes.
  - ASCII, Windows PowerShell 5.1. Each copy window has its own UI thread.
#>
param(
    [string]$Dest,            # destination folder; sources come from the clipboard
    [uint32]$ClipboardSequence, # selection the Ctrl+V helper offered
    [string]$ListFile,        # sources from a UTF-8 text file, one path per line, instead of the clipboard
    [ValidateSet('ask','overwrite','newer','skip','both')][string]$OnConflict = 'ask',
    [switch]$Verify,
    [switch]$Restartable,
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Ask,             # with -Uninstall: ask first, then say it is done (the "Installed apps" button)
    [ValidateSet('System','Light','Dark')][string]$Theme = 'System',   # System follows the Windows app setting
    [switch]$Watch,           # the Ctrl+V helper: no window of its own until there is something to ask
    [hashtable]$PendingPaste, # private handoff from the helper to one preloaded STA window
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
trap { if ($LibOnly -or $ResultFile -or ($PendingPaste -and -not $PendingPaste.Dest)) { break }; Show-StartError $_; exit 1 }

$ScriptVersion = 'v0.18'
$Threads = 8                  # Select-Threads lowers this for HDD and USB drives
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
using System.Threading.Tasks;
using System.IO;
using System.Security.Cryptography;
namespace RoboPaste {
  // Keep the decisions for the entire operation. A count of skipped files is not
  // enough to tell a deliberately skipped file from a failed replacement.
  public class Transfer {
    public string Mode;
    public bool Verify;
    public bool Moving;
    public bool LocalResume;
    public bool ExactTime;     // every side keeps 100 ns file times (NTFS, ReFS); exFAT rounds to 10 ms, FAT to 2 s
    public readonly Dictionary<string,List<ResumeFile>> Candidates = new Dictionary<string,List<ResumeFile>>(StringComparer.OrdinalIgnoreCase);
    public readonly Dictionary<string,string> Mappings = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public void CheckMappings() {
      if (Mappings.Count == 0) return;
      foreach (var m in Mappings)
        if (!String.Equals(Drive.Identity(m.Key), m.Value, StringComparison.OrdinalIgnoreCase))
          throw new IOException("Drive mapping lost or changed: " + m.Key);
    }
    public readonly Dictionary<string,bool> Conflicts = new Dictionary<string,bool>(StringComparer.OrdinalIgnoreCase);
    public readonly Dictionary<string,string> Copies = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public readonly HashSet<string> Repair = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    public bool Skip(string path) {
      bool newer;
      return Conflicts.TryGetValue(path, out newer) && (Mode == "skip" || (Mode == "newer" && !newer));
    }
  }
  public class ResumeFile {
    public string Source, Target;
    public long Length, SourceTime, TargetTime, TargetLength;
  }

  // Local /Z can restart at zero. Only reuse a prefix after comparing it
  // byte for byte under open handles. Robocopy still runs afterwards and
  // handles unsupported files, new files, directories and metadata changes.
  public sealed class LocalResume {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StreamInfo {
      public long Size;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)] public string Name;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Info {
      public uint Attr;
      public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
      public uint Serial, High, Low, Links, IdHigh, IdLow;
      public long Time { get { return ((long)Written.dwHighDateTime << 32) | (uint)Written.dwLowDateTime; } }
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr FindFirstStreamW(string path, int level, out StreamInfo info, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool FindNextStreamW(IntPtr h, out StreamInfo info);
    [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, out Info info);
    [DllImport("kernel32.dll")] static extern bool SetFileTime(Microsoft.Win32.SafeHandles.SafeFileHandle h,
      ref System.Runtime.InteropServices.ComTypes.FILETIME created, ref System.Runtime.InteropServices.ComTypes.FILETIME accessed,
      ref System.Runtime.InteropServices.ComTypes.FILETIME written);
    [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] static extern int memcmp(byte[] a, byte[] b, UIntPtr n);
    internal static bool SingleStream(string path, bool folder = false) {
      StreamInfo data;
      IntPtr h = FindFirstStreamW(path, 0, out data, 0);
      // A directory without named streams returns ERROR_HANDLE_EOF immediately.
      if (h == new IntPtr(-1)) return folder && Marshal.GetLastWin32Error() == 38;
      try { return !folder && data.Name == "::$DATA" && !FindNextStreamW(h, out data) && Marshal.GetLastWin32Error() == 38; }
      finally { FindClose(h); }
    }
    public volatile bool Done, Cancel, Paused;
    public volatile string Current;
    public string Error;
    public long Reused, Written;
    readonly byte[] source = new byte[2*1024*1024], target = new byte[2*1024*1024];
    public LocalResume(Transfer work, string[] roots) {
      ThreadPool.QueueUserWorkItem(delegate {
        try {
          foreach (string root in roots) {
            List<ResumeFile> files;
            if (!work.Candidates.TryGetValue(root, out files)) continue;
            foreach (ResumeFile f in files) {
              if (Cancel) return;
              if (work.Skip(f.Target)) continue;
              Current = f.Target;
              ContinueFile(f);
            }
          }
        } catch (Exception ex) { Error = Current + " - " + ex.Message; }
        finally { Done = true; }
      });
    }
    int ReadUpTo(FileStream stream, byte[] buf, int count) {
      int total = 0;
      while (total < count && !Cancel) {
        int n = stream.Read(buf, total, count - total);
        if (n == 0) break;
        total += n;
      }
      return total;
    }
    void ContinueFile(ResumeFile f) {
      // Never use an existing reparse point, encrypted, compressed, sparse,
      // read-only or multi-stream file as a resume buffer.
      if (!SingleStream(f.Source) || !SingleStream(f.Target)) return;
      bool writing = false;
      try {
        if ((File.GetAttributes(f.Target) & FileAttributes.ReparsePoint) != 0) return;
        using (var input = new FileStream(f.Source, FileMode.Open, FileAccess.Read, FileShare.Read, 4096, FileOptions.SequentialScan))
        using (var output = new FileStream(f.Target, FileMode.Open, FileAccess.ReadWrite, FileShare.None, 4096, FileOptions.SequentialScan)) {
          Info a, b;
          if (!GetFileInformationByHandle(input.SafeFileHandle, out a) || !GetFileInformationByHandle(output.SafeFileHandle, out b) ||
              b.Links != 1 || ((a.Attr | b.Attr) & ~0x20A6u) != 0 || a.Time != f.SourceTime || b.Time != f.TargetTime ||
              input.Length != f.Length || output.Length != f.TargetLength) return;
          long matched = 0;
          bool parallel = f.TargetLength >= 2 * 1024 * 1024;
          using (var done = parallel ? new ManualResetEventSlim(false) : null) {
            while (input.Position < input.Length) {
              while (Paused && !Cancel) Thread.Sleep(50);
              if (Cancel) return;
              int n, m = 0;
              if (!writing && parallel && output.Position < output.Length) {
                int want = (int)Math.Min(source.Length, input.Length - input.Position);
                Exception err = null;
                done.Reset();
                ThreadPool.QueueUserWorkItem(delegate {
                  try { m = ReadUpTo(output, target, want); } catch (Exception e) { err = e; } finally { done.Set(); }
                });
                try { n = ReadUpTo(input, source, want); }
                finally { done.Wait(); }
                if (err != null) throw err;
                if (Cancel) return;
                if (n == 0) throw new EndOfStreamException();
                if (m == n && memcmp(source, target, (UIntPtr)(uint)n) == 0) { matched += n; continue; }
                if (matched == 0) return;
                output.Position = matched;
                writing = true;
              } else {
                n = ReadUpTo(input, source, source.Length);
                if (Cancel) return;
                if (n == 0) throw new EndOfStreamException();
                if (!writing) {
                  m = ReadUpTo(output, target, n);
                  if (Cancel) return;
                  if (m == n && memcmp(source, target, (UIntPtr)(uint)n) == 0) { matched += n; continue; }
                  if (matched == 0) return;
                  output.Position = matched;
                  writing = true;
                }
              }
              output.Write(source, 0, n);
              Interlocked.Add(ref Written, n);
            }
          }
          if (Cancel) return;
          if (writing) output.Flush(true);
          if (!SetFileTime(output.SafeFileHandle, ref a.Created, ref a.Accessed, ref a.Written)) return;
          Interlocked.Add(ref Reused, matched);
        }
        File.SetAttributes(f.Target, File.GetAttributes(f.Source));
      } catch (IOException) { if (writing) throw; }
        catch (UnauthorizedAccessException) { if (writing) throw; }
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
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetFileInformationByHandle(
      Microsoft.Win32.SafeHandles.SafeFileHandle h, int kind, ref int value, uint size);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool RemoveDirectoryW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern uint GetFileAttributesW(string p);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool SetFileAttributesW(string p, uint a);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr p, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] static extern int memcmp(byte[] a, byte[] b, UIntPtr n);
    static readonly IntPtr Bad = new IntPtr(-1);
    const uint None = 0xFFFFFFFF;

    public long Files, Bytes, NewFiles, NewBytes, SameFiles, DiffFiles, DiffBytes, NewerFiles, NewerBytes, Links;
    public long DiffGrow, NewerGrow;                                  // extra room needed when those files are replaced
    public volatile bool Done, Cancel;
    public Transfer Transfer;
    public long Checked;
    public volatile string Current;
    public readonly Dictionary<string,string> Failed = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public readonly Dictionary<string,string> Partials = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
    public readonly List<string> Problems = new List<string>();
    public bool Dst;                                                  // set before Start: robocopy gets /DST too
    public string Fatal;
    public readonly List<string> Missing = new List<string>();
    public readonly List<string> Differs = new List<string>();
    public readonly List<string> Unreadable = new List<string>();
    public readonly List<string> DestUnreadable = new List<string>(); // destination side only: what is there is unknown, not empty
    public readonly List<string> Clashes = new List<string>();        // folder against file of the same name; in no other list or count
    public readonly HashSet<string> Fresh = new HashSet<string>(StringComparer.OrdinalIgnoreCase);  // was not there before
    public HashSet<string> Before;                                    // paths absent at the first look
    public readonly List<string> Unfinished = new List<string>();     // in Before, there now, and not equal to the source
    // A move (Cut): set Remove before Start, and only after a copy that was checked. Every source file that has an
    // equal file at the destination is deleted, then every source folder that is empty by then.
    public bool Remove;
    public long Removed, Stayed;                                      // Stayed: should have gone, but could not be removed
    public readonly List<string> NotRemoved = new List<string>();
    public long[] ItemNewFiles, ItemNewBytes;                         // subtract items renamed after the conflict prompt
    string probeS, probeD; bool probeOk;
    string[] src, dst; bool[] isDir;
    public bool[] Roots;      // whole drives; a mapped one is a share path by now and no longer looks like "X:\"
    public int Workers = 1;
    const int MaxDirectFiles = 8192, MaxDirectFolders = 256;
    const long MaxDirectBytes = 4L * 1024 * 1024 * 1024;
    public DirectCopy Batch;

    public bool CanStartDirect {
      get {
        return Done && !Cancel && Fatal == null && Batch != null && Before == null && !Remove &&
               Transfer != null && !Transfer.Moving && !Transfer.LocalResume && Files > 0 &&
               Files == Fresh.Count && Files == NewFiles && Files == Batch.Files.Count &&
               Links == 0 && Unreadable.Count == 0 && Clashes.Count == 0;
      }
    }
    // The caller holds the volume locks and has checked identity and free space.
    public DirectCopy StartDirect(int workers) {
      if (!CanStartDirect || Transfer.Mode != "skip") return null;
      DirectCopy copy = Batch;
      Batch = null;
      copy.Start(workers);
      return copy;
    }
    string itemRoot;
    readonly object sync = new object();
    readonly ManualResetEventSlim doneEvent = new ManualResetEventSlim(false);
    struct VerifyWork { public string From, Where, Original; public bool Take; }

    public bool WaitDone(int ms) { return Done || doneEvent.Wait(ms); }
    public void Start(string[] s, string[] d, bool[] dir) {
      src = s; dst = d; isDir = dir; ItemNewFiles = new long[s.Length]; ItemNewBytes = new long[s.Length];
      Thread t = new Thread(Run); t.IsBackground = true; t.Start();
    }
    void Run() {
      try {
        List<VerifyWork> loosePending = Workers > 1 && (Remove || (Transfer != null && Before != null && (Transfer.Verify || Transfer.Moving))) ? new List<VerifyWork>() : null;
        for (int i = 0; i < src.Length && !Cancel; i++) {
          itemRoot = src[i];
          long files = NewFiles, bytes = NewBytes;
          if (isDir[i]) Walk(src[i], dst[i], true, src[i].TrimEnd('\\').Length == 2 || (Roots != null && i < Roots.Length && Roots[i]), false);
          else One(src[i], dst[i], loosePending);
          ItemNewFiles[i] = NewFiles - files; ItemNewBytes[i] = NewBytes - bytes;
        }
        if (loosePending != null && loosePending.Count > 0) FlushVerify(loosePending);
      } catch (Exception e) { Fatal = e.Message; }
      Done = true;
      doneEvent.Set();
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
    void Left(string what, int err) { Interlocked.Increment(ref Stayed); lock (sync) { if (NotRemoved.Count < 200) NotRemoved.Add(what + "  (Windows error " + err + ")"); } }
    // Read-only files and folders are moved by Explorer too. The mark is put back when removing still fails.
    static int TakeDirectory(string p) {
      if (RemoveDirectoryW(p)) return 0;
      int err = Marshal.GetLastWin32Error(); uint a = GetFileAttributesW(p);
      if (err != 5 || a == None || (a & 1) == 0 || !SetFileAttributesW(p, (a & ~1u) == 0 ? 0x80 : a & ~1u)) return err;
      if (RemoveDirectoryW(p)) return 0;
      err = Marshal.GetLastWin32Error(); SetFileAttributesW(p, a); return err;
    }
    // Delete the very file we read. A second path lookup could remove a replacement.
    void Drop(string from, FileStream input) {
      string p = Long(from);
      int delete = 1;
      if (SetFileInformationByHandle(input.SafeFileHandle, 4, ref delete, 4)) { Interlocked.Increment(ref Removed); return; }
      int err = Marshal.GetLastWin32Error();
      uint a = GetFileAttributesW(p);
      if (err == 5 && a != None && (a & 1) != 0 && SetFileAttributesW(p, a == 1 ? 0x80 : a & ~1u)) {
        if (SetFileInformationByHandle(input.SafeFileHandle, 4, ref delete, 4)) { Interlocked.Increment(ref Removed); return; }
        err = Marshal.GetLastWin32Error(); SetFileAttributesW(p, a);
      }
      Left(from, err);
    }
    static bool IsLink(FindData f) { return (f.Attr & 0x400) != 0 && (f.Tag == 0xA0000003 || f.Tag == 0xA000000C); }
    public static bool IsLinkPath(string path) {
      FindData f; IntPtr h = FindFirstFileW(Long(path), out f);
      if (h == Bad) return false;
      FindClose(h); return IsLink(f);
    }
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
      if (Batch != null) {
        if (root || d.Length >= 240 || s.Length >= 240 || s.EndsWith(".") || s.EndsWith(" ") || Batch.Folders.Count >= MaxDirectFolders ||
            (look && GetFileAttributesW(Long(d)) != None) || (GetFileAttributesW(Long(s)) & ~0x20B7u) != 0) Batch = null;
        else Batch.Folders.Add(new KeyValuePair<string,string>(s, d));
      }
      if (s == itemRoot && !root && IsLinkPath(s)) { Links++; return; }
      if (s == itemRoot && IsLinkPath(d)) { Clashes.Add(d + " (destination link or junction)"); return; }
      List<FindData> a = new List<FindData>(); int err;
      if (!List(s, a, out err)) { Unreadable.Add(s + "  (Windows error " + err + ")"); }
      Dictionary<string, FindData> there = null;
      if (look) {
        List<FindData> b = new List<FindData>();
        if (List(d, b, out err)) {
          there = new Dictionary<string, FindData>(b.Count, StringComparer.OrdinalIgnoreCase);
          foreach (FindData x in b) there[x.Name] = x;
        } else if (err != 2 && err != 3) { unknown = true; NoDest(d, err); }
      }
      bool take = Remove && there != null && !root && TwoPlaces(s, d);
      List<VerifyWork> pending = Workers > 1 && (take || (Transfer != null && Before != null && (Transfer.Verify || Transfer.Moving))) ? new List<VerifyWork>() : null;
      foreach (FindData f in a) {
        if (Cancel) return;
        if (IsLink(f)) { Links++; continue; }
        FindData o = new FindData(); bool has = there != null && there.TryGetValue(f.Name, out o);
        if ((f.Attr & 0x10) != 0) {
          if (root && (f.Name.Equals("System Volume Information", StringComparison.OrdinalIgnoreCase) || f.Name.Equals("$RECYCLE.BIN", StringComparison.OrdinalIgnoreCase))) continue;
          if (has && IsLink(o)) { Clashes.Add(Join(d, f.Name) + " (destination link or junction)"); continue; }
          if (has && (o.Attr & 0x10) == 0) { Clashes.Add(Join(d, f.Name) + "  (a file is in the way of this folder)"); continue; }
          Walk(Join(s, f.Name), Join(d, f.Name), has, false, unknown);
        } else Count(f, has, o, Join(d, f.Name), unknown, Join(s, f.Name), take, pending);
      }
      if (pending != null && pending.Count > 0) FlushVerify(pending);
      // Only a folder that is empty by now goes: Windows refuses any other (error 145), and that is no fault.
      if (take && !Cancel) {
        if (Transfer != null) Transfer.CheckMappings();
        err = TakeDirectory(Long(s)); if (err != 0 && err != 145) Left(s, err);
      }
    }
    void One(string s, string d, List<VerifyWork> pending) {
      FindData f, o; IntPtr h = FindFirstFileW(Long(s), out f);
      if (h == Bad) { Unreadable.Add(s + "  (Windows error " + Marshal.GetLastWin32Error() + ")"); return; }
      FindClose(h);
      if (IsLink(f)) { Links++; return; }
      h = FindFirstFileW(Long(d), out o); int err = h == Bad ? Marshal.GetLastWin32Error() : 0;
      bool has = h != Bad, unknown = !has && err != 2 && err != 3;
      if (has) FindClose(h); else if (unknown) NoDest(d, err);
      string sp = System.IO.Path.GetDirectoryName(s), dp = System.IO.Path.GetDirectoryName(d);
      Count(f, has, o, d, unknown, s, Remove && has && sp != null && dp != null && TwoPlaces(sp, dp), pending);
    }
    // Open with extended paths just like the directory walk. Do not read through
    // a writer while checking a file. Check cancellation between blocks.
    byte[] block, block2;
    static FileStream OpenForCheck(string path, bool deleting) {
      var h = new Microsoft.Win32.SafeHandles.SafeFileHandle(CreateFileW(Long(path), deleting ? 0x80010000u : 0x80000000u, 1, IntPtr.Zero, 3, 0x08000000, IntPtr.Zero), true);
      if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
      try { return new FileStream(h, FileAccess.Read); }
      catch { h.Dispose(); throw; }
    }
    static HashAlgorithm NewSha256() {
      try { return new SHA256Cng(); } catch { return SHA256.Create(); }
    }
    byte[] Digest(FileStream stream, byte[] buf) {
      using (var sha = NewSha256()) {
        int n;
        while (!Cancel && (n = stream.Read(buf, 0, buf.Length)) > 0) sha.TransformBlock(buf, 0, n, buf, 0);
        sha.TransformFinalBlock(buf, 0, 0);
        return sha.Hash;
      }
    }
    bool HashEqual(FileStream input, FileStream output, byte[] b1, byte[] b2, bool allowParallel) {
      byte[] h1, h2 = null;
      if (allowParallel && input.Length >= 262144) {
        Exception err = null;
        using (var done = new ManualResetEventSlim(false)) {
          ThreadPool.QueueUserWorkItem(delegate {
            try { h2 = Digest(output, b2); } catch (Exception e) { err = e; } finally { done.Set(); }
          });
          try { h1 = Digest(input, b1); }
          finally { done.Wait(); }
        }
        if (err != null) throw err;
      } else {
        h1 = Digest(input, b1);
        if (Cancel) return false;
        h2 = Digest(output, b2);
      }
      if (Cancel || h1.Length != h2.Length) return false;
      for (int i = 0; i < h1.Length; i++) if (h1[i] != h2[i]) return false;
      return true;
    }
    int ReadFull(FileStream stream, byte[] buf) {
      int total = 0;
      while (total < buf.Length && !Cancel) {
        int n = stream.Read(buf, total, buf.Length - total);
        if (n == 0) break;
        total += n;
      }
      return total;
    }
    bool BytesEqual(FileStream input, FileStream output, byte[] b1, byte[] b2, bool allowParallel) {
      bool parallel = allowParallel && input.Length >= 262144;
      using (var done = parallel ? new ManualResetEventSlim(false) : null) {
        while (!Cancel) {
          int n1, n2 = 0;
          if (parallel) {
            Exception err = null;
            done.Reset();
            ThreadPool.QueueUserWorkItem(delegate {
              try { n2 = ReadFull(output, b2); } catch (Exception e) { err = e; } finally { done.Set(); }
            });
            try { n1 = ReadFull(input, b1); }
            finally { done.Wait(); }
            if (err != null) throw err;
          } else {
            n1 = ReadFull(input, b1);
            if (Cancel) return false;
            n2 = ReadFull(output, b2);
          }
          if (Cancel) return false;
          if (n1 != n2) return false;
          if (n1 == 0) return true;
          if (memcmp(b1, b2, (UIntPtr)(uint)n1) != 0) return false;
        }
      }
      return false;
    }
    bool VerifyPairCore(string from, string where, bool deleting, byte[] b1, byte[] b2, bool allowParallel) {
      Current = where;
      bool hash = !deleting && Transfer != null && Transfer.Verify;
      try {
        using (var input = OpenForCheck(from, deleting))
        using (var output = OpenForCheck(where, false)) {
          if (input.Length == output.Length && (hash ? HashEqual(input, output, b1, b2, allowParallel) : BytesEqual(input, output, b1, b2, allowParallel)) && !Cancel) {
            Interlocked.Increment(ref Checked);
            if (deleting) {
              if (Transfer != null) Transfer.CheckMappings();
              if (!Cancel) Drop(from, input);
            }
            return true;
          }
        }
        if (!Cancel) lock (sync) { Problems.Add((hash ? "SHA-256 mismatch: " : "Content mismatch: ") + where); }
      } catch (Exception e) { lock (sync) { Problems.Add("Cannot verify " + where + " (" + e.Message + ")"); } }
      return false;
    }
    bool VerifyPair(string from, string where, bool deleting) {
      if (block == null) block = new byte[2 * 1024 * 1024];
      if (block2 == null) block2 = new byte[2 * 1024 * 1024];
      return VerifyPairCore(from, where, deleting, block, block2, true);
    }
    void FlushVerify(List<VerifyWork> pending) {
      if (pending.Count == 1) {
        var w = pending[0];
        if (!Cancel) {
          if (VerifyPair(w.From, w.Where, w.Take)) SameFiles++;
          else { Failed[w.Original] = w.From; if (Transfer != null) Transfer.Repair.Add(w.Original); DiffFiles++; }
        }
        return;
      }
      Parallel.ForEach(pending, new ParallelOptions { MaxDegreeOfParallelism = Workers },
        () => new byte[][] { new byte[2 * 1024 * 1024], new byte[2 * 1024 * 1024] },
        (w, state, bufs) => {
          if (Cancel) { state.Stop(); return bufs; }
          if (VerifyPairCore(w.From, w.Where, w.Take, bufs[0], bufs[1], false)) {
            Interlocked.Increment(ref SameFiles);
          } else {
            lock (sync) { Failed[w.Original] = w.From; if (Transfer != null) Transfer.Repair.Add(w.Original); }
            Interlocked.Increment(ref DiffFiles);
          }
          return bufs;
        },
        bufs => { });
    }
    delegate uint Progress(long total, long done, long size, long copied, uint index, uint reason, IntPtr src, IntPtr dst, IntPtr data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CopyFileExW(string source, string target, Progress progress, IntPtr data, IntPtr cancel, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateDirectoryW(string path, IntPtr security);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileTime(IntPtr h, ref long created, ref long accessed, ref long written);

    // Copy only paths the scan found missing. COPY_FILE_FAIL_IF_EXISTS protects
    // files created by another process between the scan and the copy.
    public sealed class DirectCopy {
      internal readonly List<KeyValuePair<string,string>> Folders = new List<KeyValuePair<string,string>>();
      internal readonly List<KeyValuePair<string,string>> Files = new List<KeyValuePair<string,string>>();
      public volatile bool Cancel, Paused, Done, Fallback;
      readonly ManualResetEventSlim stopped = new ManualResetEventSlim();
      public void CancelAndWait() {
        Cancel = true;
        stopped.Wait();
      }
      const uint FailIfExists = 1;
      public volatile string Current;
      public string Error;
      public long Written;
      bool ShouldStop() {
        while (Paused && !Cancel) Thread.Sleep(25);
        return Cancel;
      }
      public void Start(int workers) {
        ThreadPool.QueueUserWorkItem(delegate {
          try { Copy(workers); }
          catch (Exception e) { Error = e.GetBaseException().Message; }
          finally { Done = true; stopped.Set(); }
        });
      }
      void Copy(int workers) {
        foreach (var dir in Folders) {
          if (ShouldStop()) return;
          if (!LocalResume.SingleStream(Long(dir.Key), true)) { Fallback = true; return; }
        }
        foreach (var file in Files) {
          if (ShouldStop()) return;
          if (!LocalResume.SingleStream(Long(file.Key))) { Fallback = true; return; }
        }
        foreach (var dir in Folders) {
          if (ShouldStop()) return;
          if (!CreateDirectoryW(Long(dir.Value), IntPtr.Zero)) {
            int err = Marshal.GetLastWin32Error();
            if (err != 80 && err != 183) { Fallback = true; return; }
            throw CopyError(dir.Value, err);
          }
        }
        Parallel.ForEach(Files, new ParallelOptions { MaxDegreeOfParallelism = workers }, file => {
          if (ShouldStop() || Fallback) return;
          Current = file.Key;
          long last = 0;
          if (!CopyFileExW(Long(file.Key), Long(file.Value), delegate(long total, long done, long size, long copied,
              uint index, uint reason, IntPtr src, IntPtr dst, IntPtr data) {
            Interlocked.Add(ref Written, done - last); last = done;
            return ShouldStop() ? 1u : 0u;
          }, IntPtr.Zero, IntPtr.Zero, FailIfExists) && !Cancel) {
            int err = Marshal.GetLastWin32Error();
            // Robocopy can retry a missing file. An existing target may belong
            // to someone else or be incomplete, even if its size looks right.
            if (err == 80 || err == 183 || GetFileAttributesW(Long(file.Value)) != None)
              throw CopyError(file.Value, err);
            Fallback = true;
          }
        });
        if (Fallback) return; // /DCOPY:DAT will set the directory times
        // Set timestamps after creating children, which changes the parent date.
        for (int i = Folders.Count - 1; i >= 0 && !ShouldStop(); i--) {
          var pair = Folders[i];
          var source = new DirectoryInfo(pair.Key);
          if ((GetFileAttributesW(Long(pair.Value)) & 0x410) != 0x10)
            throw new IOException("The destination folder changed: " + pair.Value);
          // Explorer and other readers may already be enumerating the folder.
          // Request only FILE_WRITE_ATTRIBUTES and share read, write and delete.
          long created = source.CreationTimeUtc.ToFileTimeUtc(), accessed = source.LastAccessTimeUtc.ToFileTimeUtc();
          long written = source.LastWriteTimeUtc.ToFileTimeUtc();
          string path = Long(pair.Value);
          IntPtr h = CreateFileW(path, 0x100, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
          if (h == Bad) throw CopyError(pair.Value, Marshal.GetLastWin32Error());
          try {
            if (!SetFileTime(h, ref created, ref accessed, ref written) || !SetFileAttributesW(path, (uint)source.Attributes))
              throw CopyError(pair.Value, Marshal.GetLastWin32Error());
          } finally { CloseHandle(h); }
        }
      }
      static IOException CopyError(string path, int code) {
        return new IOException(path + " - " + new System.ComponentModel.Win32Exception(code).Message);
      }
    }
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
    void Count(FindData f, bool has, FindData o, string where, bool unknown, string from, bool take, List<VerifyWork> pending) {
      if (has && (o.Attr & 0x10) != 0) { Clashes.Add(where + "  (a folder is in the way of this file)"); return; }
      long z = Size(f); Files++; Bytes += z;
      if (Batch != null) {
        if (has || unknown || Files > MaxDirectFiles || Bytes > MaxDirectBytes || (f.Attr & ~0x20A7u) != 0) Batch = null;
        else Batch.Files.Add(new KeyValuePair<string,string>(from, where));
      }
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
      if (Transfer != null && Transfer.ExactTime) sameTime = off == 0;
      if (IsLink(o) || (o.Attr & 0x10) != 0) { Clashes.Add(where + " (not a regular file)"); return; }
      if (Size(o) == z && sameTime) {
        // Robocopy can skip an unrelated file of the same size and date. Check such
        // pairs before clearing the step, and never discard an original on metadata alone.
        if (take || (checking && (Transfer.Verify || (Transfer.Moving && !ours)))) {
          if (pending != null) { pending.Add(new VerifyWork { From = from, Where = where, Original = original, Take = take }); return; }
          if (!VerifyPair(from, where, take)) {
            Failed[original] = from; if (Transfer != null) Transfer.Repair.Add(original); DiffFiles++; return;
          }
        }
        SameFiles++;
        return;
      }
      if (checking) Failed[original] = from;
      else if (Transfer != null) {
        Transfer.Conflicts[where] = !sameTime && late > 0;
        if (Transfer.LocalResume && Size(o) >= 1048576 && Size(o) <= z) {
          List<ResumeFile> files;
          if (!Transfer.Candidates.TryGetValue(itemRoot, out files)) Transfer.Candidates[itemRoot] = files = new List<ResumeFile>();
          files.Add(new ResumeFile { Source=from, Target=where, Length=z, TargetLength=Size(o), SourceTime=Time(f), TargetTime=Time(o) });
        }
      }
      if (ours) {
        Unfinished.Add(where);
        // Robocopy stamps an in-flight partial file as 1980-01-01 (UTC or local on FAT/exFAT).
        if (checking && !Remove && Math.Abs(Time(o) - 119600064000000000L) <= 504000000000L) Partials[original] = from;
      }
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
  public sealed class Endpoint {
    public readonly string Path, Mount, Identity, Resource;
    Endpoint(string path) {
      Path = path;
      Mount = Drive.Mount(path);
      Identity = Drive.Identity(path);
      Resource = String.IsNullOrEmpty(Identity) ? System.IO.Path.GetPathRoot(path) : Drive.Resource(Identity);
    }
    public static Endpoint[] Collect(string dest, string[] sources, bool[] folders) {
      var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
      var result = new List<Endpoint>();
      seen.Add(dest);
      result.Add(new Endpoint(dest));
      for (int i = 0; i < sources.Length; i++) {
        string path = folders[i] ? sources[i] : System.IO.Path.GetDirectoryName(sources[i]);
        if (seen.Add(path)) result.Add(new Endpoint(path));
      }
      return result.ToArray();
    }
  }
  // The UI thread owns the volume locks. If the scan outlasts the 20 ms
  // wait, the window monitors it and starts the copy after rendering.
  public sealed class LocalPaste {
    public readonly Scan Scan = new Scan();
    public readonly Endpoint[] Endpoints;
    public readonly CopyQueue Queue;
    public readonly System.Diagnostics.Stopwatch Clock = new System.Diagnostics.Stopwatch();
    public Scan.DirectCopy Worker;
    public int Threads;
    public bool UnbufferedFallback;
    LocalPaste(Endpoint[] endpoints) {
      Endpoints = endpoints;
      Queue = new CopyQueue(Array.ConvertAll(endpoints, e => e.Resource));
    }
    public static int WorkerCount(bool slowSource, bool slowDest, long count, long bytes, int limit) {
      if (slowSource) return 1;
      if (!slowDest) return limit;
      return count >= 32 && bytes <= count * 1048576L ? 4 : 2;
    }
    public static LocalPaste TryBegin(string dest, string[] sources, string[] targets, bool[] folders,
                                     Transfer transfer, int limit, long bigFile) {
      if (transfer.Moving || transfer.LocalResume) return null;
      var endpoints = Endpoint.Collect(dest, sources, folders);
      bool slowSource = false, slowDest = false;
      foreach (var e in endpoints) {
        if (String.IsNullOrEmpty(e.Identity) || !Drive.ExactTimes(e.Path)) return null;
        string kind = Drive.Kind(e.Path);
        if (kind != "ssd" && kind != "hdd") return null;
        if (kind == "hdd") {
          if (e.Path == dest) slowDest = true;
          else slowSource = true;
        }
      }
      var job = new LocalPaste(endpoints);
      bool handedOff = false;
      try {
        if (!job.Queue.TryEnter() || !job.SameVolumes()) return null;
        var scan = job.Scan;
        scan.Transfer = transfer;
        scan.Batch = new Scan.DirectCopy();
        scan.Start(sources, targets, folders);
        if (scan.WaitDone(20) && scan.CanStartDirect && job.SameVolumes() && Native.Free(dest) >= scan.Bytes) {
          transfer.Mode = "skip";
          job.Threads = WorkerCount(slowSource, slowDest, scan.Files, scan.Bytes, limit);
          job.UnbufferedFallback = !slowDest && scan.Bytes / scan.Files >= bigFile;
          job.Clock.Start();
          job.Worker = scan.StartDirect(job.Threads);
        }
        handedOff = true;
        return job;
      } finally { if (!handedOff) job.Queue.Dispose(); }
    }
    bool SameVolumes() {
      foreach (var e in Endpoints)
        if (!String.Equals(e.Identity, Drive.Identity(e.Mount), StringComparison.OrdinalIgnoreCase)) return false;
      return true;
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
        return WNetGetConnectionW(root.Substring(0, 2), b, ref size) == 0 ? b.ToString().TrimEnd('\\') : null;
      }
      if (!GetVolumePathNameW(path, b, b.Capacity)) return null;
      var vol = new System.Text.StringBuilder(128);
      return GetVolumeNameForVolumeMountPointW(b.ToString(), vol, vol.Capacity) ? vol.ToString() : null;
    }
    public static string Resource(string identity) {
      if (!identity.StartsWith(@"\\?\Volume", StringComparison.OrdinalIgnoreCase)) return Path.GetPathRoot(identity);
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
    [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] static extern int memcmp(byte[] a, byte[] b, UIntPtr n);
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
    // Only these keep a file time exactly as NTFS has it. exFAT rounds to 10 ms and FAT to 2 s, so an exact
    // comparison there calls every copied file different.
    public static bool ExactTimes(string path) {
      System.Text.StringBuilder root = new System.Text.StringBuilder(1024), fs = new System.Text.StringBuilder(64);
      if (path.StartsWith(@"\\") || !GetVolumePathNameW(path, root, 1024) || GetDriveTypeW(root.ToString()) == 4) return false;
      if (!GetVolumeInformationW(root.ToString(), IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, fs, 64)) return false;
      string n = fs.ToString().ToUpperInvariant(); return n == "NTFS" || n == "REFS";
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
    public static bool FixedPath(string path) {
      return !String.IsNullOrEmpty(path) && path.Length >= 3 && path[1] == ':' &&
             path[2] == '\\' && GetDriveTypeW(path.Substring(0, 3)) == 3;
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
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    static string Long(string p) { return p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p; }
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
    [DllImport("msvcrt.dll", CallingConvention = CallingConvention.Cdecl)] static extern int memcmp(byte[] a, byte[] b, UIntPtr n);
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
        if (e != IntPtr.Zero) { IntPtr p = GlobalLock(e); if (p != IntPtr.Zero) { cut = Marshal.ReadByte(p) == 2; GlobalUnlock(e); } }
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
    $seen = @{}; $items = [Collections.ArrayList]::new()
    foreach ($raw in $Sources) {
        if (-not $raw -or -not $raw.Trim()) { continue }
        try { $s = Get-NormalPath $raw } catch { $plan.Error = "Not a usable path: $raw"; return $plan }
        $dir = [IO.Directory]::Exists($s)
        if (-not $dir -and -not [IO.File]::Exists($s)) { $plan.Error = "This is no longer there, or cannot be opened: $s"; return $plan }
        $root = $s -match '^[A-Za-z]:\\$'
        if (-not $root -and [RoboPaste.Scan]::IsLinkPath($s)) { $plan.Error = "Select the original item instead of a link or junction: $s"; return $plan }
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
        [void]$items.Add([pscustomobject]@{ Source=$s; Target=$target; IsDir=$dir; Root=$root; Leaf=$leaf; State='' })
    }
    if ($items.Count -eq 0) { $plan.Error = 'Nothing to copy. Select files or folders in Explorer, press Ctrl+C, then try again.' }
    $plan.Items = $items.ToArray()
    $plan
}

function Select-Threads([hashtable[]]$Sides, [long]$Files = 0, [long]$Bytes = 0) {
    $net = $false; $source = $null; $dest = $null
    foreach ($side in $Sides) {
        if ($side.Kind -eq 'network') { $net = $true }
        if ($side.Kind -in 'hdd','usb') {
            if ($side.Dest) { $dest = $side } else { $source = $side }
        }
    }
    if ($source -or $dest) {
        $names = @{ hdd='a hard drive'; usb='a USB stick or memory card' }
        $n = [RoboPaste.LocalPaste]::WorkerCount([bool]$source, [bool]$dest, $Files, $Bytes, $Threads)
        if ($source) {
            return @{ Count=$n; Network=$net; SlowDest=[bool]$dest; Why="One file at a time: $($source.Name) is $($names[$source.Kind])" }
        }
        return @{ Count=$n; Network=$net; SlowDest=$true; Why="$n files at a time: $($dest.Name) is $($names[$dest.Kind]) at the destination" }
    }
    @{ Count=$Threads; Network=$net; SlowDest=$false; Why=if ($net) { "$Threads files at a time (network share)" } else { "$Threads files at a time" } }
}
function Get-Sides($Plan) {
    $roots = @{}
    foreach ($item in $Plan.Items) {
        $where = if ($item.IsDir) { $item.Source } else { [IO.Path]::GetDirectoryName($item.Source) }
        if (-not $roots.ContainsKey($where)) { $roots[$where] = 1; Get-Side $where $false }
    }
    Get-Side $Plan.Dest $true
}
function Get-Side([string]$Path, [bool]$Dest) {
    @{ Name=[IO.Path]::GetPathRoot($Path).TrimEnd('\'); Kind=[RoboPaste.Drive]::Kind($Path)
       Fat=[RoboPaste.Drive]::IsFat($Path); Exact=[RoboPaste.Drive]::ExactTimes($Path); Dest=$Dest }
}

function Get-Jobs($Plan, [string]$Mode, [bool]$Unbuffered, [int]$Count = $Threads, [bool]$Network = $false, [bool]$Dst = $false, [bool]$Resume = $false, [bool]$Exact = $false) {
    # One robocopy command line per folder; loose files are grouped by the folder they are in.
    $retry = if ($Network) { '/R:5 /W:5' } else { '/R:2 /W:2' }
    $sw = "/COPY:DAT /DCOPY:DAT /MT:$Count $retry /FFT /XJ /NP /NDL /NJH /NJS /BYTES /FP"
    if ($Resume) {
        $sw += ' /Z'
        # A preallocated partial file can have the right length and be less
        # than two seconds newer than its source. Match the scan exactly,
        # which compares exact times only when every drive stores them.
        if ($Exact) { $sw = $sw.Replace(' /FFT ', ' ') }
    }
    elseif ($Unbuffered -and -not $Network) { $sw += ' /J' }
    if ($Dst) { $sw += ' /DST' }      # the scan must run with Dst too, or the two disagree
    if ($Mode -eq 'newer') { $sw += ' /XC /XO' } elseif ($Mode -in 'skip','both') { $sw += ' /XC /XN /XO' }
    foreach ($i in @($Plan.Items | Where-Object IsDir)) {
        $extra = ''
        if ($i.Root) { $extra = ' /XD "' + $i.Source + 'System Volume Information" "' + $i.Source + '$RECYCLE.BIN"' }
        (ConvertTo-Arg $i.Source) + ' ' + (ConvertTo-Arg $i.Target) + " /E $sw$extra"
    }
    # A loose file's parent may be a hidden drive root. Never apply its attributes to the paste folder.
    $sw = $sw.Replace('/DCOPY:DAT', '/NODCOPY')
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

function Get-OuterItems($Plan) {
    # Search results can hold a folder and something inside it. The outer folder covers both during removal.
    $dirs = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in $Plan.Items) { if ($i.IsDir) { [void]$dirs.Add($i.Source) } }
    foreach ($i in $Plan.Items) {
        $up = [IO.Path]::GetDirectoryName($i.Source)
        while ($up -and -not $dirs.Contains($up)) { $up = [IO.Path]::GetDirectoryName($up) }
        if (-not $up) { $i }
    }
}
function Get-Steps($Plan, [bool]$Cut) {
    # What is copied, checked and (after Cut) removed together.
    $sets = [Collections.ArrayList]::new()
    if (-not $Cut -or $Plan.Nested) { [void]$sets.Add($Plan.Items) } else {
        foreach ($i in $Plan.Items) { if ($i.IsDir) { [void]$sets.Add(@($i)) } }
        $loose = @($Plan.Items | Where-Object { -not $_.IsDir }); if ($loose.Count) { [void]$sets.Add($loose) }
    }
    foreach ($s in $sets) { @{ Plan=@{ Items=@($s); Dest=$Plan.Dest }; End=0; Exit=0 } }
}

function New-Scan($Plan, $Before, [bool]$Dst = $false, [bool]$Remove = $false, $Transfer = $null, [int]$Workers = 1, [bool]$PrepareCopy = $false) {
    $s = [RoboPaste.Scan]::new(); $s.Dst = $Dst; $s.Remove = $Remove
    if ($PrepareCopy) { $s.Batch = [RoboPaste.Scan+DirectCopy]::new() }
    $s.Transfer = $Transfer; $s.Workers = $Workers
    $s.Roots = [bool[]]$Plan.Items.Root
    if ($null -ne $Before) { $s.Before = $Before }
    $s.Start([string[]]$Plan.Items.Source, [string[]]$Plan.Items.Target, [bool[]]$Plan.Items.IsDir)
    $s
}

function Get-Endpoints($Plan) {
    [RoboPaste.Endpoint]::Collect($Plan.Dest, $Plan.Items.Source, $Plan.Items.IsDir)
}
function Resolve-TransferPath([string]$Path, $Mappings) {
    $root = [IO.Path]::GetPathRoot($Path)
    if (-not $Mappings.ContainsKey($root)) { return $Path }
    $Mappings[$root] + $Path.Substring(2)
}
function Protect-MappedPaths($Plan, $Transfer) {
    # Robocopy can retry without returning to this process. Never give it
    # a mapped letter that could name a different share on the next retry.
    $map = $Transfer.Mappings
    if (-not $map.Count) { return }
    $Plan.Dest = Resolve-TransferPath $Plan.Dest $map
    foreach ($item in $Plan.Items) {
        $item.Source = Resolve-TransferPath $item.Source $map
        $item.Target = [IO.Path]::Combine($Plan.Dest, $item.Leaf)
        $prefix = $item.Source.TrimEnd('\') + '\'
        if ($item.Source -ieq $item.Target -or ($item.IsDir -and ($Plan.Dest.TrimEnd('\') + '\').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase))) {
            throw 'The mapped paths lead to the same file or to a folder inside the source.'
        }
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
        $job = Get-Jobs $plan 'overwrite' $false 1 ($Resume -and -not $Transfer.LocalResume) $Dst $Resume $Transfer.ExactTime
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

# Embedded icon for the window, shortcut, context menu and Installed apps entry. Kept in the script so updates carry it.
$IconData = @'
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
'@
function Get-IconBytes { [Convert]::FromBase64String(($IconData -replace '\s+', '')) }
function Save-AppIcon {
    [void][IO.Directory]::CreateDirectory($AppDir)
    $path = Join-Path $AppDir 'RoboPaste.ico'; $tmp = "$path.$PID.tmp"
    try {
        [IO.File]::WriteAllBytes($tmp, (Get-IconBytes))
        if ([IO.File]::Exists($path)) { [IO.File]::SetAttributes($path, 'Normal'); [IO.File]::Replace($tmp, $path, $null) }
        else { [IO.File]::Move($tmp, $path) }
    } finally {
        if ([IO.File]::Exists($tmp)) { try { [IO.File]::Delete($tmp) } catch { } }
    }
    $path
}
function Get-AppIconImage {
    # Straight from the embedded copy, so a window opened from a download has it too.
    try {
        $stream = New-Object IO.MemoryStream (,(Get-IconBytes))
        try {
            $decoder = New-Object Windows.Media.Imaging.IconBitmapDecoder($stream, [Windows.Media.Imaging.BitmapCreateOptions]::None, [Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
            $frame = @($decoder.Frames | Sort-Object { [Math]::Abs([int]$_.PixelWidth - 64) })[0]
            $frame.Freeze(); $frame
        } finally { $stream.Dispose() }
    } catch { $null }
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
    try { $icon = Save-AppIcon } catch { }     # no icon is better than no install
    foreach ($k in $MenuKeys) {
        $var = if ($k -like '*Background*') { '%V' } else { '%1' }
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($k)
        $key.SetValue('MUIVerb', 'Paste with Robocopy'); $key.SetValue('Position', 'Top'); $key.SetValue('Icon', $icon)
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
function New-PasteWindow {
    # A separate STA lets the helper handle Ctrl+V while a copy window is open.
    $request = @{ Ready=[Threading.ManualResetEventSlim]::new(); Go=[Threading.ManualResetEventSlim]::new() }
    $ps = [powershell]::Create()
    $rs = [runspacefactory]::CreateRunspace()
    try {
        $rs.ApartmentState = 'STA'
        $rs.ThreadOptions = 'ReuseThread'
        $rs.Open()
        $ps.Runspace = $rs
        [void]$ps.AddCommand($ScriptPath).AddParameter('PendingPaste', $request)
        @{ Request=$request; Shell=$ps; Handle=$ps.BeginInvoke() }
    } catch { $rs.Dispose(); $ps.Dispose(); throw }
}
function Send-PasteRequest($Window, [string]$Folder, [uint32]$Sequence) {
    if (-not $Window -or $Window.Handle.IsCompleted -or -not $Window.Request.Ready.IsSet -or $Window.Request.Go.IsSet) { return $false }
    $Window.Request.Dest = $Folder
    $Window.Request.Sequence = $Sequence
    $Window.Request.Go.Set()
    $true
}
function Close-PasteWindow($Window) {
    if (-not $Window) { return }
    # Wake an unused window without giving it a destination. An accepted paste
    # owns its window until the user closes it, even if the helper is disabled.
    $Window.Request.Go.Set()
    try { [void]$Window.Shell.EndInvoke($Window.Handle) }
    finally {
        $Window.Shell.Runspace.Dispose(); $Window.Shell.Dispose()
        $Window.Request.Ready.Dispose(); $Window.Request.Go.Dispose()
    }
}
function Set-PasteWatch([bool]$On) {
    $target = Join-Path $AppDir 'RoboPaste.ps1'; $user = [Microsoft.Win32.Registry]::CurrentUser
    $key = if ($On) { $user.CreateSubKey($RunKey) } else { $user.OpenSubKey($RunKey, $true) }     # switching off makes nothing
    try {
        if ($On) {
            $con = Join-Path $env:SystemRoot 'System32\conhost.exe'; $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $run = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -STA -File `"$target`" -Watch"
            $key.SetValue('RoboPaste', "`"$con`" $run")
            Start-Process $con -ArgumentList $run -WorkingDirectory $env:SystemRoot -ErrorAction Stop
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
    $icon = Join-Path $AppDir 'RoboPaste.ico'
    foreach ($f in @($target, $icon, (Join-Path $AppDir 'settings.json'), (Join-Path $AppDir 'paste.json'), (Join-Path $AppDir 'transfer.json')) + @(if ([IO.Directory]::Exists($AppDir)) { [IO.Directory]::GetFiles($AppDir, 'RoboPaste.ps1.*.tmp') + [IO.Directory]::GetFiles($AppDir, 'RoboPaste.ico.*.tmp') })) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction Stop } }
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
        if (Send-PasteRequest $W.Window $W.Dest $W.Sequence) { return }
        $i = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'), "-NoProfile -ExecutionPolicy Bypass -STA -File `"$ScriptPath`" -ClipboardSequence $($W.Sequence) -Dest `"$($W.Dest)\.`""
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
        if ($W.Sequence -ne [RoboPaste.Native]::GetClipboardSequenceNumber()) { $box.Hide(); return }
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
                if ($dest) {
                    $W.Sequence = [RoboPaste.Native]::GetClipboardSequenceNumber()
                    $files = [RoboPaste.Paste]::Files($me, [ref]$cut)
                    if ($W.Sequence -ne [RoboPaste.Native]::GetClipboardSequenceNumber()) { return }
                }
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
    function Update-PasteWindow {
        if ($W.Window -and $W.Window.Handle.IsCompleted) {
            $used = $W.Window.Request.Go.IsSet
            try { Close-PasteWindow $W.Window } catch { }
            $W.Window = $null
            if (-not $used) { $W.Cold = $true } # preloading failed, use the normal launcher
        }
        if (-not $W.Window -and -not $W.Cold -and ($W.Set.Ask -or $W.Set.Choice -eq 'robopaste')) {
            try { $W.Window = New-PasteWindow } catch { $W.Cold = $true }
        }
    }
    $warm = New-Object Windows.Threading.DispatcherTimer
    $warm.Interval = [TimeSpan]::FromSeconds(1)
    $warm.Add_Tick({ Update-PasteWindow })
    $warm.Start(); Update-PasteWindow
    $watchLoop = New-Object Windows.Threading.DispatcherFrame
    [void][powershell]::Create('CurrentRunspace').AddScript({ [Windows.Threading.Dispatcher]::PushFrame($watchLoop) }).Invoke()     # nested: see the trap above
    $warm.Stop(); $source.Dispose(); $box.Close()
    try { Close-PasteWindow $W.Window } catch { }
    return
}
$win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}; foreach ($n in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) { $id = $n.GetAttribute('Name','http://schemas.microsoft.com/winfx/2006/xaml'); if ($id) { $ui[$id] = $win.FindName($id) } }
$win.Title = 'RoboPaste'
$appIcon = Get-AppIconImage
if ($appIcon) { $win.Icon = $appIcon }
$ui.VersionRun.Text = "   $ScriptVersion"; $ui.HeadVersion.Text = "  $ScriptVersion"
foreach ($l in $ui.LinkRubinIt, $ui.LinkPupontech) { $l.Add_RequestNavigate({ param($o,$e) Start-Process explorer.exe -ArgumentList $e.Uri.AbsoluteUri; $e.Handled = $true }) }
$S = @{ Phase='setup'; Sources=@(); Dest=''; Plan=$null; Scan=$null; Jobs=@(); JobNo=0; Proc=$null; Log=$null; LogPath=''; Tail=''; Base=0L; Cur=0L
        Total=0L; Mode='overwrite'; Errors=[ordered]@{}; Seen=0L; Clock=$null; Rate=New-Object Collections.Queue; KeepDiff=0L; WasCut=$false; Stopped=$false; Exit=0; Outcome=''
        Name=''; Fresh=$null; Count=0; CloseAfter=$false; Sides=@(); Dst=$false; Renamed=0; Removed=0L; ClipSequence=0; ClipBusy=$false
        All=@(); Steps=@(); StepNo=0; Failed=0; Bad=0L; Shut=0; Links=0L; Kept=0L; Stayed=0L; Fatal=''; List=@(); NotGone=@(); MoveHead='' }
$transferFile = Join-Path $AppDir 'transfer.json'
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
        Save-PasteSettings $set
        if ($set.On -ne $was) {
            try { Set-PasteWatch $set.On }
            catch {
                $set.On = $was; Save-PasteSettings $set
                if (-not $was) { try { Set-PasteWatch $false } catch { } }
                throw
            }
        }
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
function Get-Clip($data, [bool]$Once = $false) {
    # Another program can hold the clipboard for a moment. That must not look like an empty one, so try for some seconds.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $S.WasCut = $false; $S.ClipBusy = $false; $S.ClipSequence = 0
        try {
            $sequence = [RoboPaste.Native]::GetClipboardSequenceNumber()
            $d = if ($data) { $data } else { [Windows.Forms.Clipboard]::GetDataObject() }
            if (-not $d -or -not $d.GetDataPresent('FileDrop')) { return }
            $e = $d.GetData('Preferred DropEffect')
            if ($e -is [IO.Stream]) { $S.WasCut = $e.ReadByte() -eq 2 }
            $files = $d.GetData('FileDrop')
            if ($files) {
                if ($S.WasCut -and -not $data) { $S.ClipSequence = $sequence }
                return $files
            }
        } catch { }
        $S.WasCut = $false; $S.ClipBusy = $true
        if ($Once -or $data -or $clock.Elapsed.TotalSeconds -gt 6) { return }
        Start-Sleep -Milliseconds 100
    }
}
function Clear-CutClipboard {
    # After a move the clipboard still names files that are gone. Only when it still holds what this move took.
    if (-not $S.ClipSequence) { return }
    try {
        if ([RoboPaste.Native]::GetClipboardSequenceNumber() -eq $S.ClipSequence) { [Windows.Forms.Clipboard]::Clear() }
    } catch { }
    $S.ClipSequence = 0
}
function Update-CutClipboard {
    # A move that ended early: the clipboard names items that are gone, so pasting again would be refused. Leave what still has to move.
    if (-not $S.ClipSequence) { return }
    $rest = [string[]]@($S.All | Where-Object { $_.State -ne 'moved' -and ([IO.Directory]::Exists($_.Source) -or [IO.File]::Exists($_.Source)) } | ForEach-Object Source)
    if (-not $rest.Count) { Clear-CutClipboard; return }
    try {
        if ([RoboPaste.Native]::GetClipboardSequenceNumber() -eq $S.ClipSequence) {
            $n = New-Object Windows.Forms.DataObject; $n.SetData('FileDrop', $rest)
            $n.SetData('Preferred DropEffect', (New-Object IO.MemoryStream (, [BitConverter]::GetBytes(2))))     # 2 = cut
            [Windows.Forms.Clipboard]::SetDataObject($n, $true)
            $S.ClipSequence = [RoboPaste.Native]::GetClipboardSequenceNumber()
            return
        }
    } catch { }
    $S.ClipSequence = 0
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
function Move-Whole($Plan, $Scan = $null) {
    # Cut and paste on one drive: Windows only renames, so nothing has to be copied. Only for items whose name is
    # still free at the destination; what is left over is copied, checked and then removed like any other move.
    $rest = New-Object Collections.ArrayList
    for ($n = 0; $n -lt $Plan.Items.Count; $n++) {
        $i = $Plan.Items[$n]
        if ([RoboPaste.Native]::Rename($i.Source, $i.Target)) {
            $S.Renamed++; $i.State = 'moved'
            if ($Scan) { $Scan.NewFiles -= $Scan.ItemNewFiles[$n]; $Scan.NewBytes -= $Scan.ItemNewBytes[$n] }
        } else { [void]$rest.Add($i) }
    }
    $Plan.Items = $rest.ToArray()
}

function Start-Work {
    $S.Plan = Get-Plan $S.Sources $S.Dest
    if ($S.ClipBusy -and -not @($S.Sources).Count) { $S.Plan.Error = 'Another program is using the clipboard, so the copied files could not be read. Nothing was copied. Close this window and paste again.' }
    if ($S.Plan.Error) { Set-Phase 'setup'; Show-Paths; $ui.Head.Text = "Cannot $((Get-Verb).ToLower()) this"; Set-Note $S.Plan.Error 'Danger'; $S.Outcome='refused'; return }
    # A whole drive cannot be cut in Explorer, and emptying one is never what a paste should do.
    if ($S.WasCut -and @($S.Plan.Items | Where-Object Root).Count) { $S.WasCut = $false }
    $S.Transfer = [RoboPaste.Transfer]::new()
    $S.Transfer.Verify = [bool]$ui.Verify.IsChecked
    $S.Transfer.Moving = $S.WasCut
    $local = $null
    if (-not $win.IsVisible -and -not $S.WasCut -and -not $ui.Resume.IsChecked -and
        $OnConflict -in 'ask','skip' -and $S.Plan.Items.Root -notcontains $true) {
        $items = $S.Plan.Items
        $local = [RoboPaste.LocalPaste]::TryBegin($S.Plan.Dest, $items.Source, $items.Target, $items.IsDir, $S.Transfer, $Threads, $BigFileAverage)
        if ($local) {
            $S.Queue = $local.Queue
            $S.Endpoints = $local.Endpoints
            $S.Scan = $local.Scan
            $S.Direct = $local.Worker
        }
    }
    $S.Dest = $S.Plan.Dest; $S.Errors.Clear(); $S.Stopped=$false; $S.Exit=0; $S.Renamed=0; $S.Removed=0L
    $S.All = @($S.Plan.Items); $S.Steps=@(); $S.StepNo=0; $S.Failed=0; $S.Bad=0L; $S.Shut=0; $S.Links=0L; $S.Kept=0L; $S.Stayed=0L; $S.Fatal=''; $S.List=@(); $S.NotGone=@()
    $S.RetryCount = 0; $S.Verified = 0L; $S.Retrying = $false
    Show-Paths; Set-Details ''
    Set-Note $(if ($S.WasCut) { 'You used Cut: each folder is removed from the old place once all of it has arrived and been checked.' } else { '' })
    if ($local) {
        $S.Resume = $S.UserResume = $S.AutoResume = $S.Dst = $false
        if ($S.Direct) {
            $S.Mode = 'skip'; $S.Fresh = $S.Scan.Fresh; $S.Total = $S.Scan.Bytes; $S.KeepDiff = 0
            $S.Clock = $local.Clock
            $S.Workers = [Math]::Min(4, $local.Threads)
            $S.CopyThreads = $local.Threads
            $S.Unbuffered = $local.UnbufferedFallback
            $S.Network = $S.Restartable = $false
            $ui.Hint.Text = if ($local.Threads -eq 1) { 'One file at a time' } else { "$($local.Threads) files at a time" }
            Show-Copy $S.Scan.Files
        } else {
            $S.Sides = @(Get-Sides $S.Plan)
            $timer.Interval = [TimeSpan]::FromMilliseconds(25)
        }
        return
    }
    $S.Endpoints = @(Get-Endpoints $S.Plan)
    foreach ($endpoint in $S.Endpoints) {
        if ($endpoint.Path.StartsWith('\\')) { continue }
        if ($endpoint.Identity -and $endpoint.Identity.StartsWith('\\') -and -not $endpoint.Identity.StartsWith('\\?\')) {
            $S.Transfer.Mappings[$endpoint.Mount] = $endpoint.Identity
        } elseif (-not $endpoint.Identity -and [RoboPaste.Drive]::Kind($endpoint.Path) -eq 'network') {
            Stop-Work 'failed' "Cannot confirm the original share for $($endpoint.Mount). Open its network path and paste again."
            return
        }
    }
    Enter-Queue
}
function Enter-Queue {
    $S.Queue = [RoboPaste.CopyQueue]::new([string[]]$S.Endpoints.Resource)
    if ($S.Queue.TryEnter()) { Start-QueuedWork; return }
    $ui.Head.Text = 'Queued behind another transfer'
    $ui.Left.Text = 'Waiting for a shared disk or network folder'; $ui.Right.Text=''; $ui.Now.Text=''
    Set-Phase 'queued'
}
function Test-Endpoints {
    foreach ($endpoint in $S.Endpoints) {
        if ($endpoint.Identity -and [RoboPaste.Drive]::Identity($endpoint.Mount) -ne $endpoint.Identity) {
            Stop-Work 'failed' "The drive or network share changed or disconnected. Check this path before pasting again: $($endpoint.Mount)"
            return $false
        }
    }
    $true
}
function Start-QueuedWork {
    if (-not (Test-Endpoints)) { return }
    if ($S.Retrying) { Start-Retry; return }
    if ($S.Phase -eq 'queued') {
        $S.Plan = Get-Plan $S.Sources $S.Dest
        if ($S.Plan.Error) { Stop-Work 'failed' $S.Plan.Error; return }
        $S.All = @($S.Plan.Items)
    }
    try { Protect-MappedPaths $S.Plan $S.Transfer }
    catch { Stop-Work 'failed' $_.Exception.Message; return }
    # A mapped drive is its share path by now, so a rename inside one share cannot land on another share.
    if ($S.WasCut) {
        $S.Plan.Nested = @(Get-OuterItems $S.Plan).Count -lt $S.Plan.Items.Count
        # If any name is taken, wait for the scan and conflict decision before moving anything.
        if (-not $S.Plan.Nested) {
            $S.Plan.DeferRename = [bool]($S.Plan.Items | Where-Object { [IO.Directory]::Exists($_.Target) -or [IO.File]::Exists($_.Target) } | Select-Object -First 1)
            if (-not $S.Plan.DeferRename) { Move-Whole $S.Plan }
        }
        if ($S.Plan.Items.Count -eq 0) { Clear-CutClipboard; Stop-Work 'ok' "$($S.Renamed) item(s) moved directly without copying."; return }
    }
    $ui.Head.Text = 'Looking at the files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
    # FAT and FAT32 store local time, so their dates can be an hour off after the clocks change.
    $S.Sides = @(Get-Sides $S.Plan)
    $S.Dst = $S.Sides.Fat -contains $true
    $S.UserResume = [bool]$ui.Resume.IsChecked
    $network = $S.Sides.Kind -contains 'network'
    $S.AutoResume = $network -or $S.Sides.Kind -contains 'usb'
    $S.Resume = $S.UserResume -or $S.AutoResume
    $exact = $S.Sides.Exact -notcontains $false
    $S.Transfer.LocalResume = $S.Resume -and -not $network
    $S.Transfer.ExactTime = $S.Transfer.LocalResume -and -not $S.Dst -and $exact
    $prepare = -not $S.WasCut -and -not $S.Resume -and $OnConflict -in 'ask','skip' -and
               $exact -and $S.Sides.Kind -notcontains 'unknown'
    $S.Scan = New-Scan $S.Plan $null $S.Dst $false $S.Transfer -PrepareCopy $prepare
    if ($S.Phase -ne 'scan') { Set-Phase 'scan' }
    if ($win.IsVisible -and $S.Scan.WaitDone(5)) { Complete-Scan }
    else { $timer.Interval = [TimeSpan]::FromMilliseconds(25) }
}
function Complete-Scan {
    $c = $S.Scan
    if ($c.Fatal) { Stop-Work 'failed' "Could not look through the files: $($c.Fatal)"; return }
    # Files that cannot be seen would count as new and might be overwritten without asking.
    if ($c.DestUnreadable.Count -gt 0) { Stop-Work 'failed' 'Part of the destination could not be read, so it is not safe to copy: existing files there might be overwritten without asking. Nothing was copied.' ((@($c.DestUnreadable) | ForEach-Object { "Could not read: $_" }) -join "`n"); return }
    if ($c.Clashes.Count -gt 0) { Stop-Work 'failed' 'Some items at the destination have the same name but are a different kind: a file where a folder has to go, or the other way round. Nothing was copied. Rename or remove them, then paste again.' (@($c.Clashes) -join "`n"); return }
    if ($c.DiffFiles -gt 0 -and $OnConflict -eq 'ask') {
        $ui.Head.Text = "$($c.DiffFiles) file(s) already exist and are different"
        $ui.AskText.Text = "In $($c.NewerFiles) of them your copy is newer; in $($c.DiffFiles - $c.NewerFiles) the one at the destination is newer or the same age. What should happen to the existing files? New files are copied either way. If an earlier copy was interrupted, choose Replace all."
        $ui.AskList.Text = (@($c.Differs) | Select-Object -First 100 | ForEach-Object { $_.Substring($S.Plan.Dest.TrimEnd('\').Length + 1) }) -join "`n"
        Set-Phase 'ask'; [void]$win.Activate(); return
    }
    # With no conflicts there was no permission to overwrite a file that appears later.
    Start-Copy $(if ($OnConflict -eq 'ask') { 'skip' } else { $OnConflict })
}
function Start-Copy([string]$Mode) {
    if (-not (Test-Endpoints)) { return }
    $c = $S.Scan; $S.Mode = $Mode; $S.Fresh = $c.Fresh
    if ($S.Plan.DeferRename) {
        Move-Whole $S.Plan $c
        if (-not $S.Plan.Items.Count) { Clear-CutClipboard; Stop-Work 'ok' "$($S.Renamed) item(s) moved directly without copying."; return }
    }
    $S.Transfer.Mode = $Mode
    # /Z pre-sizes files and writes unbuffered: slow on a fresh copy, especially over a share.
    # Use it when Restartable was asked for, or when the destination already has data to resume.
    $S.Restartable = [bool]$S.UserResume -or ([bool]$S.AutoResume -and $c.DiffFiles -gt 0)
    $extra = switch ($Mode) { 'overwrite' { $c.DiffBytes } 'both' { $c.DiffBytes } 'newer' { $c.NewerBytes } default { 0 } }
    $S.Total = $c.NewBytes + $extra
    $S.KeepDiff = $(switch ($Mode) { 'overwrite' { 0 } 'both' { 0 } 'newer' { $c.DiffFiles - $c.NewerFiles } default { $c.DiffFiles } })
    $count = $c.NewFiles + $c.DiffFiles - $S.KeepDiff
    $free = [RoboPaste.Native]::Free($S.Plan.Dest)
    # New files in full. A file that is replaced reuses the room of the old one, so only what it grows by counts.
    $need = $c.NewBytes + $(switch ($Mode) { 'overwrite' { $c.DiffGrow } 'both' { $c.DiffBytes } 'newer' { $c.NewerGrow } default { 0 } })
    if ($free -ge 0 -and $need -gt $free) { Stop-Work 'failed' ("Not enough room at the destination: {0} needed, {1} free. Nothing was copied." -f (Get-Size $need),(Get-Size $free)); return }
    $how = Select-Threads $S.Sides $count $S.Total; $ui.Hint.Text = $how.Why; $S.Workers = [Math]::Min(4, $how.Count)
    $S.CopyThreads = $how.Count
    $S.Network = $how.Network
    $S.Unbuffered = $count -gt 0 -and ($S.Total / $count) -ge $BigFileAverage -and -not $how.SlowDest
    $S.Clock = [Diagnostics.Stopwatch]::StartNew()
    $S.Direct = $c.StartDirect($S.CopyThreads)
    Show-Copy $count
}
function Show-Copy([long]$Count) {
    $S.JobNo = 0; $S.Base = 0L; $S.Cur = 0L; $S.Reused = 0L; $S.Rate.Clear()
    $S.StepNo = 0
    $S.Steps = @(Get-Steps $S.Plan $S.WasCut)
    $S.Jobs = @()
    $S.LogPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), ("RoboPaste-" + [guid]::NewGuid().ToString('N') + '.log'))
    $S.Count = $Count; $S.Name = ''
    $ui.Head.Text = $S.MoveHead = "$(if ($S.WasCut) { 'Moving' } else { 'Copying' }) $('{0:N0}' -f $count) file(s), $(Get-Size $S.Total)"
    [RoboPaste.Native]::KeepAwake($true)
    Set-Phase 'copy'
    if ($S.Direct) {
        $timer.Interval = [TimeSpan]::FromMilliseconds(35)
    } else { Start-Robocopy }
}
function Start-Robocopy {
    $made = 0
    $S.Jobs = @(foreach ($step in $S.Steps) {
        $jobs = @(Get-Jobs $step.Plan $S.Mode $S.Unbuffered $S.CopyThreads $S.Network $S.Dst $S.Restartable $S.Transfer.ExactTime)
        $made += $jobs.Count; $step.End = $made; $jobs
    })
    Start-NextJob
}
function Start-Retry {
    $S.Steps = @($S.Steps | Where-Object { $null -ne $_.Retry })
    # Recheck which retry targets already exist.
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
    $S.JobNo = 0; $S.StepNo = 0; $S.Base = 0L; $S.Cur = 0L; $S.Reused = 0L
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
    if (-not (Test-Endpoints)) { return }
    $step = $S.Steps[$S.StepNo]
    if (-not $S.Retrying -and -not $step.Prepared -and $S.Transfer.Candidates.Count -and $S.Mode -in 'overwrite','newer') {
        $step.Prepared = $true
        $S.Local = [RoboPaste.LocalResume]::new($S.Transfer, [string[]]$step.Plan.Items.Source)
        $ui.Head.Text = 'Checking existing data and resuming...'
        $ui.Bottleneck.Text = ''
        return
    }
    if ($S.JobNo -ge $S.Steps[$S.StepNo].End) { Start-Check; return }
    $i = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\robocopy.exe'), ($S.Jobs[$S.JobNo] + ' /UNILOG:"' + $S.LogPath + '"')
    $i.UseShellExecute = $false; $i.CreateNoWindow = $true
    try { $S.Proc = [Diagnostics.Process]::Start($i); [void]$S.Proc.Handle } catch { Stop-Work 'failed' "Robocopy did not start: $($_.Exception.Message)$(Get-MoveNote)"; return }
    [void][RoboPaste.Native]::KillWithMe($S.Proc.Handle)     # never leave robocopy running on its own when this window dies
    $S.JobNo++; $S.Tail = ''
    Start-DriveActivity
}
function Update-DirectCopy {
    $worker = $S.Direct
    if (-not $worker.Done) {
        $S.Name = $worker.Current; $S.Cur = $worker.Written
        Show-CopyProgress
        return
    }
    $S.Direct = $null
    if ($worker.Cancel) {
        Stop-Work 'stopped' 'Copy cancelled. Completed files remain at the destination.'
        if ($S.CloseAfter) { $win.Close() }
        return
    }
    if ($worker.Error) { Stop-Work 'failed' 'Could not complete the copy. Check the destination before pasting again.' $worker.Error; return }
    $S.Base = $worker.Written; $S.Cur = 0L
    if ($worker.Fallback) { Start-Robocopy; return }
    Start-Check
}
function Update-LocalResume {
    $worker = $S.Local
    $ui.Now.Text = $worker.Current
    $ui.Left.Text = "$(Get-Size $worker.Written) written"
    $ui.Right.Text = "$(Get-Size $worker.Reused) reused"
    if (-not $worker.Done) { return }
    $S.Base += $worker.Written; $S.Reused += $worker.Reused
    $S.Local = $null
    if ($worker.Cancel) {
        Stop-Work 'stopped' ('Resume cancelled. A partial file may remain at the destination.' + (Get-MoveNote))
        if ($S.CloseAfter) { $win.Close() }
        return
    }
    if ($worker.Error) { Stop-Work 'failed' ('Could not resume a file.' + (Get-MoveNote)) $worker.Error; return }
    $ui.Head.Text = $S.MoveHead
    Start-NextJob
}
function Read-Log {
    if (-not $S.Log) {
        if (-not [IO.File]::Exists($S.LogPath)) { return }
        try { $S.Log = New-Object IO.StreamReader ([IO.File]::Open($S.LogPath,'Open','Read','ReadWrite,Delete')), ([Text.Encoding]::Unicode) } catch { return }
    }
    $text = $S.Tail + $S.Log.ReadToEnd(); if (-not $text) { return }
    if (-not $text.Contains('(0x')) {
        $last = $text.LastIndexOf("`n")
        if ($last -lt 0) { $S.Tail = $text; return }
        $S.Tail = $text.Substring($last + 1)
        # With many small files this can be megabytes per tick. Only the newest name is shown.
        $start = [Math]::Max(0, $last - 8192)
        $lines = $text.Substring($start, $last - $start) -split "\r?\n"
        for ($n = $lines.Count - 1; $n -ge 0; $n--) {
            if ($lines[$n] -match '\t\s*\d+\t(.+?)\s*$') { $S.Name = $Matches[1]; break }
        }
        return
    }
    $lines = $text -split "\r?\n"; $S.Tail = $lines[-1]
    for ($n = 0; $n -lt $lines.Count - 1; $n++) {
        $l = $lines[$n]
        if ($l -match '\(0x[0-9A-Fa-f]{8}\)\s+(.+)$') { if ($S.Errors.Count -lt 200) { $why = if ($n + 1 -lt $lines.Count) { $lines[$n+1].Trim() } else { '' }; $S.Errors[$Matches[1].Trim()] = $why } }
        elseif ($l -match '\t\s*\d+\t(.+?)\s*$') { $S.Name = $Matches[1] }
    }
}
function Close-Log { if ($S.Log) { $S.Log.Dispose(); $S.Log = $null }; if ($S.LogPath -and [IO.File]::Exists($S.LogPath)) { try { [IO.File]::Delete($S.LogPath) } catch { } } }
function Show-CopyProgress {
    $done = [Math]::Min($S.Base + $S.Cur + $S.Reused, $S.Total); $t = $S.Clock.Elapsed.TotalSeconds
    $S.Rate.Enqueue(@($t,$done)); while ($S.Rate.Count -gt 20) { [void]$S.Rate.Dequeue() }
    $old = $S.Rate.Peek(); $speed = if ($t - $old[0] -gt 0.4) { ($done - $old[1]) / ($t - $old[0]) } else { 0 }
    $pct = if ($S.Total -gt 0) { [Math]::Min(99.9, 100 * $done / $S.Total) } else { 0 }
    $ui.Bar.Value = $pct; $ui.Task.ProgressValue = $pct / 100
    $ui.Left.Text = ('{0:N0}%   {1:' + $(if ($speed -lt 1e7) { 'N1' } else { 'N0' }) + '} MB/s') -f [Math]::Floor($pct), ($speed / 1e6)
    $eta = ''
    if ($speed -gt 1e5 -and $t -gt 2) { $x = [TimeSpan]::FromSeconds(($S.Total - $done) / $speed); $eta = '   ' + $(if ($x.TotalHours -ge 1) { '{0} h {1} min left' -f [Math]::Floor($x.TotalHours), $x.Minutes } elseif ($x.TotalMinutes -ge 1) { '{0} min {1} s left' -f $x.Minutes, $x.Seconds } else { '{0} s left' -f [Math]::Ceiling($x.TotalSeconds) }) }
    $ui.Right.Text = "$(Get-Size $done) of $(Get-Size $S.Total)$eta"
    $ui.Now.Text = $S.Name; $win.Title = '{0:N0}% - RoboPaste' -f [Math]::Floor($pct)
}
function Update-Copy {
    $ui.Bottleneck.Text = $S.Activity.Text
    Read-Log
    # Everything robocopy wrote, and that includes its own log: with many small files the log is a good part of it.
    $w = [RoboPaste.Native]::Written($S.Proc.Handle); if ($w -ge 0 -and $S.Log) { $w -= $S.Log.BaseStream.Length }
    if ($w -gt $S.Cur) { $S.Cur = $w }
    Show-CopyProgress
    if ($S.Proc.HasExited) {
        $code = $S.Proc.ExitCode
        Read-Log; Close-Log; $S.Base += $S.Cur; $S.Cur = 0L; $S.Proc.Dispose(); $S.Proc = $null
        if ($code -ge 8 -or $S.Transfer.Mappings.Count) {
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
        $ui.Now.Text = $S.Probe.Missing; $ui.Left.Text = if ($S.PendingExit -ge 8) { 'Will retry automatically when reconnected' } else { 'Will carry on when it is reconnected at the same path' }; $ui.Right.Text = ''
        $S.Disconnected = $true; $S.Probe = $null; $S.NextProbe = [datetime]::UtcNow.AddSeconds(3)
        return
    }
    $S.Probe = $null; $ui.Head.Text = $S.MoveHead; Set-Phase 'copy'
    if ($S.Disconnected -and $S.PendingExit -ge 8) {
        $S.Steps[$S.StepNo].Reconnected = $true
        $S.JobNo--; $S.Rate.Clear(); Start-NextJob
    } else { Complete-Job $S.PendingExit }
}
function Test-Quick {
    # Most folders are looked through at once. Waiting on the completion event saves a move of many small folders a tick for each.
    $S.Scan.WaitDone(50)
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
    $S.Scan = New-Scan $plan $S.Fresh $S.Dst $false $S.Transfer ([Math]::Max(1, [int]$S.Workers))
    if (Test-Quick) { Complete-Check } else { Set-Phase 'check' }
}
function Complete-Check {
    if (-not (Test-Endpoints)) { return }
    $S.Clock.Stop()
    $c = $S.Scan; $step = $S.Steps[$S.StepNo]
    if ($step.Reconnected -and $c.Partials.Count -gt 0 -and -not $c.Fatal) {
        $step.Reconnected = $false
        $resumeJobs = @(foreach ($entry in $c.Partials.GetEnumerator()) {
            $target = $entry.Key
            $file = @{ Source=$entry.Value; Leaf=[IO.Path]::GetFileName($target); IsDir=$false }
            $plan = @{ Items=@($file); Dest=[IO.Path]::GetDirectoryName($target) }
            Get-Jobs $plan 'overwrite' $false 1 ($S.Resume -and -not $S.Transfer.LocalResume) $S.Dst $S.Resume $S.Transfer.ExactTime
        })
        if ($resumeJobs.Count) {
            $before = if ($S.JobNo -gt 0) { @($S.Jobs[0..($S.JobNo - 1)]) } else { @() }
            $after = if ($S.JobNo -lt $S.Jobs.Count) { @($S.Jobs[$S.JobNo..($S.Jobs.Count - 1)]) } else { @() }
            $S.Jobs = @() + $before + $resumeJobs + $after
            for ($j = $S.StepNo; $j -lt $S.Steps.Count; $j++) { $S.Steps[$j].End += $resumeJobs.Count }
            $ui.Head.Text = $S.MoveHead
            $S.Clock.Start()
            Set-Phase 'copy'
            Start-NextJob
            return
        }
    }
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
    if ($S.Plan.Nested) { $plan = @{ Items=@(Get-OuterItems $plan) } }
    $S.Scan = New-Scan $plan $null $S.Dst $true $S.Transfer ([Math]::Max(1, [int]$S.Workers))
    if (Test-Quick) { Complete-Clear } else { Set-Phase 'clear' }
}
function Complete-Clear {
    $c = $S.Scan; $S.Removed += $c.Removed; $S.Stayed += $c.Stayed
    $S.Kept += $c.NewFiles + $c.DiffFiles      # no equal file at the destination (any more): never touched
    $S.NotGone += @($c.NotRemoved | ForEach-Object { "Still in the old place: $_" }) + @($c.Unreadable | ForEach-Object { "Could not open: $_" })
    if ($c.Fatal) { $S.NotGone += "Removing stopped: $($c.Fatal)" }
    $S.NotGone += @($c.Problems) + @($c.Clashes)
    foreach ($i in $S.Steps[$S.StepNo].Plan.Items) {
        if (-not [IO.Directory]::Exists($i.Source) -and -not [IO.File]::Exists($i.Source) -and !$c.Fatal -and !$c.Unreadable.Count) { $i.State = 'moved' }
    }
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
    if ($S.Reused) { $msg += " Reused $(Get-Size $S.Reused) of matching data." }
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
function Release-Transfer {
    # Keep the volume locks until any copy started before the window opened has stopped.
    if ($S.Direct) {
        $S.Direct.CancelAndWait()
        $S.Direct = $null
    }
    if ($S.Queue) { $S.Queue.Dispose(); $S.Queue = $null }
}
function Stop-Work([string]$Outcome, [string]$Message, [string]$Details = '') {
    Release-Transfer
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
    if ($S.Local -or $S.Direct) {
        $worker = if ($S.Direct) { $S.Direct } else { $S.Local }
        $worker.Cancel = $true; Set-Phase 'copy'
        $ui.Head.Text = 'Cancelling...'; $ui.BtnClose.IsEnabled = $false; Show-Part 'BtnPause' $false
        return
    }
    if ($S.Phase -eq 'connect') { Stop-Work 'stopped' ('Stopped waiting. There may be partial files at the destination. Paste again to resume.' + (Get-MoveNote)); return }
    if ($S.Phase -eq 'queued') { Stop-Work 'stopped' 'Removed from the queue.'; return }
    if ($S.Scan) { $S.Scan.Cancel = $true }
    if ($S.Proc) {
        # Only the robocopy this window started. Kill works on a paused one too.
        if (-not $S.Proc.HasExited) { try { $S.Proc.Kill(); [void]$S.Proc.WaitForExit(5000) } catch { } }
        $S.Proc.Dispose(); $S.Proc = $null
        $ui.Head.Text = 'Cancelling, checking for partial files...'; $ui.Left.Text=''; $ui.Right.Text=''; $ui.Now.Text=''
        [RoboPaste.Native]::KeepAwake($false); Close-Log
        # Report differences without running Keep both or removing anything.
        $rules = [RoboPaste.Transfer]::new(); $rules.ExactTime = $S.Transfer.ExactTime
        $S.Scan = New-Scan $S.Steps[$S.StepNo].Plan $S.Fresh $S.Dst $false $rules; Set-Phase 'tidy'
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
    # A path missing at scan time might now hold someone else's work.
    Clear-RootAttributes $S.Steps[$S.StepNo].Plan
    $left = @($S.Scan.Unfinished | Select-Object -First 200 | ForEach-Object { "Possibly incomplete: $_" })
    $msg = 'Destination files were left in place. Some may be incomplete. Check them before pasting again.' + (Get-MoveNote)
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
    if ($S.Local -or $S.Direct) {
        $worker = if ($S.Direct) { $S.Direct } else { $S.Local }
        $worker.Paused = -not $worker.Paused
        if ($worker.Paused) { $S.Clock.Stop(); Set-Phase 'paused' }
        else { $S.Clock.Start(); Set-Phase 'copy' }
        [RoboPaste.Native]::KeepAwake(!$worker.Paused)
        return
    }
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
        if ($timer.Interval.TotalMilliseconds -lt 200) { $timer.Interval = [TimeSpan]::FromMilliseconds(200) }
        switch ($S.Phase) {
            'queued' { if ($S.Queue.TryEnter()) { Start-QueuedWork } }
            'connect' { Update-Connection }
            'scan'  { $ui.Left.Text = '{0:N0} files, {1}' -f $S.Scan.Files, (Get-Size $S.Scan.Bytes); if ($S.Scan.Done) { Complete-Scan } }
            'copy'  { if ($S.Direct) { Update-DirectCopy } elseif ($S.Local) { Update-LocalResume } elseif ($S.Proc) { Update-Copy } }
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
        $timer.Stop(); @{ outcome=$(if ($S.Phase -eq 'ask') { 'ask' } else { $S.Outcome }); head=$ui.Head.Text; note=$ui.Note.Text; details=$ui.Details.Text; exit=$S.Exit; seconds=$(if ($S.Clock) { $S.Clock.Elapsed.TotalSeconds }); total=$S.Total; written=$S.Base; reused=$S.Reused; jobs=$S.Jobs; renamed=$S.Renamed; removed=$S.Removed } | ConvertTo-Json | Set-Content -LiteralPath $ResultFile -Encoding UTF8
        $win.Close()
    }
})
function Get-Sources([bool]$Once = $false) {
    if ($ListFile) {
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ListFile)
        $S.Sources = [IO.File]::ReadAllLines($path)
    } else { $S.Sources = @(Get-Clip -Once $Once) }
    if ($Cut) { $S.WasCut = $true }
}
function Start-Paste([bool]$Early = $false) {
    if ($S.PasteStarted -or $S.Phase -ne 'scan') { return }
    if (-not $Early -and -not $win.IsVisible) { return }
    try {
        # Never wait for a busy clipboard or start a move before the window is up.
        if ($Early -and ($Cut -or $ui.Resume.IsChecked -or -not [RoboPaste.Drive]::FixedPath($S.Dest))) { return }
        if (-not $S.SourcesRead) {
            Get-Sources $Early
            $S.SourcesRead = -not $S.ClipBusy
        }
        if ($Early) {
            if ($S.ClipBusy -or $S.WasCut -or $S.Sources.Count -gt 32) { return }
            foreach ($path in $S.Sources) { if (-not [RoboPaste.Drive]::FixedPath($path)) { return } }
        }
        if ($S.Phase -ne 'scan' -or (-not $Early -and -not $win.IsVisible)) { return }
        $S.PasteStarted = $true
        if ($ClipboardSequence -and $ClipboardSequence -ne [RoboPaste.Native]::GetClipboardSequenceNumber()) {
            Stop-Work 'stopped' 'The clipboard changed. Nothing was pasted. Select the files again and press Ctrl+V.'
            return
        }
        Start-Work
    } catch { Stop-Work 'failed' "Something went wrong in this window: $($_.Exception.Message)" $_.ScriptStackTrace }
}
$win.Add_ContentRendered({
    [RoboPaste.Native]::TakeFront((New-Object Windows.Interop.WindowInteropHelper $win).Handle, $front)
    # Below Render and Input, so the first picture precedes moves and slow clipboard reads.
    [void]$win.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{
        if ($Dest) { Start-Paste }
        if (($S.Direct -and $S.Direct.Done) -or ($S.Phase -eq 'scan' -and $S.Scan.Done)) {
            $timer.Interval = [TimeSpan]::FromMilliseconds(1)
        }
        $timer.Start()
        if (-not $ResultFile -and (Test-Menu) -and (Test-UpdateDue $U.Settings ([datetime]::UtcNow))) { Start-Update 'check' $false }
    })
})

if ($PendingPaste) {
    # Prepare the controls now. Read the clipboard and preferences only after
    # the helper hands over an actual request, possibly hours later.
    Set-Phase 'scan'
    $win.Content.Measure([Windows.Size]::new($win.Width, [double]::PositiveInfinity))
    $PendingPaste.Ready.Set()
    $PendingPaste.Go.Wait()
    if (-not $PendingPaste.Dest) { return }
    $Dest = $PendingPaste.Dest
    $ClipboardSequence = $PendingPaste.Sequence
    $front = [RoboPaste.Native]::GetForegroundWindow()
    $U.Settings = Get-UpdateSettings
}
$dark = $Theme -eq 'Dark'
if ($Theme -eq 'System') { try { $dark = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0 } catch { } }
if ($dark) { $d = $win.Resources['Theme.Dark']; foreach ($k in @($d.Keys)) { $win.Resources[$k] = $d[$k] } }
if (-not $ResultFile -or $env:ROBOPASTE_APPDIR) {
    try {
        $prefs = [IO.File]::ReadAllText($transferFile) | ConvertFrom-Json
        $ui.Verify.IsChecked = $prefs.Verify -eq $true
        $ui.Resume.IsChecked = $prefs.Resume -eq $true
    } catch { }
}
if ($Verify) { $ui.Verify.IsChecked = $true }
if ($Restartable) { $ui.Resume.IsChecked = $true }
Set-Note ''; Set-Details ''; $ui.Head.Text = 'What do you want to copy?'
if ($Dest) {
    $S.Dest = if ($PendingPaste) { $Dest } else { Get-RealDest $Dest ([RoboPaste.Native]::ParentCommand()) }
    $ui.To.Text = $S.Dest; $ui.Head.Text = 'Looking at the files...'
    if (-not $PendingPaste) { Set-Phase 'scan' }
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
try {
    if ($Dest) { Start-Paste $true }
    [void]$win.ShowDialog()
} finally {
    $timer.Stop(); Close-Log; Release-Transfer
}
# PowerShell would wait for a request that is still under way before it ends.
if ($U.Job -or @($UpdateAbandoned | Where-Object { -not $_.Handle.IsCompleted }).Count) {
    if ($U.Step -eq 'download') { try { [IO.Directory]::Delete($U.Folder, $true) } catch { } }
    if (-not $PendingPaste) { [Environment]::Exit(0) }
}
