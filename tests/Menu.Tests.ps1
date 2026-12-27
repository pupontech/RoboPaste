# Tests for the right-click menu: installs under test names and asks Windows which entries Explorer would show.
# The real RoboPaste entries are not touched. The test entries are removed again at the end.
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File tests\Menu.Tests.ps1
$tool = Get-ChildItem "$PSScriptRoot\..\Tool files\RoboPaste.v*.ps1" | Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $tool) { 'FAIL  no RoboPaste.v*.ps1 found'; exit 1 }
. $tool.FullName -LibOnly
$ErrorActionPreference = 'Stop'
"Testing $($tool.Name)"
$failed = 0
function Assert([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { "PASS  $Name" } else { $script:failed++; "FAIL  $Name" + $(if ($Got) { "  (got: $Got)" } else { '' }) }
}
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class Background {   // the menu for the empty space of a folder
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E6-0000-0000-C000-000000000046")] interface IFolder {
    void Parse(IntPtr h, IntPtr b, [MarshalAs(UnmanagedType.LPWStr)] string n, IntPtr e, out IntPtr p, IntPtr a);
    void EnumObjects(IntPtr h, int f, out IntPtr e);
    void BindToObject(IntPtr p, IntPtr b, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
    void BindToStorage(IntPtr p, IntPtr b, ref Guid r, out IntPtr o);
    [PreserveSig] int CompareIDs(IntPtr l, IntPtr a, IntPtr b);
    void CreateViewObject(IntPtr h, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
  }
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214E4-0000-0000-C000-000000000046")] interface IMenu { [PreserveSig] int QueryContextMenu(IntPtr m, uint i, uint f, uint l, uint fl); }
  [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)] static extern void SHParseDisplayName(string n, IntPtr b, out IntPtr p, uint a, out uint o);
  [DllImport("shell32.dll", PreserveSig = false)] static extern void SHBindToObject(IntPtr f, IntPtr p, IntPtr b, ref Guid r, [MarshalAs(UnmanagedType.Interface)] out object o);
  [DllImport("user32.dll")] static extern IntPtr CreatePopupMenu();
  [DllImport("user32.dll")] static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] static extern bool DestroyMenu(IntPtr m);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetMenuStringW(IntPtr m, uint i, StringBuilder s, int n, uint f);
  public static string[] Get(string path) {
    List<string> r = new List<string>(); IntPtr p; uint x; object f, c;
    Guid g = new Guid("000214E6-0000-0000-C000-000000000046"), k = new Guid("000214E4-0000-0000-C000-000000000046");
    SHParseDisplayName(path, IntPtr.Zero, out p, 0, out x); SHBindToObject(IntPtr.Zero, p, IntPtr.Zero, ref g, out f);
    ((IFolder)f).CreateViewObject(IntPtr.Zero, ref k, out c);
    IntPtr m = CreatePopupMenu(); ((IMenu)c).QueryContextMenu(m, 0, 1, 0x7fff, 0);
    for (uint i = 0; i < GetMenuItemCount(m); i++) { StringBuilder s = new StringBuilder(260); GetMenuStringW(m, i, s, 260, 0x400); if (s.Length > 0) r.Add(s.ToString()); }
    DestroyMenu(m); return r.ToArray();
  }
}
'@
$id = [guid]::NewGuid().ToString('N').Substring(0, 8); $label = "RoboPaste test $id"
$work = Join-Path ([IO.Path]::GetTempPath()) "RoboPasteMenu-$id"
$AppDir = "$work\appdir"
$RunKey = "Software\RoboPasteTest-$id-run"
$MenuKeys = @($MenuKeys | ForEach-Object { $_ -replace 'RIT\.RoboPaste$', "RIT.RoboPasteTest-$id" })
$StartMenuDir = "$work\programs"
$UninstallKey = "Software\RoboPasteTest-$id"
if (@($MenuKeys | Where-Object { $_ -notlike "*RIT.RoboPasteTest-$id" }).Count) { 'FAIL  test names were not set'; exit 1 }
$user = [Microsoft.Win32.Registry]::CurrentUser
function Set-Label { foreach ($k in $MenuKeys) { $x = $user.OpenSubKey($k, $true); $x.SetValue('MUIVerb', $label); $x.Close() } }
function Get-Verbs($Item) { @($Item.Verbs() | ForEach-Object { $_.Name -replace '&', '' }) }
try {
    [void][IO.Directory]::CreateDirectory("$work\folder")
    # As v0.1 to v0.3 left it: Single in all three places. Installing has to repair that.
    foreach ($k in $MenuKeys) { $x = $user.CreateSubKey($k); $x.SetValue('MultiSelectModel', 'Single'); $x.CreateSubKey('command').Close(); $x.Close() }
    Set-Label
    Assert 'before: with the old setting Windows hides the entry in empty space' (@([Background]::Get("$work\folder")) -notcontains $label)
    Install-Menu; Set-Label
    $shell = New-Object -ComObject Shell.Application
    $seen = @([Background]::Get("$work\folder"))
    Assert 'shown when right-clicking the empty space in a folder' ($seen -contains $label) ($seen -join ' | ')
    Assert 'shown when right-clicking a folder' ((Get-Verbs ($shell.NameSpace($work).ParseName('folder'))) -contains $label)
    Assert 'shown when right-clicking a drive' ((Get-Verbs ($shell.NameSpace(17).ParseName("$env:SystemDrive\"))) -contains $label)
    Assert 'the script was copied' ([IO.File]::Exists("$AppDir\RoboPaste.ps1"))
    Uninstall-Menu
    Assert 'removing leaves no key and no folder' (@($MenuKeys | Where-Object { $user.OpenSubKey($_) }).Count -eq 0 -and -not [IO.Directory]::Exists($AppDir))
} catch { $failed++; "FAIL  stopped by an error: $($_.Exception.Message)"; $_.ScriptStackTrace
} finally {
    foreach ($k in @($MenuKeys) + $UninstallKey) { $user.DeleteSubKeyTree($k, $false) }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Continue }
}
''
if ($failed) { "$failed FAILED"; exit 1 }
'All passed'; exit 0
