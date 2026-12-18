# Evencopy

Evencopy brings the power of Microsoft's Robocopy engine into a simple graphical interface. Create and maintain an exact 1:1 mirror of your files and folders with incremental synchronization, preserving their original format and directory structure.

For Windows, on demand or on a schedule. One `Evencopy.exe`, fully portable.

Under the hood it is a PowerShell/WPF front end over Robocopy, built for one job: reliable 1:1 local mirrors (media libraries, a user profile) to external drives.

## Features

- Plain files: open the backup in File Explorer on any PC, no app needed to get files back
- Clean window that follows the Windows light or dark theme
- Live progress: percent, speed, copied of total, elapsed time and ETA, accurate at any thread count
- One row per folder with its result, how much was copied, and the folder's total size
- Backup drive picker in the header. The app remembers the drive itself, follows it when Windows changes its letter, and refuses to copy to a different drive that took the old letter
- Settings window with folder pickers, no file editing needed
- Scheduling: On Demand, hourly, daily or weekly, set up for you in Windows Task Scheduler, and it can run while nobody is signed in
- Scheduled runs are silent, skip quietly when the backup drive is not connected, and notify you only when something goes wrong
- Optional copying of files that are open in other programs, using a Windows drive snapshot
- Cancel at any time - the next run picks up where it left off
- Readable log with a summary of every run and a list of any failed files
- Lock file that prevents two backups to the same destination from overlapping

## Getting started

1. Download `Evencopy.exe` from [Releases](https://github.com/onemast/evencopy/releases) and put it in a folder of its own.
2. Run it and choose your backup drive at the top right.
3. Open **Settings**, add the folders to back up and click **Save**.
4. Click **Start backup**.

Each folder is mirrored into its own subfolder of the destination, named after the source folder.

## Settings

| Tab | What it does |
|---|---|
| Backup | The destination, the folders to back up, and where the log file is written |
| Schedule | On Demand, every hour, every day or every week, the time, and whether to run when nobody is signed in |
| Exclusions | Folders to skip, by location or by name wherever they appear, and file names or patterns such as `*.tmp` |
| Options | Folder icons, system files, junctions, timestamps, restartable mode, copying open files, copy threads and retries. Hover over the info icons for details |
| About | Version, features and links |

The destination has to be on a different drive than Windows. A folder on that drive (`D:\Backups`) or a network path (`\\server\share`) can be entered under Backup.

Settings are stored in `config.ini` next to the exe. You can keep a separate copy of the app in its own folder for each backup job (for example one for media and one for your profile). Each copy has its own settings and its own schedule.

`%USERPROFILE%` can be used in any path.

## Scheduling

Choosing a schedule creates a task in Windows Task Scheduler (under `\Evencopy\`) that starts the app with `/auto`. Setting it back to On Demand removes the task.

- Scheduled backups run while you are signed in to Windows. Tick **Also run when nobody is signed in** to run them signed out too. Windows then asks for admin approval and your Windows password (not a PIN), and keeps the password with the task. Evencopy does not store it.
- After changing your Windows password, use **Update password** in Settings, or signed-out backups stop running.
- When running signed out, use `\\server\share` paths instead of mapped network drives. Failure notifications cannot appear, so check the last backup result in the main window.
- If the backup drive is not connected, that run is skipped without any message.
- The main window shows when the last backup ran and when the next one is due.

## Important notes

- **It is always an exact copy.** Files removed from the source are removed from the backup on the next run. It protects against a dead drive, not against deleting something by mistake. Do not point it at a drive that holds anything else in the same folders.
- **Not a versioned backup.** There is one copy, kept in sync. There is no history to go back to.
- **Backing up a whole drive works.** Add the drive itself (`D:\`) under folders to back up and it is stored in a subfolder named after its letter, for example `J:\D`. The Recycle Bin and System Volume Information are always skipped.
- **Files in use.** Apps that are open can lock a few of their files. Those are listed after the run and picked up next time. Running the backup with apps closed avoids it. If an app is never closed, turn on **Copy open files** under Options: after the normal copy, the files that were in use are copied from a temporary snapshot of the drive. Windows asks for admin approval when you save a schedule and when you start a backup yourself, and scheduled backups run with admin rights. It works for files on local drives, and the backup can be saved anywhere, including a network location. The copy is the file as it was at that moment, so keep using the app's own backup as well.
- **Antivirus warnings.** The exe is not code signed and is built with ps2exe, so a few antivirus engines may flag it by mistake, and Windows SmartScreen may warn on first run (More info, then Run anyway). Microsoft Defender currently flags 1.0.1 by mistake. It was reported to Microsoft on December 17, 2026 and is under review. Most major engines report it clean: see the [VirusTotal scan of 1.0.1](https://www.virustotal.com/gui/file/0e10d620f38aac00fade88a81b107403ee92aeb0143d19e308356984f7b3bca4). The full source is in this repo if you want to check it or build the exe yourself.

## Building the exe

The exe is built from `Source\Evencopy.ps1` with [ps2exe](https://github.com/MScholtes/PS2EXE). `Source\Compile Evencopy exe.bat` does it in one step (requires the ps2exe module):

```powershell
Invoke-ps2exe -inputFile Evencopy.ps1 -outputFile Evencopy.exe -iconFile icon.ico -title 'Evencopy' -product 'Evencopy' -version '1.0.1.0' -noConsole -STA -DPIAware -noOutput
```

## Changelog

See [Releases](https://github.com/onemast/evencopy/releases). Each version's notes are on its release.

## License

Open source under the [MIT License](LICENSE). Copyright (c) 2026 Onemast.
