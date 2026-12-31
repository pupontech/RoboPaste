# RoboPaste

RoboPaste adds **Paste with Robocopy** to File Explorer in Windows 11. It shows copy speed and time remaining, asks what to do with conflicting files, and checks file sizes and dates after copying.

![Paste with Robocopy in a folder's right-click menu](screenshots/right-click.png)

## Setup

1. Download the **RoboPaste** ZIP from the [latest release](https://github.com/pupontech/RoboPaste/releases/latest).
2. Right-click the ZIP and choose **Extract All**.
3. Open the extracted folder and double-click **START HERE.bat**.
4. Click **Install**. You can delete the extracted folder afterwards.

![The RoboPaste window with the Install button highlighted](screenshots/setup.png)

RoboPaste installs for your Windows account. You don't need an administrator password. You'll find it in the Start menu and under **Installed apps** in Settings. Windows 10 hasn't been tested.

## Everyday use

1. Select files or folders in Explorer. Press **Ctrl+C** to copy or **Ctrl+X** to [move](#cut-and-paste).
2. Right-click the destination folder or the empty space inside it.
3. Choose **Show more options**, then **Paste with Robocopy**.

You can also open RoboPaste and pick files or drag them into the window. Files you add this way are always copied.

![RoboPaste copying 30 files with speed and time remaining](screenshots/main.png)

If a disk is at least 90% active and 15 percentage points busier than the other, RoboPaste names it as the likely bottleneck. Disk activity includes other apps. If both paths share a disk, you'll see it once. Network paths and missing Windows counters can prevent an estimate.

## Existing files

If a file at the destination has a different size or date, you can replace all conflicting files, replace only older ones, keep the existing files or keep both versions.

**Keep both** leaves the existing file alone and gives the incoming copy the next free name, such as `Report (2).pdf`. This also works inside subfolders. RoboPaste saves the numbered copies after Robocopy finishes the other files.

![RoboPaste asking how to handle three existing files](screenshots/already-there.png)

## Concurrent transfers and verification

Transfers on separate disks can run together. If two windows need the same physical disk or network share, one waits. You can cancel a queued transfer. When Windows can't identify a disk, RoboPaste uses the volume or drive path to decide which transfers can run together.

Before reporting **Copy finished**, RoboPaste compares file sizes and timestamps. To compare file contents, open RoboPaste from the Start menu, expand **Advanced options** and select **Verify file contents with SHA-256**. RoboPaste reads both files, even if their sizes and dates already match. It excludes files you explicitly skipped. This takes extra time, especially over a network.

The same panel lets you turn on **Use restartable copying on local drives** to [reuse data after an interruption](#recovering-a-transfer). Both settings apply to future pastes.

![RoboPaste reporting Copy finished](screenshots/finished.png)

## Ctrl+V in File Explorer

To use RoboPaste with **Ctrl+V**, open it from the Start menu and tick **Offer RoboPaste when I press Ctrl+V in File Explorer**. This option is off by default and leaves the standard right-click **Paste** command alone.

When you paste files in Explorer or on the desktop, choose **RoboPaste** or **Windows copy**. Press **Esc** to cancel. Tick **Remember my choice and don't ask again** to skip the prompt next time. You can change your choice in RoboPaste or select **Ask every time** to bring the prompt back.

Windows handles the paste directly when you paste into the original folder, paste into a ZIP or library, or type in the address bar, search box or a file name.

Enabling this option starts a hidden PowerShell helper now and at sign-in. It prepares one copy window in advance. If that window is busy or still loading, the helper opens a separate window. Turning the helper off lets an active copy finish.

The helper registers only **Ctrl+V**, and only while Explorer or the desktop is in front and the clipboard holds files. It uses no keyboard hook.

## Cut and paste

On the same drive or within one network share, Windows can move an item by renaming it if its destination name is free. This also works on mapped drives. If any item needs a conflict decision, RoboPaste waits for your answer before renaming anything.

When moving between drives or merging folders, RoboPaste copies and checks each selected folder before removing its originals. Loose files move last, as a group. If you select both a folder and something inside it, RoboPaste checks both destinations before removing either original.

Even with optional verification off, RoboPaste checks the contents of pre-existing matches and compares each file with its copy using SHA-256 immediately before removal. A same-drive rename needs no checksum.

RoboPaste keeps the originals in a folder if any file in that folder fails to copy or verify. Other folders can still move. It also keeps a file if you chose to keep a different version at the destination, the original changed after copying, or both paths lead to the same folder. If two files match in size and date but their contents differ, RoboPaste reports a mismatch and keeps the originals. Check both copies before you retry. A retry can replace the destination file.

RoboPaste skips links and junctions. Select the original item directly. If a link or junction blocks an incoming folder at the destination, the paste stops.

If a move stops early, the window lists which folders moved and which stayed behind. If the clipboard still holds the cut selection, RoboPaste updates it with the remaining items so you can paste again.

## Recovering a transfer

If a drive or share disconnects, leave the window open and reconnect it at the same path. RoboPaste checks every three seconds and retries a failed command when the original volume or share returns. It uses the original network path for mapped drives and stops if the drive letter points to a different share. Check the original destination before pasting again. Some files may already be there.

After a crash or reboot, **paste the same selection again** to the same destination. Choose **Replace all** only if you want to replace the listed conflicts. With local restartable copying enabled, RoboPaste compares complete 1 MiB blocks from the start of each eligible file and resumes at the first difference. The completion message shows how much data it reused. Compressed, encrypted, sparse and multi-stream files use Robocopy and may start over. Numbered copies start over.

For a failed file, fix the cause, such as an app holding the file open. Check both versions before choosing **Retry failed files**. Once you approve replacement, RoboPaste retries just the failed paths and checks the affected folders again. If an entire folder was unreadable, paste it again once access is restored.

**Cancel** leaves partial files at the destination. Check them before pasting again. A partial file can show its full size. **Verify file contents with SHA-256** catches differences even when sizes and dates match.

## How RoboPaste copies files

RoboPaste can scan local files while the copy window opens. If a paste has to wait for another transfer, RoboPaste checks the destination again when the disk is free. Moves wait until the window is visible.

When all files are new and both drives use NTFS or ReFS, RoboPaste can copy directly through Windows `CopyFileEx` using the file cache. This works on local SSDs and hard drives for up to 4 GiB, 8,192 files and 256 folders per batch. If a file appears at the destination after the scan, RoboPaste leaves it alone.

RoboPaste uses Robocopy for folder merges, network copies, restartable transfers, files with extra data streams and moves that require copying. Both methods limit how many files they copy at once and check the destination afterwards.

### Robocopy settings by drive type

Memory cards use the same settings as USB sticks.

| Drives | Threads | Retries | Unbuffered I/O (`/J`) |
| --- | --- | --- | --- |
| Local SSD to local SSD | `/MT:8` | `/R:2 /W:2` | On for files averaging at least 8 MiB |
| HDD or USB stick as source | `/MT:1` | `/R:2 /W:2` | On for a local SSD destination and files averaging at least 8 MiB |
| HDD or USB stick as destination only | `/MT:2`, or `/MT:4` for at least 32 files averaging 1 MiB or less | `/R:2 /W:2` | Off |
| Network share, including mapped drives | `/MT:8` unless the HDD or USB limits apply | `/R:5 /W:5` | Off |

Restartable mode (`/Z`) takes precedence over `/J`. It preallocates files and can slow down a new copy, especially over a network. RoboPaste uses `/Z` when you enable restartable copying or when a network or USB transfer finds a partial or different file at the destination.

Robocopy jobs use `/COPY:DAT /XJ`. Folder copies add `/E /DCOPY:DAT`. Loose files use `/NODCOPY` to keep the destination folder's attributes intact. RoboPaste never runs `/MIR`, `/PURGE`, `/MOV` or `/MOVE`.

By default, `/FFT` allows two seconds of timestamp rounding. Restartable local copies compare exact times when every drive involved is NTFS or ReFS. FAT and FAT32 also get `/DST` to account for daylight-saving changes.

## Updates

Open **RoboPaste** from the Start menu and click **Check for updates**. If a newer version is available, click the **Update to** button showing the new version. RoboPaste checks the ZIP against GitHub's checksum before installing it, then opens the new version.

RoboPaste also checks GitHub once a week when you open a window. It asks before installing an update. Untick **Check for updates once a week** to turn off automatic checks.

For versions before 0.5, download the latest ZIP, extract it and open **START HERE.bat** to replace the older copy. The [releases page](https://github.com/pupontech/RoboPaste/releases) lists the changes in each version.

## If nothing happens

Open **START HERE.bat** to see whether a company policy blocks PowerShell or its scripts. If RoboPaste fails during startup, an error box shows the reason.

If **START HERE.bat** works but the right-click menu does nothing, check your antivirus history for a blocked PowerShell launch.

## Uninstall

Click **Uninstall** in RoboPaste or remove it from **Installed apps** in Windows Settings. This removes the menu entries, program and settings. RoboPaste removes the folder `%LOCALAPPDATA%\RIT-RoboPaste` if it's empty.

## License

MIT License. See [LICENSE](LICENSE). Made by Rubin IT Computers and Telecom in conjunction with pupontech.com.
