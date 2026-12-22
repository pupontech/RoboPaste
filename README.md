# RoboPaste

RoboPaste puts a simple copy window on top of Windows `robocopy`. Copy files in Explorer with **Ctrl+C**, right-click the destination folder, and choose **Paste with Robocopy**. It shows progress and speed, asks before overwriting changed files, and checks that every file arrived with the right size and date.

![The RoboPaste window copying 30 files with progress bar, speed, and time remaining](screenshots/main.png)

## Automatic robocopy flags by drive type

Before starting a copy, RoboPaste checks what kind of storage sits on both the source and destination sides (local SSD, spinning hard drive, USB stick or SD card, or a network share) and picks the flags automatically:

| Drives involved | Threads | Retries | Unbuffered I/O (`/J`) |
| --- | --- | --- | --- |
| Local SSD to local SSD | `/MT:8` | `/R:2 /W:2` | On when average file size is 8 MB or larger |
| Either side is an HDD, USB stick, or SD card | `/MT:1` | `/R:2 /W:2` | On when local and average file size is 8 MB or larger |
| Either side is a network share (UNC or mapped drive) | `/MT:8` (`/MT:1` if the other side is HDD/USB) | `/R:5 /W:5` | Off |

Hard drives and flash sticks slow down when eight transfers fight over the same disk, so RoboPaste drops to one file at a time (`/MT:1`). SSDs and network shares run eight files at once (`/MT:8`) to keep throughput high. When either side is a network share, retries increase to `/R:5 /W:5` to ride out short Wi-Fi or SMB drops, and `/J` is turned off so Windows keeps SMB caching active.

Base flags used on every copy: `/E /COPY:DAT /DCOPY:DAT /FFT /XJ`. RoboPaste never runs `/MIR`, `/PURGE`, or `/MOVE`, and pressing **Ctrl+X** (Cut) is still treated as a copy.

## Requirements

Windows 11, no administrator password required. Not tested on Windows 10.

## Setup

1. Download the [zip](https://github.com/pupontech/RoboPaste/archive/refs/heads/main.zip) (or clone this repo).
2. Right-click the zip and choose **Extract All**.
3. Open the extracted folder and double-click **START HERE.bat**.
4. Click **Add to right-click menu**.

![The RoboPaste setup window with the Add to right-click menu button highlighted](screenshots/setup.png)

To update later, download the new zip, extract it, open **START HERE.bat**, and click **Update right-click menu**.

## Everyday use

1. Select files or folders in Explorer and press **Ctrl+C**.
2. Right-click the destination folder.
3. Click **Show more options**, then **Paste with Robocopy**.

You can also open **START HERE.bat** directly and pick or drag-and-drop files in the window. When the copy finishes, RoboPaste compares file sizes and timestamps at the destination and reports **Copy finished**.

![The RoboPaste window showing Copy finished after verifying all files](screenshots/finished.png)

## Existing files

If a file already exists at the destination and differs in size or timestamp, RoboPaste pauses and asks whether to replace only older files, keep existing files, or replace all.

![RoboPaste asking how to handle 3 files that already exist](screenshots/already-there.png)

If a transfer gets cut off by a power loss or dropped connection, paste again and choose **Replace all**. Clicking **Cancel** during a copy deletes only unfinished files that the current run created.

## Uninstall

Open **START HERE.bat**, click **Remove from right-click menu**, and delete the folder. The menu entry is installed per user under `%LOCALAPPDATA%\RIT-RoboPaste`.

## License

MIT License. See [LICENSE](LICENSE). Made by Rubin IT Computers and Telecom in conjunction with pupontech.com.
