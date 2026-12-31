# RoboPaste

![Paste with Robocopy at the top of the right-click menu in a folder](screenshots/right-click.png)

RoboPaste puts a simple copy window on top of Windows `robocopy`. Copy files in Explorer with **Ctrl+C** (or cut them with **Ctrl+X**), right-click the destination folder, and choose **Paste with Robocopy**. It shows progress and speed, asks before overwriting changed files, and checks that every file arrived with the right size and date.

![The RoboPaste window copying 30 files with progress bar, speed, and time remaining](screenshots/main.png)

During a copy, RoboPaste shows the likely bottleneck when one physical disk is at least 90% active and at least 15 percentage points busier than the other. It names the source or destination drive and shows its active time. Activity includes other apps. If both paths share a disk, RoboPaste reports that disk once. Network paths and unavailable Windows counters may prevent an estimate.

## Automatic robocopy flags by drive type

Before starting a copy, RoboPaste checks what kind of storage sits on both the source and destination sides (local SSD, spinning hard drive, USB stick or SD card, or a network share) and picks the flags automatically:

| Drives involved | Threads | Retries | Unbuffered I/O (`/J`) |
| --- | --- | --- | --- |
| Local SSD to local SSD | `/MT:8` | `/R:2 /W:2` | On when average file size is 8 MB or larger |
| HDD or USB stick on the source side | `/MT:1` | `/R:2 /W:2` | On for local copies averaging 8 MB or larger, unless restartable or the destination is HDD/USB |
| HDD or USB stick only on the destination side | `/MT:2` | `/R:2 /W:2` | Off (writes use the Windows write cache) |
| Either side is a network share (UNC or mapped drive) | `/MT:8` (`/MT:1` if the source is HDD/USB, `/MT:2` if only the destination is) | `/R:5 /W:5` | Off |

A slow source means one file at a time (`/MT:1`), because hard drives and flash cards slow down when transfers compete for the same disk. A slow destination alone gets two files at a time (`/MT:2`): the writes queue in the Windows cache, and `/J` stays off so that cache remains active. SSDs and network shares use eight files at once (`/MT:8`). On a network share, retries rise to `/R:5 /W:5` to ride out short drops. A FAT or FAT32 destination gets `/DST`, so the daylight-saving hour shift does not make files look changed.

Restartable mode (`/Z`) pre-sizes files and writes unbuffered, which is much slower on a fresh copy, especially over a share. RoboPaste passes `/Z` when **Restartable** is on, or automatically when a network or USB copy has something to resume (a partial or different file already at the destination). Fresh copies skip it; interrupting and pasting again still resumes them.

Robocopy jobs use `/COPY:DAT /XJ`. Folder copies add `/E /DCOPY:DAT`. Loose files use `/NODCOPY` so their parent folder's attributes don't change the destination folder.

Jobs normally use `/FFT` for a two-second timestamp tolerance. Restartable local copies compare exact times when every drive involved is NTFS or ReFS. This helps detect incomplete files that already have their full size. exFAT, FAT and FAT32 round file times, so the tolerance stays on for them. RoboPaste never runs `/MIR`, `/PURGE`, or `/MOVE`. A cut (**Ctrl+X**) is copied the same way, and RoboPaste removes the originals itself afterwards (see [Cut and paste](#cut-and-paste)).

## Requirements

Windows 11, no administrator password required. Not tested on Windows 10.

## Setup

1. Download the zip from the [latest release](https://github.com/pupontech/RoboPaste/releases/latest) (or clone this repo).
2. Right-click the zip and choose **Extract All**.
3. Open the extracted folder and double-click **START HERE.bat**.
4. Click **Install**. You can delete the downloaded folder afterwards.

![The RoboPaste setup window with the Install button highlighted](screenshots/setup.png)

Installing adds **Paste with Robocopy** to the right-click menu and **RoboPaste** to the Start menu and to **Installed apps** in Windows Settings. It is for your Windows user only and needs no administrator password.

## Updates

Open **RoboPaste** from the Start menu and click **Check for updates**. If there is a newer version, the button changes to **Update to** that version, and one more click installs it. When the update is installed, RoboPaste closes and opens the new version by itself.

RoboPaste also checks by itself once a week, when one of its windows opens. It only tells you about a new version and never installs one without a click. Untick **Check for updates once a week** to turn that off.

The check asks GitHub for the latest release and sends nothing about you or your PC. A download is installed only if it matches the checksum GitHub lists for it.

Versions before 0.5 have no update button: download the new zip once, extract it, and open **START HERE.bat**. It replaces the older copy by itself.

The [releases page](https://github.com/pupontech/RoboPaste/releases) lists what changed in each version.

## Everyday use

1. Select files or folders in Explorer and press **Ctrl+C**.
2. Right-click the destination folder, or the empty space inside it.
3. Click **Show more options**, then **Paste with Robocopy**.

You can also open **START HERE.bat** directly and pick or drag-and-drop files in the window. When the copy finishes, RoboPaste compares file sizes and timestamps at the destination and reports **Copy finished**.

![The RoboPaste window showing Copy finished after verifying all files](screenshots/finished.png)

## Concurrent transfers and verification

When two RoboPaste windows need the same physical disk or network share, one waits. Transfers on independent drives can run together. Cancel a queued transfer to remove it from the queue. If Windows cannot identify a physical disk, RoboPaste uses the volume or drive path instead.

Open RoboPaste from the Start menu and expand **Advanced options**. Changes are saved for future pastes.

- **Verify file contents with SHA-256** reads both files after copying, including pairs that already match in size and date. Files you explicitly skipped are excluded. This takes extra time, especially over a network. A failed check blocks removal of the originals in that move step. RoboPaste checks contents again before removing each original. A same-drive rename needs no copy or checksum.
- **Use restartable copying on local drives** lets RoboPaste reuse matching data after an interruption. Comparing existing data takes extra time.

## Ctrl+V in File Explorer

This is off until you switch it on. Open **RoboPaste** from the Start menu and tick **Offer RoboPaste when I press Ctrl+V in File Explorer**.

From then on, pressing **Ctrl+V** with files on the clipboard opens a small box with two buttons: **RoboPaste** and **Windows copy**. Esc closes it without pasting anything. It works in File Explorer windows and on the desktop. The normal **Paste** in the right-click menu stays as it is.

**Ask every time** shows the box each time. Choose **Always use RoboPaste** or **Always use Windows copy** instead and Ctrl+V skips the box. You can also tick **Remember my choice and don't ask again** in the box itself, which works for either button. Choose **Ask every time** to get the box back.

Windows does the paste, without a question, when:

- the files come from the same folder (Windows then makes a copy next to them),
- the place is not a real folder, such as a zip file or a library,
- the keyboard is in the address bar, the search box or a file name you are typing.

Switching this on starts a small hidden helper, now and each time you sign in. It is a second PowerShell process and uses about 120 MB of memory. It has no keyboard hook: it only claims Ctrl+V while File Explorer or the desktop is in front and files are on the clipboard, so it does not see anything else you type.

## Cut and paste

Press **Ctrl+X** instead of **Ctrl+C** and the paste becomes a move. The window says **Moving** and ends with **Move finished**.

- **Same drive:** Windows can rename items whose names are free at the destination. This also works within one network share, including a mapped drive. If another item needs a conflict decision, RoboPaste waits for your choice before renaming anything. If you select both a folder and something inside it, RoboPaste copies and checks both destinations before removing the originals.
- **Another drive, or a folder that already exists there:** RoboPaste copies and checks each folder before removing its originals. Loose files come last, as one group. Even with optional verification off, RoboPaste checks the contents of pre-existing matches and compares each file with its copy using SHA-256 immediately before removing the original. This can take extra time, especially over a network.

If the contents differ despite matching sizes and dates, RoboPaste keeps the originals and reports a mismatch. Check both files before choosing **Retry failed files**, which can replace the destination version.

An original stays where it is when:

- the copy of that folder had any problem (then nothing in that folder is removed; the other folders still move),
- you chose to keep a different file that was already at the destination,
- the file changed after it was copied,
- it is a link or junction, which RoboPaste does not copy,
- both paths lead to the same folder, for example a mapped drive and its share name.

Cancelling a move never removes an original that was not copied and checked. When a move stops early, the window lists which folders were moved and which are still in the old place. If the clipboard still holds the original cut selection, RoboPaste updates it with the remaining items so you can paste again to finish.

"One at a time" means the folders you selected. If you cut a single folder, its originals are removed once all of it has been copied and checked. The same goes for a selection that holds a folder together with something inside it.

Files picked or dropped in the window are always copied, never moved. Select the original item directly if RoboPaste refuses a link or junction. A destination link or junction in the way of an incoming folder also stops the paste.

## Existing files

If a file already exists at the destination and differs in size or timestamp, RoboPaste asks whether to replace only older files, keep existing files, keep both, or replace all. **Keep both** leaves the destination file alone and gives the incoming file the next free name, such as `Report (2).pdf`. This works inside subfolders too. Windows copies the numbered files separately after Robocopy finishes the other files.

![RoboPaste asking how to handle 3 files that already exist](screenshots/already-there.png)

## Recovering a transfer

- For mapped drives, RoboPaste uses the original network path throughout the transfer, including Robocopy's internal retries. If the drive letter changes to another share, RoboPaste stops. Check the original destination before pasting again. A copy may already have arrived there. If the drive letter is disconnected, RoboPaste waits, even when the copy itself has finished. Reconnect the letter to the same share and it carries on.
- If Robocopy reports a failure and a drive or share is offline, leave the window open. RoboPaste checks every three seconds and retries the interrupted command when the original volume or share returns. Reconnect it at the same path.
- After a crash or reboot, **paste the same selection again** to the same destination. If asked, choose **Replace all** only if you want to replace the listed conflicts. With restartable copying enabled locally, RoboPaste compares complete 1 MiB blocks from the start of each eligible file and writes from the first difference. The completion message shows how much it reused. Files with extra data streams, compressed or encrypted files, sparse files and other special cases go through Robocopy and may start over. Network transfers use Robocopy's restartable mode when resuming an interrupted copy (or when Restartable is switched on). Numbered copies start over.
- For failed files, fix the cause (for example, close the app that has a file open) and choose **Retry failed files**. Confirm replacement of the failed paths. RoboPaste retries just those files and checks the affected folders again. If an entire folder could not be read, paste it again once access is restored.
- **Cancel** leaves destination files in place. Some may be incomplete, even if they show the full size. Review them before pasting again. Turn on **Verify file contents with SHA-256** to catch incomplete copies with matching sizes and dates.

## If nothing happens

Open **START HERE.bat**. If a company policy blocks PowerShell scripts, or PowerShell itself is blocked, its window says so and what to do about it. If RoboPaste fails while it is starting, an error box shows the reason.

An antivirus program can also block RoboPaste, because it runs PowerShell without a console window. If START HERE works but the right-click menu does nothing, check your antivirus history and allow RoboPaste there.

## Uninstall

Open **RoboPaste** from the Start menu and click **Uninstall**, or uninstall it from **Installed apps** in Windows Settings. That removes the menu entries, the program and its settings, including the folder `%LOCALAPPDATA%\RIT-RoboPaste` if nothing else is in it.

## License

MIT License. See [LICENSE](LICENSE). Made by Rubin IT Computers and Telecom in conjunction with pupontech.com.
