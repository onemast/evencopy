# Evencopy - WPF window over a Robocopy mirror engine, driven by config.ini
$appVersion = '1.0.0'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing, System.Windows.Forms

# /auto = scheduled run: no window, back up quietly, speak up only on problems
$script:autoMode = ($args -contains '/auto')

# /schedule = started by the app itself with admin rights, only to register the Windows task
$script:startArgs = @($args)
$script:helperMode = ($script:startArgs.Count -gt 0 -and $script:startArgs[0] -eq '/schedule')
$script:autoLoop = $false
$script:lastOutcome = $null
$script:lastMessage = ''
$script:startFailure = $null

# Native helpers: process IO write counter (drives the progress bar) and dark title bar
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SBNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessIoCounters(IntPtr handle, out IO_COUNTERS counters);
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    public static long WriteBytes(IntPtr handle) {
        IO_COUNTERS c;
        if (GetProcessIoCounters(handle, out c)) return (long)c.WriteTransferCount;
        return -1;
    }
    public static void DarkTitle(IntPtr hwnd) {
        int v = 1;
        try { DwmSetWindowAttribute(hwnd, 20, ref v, 4); } catch { }
    }

    // Bring a window forward, restoring it first when it is minimized
    [DllImport("user32.dll")]
    static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")]
    static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")]
    static extern bool IsIconic(IntPtr hwnd);
    public static void BringToFront(IntPtr hwnd) {
        if (IsIconic(hwnd)) ShowWindow(hwnd, 9);
        SetForegroundWindow(hwnd);
    }

    // Volume serial number of a drive root such as "J:\", used to recognise the backup drive under any letter
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool GetVolumeInformationW(string root, System.Text.StringBuilder name, int nameSize,
        out uint serial, out uint maxLen, out uint flags, System.Text.StringBuilder fs, int fsSize);
    public static string VolumeId(string root) {
        uint serial, maxLen, flags;
        if (GetVolumeInformationW(root, null, 0, out serial, out maxLen, out flags, null, 0)) return serial.ToString("X8");
        return null;
    }

    // Modern Windows folder picker (the Explorer-style dialog)
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")]
    class FileOpenDialogRCW { }

    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
    }

    [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileDialog {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
    }

    public static string PickFolder(IntPtr owner, string title) {
        IFileDialog dialog = (IFileDialog)new FileOpenDialogRCW();
        uint options;
        dialog.GetOptions(out options);
        dialog.SetOptions(options | 0x20 | 0x40);
        if (title != null) dialog.SetTitle(title);
        if (dialog.Show(owner) != 0) return null;
        IShellItem item;
        dialog.GetResult(out item);
        string path;
        item.GetDisplayName(0x80058000, out path);
        return path;
    }
}
'@

$ErrorActionPreference = 'Stop'

# Folder holding config.ini: script folder, or the exe folder when compiled
if ($PSScriptRoot) {
    $script:appDir = $PSScriptRoot
    $script:exePath = $null
} else {
    $script:exePath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $script:appDir = Split-Path -Parent $script:exePath
}
$script:configPath = Join-Path $script:appDir "config.ini"

# -----------------------------------------
# Config
# -----------------------------------------

# Create the default config.ini when none exists
function Initialize-Config {
    if (Test-Path -LiteralPath $script:configPath) { return }
    $iniContent = @'
[General]
BackupLocation=
LogFile=

[SourceFolders]
C:\Users\Public

[ExcludeFolders]
$Recycle.Bin
System Volume Information
%USERPROFILE%\AppData\Local\Temp
%USERPROFILE%\AppData\Local\Microsoft\WindowsApps
%USERPROFILE%\AppData\Local\NVIDIA\DXCache
%USERPROFILE%\AppData\Local\Google\Chrome\User Data\Default\Network
%USERPROFILE%\AppData\Local\Steam\htmlcache\Network
%USERPROFILE%\AppData\Local\Packages
%USERPROFILE%\AppData\Local\Microsoft\Windows\WebCache
%USERPROFILE%\AppData\Local\Microsoft\Windows\Notifications
%USERPROFILE%\AppData\Local\NVIDIA Corporation\NVIDIA App\NvBackend
%USERPROFILE%\AppData\Local\Google\Chrome\User Data\Default\Sessions

[ExcludeFiles]
NTUSER.DAT
NTUSER.DAT*
usrClass.dat
usrClass.dat*
WebCacheLock.dat
Cookies
Cookies-journal
NetworkData
NetworkData-journal
Cookies.sqlite
Cookies.sqlite-journal

[Options]
Retries=1              ; 0 - 10
WaitSeconds=5          ; Seconds between retries
Threads=16             ; 1 - 128
Restartable=No         ; Yes or No  -> /Z
UseFatTimestamps=Yes   ; Yes or No  -> /FFT
ExcludeJunctions=Yes   ; Yes or No  -> /XJ
ExcludeSystem=Yes      ; Yes or No  -> /XA:S
CopyDesktopIni=Yes     ; Yes or No  -> copy desktop.ini even when ExcludeSystem=Yes
'@
    Set-Content -Path $script:configPath -Value $iniContent -Encoding UTF8
}

# Parse an ini file into section -> list of lines
function Read-Ini {
    param ([string]$path)
    $ini = @{}
    $section = ""
    foreach ($line in Get-Content -LiteralPath $path) {
        $raw = $line.Trim()
        if ($raw -eq "" -or $raw.StartsWith(";") -or $raw.StartsWith("#")) { continue }
        $trim = $raw.Split(";")[0].Trim()
        if ($trim -eq "") { continue }
        if ($trim.StartsWith("[") -and $trim.EndsWith("]")) {
            $section = $trim.TrimStart("[").TrimEnd("]")
            if (-not $ini.ContainsKey($section)) { $ini[$section] = @() }
            continue
        }
        if ($section -ne "") { $ini[$section] += $trim }
    }
    return $ini
}

# Load and validate config.ini, throws a readable message when invalid
function Get-Config {
    # -Raw keeps %USERPROFILE% unexpanded and skips validation, for the Settings window
    param([switch]$Raw)
    Initialize-Config
    $ini = Read-Ini $script:configPath
    if (-not $ini.ContainsKey("General")) {
        if (-not $Raw) { throw "config.ini is missing the [General] section." }
        $ini["General"] = @()
    }

    $userDir = $env:USERPROFILE.Replace('$', '$$')
    $expand = {
        param($s)
        $v = ([string]$s).Trim().Trim('"')
        if ($Raw) { $v } else { $v -ireplace '%USERPROFILE%', $userDir }
    }
    $list = {
        param($name)
        $out = @()
        if ($ini.ContainsKey($name)) {
            foreach ($l in $ini[$name]) {
                if ($l -and $l.Trim() -ne "") { $out += (& $expand $l) }
            }
        }
        , $out
    }

    $cfg = @{
        DestRoot     = (& $expand ((@($ini["General"]) | Where-Object { $_ -like "BackupLocation=*" } | Select-Object -First 1) -replace "^BackupLocation=", ""))
        LogFile      = (& $expand ((@($ini["General"]) | Where-Object { $_ -like "LogFile=*" } | Select-Object -First 1) -replace "^LogFile=", ""))
        DriveId      = ([string]((@($ini["General"]) | Where-Object { $_ -like "DriveId=*" } | Select-Object -First 1) -replace "^DriveId=", "")).Trim()
        Sources      = (& $list "SourceFolders")
        ExcludeDirs  = (& $list "ExcludeFolders")
        ExcludeFiles = (& $list "ExcludeFiles")
        Retries      = 1
        Wait         = 5
        Threads      = 16
        Restartable  = $true
        FatTime      = $true
        XJ           = $true
        XS           = $true
        DesktopIni   = $true
    }

    if ($ini.ContainsKey("Options")) {
        foreach ($line in $ini["Options"]) {
            $parts = $line.Split('=', 2)
            if ($parts.Count -ne 2) { continue }
            $key = $parts[0].Trim()
            $val = $parts[1].Trim()
            $yes = ($val.ToLower() -eq 'yes')
            [int]$num = 0
            $isNum = [int]::TryParse($val, [ref]$num)
            switch ($key) {
                'Retries'          { if ($isNum) { $cfg.Retries = $num } }
                'WaitSeconds'      { if ($isNum) { $cfg.Wait = $num } }
                'Threads'          { if ($isNum) { $cfg.Threads = $num } }
                'Restartable'      { $cfg.Restartable = $yes }
                'UseFatTimestamps' { $cfg.FatTime = $yes }
                'ExcludeJunctions' { $cfg.XJ = $yes }
                'ExcludeSystem'    { $cfg.XS = $yes }
                'CopyDesktopIni'   { $cfg.DesktopIni = $yes }
            }
        }
    }

    # Schedule: Manual, Hourly, Daily or Weekly, with a 24h time and a weekday
    $cfg.Schedule = @{ Frequency = 'Manual'; Time = '03:00'; Day = 'Monday'; SignedOut = $false }
    if ($ini.ContainsKey("Schedule")) {
        foreach ($line in $ini["Schedule"]) {
            $parts = $line.Split('=', 2)
            if ($parts.Count -ne 2) { continue }
            $key = $parts[0].Trim()
            $val = $parts[1].Trim()
            switch ($key) {
                'Frequency' { if ($val -in @('Manual', 'Hourly', 'Daily', 'Weekly')) { $cfg.Schedule.Frequency = $val } }
                'Time'      { if ($val -match '^\d{2}:\d{2}$') { $cfg.Schedule.Time = $val } }
                'Day'       { if ($val -in [enum]::GetNames([System.DayOfWeek])) { $cfg.Schedule.Day = $val } }
                'SignedOut' { $cfg.Schedule.SignedOut = ($val -eq 'Yes') }
            }
        }
    }

    if (-not $Raw) {
        if ($cfg.Sources.Count -eq 0) { throw "Nothing to back up yet. Open Settings to add folders." }
        if ($cfg.DestRoot -and -not $cfg.LogFile) { $cfg.LogFile = $cfg.DestRoot.TrimEnd('\') + '\log.txt' }
    }
    return $cfg
}

# Write settings back to config.ini in the same format the app reads
function Save-Config {
    param($cfg)
    $yn = { param($b) if ($b) { 'Yes' } else { 'No' } }
    $opt = { param($k, $v, $note) ("$k=$v").PadRight(23) + "; $note" }
    $lines = @('[General]', "BackupLocation=$($cfg.DestRoot)", "LogFile=$($cfg.LogFile)")
    if ($cfg.DriveId) { $lines += "DriveId=$($cfg.DriveId)" }
    $lines += @('', '[SourceFolders]')
    $lines += $cfg.Sources
    $lines += @('', '[ExcludeFolders]')
    $lines += $cfg.ExcludeDirs
    $lines += @('', '[ExcludeFiles]')
    $lines += $cfg.ExcludeFiles
    $lines += @('', '[Options]')
    $lines += (& $opt 'Retries' $cfg.Retries '0 - 10')
    $lines += (& $opt 'WaitSeconds' $cfg.Wait 'Seconds between retries')
    $lines += (& $opt 'Threads' $cfg.Threads '1 - 128')
    $lines += (& $opt 'Restartable' (& $yn $cfg.Restartable) 'Yes or No  -> /Z')
    $lines += (& $opt 'UseFatTimestamps' (& $yn $cfg.FatTime) 'Yes or No  -> /FFT')
    $lines += (& $opt 'ExcludeJunctions' (& $yn $cfg.XJ) 'Yes or No  -> /XJ')
    $lines += (& $opt 'ExcludeSystem' (& $yn $cfg.XS) 'Yes or No  -> /XA:S')
    $lines += (& $opt 'CopyDesktopIni' (& $yn $cfg.DesktopIni) 'Yes or No  -> copy desktop.ini even when ExcludeSystem=Yes')
    if ($cfg.Schedule) {
        $lines += @('', '[Schedule]')
        $lines += (& $opt 'Frequency' $cfg.Schedule.Frequency 'Manual, Hourly, Daily, Weekly')
        $lines += (& $opt 'Time' $cfg.Schedule.Time '24h HH:mm, used by Daily and Weekly')
        $lines += (& $opt 'Day' $cfg.Schedule.Day 'Weekday, used by Weekly')
        $lines += (& $opt 'SignedOut' (& $yn $cfg.Schedule.SignedOut) 'Yes or No  -> also run while nobody is signed in')
    }
    # Keep the remembered window size, which lives in the same file
    $size = Get-WindowSize
    if ($size) { $lines += @('', '[Window]', "Width=$($size.Width)", "Height=$($size.Height)") }
    Set-Content -LiteralPath $script:configPath -Value $lines -Encoding UTF8
}

# Set one key in one section of config.ini, leaving every other line as it is
function Set-IniValue {
    param([string]$section, [string]$key, [string]$value)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($l in (Get-Content -LiteralPath $script:configPath)) { $lines.Add($l) }
    $header = "[$section]"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -ieq $header) { $start = $i; break } }
    if ($start -lt 0) {
        $lines.Add(''); $lines.Add($header); $lines.Add("$key=$value")
    } else {
        $end = $lines.Count
        for ($i = $start + 1; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim().StartsWith('[')) { $end = $i; break } }
        $found = $false
        for ($i = $start + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match ('^\s*' + [regex]::Escape($key) + '\s*=')) { $lines[$i] = "$key=$value"; $found = $true; break }
        }
        if (-not $found) {
            # Insert after the last non-blank line of the section
            $at = $end
            while ($at -gt $start + 1 -and $lines[$at - 1].Trim() -eq '') { $at-- }
            $lines.Insert($at, "$key=$value")
        }
    }
    Set-Content -LiteralPath $script:configPath -Value $lines -Encoding UTF8
}

# -----------------------------------------
# Backup drive identity
# -----------------------------------------

# Serial number of the volume on a drive letter, or $null when it is not connected
function Get-DriveId {
    param([string]$letter)
    try { return [SBNative]::VolumeId($letter.Substring(0, 1).ToUpper() + ':\') } catch { return $null }
}

# Connected local drives that can hold a backup (the Windows drive is left out)
function Get-BackupDrives {
    $system = $env:SystemDrive.Substring(0, 1).ToUpper()
    $out = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -notin @('Fixed', 'Removable')) { continue }
        if (-not $d.IsReady) { continue }
        $letter = $d.Name.Substring(0, 1).ToUpper()
        if ($letter -eq $system) { continue }
        $out += @{ Letter = $letter; Label = $d.VolumeLabel; Free = $d.AvailableFreeSpace; Total = $d.TotalSize; Id = (Get-DriveId $letter) }
    }
    , $out
}

# True for a path on the drive Windows runs from, which is never a backup drive
function Test-WindowsDrive {
    param([string]$path)
    $path = $path -ireplace '%USERPROFILE%', $env:USERPROFILE.Replace('$', '$$')
    return ($path -match '^[A-Za-z]:' -and $path.Substring(0, 1) -ieq $env:SystemDrive.Substring(0, 1))
}

# Where the backup drive stands: none (not chosen yet), ok, unbound (no drive remembered yet), moved (same drive, new letter),
# wrong (another drive sits on the letter), missing, or nonletter (network or relative destination)
function Get-DestState {
    param($cfg)
    $dest = [string]$cfg.DestRoot
    if (-not $dest -or (Test-WindowsDrive $dest)) { return @{ State = 'none' } }
    if ($dest -notmatch '^[A-Za-z]:') { return @{ State = 'nonletter' } }
    $letter = $dest.Substring(0, 1).ToUpper()
    $id = Get-DriveId $letter
    $want = $cfg.DriveId
    if (-not $want) {
        if ($id) { return @{ State = 'unbound'; Letter = $letter } }
        return @{ State = 'missing'; Letter = $letter }
    }
    if ($id -and $id -eq $want) { return @{ State = 'ok'; Letter = $letter } }
    foreach ($d in (Get-BackupDrives)) {
        if ($d.Id -eq $want) { return @{ State = 'moved'; Letter = $letter; NewLetter = $d.Letter } }
    }
    if ($id) { return @{ State = 'wrong'; Letter = $letter } }
    return @{ State = 'missing'; Letter = $letter }
}

# Point the backup at a drive letter: keeps any folder part, moves the log along, remembers the drive
function Set-Destination {
    param([string]$letter)
    $letter = $letter.Substring(0, 1).ToUpper()
    $raw = Get-Config -Raw
    $oldDest = [string]$raw.DestRoot
    $oldLog = [string]$raw.LogFile
    # A folder on another backup drive is kept. Coming from nothing or from the Windows drive, use the drive itself
    $fromDrive = ($oldDest -match '^[A-Za-z]:' -and -not (Test-WindowsDrive $oldDest))
    if ($fromDrive) { $newDest = $letter + $oldDest.Substring(1) } else { $newDest = $letter + ':' }
    if (-not $oldLog -or $oldLog -ieq ($oldDest.TrimEnd('\') + '\log.txt')) {
        $newLog = $newDest.TrimEnd('\') + '\log.txt'
    } elseif ($fromDrive -and $oldLog -match '^[A-Za-z]:' -and $oldLog.Substring(0, 1) -ieq $oldDest.Substring(0, 1)) {
        $newLog = $letter + $oldLog.Substring(1)
    } else {
        $newLog = $oldLog
    }
    Set-IniValue 'General' 'BackupLocation' $newDest
    Set-IniValue 'General' 'LogFile' $newLog
    $id = Get-DriveId $letter
    if ($id) { Set-IniValue 'General' 'DriveId' $id }
}

# Follow the backup drive to a new letter when Windows has reassigned it. Returns the state found
function Sync-Destination {
    param($cfg)
    $state = Get-DestState $cfg
    if ($state.State -eq 'moved') { Set-Destination $state.NewLetter }
    return $state
}

# Config for display purposes: the validated one when possible, the raw one otherwise
function Get-ConfigLoose {
    try { return Get-Config } catch { return Get-Config -Raw }
}

# Remembered main window size from config.ini, or $null when none is saved
function Get-WindowSize {
    if (-not (Test-Path -LiteralPath $script:configPath)) { return $null }
    $ini = Read-Ini $script:configPath
    if (-not $ini.ContainsKey('Window')) { return $null }
    $size = @{ Width = 0; Height = 0 }
    foreach ($line in $ini['Window']) {
        $parts = $line.Split('=', 2)
        if ($parts.Count -ne 2) { continue }
        [int]$n = 0
        if ([int]::TryParse($parts[1].Trim(), [ref]$n) -and $size.ContainsKey($parts[0].Trim())) { $size[$parts[0].Trim()] = $n }
    }
    if ($size.Width -le 0 -or $size.Height -le 0) { return $null }
    return $size
}

# Store the main window size in config.ini without touching any other line
function Set-WindowSize {
    param([int]$width, [int]$height)
    if (-not (Test-Path -LiteralPath $script:configPath)) { return }
    $kept = New-Object System.Collections.Generic.List[string]
    $inWindow = $false
    foreach ($line in (Get-Content -LiteralPath $script:configPath)) {
        $trim = $line.Trim()
        if ($trim.StartsWith('[') -and $trim.EndsWith(']')) { $inWindow = ($trim -ieq '[Window]') }
        if (-not $inWindow) { $kept.Add($line) }
    }
    while ($kept.Count -gt 0 -and $kept[$kept.Count - 1].Trim() -eq '') { $kept.RemoveAt($kept.Count - 1) }
    $kept.Add('')
    $kept.Add('[Window]')
    $kept.Add("Width=$width")
    $kept.Add("Height=$height")
    Set-Content -LiteralPath $script:configPath -Value $kept -Encoding UTF8
}

# -----------------------------------------
# Schedule (Windows Task Scheduler)
# -----------------------------------------

$script:taskPath = '\Evencopy\'

# One task per install folder, so separate copies of the app keep separate schedules
function Get-TaskName {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($script:appDir.ToLower()))
    return 'Evencopy ' + ([System.BitConverter]::ToString($hash, 0, 4) -replace '-', '')
}

# The registered task for this install, or $null
function Get-BackupTask {
    return Get-ScheduledTask -TaskName (Get-TaskName) -TaskPath $script:taskPath -ErrorAction SilentlyContinue
}

# One window per install folder: opening it again brings the open window forward and quits
# Scheduled runs and the admin helper are not counted, so a backup is never skipped
if (-not $env:EVENCOPY_NOUI -and -not $script:autoMode -and -not $script:helperMode) {
    $firstWindow = $false
    $script:instanceMutex = New-Object System.Threading.Mutex($false, ('Local\' + (Get-TaskName)), [ref]$firstWindow)
    if (-not $firstWindow) {
        if ($script:exePath) {
            foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
                try {
                    if ($p.Id -ne $PID -and $p.MainWindowHandle -ne [IntPtr]::Zero -and $p.Path -ieq $script:exePath) {
                        [SBNative]::BringToFront($p.MainWindowHandle)
                        break
                    }
                } catch { }
            }
        }
        [System.Environment]::Exit(0)
    }
}

# Trigger, action and settings shared by every kind of scheduled task
function New-ScheduleParts {
    param($schedule)
    $at = [datetime]::ParseExact($schedule.Time, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    switch ($schedule.Frequency) {
        'Hourly' {
            $now = Get-Date
            $nextHour = $now.Date.AddHours($now.Hour + 1)
            $trigger = New-ScheduledTaskTrigger -Once -At $nextHour -RepetitionInterval (New-TimeSpan -Hours 1)
        }
        'Daily'  { $trigger = New-ScheduledTaskTrigger -Daily -At $at }
        'Weekly' { $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $schedule.Day -At $at }
    }

    # Compiled: run the exe itself. As a script: run it through PowerShell
    if ($script:exePath) {
        $action = New-ScheduledTaskAction -Execute $script:exePath -Argument '/auto' -WorkingDirectory $script:appDir
    } else {
        $scriptFile = Join-Path $script:appDir 'Evencopy.ps1'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $script:appDir `
            -Argument ('-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $scriptFile + '" /auto')
    }

    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ([timespan]::Zero)
    return @{ Trigger = $trigger; Action = $action; Settings = $settings }
}

# Create, replace or remove the scheduled task. With a password it also runs while nobody is signed in
# An existing task is replaced in one step, so a refused change leaves the old schedule working
function Set-BackupSchedule {
    param($schedule, [string]$user, [string]$password)
    $name = Get-TaskName
    if ($schedule.Frequency -eq 'Manual') {
        if (Get-BackupTask) { Unregister-ScheduledTask -TaskName $name -TaskPath $script:taskPath -Confirm:$false }
        return
    }
    if (-not $user) { $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name }
    $parts = New-ScheduleParts $schedule
    $about = "Evencopy scheduled run for $($script:appDir)"
    if ($schedule.SignedOut) {
        Register-ScheduledTask -TaskName $name -TaskPath $script:taskPath -Action $parts.Action -Trigger $parts.Trigger `
            -Settings $parts.Settings -User $user -Password $password -RunLevel Limited -Description $about -Force | Out-Null
    } else {
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $name -TaskPath $script:taskPath -Action $parts.Action -Trigger $parts.Trigger `
            -Settings $parts.Settings -Principal $principal -Description $about -Force | Out-Null
    }
}

# Let the person who owns the backup see a task that was registered with admin rights
function Grant-TaskAccess {
    param([string]$user, [string]$rights)
    try {
        $sid = (New-Object System.Security.Principal.NTAccount $user).Translate([System.Security.Principal.SecurityIdentifier]).Value
        $service = New-Object -ComObject Schedule.Service
        $service.Connect()
        $task = $service.GetFolder($script:taskPath.TrimEnd('\')).GetTask((Get-TaskName))
        $task.SetSecurityDescriptor("D:(A;;FA;;;BA)(A;;FA;;;SY)(A;;$rights;;;$sid)", 0)
    } catch {}
}

# True when saving needs to touch the Windows task at all, so unrelated changes never ask for a password
function Test-ScheduleChange {
    param($old, $new, $task)
    if ($new.Frequency -eq 'Manual') { return ([bool]$task -or $old.Frequency -ne 'Manual') }
    if (-not $task) { return $true }
    if ($script:exePath -and @($task.Actions)[0].Execute -ine $script:exePath) { return $true }
    if ($old.Frequency -ne $new.Frequency -or [bool]$old.SignedOut -ne [bool]$new.SignedOut) { return $true }
    if ($new.Frequency -in @('Daily', 'Weekly') -and $old.Time -ne $new.Time) { return $true }
    if ($new.Frequency -eq 'Weekly' -and $old.Day -ne $new.Day) { return $true }
    return $false
}

# Apply a schedule, going through the admin helper only when Windows requires it
function Update-BackupSchedule {
    param($old, $new, $task)
    $needsAdmin = ($new.SignedOut -or $old.SignedOut -or ($task -and [string]$task.Principal.LogonType -eq 'Password'))
    if (-not $needsAdmin) {
        try {
            Set-BackupSchedule $new
            return
        } catch {
            if ($_.Exception.HResult -ne -2147024891 -and $_.Exception.Message -notmatch 'denied|0x80070005') { throw }
        }
    }
    Invoke-ElevatedSchedule $new
}

# Run this same app with admin rights just to register the task. The password is asked for in there,
# so it is never passed on a command line or written to a file
function Invoke-ElevatedSchedule {
    param($schedule)
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $line = '/schedule ' + $schedule.Frequency + ' ' + $schedule.Time + ' ' + $schedule.Day + ' ' +
        $(if ($schedule.SignedOut) { '1' } else { '0' }) + ' "' + $user + '"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $true
    $psi.Verb = 'runas'
    if ($script:exePath) {
        $psi.FileName = $script:exePath
        $psi.Arguments = $line
    } else {
        $psi.FileName = 'powershell.exe'
        $psi.WindowStyle = 'Hidden'
        $psi.Arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "' + (Join-Path $script:appDir 'Evencopy.ps1') + '" ' + $line
    }
    try {
        $helper = [System.Diagnostics.Process]::Start($psi)
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        if ($inner.NativeErrorCode -eq 1223) { throw "the admin prompt was cancelled." }
        throw
    }
    # Keep the window painted while the password is being typed
    while (-not $helper.HasExited) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
    switch ($helper.ExitCode) {
        0 { return }
        2 { throw "no password was entered." }
        default { throw "Windows did not accept it." }
    }
}

$passwordXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Evencopy" Width="460" SizeToContent="Height" ResizeMode="NoResize" Topmost="True"
        Background="#1B1C1F" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
    <Window.Resources>
        __SHARED__
    </Window.Resources>
    <StackPanel Margin="24,20,24,20">
        <TextBlock Text="Windows password" FontSize="19" FontWeight="SemiBold" Foreground="#F2F3F5"/>
        <TextBlock x:Name="PwText" FontSize="13" Foreground="#C9CCD1" TextWrapping="Wrap" Margin="0,8,0,12"/>
        <PasswordBox x:Name="PwBox" Background="#26282C" Foreground="#F2F3F5" CaretBrush="#F2F3F5" BorderBrush="#44474E"
                     BorderThickness="1" Padding="8,7" FontSize="14"/>
        <TextBlock Text="Use the real password, a PIN does not work. Windows keeps it with the scheduled task. Evencopy does not store it."
                   FontSize="11.5" Foreground="#8B8F98" TextWrapping="Wrap" Margin="0,8,0,0"/>
        <TextBlock x:Name="PwError" FontSize="13" Foreground="#F47067" TextWrapping="Wrap" Margin="0,10,0,0"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
            <Button x:Name="PwCancel" Style="{StaticResource Btn}" Content="Cancel" IsCancel="True"/>
            <Button x:Name="PwOk" Style="{StaticResource BtnPrimary}" Content="Turn on" IsDefault="True" Margin="8,0,0,0"/>
        </StackPanel>
    </StackPanel>
</Window>
'@

# Ask for the Windows password and register the signed-out task with it. True when it was registered
function Show-PasswordDialog {
    param($schedule, [string]$user)
    $dlg = [Windows.Markup.XamlReader]::Parse((Convert-Theme $passwordXaml).Replace('__SHARED__', $sharedStyles))
    $script:pw = @{ Window = $dlg; Box = $dlg.FindName('PwBox'); Error = $dlg.FindName('PwError'); Schedule = $schedule; User = $user; Done = $false }
    $dlg.FindName('PwText').Text = "To run backups while nobody is signed in, Windows needs the password for $user."
    $dlg.Add_SourceInitialized({
        try {
            if (-not $script:isLight) { [SBNative]::DarkTitle((New-Object System.Windows.Interop.WindowInteropHelper $script:pw.Window).Handle) }
        } catch {}
    })
    $dlg.Add_ContentRendered({ [void]$script:pw.Window.Activate(); [void]$script:pw.Box.Focus() })
    $dlg.FindName('PwOk').Add_Click({
        $p = $script:pw
        if (-not $p.Box.Password) { $p.Error.Text = "Enter the password."; return }
        try {
            Set-BackupSchedule $p.Schedule $p.User $p.Box.Password
            $p.Done = $true
            $p.Window.Close()
        } catch {
            if ($_.Exception.HResult -eq -2147023570 -or $_.Exception.Message -match 'password|0x8007052E') {
                $p.Error.Text = "That password was not accepted. Try again."
            } else {
                $p.Error.Text = "Windows refused the task: " + $_.Exception.Message
            }
            $p.Box.Clear()
            [void]$p.Box.Focus()
        }
    })
    [void]$dlg.ShowDialog()
    $script:pw.Box.Clear()
    return $script:pw.Done
}

# Admin helper: "/schedule <frequency> <HH:mm> <day> <0|1> <user>". Returns the exit code
function Invoke-ScheduleHelper {
    param([string[]]$helperArgs)
    try {
        $schedule = @{ Frequency = $helperArgs[1]; Time = $helperArgs[2]; Day = $helperArgs[3]; SignedOut = ($helperArgs[4] -eq '1') }
        $user = $helperArgs[5]
        if ($schedule.Frequency -notin @('Manual', 'Hourly', 'Daily', 'Weekly') -or -not $user) { return 1 }
        if ($schedule.SignedOut -and $schedule.Frequency -ne 'Manual') {
            if (-not (Show-PasswordDialog $schedule $user)) { return 2 }
            Grant-TaskAccess $user 'FRFX'
        } else {
            Set-BackupSchedule $schedule $user
            if ($schedule.Frequency -ne 'Manual') { Grant-TaskAccess $user 'FA' }
        }
        return 0
    } catch {
        [void][System.Windows.MessageBox]::Show("Windows refused the schedule: " + $_.Exception.Message, "Evencopy", 'OK', 'Warning')
        return 1
    }
}

# Friendly day wording for a timestamp: Today, Yesterday or a date
function Format-When {
    param([datetime]$when)
    $time = $when.ToString('h:mm tt')
    $days = ($when.Date - (Get-Date).Date).Days
    if ($days -eq 0) { return "today $time" }
    if ($days -eq -1) { return "yesterday $time" }
    if ($days -eq 1) { return "tomorrow $time" }
    return $when.ToString('MMM d') + ", $time"
}

# Describe the most recent run from the top block of the log file
function Get-LastBackupText {
    param([string]$logFile)
    if (-not $logFile -or -not (Test-Path -LiteralPath $logFile)) { return "Last backup: none yet" }
    $block = @()
    foreach ($line in (Get-Content -LiteralPath $logFile -TotalCount 80)) {
        $block += $line
        if ($line -like 'Backup Ended:*') { break }
    }
    $ended = $block | Where-Object { $_ -like 'Backup Ended:*' } | Select-Object -First 1
    if (-not $ended) { return "Last backup: none yet" }
    [datetime]$when = [datetime]::MinValue
    if (-not [datetime]::TryParse(($ended -replace '^Backup Ended:\s*', ''), [ref]$when)) { return "Last backup: unknown" }

    $text = ($block -join "`n")
    $result = 'OK'
    if ($text -match 'CANCELLED') { $result = 'cancelled' }
    elseif ($text -match 'ERR\(\d+\)' -or $text -notmatch "Errors:\s*`n\s*None") { $result = 'with errors' }
    return "Last backup: " + (Format-When $when) + ", $result"
}

# Describe when the next scheduled run happens, from the real task
function Get-NextBackupText {
    param($schedule)
    $task = Get-BackupTask
    if (-not $task) {
        if ($schedule -and $schedule.Frequency -ne 'Manual') {
            return "Schedule is not active on this PC. Open Settings and click Save to turn it on."
        }
        return "Next backup: On Demand"
    }
    $info = $task | Get-ScheduledTaskInfo
    if ($info.NextRunTime) { return "Next backup: " + (Format-When $info.NextRunTime) }
    return "Next backup: scheduled"
}

# -----------------------------------------
# Engine helpers
# -----------------------------------------

# Format a byte count as a short human readable string
function Format-Bytes {
    param([double]$bytes)
    if ($bytes -ge 1TB) { return ('{0:N2} TB' -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N0} KB' -f ($bytes / 1KB)) }
    return ('{0:N0} B' -f $bytes)
}

# Pull Copied / Skipped / Extras file counts from a Robocopy summary
function Get-RoboStats {
    param([string]$robocopyText)
    $stats = @{ Copied = "0"; Skipped = "0"; Extras = "0"; Total = "0"; TotalBytes = [long]0; CopiedBytes = [long]0 }
    $m = [regex]::Match($robocopyText, 'Files\s*:\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)')
    if ($m.Success) {
        $stats.Total   = $m.Groups[1].Value
        $stats.Copied  = $m.Groups[2].Value
        $stats.Skipped = $m.Groups[3].Value
        $stats.Extras  = $m.Groups[6].Value
    }
    # Sizes: total considered and actually copied, exact because the run uses /BYTES
    $b = [regex]::Match($robocopyText, 'Bytes\s*:\s*(\d+)\s+(\d+)')
    if ($b.Success) {
        $stats.TotalBytes  = [long]$b.Groups[1].Value
        $stats.CopiedBytes = [long]$b.Groups[2].Value
    }
    return $stats
}

# True when a source is a whole drive such as D: or D:\
function Test-DriveRoot {
    param([string]$src)
    return ($src.Trim() -match '^[A-Za-z]:\\?$')
}

# Robocopy source path and extra options for a source folder
# A whole drive always skips the two Windows system folders that live only at a drive's top level
function Get-SourceArgs {
    param([string]$src)
    if (-not (Test-DriveRoot $src)) { return @{ Path = $src; Extra = @() } }
    $root = $src.Substring(0, 2) + '\'
    return @{ Path = $root; Extra = @('/XD', ($root + 'System Volume Information'), ($root + '$Recycle.Bin')) }
}

# Destination subfolder name for a source: its last folder name
function Get-DestName {
    param([string]$src)
    # A whole drive has no folder name, so it is stored under its letter: D:\ -> D
    if (Test-DriveRoot $src) { return $src.Substring(0, 1).ToUpper() }
    $name = Split-Path $src -Leaf
    if (-not $name) { $name = ($src -replace '^\\\\[^\\]+\\', '') }
    return $name
}

# Join arguments into one command line, quoting the ones with spaces
function Join-Args {
    param([string[]]$list)
    $parts = foreach ($a in $list) {
        if ($a.Contains('"')) { $a }
        elseif ($a -match '\s') {
            if ($a.EndsWith('\')) { $a += '\' }
            '"' + $a + '"'
        }
        else { $a }
    }
    return ($parts -join ' ')
}

# Start a hidden Robocopy process
function Start-Robo {
    param([string[]]$argList)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'robocopy.exe'
    $psi.Arguments = (Join-Args $argList)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($psi)
}

# Build the Robocopy option sets for the scan and copy passes
function Get-RoboArgs {
    param($cfg)
    # Always an exact copy: every subfolder, and files gone from the source are removed from the backup
    $a = @('/MIR')
    if ($cfg.Retries -ge 0) { $a += "/R:$($cfg.Retries)" }
    if ($cfg.Wait -ge 0) { $a += "/W:$($cfg.Wait)" }
    if ($cfg.FatTime) { $a += '/FFT' }
    if ($cfg.Restartable) { $a += '/Z' }
    if ($cfg.ExcludeDirs.Count -gt 0) { $a += '/XD'; $a += $cfg.ExcludeDirs }
    if ($cfg.XJ) { $a += '/XJ' }
    if ($cfg.ExcludeFiles.Count -gt 0) { $a += '/XF'; $a += $cfg.ExcludeFiles }
    if ($cfg.XS) { $a += '/XA:S' }
    $a += '/BYTES'
    $a += '/NP'

    # Scan pass: list-only, no file listing, no /MT (unreliable with /L)
    $scan = $a + @('/L', '/NJH', '/NFL', '/NDL')

    $copy = $a
    if ($cfg.Threads -gt 1) { $copy += "/MT:$($cfg.Threads)" }

    # desktop.ini pass, respects junction and folder excludes
    $ini = @('desktop.ini', '/S', '/XJ', "/R:$($cfg.Retries)", "/W:$($cfg.Wait)", "/MT:$($cfg.Threads)", '/NJH', '/NJS', '/NFL', '/NDL', '/NP')
    if ($cfg.ExcludeDirs.Count -gt 0) { $ini += '/XD'; $ini += $cfg.ExcludeDirs }

    return @{ Scan = $scan; Copy = $copy; Ini = $ini }
}

# -----------------------------------------
# Window
# -----------------------------------------

# Logo: the app icon and the name (Montserrat Bold, SIL Open Font License) as shapes, so no font is needed
# The name box is as tall as the capital E, which centers it on the icon. The p and y hang below it
$logoIcon = @'
<Canvas Width="1024" Height="1024">
    <Rectangle Canvas.Left="40" Canvas.Top="40" Width="944" Height="944" RadiusX="225" RadiusY="225">
        <Rectangle.Fill>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#2DD4BF" Offset="0"/>
                <GradientStop Color="#0D7490" Offset="1"/>
            </LinearGradientBrush>
        </Rectangle.Fill>
    </Rectangle>
    <Path Data="M 512,495 L 775,660 L 512,825 L 249,660 Z" Fill="White" Stroke="White" StrokeThickness="56" StrokeLineJoin="Round" Opacity="0.37"/>
    <Path Data="M 512,355 L 775,520 L 512,685 L 249,520 Z" Fill="White" Stroke="White" StrokeThickness="56" StrokeLineJoin="Round" Opacity="0.65"/>
    <Path Data="M 512,215 L 775,380 L 512,545 L 249,380 Z" Fill="White" Stroke="White" StrokeThickness="56" StrokeLineJoin="Round" Opacity="1"/>
</Canvas>
'@
$logoName = @'
<Canvas Width="501.4" Height="70">
    <Path Fill="#F2F3F5" Data="F1M0,0L52.9,0 52.9,13 16.1,13 16.1,28.2 48.6,28.2 48.6,40.8 16.1,40.8 16.1,57 54.2,57 54.2,70 0,70 0,0z M57.5,16.2L73.6,16.2 88.5,52.8 103.9,16.2 118.9,16.2 96.2,70 80.1,70 57.5,16.2z M148.6,27.2C141.5,27.2,136.4,31.5,135.3,38.4L161.8,38.4C160.7,31.6,155.6,27.2,148.6,27.2z M148.5,15.4C164.3,15.4 176.5,26 176.5,43.3 176.5,44.5 176.3,46.2 176.2,47.5L135.5,47.5C137,54.2 142.7,58.3 150.9,58.3 156.6,58.3 160.7,56.6 164.4,53.1L172.7,62.1C167.7,67.8 160.2,70.8 150.5,70.8 131.9,70.8 119.8,59.1 119.8,43.1 119.8,27 132.1,15.4 148.5,15.4z M219.6,15.4C232.3,15.4,241.9,22.8,241.9,39.2L241.9,70 226.3,70 226.3,41.6C226.3,32.9 222.3,28.9 215.4,28.9 207.9,28.9 202.5,33.5 202.5,43.4L202.5,70 186.9,70 186.9,16.2 201.8,16.2 201.8,22.5C206,17.9,212.3,15.4,219.6,15.4z M282.6,15.4C293.9,15.4,302.8,20.3,306.7,29.1L294.6,35.6C291.7,30.5 287.4,28.2 282.5,28.2 274.6,28.2 268.4,33.7 268.4,43.1 268.4,52.5 274.6,58 282.5,58 287.4,58 291.7,55.8 294.6,50.6L306.7,57.2C302.8,65.8 293.9,70.8 282.6,70.8 265.1,70.8 252.6,59.3 252.6,43.1 252.6,26.9 265.1,15.4 282.6,15.4z M340.6,28.2C332.8,28.2 326.8,33.8 326.8,43.1 326.8,52.4 332.8,58 340.6,58 348.4,58 354.3,52.4 354.3,43.1 354.3,33.8 348.4,28.2 340.6,28.2z M340.6,15.4C357.7,15.4 370.1,26.9 370.1,43.1 370.1,59.3 357.7,70.8 340.6,70.8 323.5,70.8 311,59.3 311,43.1 311,26.9 323.5,15.4 340.6,15.4z M409.6,28.2C401.8,28.2 395.9,33.8 395.9,43.1 395.9,52.4 401.8,58 409.6,58 417.4,58 423.3,52.4 423.3,43.1 423.3,33.8 417.4,28.2 409.6,28.2z M412.3,15.4C427.4,15.4 439.1,26.2 439.1,43.1 439.1,60 427.4,70.8 412.3,70.8 405.6,70.8 400.1,68.7 396.1,64.3L396.1,89.4 380.5,89.4 380.5,16.2 395.4,16.2 395.4,22.4C399.3,17.7,405.1,15.4,412.3,15.4z M440,16.2L456.1,16.2 471.2,52.7 486.4,16.2 501.4,16.2 477.1,73.3C471.9,86.3 464.5,90.2 454.8,90.2 449.3,90.2 443.3,88.4 439.8,85.3L445.5,74.2C447.9,76.3 451.2,77.6 454.3,77.6 458.6,77.6 461,75.7 463.1,70.9L463.3,70.4 440,16.2z"/>
</Canvas>
'@

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Evencopy" Width="800" Height="640" MinWidth="640" MinHeight="500"
        Background="#1B1C1F" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
    <Window.Resources>
        <Style x:Key="Btn" TargetType="Button">
            <Setter Property="Foreground" Value="#E6E7EA"/>
            <Setter Property="Background" Value="#2E3035"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Padding" Value="18,9"/>
            <Setter Property="MinWidth" Value="96"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="B" Background="{TemplateBinding Background}" CornerRadius="7" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="B" Property="Opacity" Value="0.85"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="B" Property="Opacity" Value="0.7"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="B" Property="Opacity" Value="0.35"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="BtnPrimary" TargetType="Button" BasedOn="{StaticResource Btn}">
            <Setter Property="Background" Value="#3B82F6"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
        </Style>
        <Style TargetType="ComboBox">
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton Focusable="False" ClickMode="Press" Cursor="Hand"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="#26282C" BorderBrush="#44474E" BorderThickness="1">
                                            <Path HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,11,0"
                                                  Data="M 0 0 L 4 4 L 8 0" Stroke="#8B8F98" StrokeThickness="1.5"/>
                                        </Border>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}"
                                              Margin="10,7,30,7" VerticalAlignment="Center" HorizontalAlignment="Left"/>
                            <Popup x:Name="PART_Popup" Placement="Bottom" AllowsTransparency="True" Focusable="False"
                                   IsOpen="{Binding IsDropDownOpen, RelativeSource={RelativeSource TemplatedParent}}">
                                <Border Background="#26282C" BorderBrush="#44474E" BorderThickness="1" Margin="0,2,0,0"
                                        MinWidth="{TemplateBinding ActualWidth}">
                                    <ScrollViewer MaxHeight="280" VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBoxItem">
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBoxItem">
                        <Border x:Name="Bd" Background="Transparent" Padding="10,7">
                            <ContentPresenter/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsHighlighted" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#34363C"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ProgressBar">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ProgressBar">
                        <Grid>
                            <Border x:Name="PART_Track" Background="#34363C" CornerRadius="5"/>
                            <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" CornerRadius="5" HorizontalAlignment="Left"/>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="8"/>
            <Setter Property="MinWidth" Value="8"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="Transparent">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Border Background="#44474E" CornerRadius="4"/>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="Orientation" Value="Horizontal">
                    <Setter Property="Width" Value="Auto"/>
                    <Setter Property="MinWidth" Value="0"/>
                    <Setter Property="Height" Value="8"/>
                    <Setter Property="MinHeight" Value="8"/>
                    <Setter Property="Template">
                        <Setter.Value>
                            <ControlTemplate TargetType="ScrollBar">
                                <Grid Background="Transparent">
                                    <Track x:Name="PART_Track" Orientation="Horizontal">
                                        <Track.Thumb>
                                            <Thumb>
                                                <Thumb.Template>
                                                    <ControlTemplate TargetType="Thumb">
                                                        <Border Background="#44474E" CornerRadius="4"/>
                                                    </ControlTemplate>
                                                </Thumb.Template>
                                            </Thumb>
                                        </Track.Thumb>
                                    </Track>
                                </Grid>
                            </ControlTemplate>
                        </Setter.Value>
                    </Setter>
                </Trigger>
            </Style.Triggers>
        </Style>
    </Window.Resources>
    <Grid Margin="26,22,26,22">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Grid Grid.Row="0">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Top">
                <Viewbox Width="32" Height="32">
                    __LOGOICON__
                </Viewbox>
                <Viewbox Height="16.8" VerticalAlignment="Center" Margin="9,0,0,0" AutomationProperties.Name="Evencopy">
                    __LOGONAME__
                </Viewbox>
            </StackPanel>
            <StackPanel HorizontalAlignment="Right" VerticalAlignment="Top">
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,1,0,0">
                    <TextBlock x:Name="DestText" Foreground="#C9CCD1" FontSize="13" VerticalAlignment="Center"/>
                    <ComboBox x:Name="DestBox" MinWidth="200" Margin="10,0,0,0" ToolTip="Choose the drive that receives the backup"/>
                </StackPanel>
                <TextBlock x:Name="DestFree" Foreground="#8B8F98" FontSize="11.5" HorizontalAlignment="Right" Margin="0,4,0,0"/>
            </StackPanel>
        </Grid>

        <StackPanel Grid.Row="1" Margin="0,18,0,12">
            <TextBlock x:Name="StatusText" FontSize="14" Foreground="#C9CCD1" TextTrimming="CharacterEllipsis"/>
            <Grid Margin="0,4,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock x:Name="InfoText" FontSize="12" Foreground="#8B8F98" TextTrimming="CharacterEllipsis"/>
                <TextBlock Grid.Column="1" x:Name="NextText" FontSize="12" Foreground="#8B8F98" Margin="16,0,0,0"/>
            </Grid>
        </StackPanel>

        <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <StackPanel x:Name="RowsPanel" Margin="0,0,6,0"/>
        </ScrollViewer>


        <Border Grid.Row="4" Background="#26282C" CornerRadius="10" Padding="18,14,18,16" Margin="0,12,0,0">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" x:Name="PctText" FontSize="22" FontWeight="SemiBold" Foreground="#F2F3F5" Text="Ready"/>
                <TextBlock Grid.Row="0" x:Name="SpeedText" FontSize="13" Foreground="#8B8F98" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,3"/>
                <ProgressBar Grid.Row="1" x:Name="Bar" Height="10" Margin="0,10,0,10" Minimum="0" Maximum="100" Value="0" Foreground="#3B82F6"/>
                <TextBlock Grid.Row="2" x:Name="BytesText" FontSize="12.5" Foreground="#8B8F98"/>
                <TextBlock Grid.Row="2" x:Name="TimeText" FontSize="12.5" Foreground="#8B8F98" HorizontalAlignment="Right"/>
            </Grid>
        </Border>

        <Grid Grid.Row="5" Margin="0,16,0,0">
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Left">
                <Button x:Name="ConfigButton" Style="{StaticResource Btn}" Content="Settings"/>
                <Button x:Name="LogButton" Style="{StaticResource Btn}" Content="Open log" Margin="8,0,0,0"/>
                <Button x:Name="ErrorsButton" Style="{StaticResource Btn}" Content="View errors" Margin="8,0,0,0" Visibility="Collapsed"/>
            </StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="CancelButton" Style="{StaticResource Btn}" Content="Cancel" IsEnabled="False"/>
                <Button x:Name="StartButton" Style="{StaticResource BtnPrimary}" Content="Start backup" Margin="8,0,0,0"/>
            </StackPanel>
        </Grid>
    </Grid>
</Window>
'@

$rowXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Background="#26282C" CornerRadius="8" Padding="16,11" Margin="0,0,0,8">
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel VerticalAlignment="Center">
            <TextBlock x:Name="RName" Foreground="#F2F3F5" FontSize="14" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="RPath" Foreground="#8B8F98" FontSize="11.5" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
        <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="16,0,0,0">
            <TextBlock x:Name="RStatus" FontSize="13" FontWeight="SemiBold" HorizontalAlignment="Right"/>
            <TextBlock x:Name="RDetail" Foreground="#8B8F98" FontSize="11.5" Margin="0,2,0,0" HorizontalAlignment="Right" TextAlignment="Right"/>
        </StackPanel>
    </Grid>
</Border>
'@

# Follow the Windows app theme: the markup is authored dark and remapped for light mode
$script:isLight = $false
try {
    $themeKey = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop
    $script:isLight = ($themeKey.AppsUseLightTheme -eq 1)
} catch {}

$script:lightMap = @{
    '#1B1C1F' = '#F3F4F6'
    '#26282C' = '#FFFFFF'
    '#2E3035' = '#E4E6EA'
    '#E6E7EA' = '#1F2328'
    '#34363C' = '#E1E4E8'
    '#44474E' = '#C4C8CE'
    '#F2F3F5' = '#1B1C1F'
    '#6D717A' = '#8A8F98'
    '#C9CCD1' = '#3A3F47'
    '#8B8F98' = '#6B7280'
    '#2A1E20' = '#FDECEC'
    '#7A2E35' = '#F1B5B5'
    '#F47067' = '#D1343B'
    '#E0B4B0' = '#8A2A2A'
    '#F2C94C' = '#D99A00'
}

# Swap every dark palette color in a markup string for its light counterpart
function Convert-Theme {
    param([string]$markup)
    if (-not $script:isLight) { return $markup }
    return [regex]::Replace($markup, '#[0-9A-Fa-f]{6}', [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        $key = $m.Value.ToUpper()
        if ($script:lightMap.ContainsKey($key)) { $script:lightMap[$key] } else { $m.Value }
    })
}

$xaml = Convert-Theme $xaml.Replace('__LOGOICON__', $logoIcon).Replace('__LOGONAME__', $logoName)
$rowXaml = Convert-Theme $rowXaml

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in 'DestText', 'DestBox', 'DestFree', 'StatusText', 'InfoText', 'NextText', 'RowsPanel', 'ErrorsButton',
               'PctText', 'SpeedText', 'Bar', 'BytesText', 'TimeText', 'LogButton', 'ConfigButton', 'CancelButton', 'StartButton') {
    $ui[$n] = $window.FindName($n)
}

# Palette
$brushConv = New-Object Windows.Media.BrushConverter
if ($script:isLight) {
    $colors = @{
        Text   = $brushConv.ConvertFromString('#3A3F47')
        Dim    = $brushConv.ConvertFromString('#6B7280')
        Blue   = $brushConv.ConvertFromString('#2563EB')
        Cyan   = $brushConv.ConvertFromString('#0E8FA3')
        Green  = $brushConv.ConvertFromString('#1A9B5F')
        Yellow = $brushConv.ConvertFromString('#D99A00')
        Red    = $brushConv.ConvertFromString('#D1343B')
    }
} else {
    $colors = @{
        Text   = $brushConv.ConvertFromString('#C9CCD1')
        Dim    = $brushConv.ConvertFromString('#8B8F98')
        Blue   = $brushConv.ConvertFromString('#6CA8FF')
        Cyan   = $brushConv.ConvertFromString('#56C8D8')
        Green  = $brushConv.ConvertFromString('#4CC38A')
        Yellow = $brushConv.ConvertFromString('#F2C94C')
        Red    = $brushConv.ConvertFromString('#F47067')
    }
}

$script:rows = @{}
$script:run = $null
$script:lastLog = $null

# Set the status line under the header
function Set-Status {
    param([string]$text, [string]$color = 'Text')
    $ui.StatusText.Text = $text
    $ui.StatusText.Foreground = $colors[$color]
}

# Update one folder row
function Set-Row {
    param([string]$src, [string]$status, [string]$color, [string]$detail = '')
    $row = $script:rows[$src]
    if (-not $row) { return }
    $row.Status.Text = $status
    $row.Status.Foreground = $colors[$color]
    $row.Detail.Text = $detail
}

# Rebuild the folder list from the configured sources
function Reset-Rows {
    param($cfg)
    $ui.RowsPanel.Children.Clear()
    $script:rows = @{}
    foreach ($src in $cfg.Sources) {
        if ($script:rows.ContainsKey($src)) { continue }
        $el = [Windows.Markup.XamlReader]::Parse($rowXaml)
        $el.FindName('RName').Text = (Get-DestName $src)
        $el.FindName('RPath').Text = $src
        $script:rows[$src] = @{ Status = $el.FindName('RStatus'); Detail = $el.FindName('RDetail') }
        [void]$ui.RowsPanel.Children.Add($el)
        Set-Row $src 'Ready' 'Dim'
    }
}

# Show the destination and its free space in the header
function Update-Dest {
    param($cfg)
    $ui.DestFree.Text = ''
    $ui.DestFree.Foreground = $colors.Dim
    # Filling the list must not look like the user picking a drive
    $script:destLoading = $true
    try {
        $ui.DestBox.Items.Clear()
        $state = Get-DestState $cfg
        if ($state.State -eq 'nonletter') {
            # Network or relative destination: nothing to pick from, show it as text
            $ui.DestBox.Visibility = 'Collapsed'
            $ui.DestText.Text = "Backing up to " + $cfg.DestRoot
            return
        }
        $ui.DestBox.Visibility = 'Visible'
        $ui.DestText.Text = "Backing up to"
        $current = $state.Letter

        # One entry per connected drive, plus the configured one when it is not connected
        # Get-BackupDrives already returns an array. Wrapping it in @() again would merge all drives into one entry
        $drives = Get-BackupDrives
        if ($current -and -not ($drives | Where-Object { $_.Letter -eq $current })) {
            $label = 'not connected'
            try {
                $di = New-Object System.IO.DriveInfo $current
                if ($di.IsReady) { $label = $(if ($di.VolumeLabel) { $di.VolumeLabel } else { 'Local Disk' }) }
            } catch {}
            $drives = @(@{ Letter = $current; Label = $label }) + $drives
        }
        if ($state.State -in @('none', 'wrong')) {
            # Shown in the closed box only, it is not an entry in the list
            $hint = New-Object Windows.Controls.ComboBoxItem
            $hint.Content = $(if ($drives.Count -gt 0) { 'Choose a drive' } else { 'No drive connected' })
            $hint.Visibility = 'Collapsed'
            [void]$ui.DestBox.Items.Add($hint)
            $ui.DestBox.SelectedItem = $hint
        }
        foreach ($d in $drives) {
            $item = New-Object Windows.Controls.ComboBoxItem
            $item.Content = $d.Letter + ":   " + $(if ($d.Label) { $d.Label } else { 'Local Disk' })
            $item.Tag = $d.Letter
            [void]$ui.DestBox.Items.Add($item)
            # With a wrong drive on the letter nothing is preselected, so picking that same drive still registers
            if ($d.Letter -eq $current -and $state.State -ne 'wrong') { $ui.DestBox.SelectedItem = $item }
        }

        if ($state.State -eq 'none') {
            $ui.DestFree.Text = $(if ($drives.Count -gt 0) { "No backup drive chosen yet" } else { "Connect a backup drive" })
            $ui.DestFree.Foreground = $colors.Red
        } elseif ($state.State -eq 'wrong') {
            $ui.DestFree.Text = "$($current): is not your backup drive. Choose the right one."
            $ui.DestFree.Foreground = $colors.Red
        } elseif ($state.State -eq 'missing') {
            $ui.DestFree.Text = "Drive not connected"
            $ui.DestFree.Foreground = $colors.Red
        } else {
            $drive = New-Object System.IO.DriveInfo $current
            if ($drive.IsReady) {
                # The list shows drives only, so a destination folder is named here
                $folder = ([string]$cfg.DestRoot).TrimEnd('\')
                $lead = $(if ($folder.Length -gt 2) { "Saving in $folder, " } else { "Drive connected, " })
                $ui.DestFree.Text = $lead + (Format-Bytes $drive.AvailableFreeSpace) + " free of " + (Format-Bytes $drive.TotalSize)
                $ui.DestFree.Foreground = $colors.Green
            }
        }
    } catch {
    } finally {
        $script:destLoading = $false
    }
}

# Refresh the "Last backup / Next backup" line under the status
function Update-Info {
    if ($script:autoMode) { return }
    try {
        $cfg = Get-Config -Raw
        $log = ([string]$cfg.LogFile) -ireplace '%USERPROFILE%', $env:USERPROFILE.Replace('$', '$$')
        $ui.InfoText.Text = Get-LastBackupText $log
        $ui.NextText.Text = Get-NextBackupText $cfg.Schedule
    } catch {
        $ui.InfoText.Text = ''
        $ui.NextText.Text = ''
    }
}

# Reset the progress card to its idle look
function Reset-Progress {
    param([string]$label = 'Ready')
    $ui.PctText.Text = $label
    $ui.SpeedText.Text = ''
    $ui.BytesText.Text = ''
    $ui.TimeText.Text = ''
    $ui.Bar.Value = 0
    $ui.Bar.Foreground = $colors.Blue
}

# Redraw the progress card for the copy pass
function Update-Progress {
    param([long]$done)
    $r = $script:run
    $elapsed = $r.Watch.Elapsed
    $ui.TimeText.Text = 'Elapsed ' + ('{0:hh\:mm\:ss}' -f $elapsed)
    if ($r.Total -le 0) {
        $ui.PctText.Text = 'Checking'
        $ui.BytesText.Text = 'Nothing to copy'
        return
    }
    if ($done -gt $r.Total) { $done = $r.Total }
    $pct = [math]::Floor($done * 100.0 / $r.Total)
    $ui.Bar.Value = ($done * 100.0 / $r.Total)
    $ui.PctText.Text = "$pct%"
    $ui.BytesText.Text = (Format-Bytes $done) + " of " + (Format-Bytes $r.Total)

    # Speed over the last few seconds
    $now = $elapsed.TotalSeconds
    $r.Samples.Enqueue(@($now, $done))
    while ($r.Samples.Count -gt 2 -and ($now - $r.Samples.Peek()[0]) -gt 3) { [void]$r.Samples.Dequeue() }
    $first = $r.Samples.Peek()
    $span = $now - $first[0]
    if ($span -gt 0.5) {
        $ui.SpeedText.Text = (Format-Bytes (($done - $first[1]) / $span)) + "/s"
    }

    # ETA from the overall average
    if ($done -gt 0 -and $done -lt $r.Total) {
        $etaSec = $elapsed.TotalSeconds * ($r.Total - $done) / $done
        $ui.TimeText.Text += '   ETA ' + ('{0:hh\:mm\:ss}' -f [timespan]::FromSeconds($etaSec))
    }
}

# Enable or disable buttons for a running backup
function Set-Running {
    param([bool]$running)
    $ui.StartButton.IsEnabled = (-not $running)
    $ui.CancelButton.IsEnabled = $running
    $ui.ConfigButton.IsEnabled = (-not $running)
    $ui.DestBox.IsEnabled = (-not $running)
}

# Read and delete the Robocopy output file of the step that just finished
function Read-RoboOutput {
    $r = $script:run
    $lines = @()
    if (Test-Path -LiteralPath $r.OutFile) {
        $lines = @(Get-Content -LiteralPath $r.OutFile)
        Remove-Item -LiteralPath $r.OutFile -Force -ErrorAction SilentlyContinue
    }
    return , $lines
}

# Write the run summary to the top of the log file
function Write-RunLog {
    param([string]$note = '')
    $r = $script:run
    $end = Get-Date
    $duration = [timespan]::FromSeconds([math]::Floor(($end - $r.StartTime).TotalSeconds))

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("======================================")
    $lines.Add("Backup Started: " + $r.StartTime.ToString("MMMM d, yyyy hh:mm:ss tt"))
    $lines.Add("--------------------------------------")
    foreach ($l in $r.Summary) { $lines.Add($l) }
    if ($note) { $lines.Add($note) }
    $lines.Add("Duration: " + $duration.ToString())
    $lines.Add("--------------------------------------")
    $lines.Add("Errors:")
    if ($r.Errors.Count -eq 0) {
        $lines.Add("None")
    } else {
        $shown = [math]::Min(50, $r.Errors.Count)
        for ($i = 0; $i -lt $shown; $i++) { $lines.Add($r.Errors[$i]) }
        if ($r.Errors.Count -gt 50) { $lines.Add("... and " + ($r.Errors.Count - 50) + " more") }
    }
    $lines.Add("--------------------------------------")
    $lines.Add("Backup Ended: " + $end.ToString("MMMM d, yyyy hh:mm:ss tt"))
    $lines.Add("======================================")
    $lines.Add("")

    $logFile = $r.Cfg.LogFile
    $existing = if (Test-Path -LiteralPath $logFile) { Get-Content -LiteralPath $logFile -Raw } else { "" }
    Set-Content -LiteralPath $logFile -Value ((($lines -join "`r`n") + "`r`n") + $existing)
}

# Release everything a run holds: process, temp file, lock, timer
function Clear-Run {
    $r = $script:run
    if (-not $r) { return }
    $timer.Stop()
    if ($r.Proc -and -not $r.Proc.HasExited) {
        try { $r.Proc.Kill(); [void]$r.Proc.WaitForExit(5000) } catch {}
    }
    if (Test-Path -LiteralPath $r.OutFile) { Remove-Item -LiteralPath $r.OutFile -Force -ErrorAction SilentlyContinue }
    if ($r.LockFile -and (Test-Path -LiteralPath $r.LockFile)) { Remove-Item -LiteralPath $r.LockFile -Force -ErrorAction SilentlyContinue }
    $script:lastLog = $r.Cfg.LogFile
    $script:run = $null
    Set-Running $false
    # A scheduled run ends its message loop once the run is over
    if ($script:autoLoop) {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvokeShutdown([System.Windows.Threading.DispatcherPriority]::Background)
    }
}

# Keep the failed-item list of the last run and offer the View errors button for it
function Show-Errors {
    param($errors)
    $script:lastErrors = @($errors)
    if ($script:lastErrors.Count -eq 0) { $ui.ErrorsButton.Visibility = 'Collapsed'; return }
    $ui.ErrorsButton.Content = "View errors (" + ('{0:N0}' -f $script:lastErrors.Count) + ")"
    $ui.ErrorsButton.Visibility = 'Visible'
}

# Plain-language reason for a Robocopy error code
function Get-ErrorReason {
    param([string]$code)
    switch ($code) {
        '5'  { return 'Windows denied access' }
        '32' { return 'in use by another program' }
        '33' { return 'in use by another program' }
        '2'  { return 'disappeared during the backup' }
        '3'  { return 'disappeared during the backup' }
        default { return "error $code" }
    }
}

$errorsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Backup errors" Width="860" Height="540" MinWidth="520" MinHeight="320"
        Background="#1B1C1F" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        FontFamily="Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
    <Window.Resources>
        __SHARED__
    </Window.Resources>
    <Grid Margin="24,20,24,20">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" x:Name="ErrTitle" FontSize="19" FontWeight="SemiBold" Foreground="#F2F3F5"/>
        <TextBlock Grid.Row="1" x:Name="ErrSummary" FontSize="12.5" Foreground="#8B8F98" TextWrapping="Wrap" Margin="0,6,0,14"/>
        <TextBox Grid.Row="2" x:Name="ErrList" IsReadOnly="True" Background="#26282C" Foreground="#C9CCD1" BorderBrush="#44474E"
                 BorderThickness="1" Padding="10,8" FontFamily="Consolas" FontSize="12" TextWrapping="NoWrap"
                 VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
        <Grid Grid.Row="3" Margin="0,16,0,0">
            <TextBlock x:Name="ErrCopied" FontSize="12.5" Foreground="#8B8F98" VerticalAlignment="Center"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="ErrCopy" Style="{StaticResource Btn}" Content="Copy list"/>
                <Button x:Name="ErrClose" Style="{StaticResource BtnPrimary}" Content="Close" Margin="8,0,0,0"/>
            </StackPanel>
        </Grid>
    </Grid>
</Window>
'@

# Open the errors of the last run in their own window
function Show-ErrorsDialog {
    $errors = @($script:lastErrors)
    if ($errors.Count -eq 0) { return }
    $markup = (Convert-Theme $errorsXaml).Replace('__SHARED__', $sharedStyles)
    $dlg = [Windows.Markup.XamlReader]::Parse($markup)
    $script:errDlg = @{ Window = $dlg; List = $dlg.FindName('ErrList'); Copied = $dlg.FindName('ErrCopied') }
    if ($window.IsVisible) { $dlg.Owner = $window }

    $n = $errors.Count
    $dlg.FindName('ErrTitle').Text = $(if ($n -eq 1) { '1 item could not be copied' } else { ('{0:N0}' -f $n) + ' items could not be copied' })

    # Count by reason, most common first
    $reasons = $errors | ForEach-Object { if ($_ -match 'ERROR (\d+) \(0x') { Get-ErrorReason $Matches[1] } else { 'other' } } |
        Group-Object | Sort-Object Count -Descending | ForEach-Object { ('{0:N0}' -f $_.Count) + ' ' + $_.Name }
    $dlg.FindName('ErrSummary').Text = "Everything else was backed up. Reasons: " + ($reasons -join ', ') +
        ". Folders Windows denies access to are protected system folders; add them under Excluded folders in Settings to stop seeing them."
    $script:errDlg.List.Text = ($errors -join "`r`n")

    $dlg.Add_SourceInitialized({
        try {
            if (-not $script:isLight) {
                [SBNative]::DarkTitle((New-Object System.Windows.Interop.WindowInteropHelper $script:errDlg.Window).Handle)
            }
        } catch {}
    })
    $dlg.FindName('ErrCopy').Add_Click({
        try {
            [System.Windows.Clipboard]::SetText($script:errDlg.List.Text)
            $script:errDlg.Copied.Text = 'Copied to the clipboard.'
        } catch { $script:errDlg.Copied.Text = 'Could not copy.' }
    })
    $dlg.FindName('ErrClose').Add_Click({ $script:errDlg.Window.Close() })
    [void]$dlg.ShowDialog()
}

# Start scanning the next source that exists, or move on to the copy pass
function Start-NextScan {
    $r = $script:run
    while ($true) {
        $r.Index++
        if ($r.Index -ge $r.Cfg.Sources.Count) {
            # Scan finished: begin the copy pass
            $r.Phase = 'Copy'
            $r.Index = -1
            $r.Watch = [System.Diagnostics.Stopwatch]::StartNew()
            $ui.Bar.Foreground = $colors.Blue
            $ui.Bar.Value = 0
            Update-Progress 0
            Start-NextCopy
            return
        }
        $src = $r.Cfg.Sources[$r.Index]
        if (-not (Test-Path -LiteralPath $src)) {
            Set-Row $src 'Not found' 'Red'
            continue
        }
        Set-Row $src 'Scanning' 'Blue'
        Set-Status "Scanning $src"
        $dest = Join-Path $r.Cfg.DestRoot (Get-DestName $src)
        $sa = Get-SourceArgs $src
        $r.Proc = Start-Robo (@($sa.Path, $dest) + $r.Args.Scan + $sa.Extra + ('/UNILOG:"' + $r.OutFile + '"'))
        return
    }
}

# Start copying the next source, or finish the run
function Start-NextCopy {
    $r = $script:run
    while ($true) {
        $r.Index++
        if ($r.Index -ge $r.Cfg.Sources.Count) { Complete-Run; return }
        $src = $r.Cfg.Sources[$r.Index]
        $name = Get-DestName $src
        if (-not $r.ToCopy.ContainsKey($src)) {
            $r.Summary.Add("$name SKIP")
            continue
        }
        $dest = Join-Path $r.Cfg.DestRoot $name
        if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
        $bytes = $r.ToCopy[$src]
        if ($bytes -gt 0) {
            Set-Row $src 'Copying' 'Blue' ((Format-Bytes $bytes) + " to copy")
        } else {
            Set-Row $src 'Checking' 'Blue'
        }
        Set-Status "Backing up $src"
        $r.Phase = 'Copy'
        $sa = Get-SourceArgs $src
        $r.Proc = Start-Robo (@($sa.Path, $dest) + $r.Args.Copy + $sa.Extra + ('/UNILOG:"' + $r.OutFile + '"'))
        return
    }
}

# A folder finished copying: record stats, errors and its final status
function Complete-Folder {
    $r = $script:run
    $src = $r.Cfg.Sources[$r.Index]
    $name = Get-DestName $src
    $exit = $r.Exit
    $stats = Get-RoboStats -robocopyText ($r.Result -join "`n")

    # Copying a whole drive makes Robocopy mark the backup folder hidden and system, like the drive root itself
    if (Test-DriveRoot $src) {
        try {
            $destDir = New-Object System.IO.DirectoryInfo (Join-Path $r.Cfg.DestRoot $name)
            if ($destDir.Exists) {
                $destDir.Attributes = $destDir.Attributes -band (-bnot ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System))
            }
        } catch {}
    }

    # Failed-file lines, timestamps stripped, retries deduped
    $errLines = $r.Result |
        Where-Object { $_ -match 'ERROR \d+ \(0x' } |
        ForEach-Object { ($_ -replace '^\s*\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\s*', '').Trim() } |
        Select-Object -Unique
    foreach ($e in $errLines) { $r.Errors.Add("$name : $e") }

    $line = "$name Copied=" + $stats.Copied + " Skipped=" + $stats.Skipped + " Extras=" + $stats.Extras +
        " CopiedSize=" + (Format-Bytes $stats.CopiedBytes) + " TotalSize=" + (Format-Bytes $stats.TotalBytes)
    if ($exit -gt 3) { $line += " ERR(" + $exit + ")" }
    $r.Summary.Add($line)
    if ($exit -gt $r.WorstExit) { $r.WorstExit = $exit }

    # Run totals for the summary card
    $r.CopiedBytes += $stats.CopiedBytes
    $r.CopiedFiles += [long]$stats.Copied
    $r.HeldBytes   += $stats.TotalBytes
    $r.HeldFiles   += [long]$stats.Total

    # Row detail: what this run copied, then the size of the folder as backed up
    $fileWord = { param([long]$n) ('{0:N0}' -f $n) + $(if ($n -eq 1) { ' file' } else { ' files' }) }
    if ([long]$stats.Copied -gt 0) {
        $line1 = (Format-Bytes $stats.CopiedBytes) + " copied in " + (& $fileWord ([long]$stats.Copied))
    } else {
        $line1 = "Nothing to copy"
    }
    if ([long]$stats.Extras -gt 0) { $line1 += ", " + ('{0:N0}' -f [long]$stats.Extras) + " removed" }
    $line2 = "Folder total: " + (Format-Bytes $stats.TotalBytes) + " in " + (& $fileWord ([long]$stats.Total))
    # The Robocopy code is only worth showing when something went wrong
    if ($exit -gt 3) { $line2 += "  (code $exit)" }
    $detail = $line1 + "`n" + $line2
    $errCount = @($errLines).Count
    $errWord = $(if ($errCount -eq 1) { '1 error' } else { "$errCount errors" })
    if ($exit -eq 0) { Set-Row $src 'In sync' 'Cyan' $detail }
    elseif ($exit -ge 16) { Set-Row $src 'Failed' 'Red' $detail }
    elseif ($exit -ge 8) {
        # Some files could not be copied, the rest of the folder is fine
        if ([int]$stats.Copied -gt 0) { Set-Row $src "Copied, $errWord" 'Yellow' $detail }
        elseif ($errCount -gt 0) { Set-Row $src $errWord 'Yellow' $detail }
        else { Set-Row $src 'Some files failed' 'Yellow' $detail }
    }
    elseif ($exit -ge 4) { Set-Row $src 'Mismatches' 'Yellow' $detail }
    else { Set-Row $src 'Copied' 'Green' $detail }

    Start-NextCopy
}

# All folders done: write the log and show the outcome
function Complete-Run {
    $r = $script:run
    Write-RunLog
    $elapsed = '{0:hh\:mm\:ss}' -f $r.Watch.Elapsed
    $ui.Bar.Value = 100
    $ui.SpeedText.Text = ''
    $ui.TimeText.Text = "Took $elapsed"
    # Totals for the whole run: what was copied, and what the backup now holds
    if ($r.CopiedFiles -gt 0) {
        $copiedLine = (Format-Bytes $r.CopiedBytes) + " copied in " + ('{0:N0}' -f $r.CopiedFiles) + $(if ($r.CopiedFiles -eq 1) { ' file' } else { ' files' })
    } else {
        $copiedLine = "Nothing needed copying"
    }
    $ui.BytesText.Text = $copiedLine + "`n" + "Backup now holds " + (Format-Bytes $r.HeldBytes) + " in " + ('{0:N0}' -f $r.HeldFiles) + " files"
    if ($r.WorstExit -ge 16) {
        $ui.PctText.Text = 'Failed'
        $ui.Bar.Foreground = $colors.Red
        Set-Status "Backup failed. Open the log for details." 'Red'
        $script:lastOutcome = 'errors'
        $script:lastMessage = "The backup failed. Open Evencopy to see the log."
    } elseif ($r.WorstExit -ge 8 -or $r.Errors.Count -gt 0) {
        # Everything else copied, a few files could not be (usually in use by another app)
        $n = $r.Errors.Count
        $files = $(if ($n -eq 1) { '1 file' } else { "$n files" })
        $ui.PctText.Text = "Complete, $files skipped"
        $ui.Bar.Foreground = $colors.Yellow
        Set-Status "Backup complete, but $files could not be copied." 'Yellow'
        $script:lastOutcome = 'errors'
        $script:lastMessage = "$files could not be copied. Open Evencopy to see the log."
    } elseif ($r.WorstExit -ge 4) {
        $ui.PctText.Text = 'Finished'
        $ui.Bar.Foreground = $colors.Yellow
        Set-Status "Backup finished, some files did not match." 'Yellow'
        $script:lastOutcome = 'mismatch'
        $script:lastMessage = "Some files did not match. Open Evencopy to see the log."
    } else {
        $ui.PctText.Text = 'Complete'
        $ui.Bar.Foreground = $colors.Green
        Set-Status "Backup complete." 'Green'
        $script:lastOutcome = 'ok'
    }
    Show-Errors $r.Errors
    $cfg = $r.Cfg
    Clear-Run
    Update-Dest $cfg
    Update-Info

    # Show what could not be copied in its own window, once the main window has repainted
    if (-not $script:autoMode -and -not $env:EVENCOPY_NOUI -and @($script:lastErrors).Count -gt 0) {
        [void]$window.Dispatcher.BeginInvoke([action] { try { Show-ErrorsDialog } catch {} }, [System.Windows.Threading.DispatcherPriority]::Background)
    }
}

# One timer tick: advance the scan / copy state machine
function Step-Run {
    $r = $script:run
    if (-not $r) { return }
    $p = $r.Proc
    $src = $r.Cfg.Sources[$r.Index]

    if ($r.Phase -eq 'Scan') {
        if (-not $p.HasExited) { return }
        $text = ((Read-RoboOutput) -join "`n")
        $m = [regex]::Match($text, 'Bytes\s*:\s*(\d+)\s+(\d+)')
        $bytes = [long]0
        if ($m.Success) { $bytes = [long]$m.Groups[2].Value }
        $r.ToCopy[$src] = $bytes
        $r.Total += $bytes
        if ($bytes -gt 0) {
            Set-Row $src 'Waiting' 'Dim' ((Format-Bytes $bytes) + " to copy")
        } else {
            Set-Row $src 'Waiting' 'Dim' 'Nothing to copy'
        }
        $ui.Bar.Value = (($r.Index + 1) * 100.0 / $r.Cfg.Sources.Count)
        $ui.BytesText.Text = (Format-Bytes $r.Total) + " to copy so far"
        Start-NextScan
        return
    }

    if ($r.Phase -eq 'Copy') {
        $bytes = $r.ToCopy[$src]
        if (-not $p.HasExited) {
            # Bytes written by this Robocopy process, capped so metadata cannot overshoot
            $written = [SBNative]::WriteBytes($p.Handle)
            if ($written -lt 0) { $written = 0 }
            if ($written -gt $bytes) { $written = $bytes }
            Update-Progress ($r.Done + $written)
            return
        }
        $r.Exit = $p.ExitCode
        $r.Result = Read-RoboOutput
        $r.Done += $bytes
        Update-Progress $r.Done
        if ($r.Cfg.DesktopIni) {
            $dest = Join-Path $r.Cfg.DestRoot (Get-DestName $src)
            $r.Phase = 'Ini'
            $sa = Get-SourceArgs $src
            $r.Proc = Start-Robo (@($sa.Path, $dest) + $r.Args.Ini + $sa.Extra)
            return
        }
        Complete-Folder
        return
    }

    if ($r.Phase -eq 'Ini') {
        if (-not $p.HasExited) { Update-Progress $r.Done; return }
        Complete-Folder
    }
}

# Start button: validate, lock, and kick off the scan pass
function Start-Backup {
    if ($script:run) { return }
    $ui.ErrorsButton.Visibility = 'Collapsed'
    $script:startFailure = $null
    $script:lastOutcome = $null
    try {
        $cfg = Get-Config
    } catch {
        $script:startFailure = 'config'
        Set-Status $_.Exception.Message 'Red'
        return
    }

    # Follow the backup drive if Windows gave it a new letter, and never write to a different drive
    $destState = @{ State = 'nonletter' }
    try {
        $destState = Sync-Destination $cfg
        if ($destState.State -eq 'moved') { $cfg = Get-Config }
    } catch {}
    if ($destState.State -eq 'none') {
        $script:startFailure = 'config'
        Reset-Rows $cfg
        Update-Dest $cfg
        Set-Status "Choose a backup drive at the top right first." 'Red'
        return
    }
    if ($destState.State -eq 'wrong') {
        $script:startFailure = 'wrongdrive'
        Reset-Rows $cfg
        Update-Dest $cfg
        Set-Status ("$($destState.Letter): is not your backup drive, so nothing was copied. Choose the backup drive at the top right.") 'Red'
        return
    }
    Reset-Rows $cfg
    Update-Dest $cfg
    Reset-Progress

    try {
        # Destination drive must be connected
        $root = [System.IO.Path]::GetPathRoot($cfg.DestRoot)
        if ($root -match '^[A-Za-z]:' -and -not (Test-Path -LiteralPath ($root.Substring(0, 2) + '\'))) {
            $script:startFailure = 'nodrive'
            Set-Status ("Backup drive " + $root.Substring(0, 2) + " is not connected.") 'Red'
            return
        }
        if (-not (Test-Path -LiteralPath $cfg.DestRoot)) { New-Item -ItemType Directory -Path $cfg.DestRoot -Force | Out-Null }
        $logDir = Split-Path $cfg.LogFile -Parent
        if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

        # PID-aware lock: refuse to overlap a live run, clean up a stale one
        $lockFile = Join-Path $cfg.DestRoot "backup.lock"
        if (Test-Path -LiteralPath $lockFile) {
            $existingPid = $null
            try { $existingPid = Get-Content -LiteralPath $lockFile | Select-Object -First 1 } catch {}
            if ($existingPid -and (Get-Process -Id $existingPid -ErrorAction SilentlyContinue)) {
                $script:startFailure = 'locked'
                Set-Status "A backup to this destination is already running (PID $existingPid)." 'Yellow'
                return
            }
            Remove-Item -LiteralPath $lockFile -Force
        }
        Set-Content -LiteralPath $lockFile -Value $PID

        # First backup to this drive: remember which drive it is
        if ($destState.State -eq 'unbound') {
            $newId = Get-DriveId $destState.Letter
            if ($newId) { Set-IniValue 'General' 'DriveId' $newId }
        }
    } catch {
        $script:startFailure = 'prepare'
        Set-Status ("Cannot prepare the destination: " + $_.Exception.Message) 'Red'
        return
    }

    $script:run = @{
        Cfg       = $cfg
        Args      = (Get-RoboArgs $cfg)
        Phase     = 'Scan'
        Index     = -1
        Proc      = $null
        OutFile   = (Join-Path $env:TEMP ("Evencopy_" + $PID + ".tmp"))
        LockFile  = $lockFile
        ToCopy    = @{}
        Total     = [long]0
        Done      = [long]0
        CopiedBytes = [long]0
        CopiedFiles = [long]0
        HeldBytes   = [long]0
        HeldFiles   = [long]0
        Exit      = 0
        Result    = @()
        WorstExit = 0
        StartTime = (Get-Date)
        Watch     = [System.Diagnostics.Stopwatch]::StartNew()
        Samples   = (New-Object System.Collections.Queue)
        Summary   = (New-Object System.Collections.Generic.List[string])
        Errors    = (New-Object System.Collections.Generic.List[string])
    }
    Set-Running $true
    $ui.PctText.Text = 'Scanning'
    $ui.Bar.Foreground = $colors.Blue
    try {
        Start-NextScan
        if ($script:run) { $timer.Start() }
    } catch {
        Stop-WithError $_.Exception.Message
    }
}

# Cancel button: stop Robocopy, log the partial run, release the lock
function Stop-Backup {
    $r = $script:run
    if (-not $r) { return }
    $timer.Stop()
    if ($r.Proc -and -not $r.Proc.HasExited) {
        try { $r.Proc.Kill(); [void]$r.Proc.WaitForExit(5000) } catch {}
    }
    foreach ($src in $r.Cfg.Sources) {
        $row = $script:rows[$src]
        if ($row -and $row.Status.Text -in @('Scanning', 'Copying', 'Checking', 'Waiting', 'Ready')) {
            Set-Row $src 'Cancelled' 'Dim' $row.Detail.Text
        }
    }
    try { Write-RunLog "CANCELLED by user" } catch {}
    $ui.PctText.Text = 'Cancelled'
    $ui.SpeedText.Text = ''
    $ui.TimeText.Text = 'Stopped after ' + ('{0:hh\:mm\:ss}' -f $r.Watch.Elapsed)
    $ui.Bar.Foreground = $colors.Dim
    Set-Status "Backup cancelled. Run it again to pick up where it left off." 'Yellow'
    Clear-Run
    Update-Info
}

# Unexpected failure mid-run: stop cleanly and show why
function Stop-WithError {
    param([string]$message)
    $script:lastOutcome = 'stopped'
    $script:lastMessage = $message
    Clear-Run
    $ui.PctText.Text = 'Stopped'
    $ui.Bar.Foreground = $colors.Red
    Set-Status ("Backup stopped: " + $message) 'Red'
}

# -----------------------------------------
# Wiring
# -----------------------------------------

$settingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Settings" Width="680" Height="620" MinWidth="600" MinHeight="520"
        Background="#1B1C1F" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        FontFamily="Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
    <Window.Resources>
        __SHARED__
        <Style TargetType="TabControl">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabControl">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <Border BorderBrush="#34363C" BorderThickness="0,0,0,1"/>
                            <TabPanel IsItemsHost="True"/>
                            <ContentPresenter Grid.Row="1" ContentSource="SelectedContent"/>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="TabItem">
            <Setter Property="Foreground" Value="#8B8F98"/>
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabItem">
                        <Border x:Name="Line" Cursor="Hand" Background="Transparent" BorderBrush="Transparent" BorderThickness="0,0,0,2" Padding="4,8,4,9" Margin="0,0,22,0">
                            <ContentPresenter ContentSource="Header"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Foreground" Value="#F2F3F5"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter Property="Foreground" Value="#F2F3F5"/>
                                <Setter TargetName="Line" Property="BorderBrush" Value="#3B82F6"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="BtnSmall" TargetType="Button" BasedOn="{StaticResource Btn}">
            <Setter Property="Padding" Value="13,7"/>
            <Setter Property="MinWidth" Value="0"/>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#26282C"/>
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="CaretBrush" Value="#F2F3F5"/>
            <Setter Property="BorderBrush" Value="#44474E"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
        </Style>
        <Style TargetType="ListBox">
            <Setter Property="Background" Value="#26282C"/>
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="BorderBrush" Value="#44474E"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="SelectionMode" Value="Extended"/>
            <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="Foreground" Value="#C9CCD1"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Margin" Value="0,0,0,9"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
        </Style>
        <Style x:Key="Info" TargetType="ContentControl">
            <Setter Property="Margin" Value="8,1,0,0"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
            <Setter Property="Focusable" Value="False"/>
            <Setter Property="Cursor" Value="Help"/>
            <Setter Property="SnapsToDevicePixels" Value="False"/>
            <Setter Property="UseLayoutRounding" Value="False"/>
            <Setter Property="ToolTipService.InitialShowDelay" Value="150"/>
            <Setter Property="ToolTipService.ShowDuration" Value="60000"/>
            <Setter Property="ToolTip">
                <Setter.Value>
                    <ToolTip Placement="Bottom" HasDropShadow="True">
                        <ToolTip.Template>
                            <ControlTemplate TargetType="ToolTip">
                                <Border Background="#26282C" BorderBrush="#44474E" BorderThickness="1" CornerRadius="6" Padding="14,11" MaxWidth="370">
                                    <TextBlock Text="{Binding PlacementTarget.Tag, RelativeSource={RelativeSource TemplatedParent}}"
                                               Foreground="#F2F3F5" FontFamily="Segoe UI" FontSize="12.5" LineHeight="18" TextWrapping="Wrap"/>
                                </Border>
                            </ControlTemplate>
                        </ToolTip.Template>
                    </ToolTip>
                </Setter.Value>
            </Setter>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ContentControl">
                        <Grid Width="16" Height="16" Background="Transparent">
                            <Ellipse x:Name="Disc" Fill="#8B8F98" Opacity="0.5"/>
                            <Ellipse Width="2.2" Height="2.2" Fill="White" HorizontalAlignment="Center" VerticalAlignment="Top" Margin="0,3.6,0,0"/>
                            <Rectangle Width="2" Height="5.4" RadiusX="1" RadiusY="1" Fill="White" HorizontalAlignment="Center" VerticalAlignment="Top" Margin="0,7,0,0"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Disc" Property="Fill" Value="#3B82F6"/>
                                <Setter TargetName="Disc" Property="Opacity" Value="1"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="H" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="FontSize" Value="15"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Margin" Value="0,20,0,3"/>
        </Style>
        <Style x:Key="Hint" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#8B8F98"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Margin" Value="0,0,0,8"/>
            <Setter Property="TextWrapping" Value="Wrap"/>
        </Style>
        <Style x:Key="Label" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#C9CCD1"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
        </Style>
        <Style x:Key="Dim" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#8B8F98"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
            <Setter Property="Margin" Value="8,1,0,0"/>
        </Style>
        <Style x:Key="Value" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#F2F3F5"/>
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
            <Setter Property="HorizontalAlignment" Value="Right"/>
        </Style>
    </Window.Resources>
    <Grid Margin="26,10,26,20">
        <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TabControl Grid.Row="0" x:Name="Tabs">
            <TabItem Header="Backup">
                <Grid Margin="0,18,0,0">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <StackPanel Grid.Row="0">
                        <TextBlock Style="{StaticResource H}" Margin="0,0,0,3" Text="Backup destination"/>
                        <TextBlock Style="{StaticResource Hint}" Text="The drive or folder that receives the backup. Each folder below gets its own subfolder there."/>
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="DestBox"/>
                            <Button Grid.Column="1" x:Name="DestBrowse" Style="{StaticResource BtnSmall}" Content="Choose folder" Margin="8,0,0,0"/>
                        </Grid>
                        <TextBlock Style="{StaticResource H}" Text="Folders to back up"/>
                        <TextBlock Style="{StaticResource Hint}" Text="The backup is an exact copy of these folders. Files you delete here are also removed from the backup at the next run."/>
                    </StackPanel>
                    <ListBox Grid.Row="1" x:Name="SourcesList"/>
                    <StackPanel Grid.Row="2">
                        <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
                            <Button x:Name="SourceAdd" Style="{StaticResource BtnSmall}" Content="Add folder"/>
                            <Button x:Name="SourceRemove" Style="{StaticResource BtnSmall}" Content="Remove selected" Margin="8,0,0,0"/>
                        </StackPanel>
                        <TextBlock Style="{StaticResource H}" Text="Log file"/>
                        <TextBlock Style="{StaticResource Hint}" Text="A summary of every backup is added here."/>
                        <TextBox x:Name="LogBox"/>
                    </StackPanel>
                </Grid>
            </TabItem>
            <TabItem Header="Schedule">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,18,0,0">
                    <StackPanel Margin="0,0,12,0">
                        <TextBlock Style="{StaticResource Hint}" Text="Scheduled backups run quietly in the background. If the backup drive is not connected, that run is skipped. You are only notified when something goes wrong."/>
                        <ComboBox x:Name="SchedBox" Width="240" HorizontalAlignment="Left">
                            <ComboBoxItem Tag="Manual" Content="On Demand"/>
                            <ComboBoxItem Tag="Hourly" Content="Every hour"/>
                            <ComboBoxItem Tag="Daily" Content="Every day"/>
                            <ComboBoxItem Tag="Weekly" Content="Every week"/>
                        </ComboBox>
                        <StackPanel x:Name="WhenPart" Orientation="Horizontal" Margin="0,8,0,0">
                            <StackPanel x:Name="DayPart" Orientation="Horizontal" Margin="0,0,12,0">
                                <TextBlock Style="{StaticResource Label}" Text="On" Margin="0,0,10,0"/>
                                <ComboBox x:Name="DayBox" Width="130">
                                    <ComboBoxItem Tag="Monday" Content="Monday"/>
                                    <ComboBoxItem Tag="Tuesday" Content="Tuesday"/>
                                    <ComboBoxItem Tag="Wednesday" Content="Wednesday"/>
                                    <ComboBoxItem Tag="Thursday" Content="Thursday"/>
                                    <ComboBoxItem Tag="Friday" Content="Friday"/>
                                    <ComboBoxItem Tag="Saturday" Content="Saturday"/>
                                    <ComboBoxItem Tag="Sunday" Content="Sunday"/>
                                </ComboBox>
                            </StackPanel>
                            <TextBlock Style="{StaticResource Label}" Text="At" Margin="0,0,10,0"/>
                            <ComboBox x:Name="HourBox" Width="72"/>
                            <TextBlock Style="{StaticResource Label}" Text=":" Margin="6,0,6,0"/>
                            <ComboBox x:Name="MinuteBox" Width="72"/>
                            <ComboBox x:Name="AmPmBox" Width="76" Margin="8,0,0,0"/>
                        </StackPanel>
                        <StackPanel x:Name="SignedOutPart" Margin="0,12,0,0">
                            <StackPanel Orientation="Horizontal">
                                <CheckBox x:Name="SignedOutCheck" Content="Also run when nobody is signed in" Margin="0" VerticalAlignment="Center"/>
                                <Button x:Name="PasswordButton" Style="{StaticResource BtnSmall}" Content="Update password" Margin="14,0,0,0"/>
                            </StackPanel>
                            <TextBlock x:Name="SignedOutHint" Style="{StaticResource Hint}" Margin="0,6,0,0" Text="Windows asks for admin approval and your Windows password when you save. Failure notifications cannot appear while nobody is signed in, so check Last backup in the main window. If your password changes, use Update password here."/>
                        </StackPanel>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>
            <TabItem Header="Exclusions">
                <Grid Margin="0,18,0,0">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="3*"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="2*"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <StackPanel Grid.Row="0">
                        <TextBlock Style="{StaticResource H}" Margin="0,0,0,3" Text="Excluded folders"/>
                        <TextBlock Style="{StaticResource Hint}" Text="These folders are not backed up. Choose a folder to skip just that one, or type a name like Temp to skip every folder called Temp."/>
                    </StackPanel>
                    <ListBox Grid.Row="1" x:Name="ExDirsList"/>
                    <StackPanel Grid.Row="2">
                        <Grid Margin="0,8,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="ExDirBox"/>
                            <Button Grid.Column="1" x:Name="ExDirAdd" Style="{StaticResource BtnSmall}" Content="Add" Margin="8,0,0,0"/>
                            <Button Grid.Column="2" x:Name="ExDirBrowse" Style="{StaticResource BtnSmall}" Content="Choose folder" Margin="8,0,0,0"/>
                            <Button Grid.Column="3" x:Name="ExDirRemove" Style="{StaticResource BtnSmall}" Content="Remove selected" Margin="8,0,0,0"/>
                        </Grid>
                        <TextBlock Style="{StaticResource H}" Text="Excluded files"/>
                        <TextBlock Style="{StaticResource Hint}" Text="These files are not backed up. Type a file name, or *.tmp to skip every file ending in .tmp."/>
                    </StackPanel>
                    <ListBox Grid.Row="3" x:Name="ExFilesList"/>
                    <StackPanel Grid.Row="4">
                        <Grid Margin="0,8,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="ExFileBox"/>
                            <Button Grid.Column="1" x:Name="ExFileAdd" Style="{StaticResource BtnSmall}" Content="Add" Margin="8,0,0,0"/>
                            <Button Grid.Column="2" x:Name="ExFileRemove" Style="{StaticResource BtnSmall}" Content="Remove selected" Margin="8,0,0,0"/>
                        </Grid>
                    </StackPanel>
                </Grid>
            </TabItem>
            <TabItem Header="Options">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,18,0,0">
                    <StackPanel Margin="0,0,12,0">
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                            <CheckBox x:Name="IniCheck" Content="Keep custom folder icons (desktop.ini)" Margin="0"/>
                            <ContentControl Style="{StaticResource Info}" Tag="On: folders with a custom icon or name keep it on the backup.&#10;&#10;Off: those folders can look like plain folders on the backup. Your files are not affected.&#10;&#10;Recommended: on."/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                            <CheckBox x:Name="SystemCheck" Content="Skip system files" Margin="0"/>
                            <ContentControl Style="{StaticResource Info}" Tag="On: leaves out files that Windows marks as system files. They belong to this PC and are no use on another one.&#10;&#10;Off: tries to copy them too. Many are in use by Windows, so expect more errors.&#10;&#10;Recommended: on."/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                            <CheckBox x:Name="JunctionCheck" Content="Skip junctions and symbolic links" Margin="0"/>
                            <ContentControl Style="{StaticResource Info}" Tag="Junctions and symbolic links look like folders or files but only point to another place.&#10;&#10;On: they are not followed, so the same files are not copied twice and the backup cannot go in circles.&#10;&#10;Off: the backup follows them and copies what they point to.&#10;&#10;Recommended: on. If you need something behind a link, add its real folder under Backup."/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                            <CheckBox x:Name="FatCheck" Content="Allow 2-second timestamp differences (recommended for external drives)" Margin="0"/>
                            <ContentControl Style="{StaticResource Info}" Tag="Some external drives and network storage save file times less precisely than Windows does.&#10;&#10;On: a file whose time is off by 2 seconds or less counts as unchanged.&#10;&#10;Off: times must match exactly. On those drives, unchanged files may be copied again every time.&#10;&#10;Recommended: on."/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                            <CheckBox x:Name="RestartCheck" Content="Restartable mode (slower, only for unreliable network links)" Margin="0"/>
                            <ContentControl Style="{StaticResource Info}" Tag="On: if copying a large file is interrupted, it can continue from where it stopped. Copying is slower.&#10;&#10;Off: an interrupted file is copied again from the start.&#10;&#10;Recommended: off. Turn it on only for large files over a network that keeps dropping."/>
                        </StackPanel>
                        <Grid Margin="0,8,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="44"/>
                            </Grid.ColumnDefinitions>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="34"/>
                                <RowDefinition Height="34"/>
                                <RowDefinition Height="34"/>
                            </Grid.RowDefinitions>

                            <StackPanel Grid.Row="0" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,18,0">
                                <TextBlock Style="{StaticResource Label}" Text="Copy threads"/>
                                <TextBlock Style="{StaticResource Dim}" Text="default 16"/>
                                <ContentControl Style="{StaticResource Info}" Tag="How many files are copied at the same time.&#10;&#10;Higher helps most with lots of small files. It makes little difference for a few large ones.&#10;&#10;Recommended: 16. Try 4 to 8 if the PC feels slow during a backup, or if the backup drive is an older hard disk."/>
                            </StackPanel>
                            <TextBlock Grid.Row="0" Grid.Column="1" Style="{StaticResource Dim}" Text="1" Margin="0,0,8,0"/>
                            <Slider Grid.Row="0" Grid.Column="2" x:Name="ThreadsSlider" Minimum="1" Maximum="128" TickFrequency="1" IsSnapToTickEnabled="True" SmallChange="1" LargeChange="8" VerticalAlignment="Center"/>
                            <TextBlock Grid.Row="0" Grid.Column="3" Style="{StaticResource Dim}" Text="128" Margin="8,0,0,0"/>
                            <TextBlock Grid.Row="0" Grid.Column="4" Style="{StaticResource Value}" Text="{Binding Value, ElementName=ThreadsSlider, StringFormat={}{0:0}}"/>

                            <StackPanel Grid.Row="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,18,0">
                                <TextBlock Style="{StaticResource Label}" Text="Retries on a failed file"/>
                                <TextBlock Style="{StaticResource Dim}" Text="default 1"/>
                                <ContentControl Style="{StaticResource Info}" Tag="How many times to try again when a file cannot be copied, usually because another program has it open.&#10;&#10;0 skips the file straight away and lists it under View errors.&#10;&#10;Recommended: 1. Higher numbers make the backup slower when many files are in use."/>
                            </StackPanel>
                            <TextBlock Grid.Row="1" Grid.Column="1" Style="{StaticResource Dim}" Text="0" Margin="0,0,8,0"/>
                            <Slider Grid.Row="1" Grid.Column="2" x:Name="RetriesSlider" Minimum="0" Maximum="10" TickFrequency="1" IsSnapToTickEnabled="True" TickPlacement="BottomRight" SmallChange="1" LargeChange="1" VerticalAlignment="Center"/>
                            <TextBlock Grid.Row="1" Grid.Column="3" Style="{StaticResource Dim}" Text="10" Margin="8,0,0,0"/>
                            <TextBlock Grid.Row="1" Grid.Column="4" Style="{StaticResource Value}" Text="{Binding Value, ElementName=RetriesSlider, StringFormat={}{0:0}}"/>

                            <StackPanel Grid.Row="2" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,18,0">
                                <TextBlock Style="{StaticResource Label}" Text="Seconds between retries"/>
                                <TextBlock Style="{StaticResource Dim}" Text="default 5"/>
                                <ContentControl Style="{StaticResource Info}" Tag="How long to wait before trying a failed file again.&#10;&#10;For example, 1 retry with 5 seconds adds up to 5 seconds for each file that is in use.&#10;&#10;Recommended: 5."/>
                            </StackPanel>
                            <TextBlock Grid.Row="2" Grid.Column="1" Style="{StaticResource Dim}" Text="0" Margin="0,0,8,0"/>
                            <Slider Grid.Row="2" Grid.Column="2" x:Name="WaitSlider" Minimum="0" Maximum="60" TickFrequency="1" IsSnapToTickEnabled="True" SmallChange="1" LargeChange="5" VerticalAlignment="Center"/>
                            <TextBlock Grid.Row="2" Grid.Column="3" Style="{StaticResource Dim}" Text="60" Margin="8,0,0,0"/>
                            <TextBlock Grid.Row="2" Grid.Column="4" Style="{StaticResource Value}" Text="{Binding Value, ElementName=WaitSlider, StringFormat={}{0:0}}"/>
                        </Grid>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>
            <TabItem Header="About">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,18,0,0">
                    <StackPanel Margin="0,0,12,0">
                        <StackPanel Orientation="Horizontal" Margin="0,0,0,18">
                            <Viewbox Width="54" Height="54">
                                __LOGOICON__
                            </Viewbox>
                            <StackPanel VerticalAlignment="Center" Margin="14,4,0,0">
                                <Viewbox Height="16.8" HorizontalAlignment="Left" AutomationProperties.Name="Evencopy">
                                    __LOGONAME__
                                </Viewbox>
                                <TextBlock x:Name="AboutVersion" FontSize="12.5" Foreground="#8B8F98" Margin="0,8,0,0"/>
                            </StackPanel>
                        </StackPanel>
                        <TextBlock FontSize="13" Foreground="#C9CCD1" LineHeight="20" TextWrapping="Wrap" Margin="0,0,0,18" Text="Evencopy is not a regular backup tool. Instead of piling up old versions or packing your files into archives, it keeps one exact copy of your files and folders on another drive."/>
                        <TextBlock Style="{StaticResource H}" Margin="0,0,0,10" Text="Features"/>
                        <TextBlock Style="{StaticResource Label}" FontWeight="SemiBold" Text="An exact 1:1 copy"/>
                        <TextBlock Style="{StaticResource Hint}" FontSize="12.5" Margin="0,1,0,11" Text="Each run makes the backup match your files and folders exactly. No older versions, no bloated backups. Files you deleted are also removed from the backup."/>
                        <TextBlock Style="{StaticResource Label}" FontWeight="SemiBold" Text="Plain files"/>
                        <TextBlock Style="{StaticResource Hint}" FontSize="12.5" Margin="0,1,0,11" Text="Open your backup in File Explorer on any PC. You do not need this app to get your files back."/>
                        <TextBlock Style="{StaticResource Label}" FontWeight="SemiBold" Text="Runs on its own"/>
                        <TextBlock Style="{StaticResource Hint}" FontSize="12.5" Margin="0,1,0,11" Text="Back up every hour, day or week, or on demand."/>
                        <TextBlock Style="{StaticResource Label}" FontWeight="SemiBold" Text="Fully portable"/>
                        <TextBlock Style="{StaticResource Hint}" FontSize="12.5" Margin="0,1,0,11" Text="One file, nothing to install. Your settings stay next to it."/>
                        <TextBlock Style="{StaticResource Label}" FontWeight="SemiBold" Text="Open source"/>
                        <TextBlock Style="{StaticResource Hint}" FontSize="12.5" Margin="0,1,0,11">Free to use, change and share under the <Hyperlink x:Name="LicenseLink" Foreground="#3B82F6" FontWeight="SemiBold" TextDecorations="None" Cursor="Hand">MIT License</Hyperlink>.</TextBlock>
                        <Border BorderBrush="#34363C" BorderThickness="0,1,0,0" Margin="0,5,0,0" Padding="0,13,0,0">
                            <TextBlock FontSize="12.5" Foreground="#8B8F98">
                                <Run Text="&#169; 2026 "/><Hyperlink x:Name="OnemastLink" Foreground="#8B8F98" TextDecorations="None" Cursor="Hand">Onemast</Hyperlink><Run Text="      "/><Hyperlink x:Name="SiteLink" Foreground="#3B82F6" TextDecorations="None" Cursor="Hand">evencopy.com</Hyperlink><Run Text="      "/><Hyperlink x:Name="GitHubLink" Foreground="#3B82F6" TextDecorations="None" Cursor="Hand">GitHub</Hyperlink>
                            </TextBlock>
                        </Border>
                    </StackPanel>
                </ScrollViewer>
            </TabItem>
        </TabControl>
        <Grid Grid.Row="1" Margin="0,16,0,0">
            <TextBlock x:Name="ErrorText" Foreground="#F47067" FontSize="13" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,220,0"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="SettingsCancel" Style="{StaticResource Btn}" Content="Cancel"/>
                <Button x:Name="SettingsSave" Style="{StaticResource BtnPrimary}" Content="Save" Margin="8,0,0,0"/>
            </StackPanel>
        </Grid>
    </Grid>
</Window>
'@

# Shared button, progress bar and scroll bar styles, lifted from the main window markup
$sharedStyles = [regex]::Match($xaml, '(?s)<Window\.Resources>(.*?)</Window\.Resources>').Groups[1].Value
$settingsXaml = (Convert-Theme $settingsXaml.Replace('__LOGOICON__', $logoIcon).Replace('__LOGONAME__', $logoName)).Replace('__SHARED__', $sharedStyles)

$script:st = $null
$script:settingsSaved = $false

# Open the Explorer-style folder picker, returns $null when cancelled
function Select-Folder {
    param($owner, [string]$title)
    $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $owner).Handle
    return [SBNative]::PickFolder($hwnd, $title)
}

# Add a value to a settings list, skipping blanks and duplicates
function Add-ListValue {
    param($listBox, [string]$value)
    $value = $value.Trim().Trim('"')
    if (-not $value) { return }
    foreach ($existing in $listBox.Items) {
        if ([string]$existing -ieq $value) { return }
    }
    [void]$listBox.Items.Add($value)
}

# Remove the selected entries from a settings list
function Remove-ListSelection {
    param($listBox)
    foreach ($item in @($listBox.SelectedItems)) { $listBox.Items.Remove($item) }
}

# Open a web page in the default browser
function Open-Link {
    param([string]$url)
    try { Start-Process $url } catch { $script:st.ErrorText.Text = "Could not open $url" }
}

# Show the day and time pickers only for the schedules that use them
function Update-ScheduleFields {
    $s = $script:st
    $frequency = 'Manual'
    if ($s.SchedBox.SelectedItem) { $frequency = [string]$s.SchedBox.SelectedItem.Tag }
    $s.DayPart.Visibility = $(if ($frequency -eq 'Weekly') { 'Visible' } else { 'Collapsed' })
    $s.WhenPart.Visibility = $(if ($frequency -in @('Daily', 'Weekly')) { 'Visible' } else { 'Collapsed' })
    $s.SignedOutPart.Visibility = $(if ($frequency -ne 'Manual') { 'Visible' } else { 'Collapsed' })
    $ticked = [bool]$s.SignedOutCheck.IsChecked
    $s.SignedOutHint.Visibility = $(if ($ticked) { 'Visible' } else { 'Collapsed' })
    # A new password only makes sense for a signed-out schedule that already exists
    $s.PasswordButton.Visibility = $(if ($ticked -and $s.SavedSchedule.SignedOut) { 'Visible' } else { 'Collapsed' })
}

# Fill a dropdown with plain values and select one
function Set-ComboItems {
    param($box, [string[]]$values, [string]$selected)
    foreach ($v in $values) {
        $item = New-Object Windows.Controls.ComboBoxItem
        $item.Content = $v
        $item.Tag = $v
        [void]$box.Items.Add($item)
        if ($v -eq $selected) { $box.SelectedItem = $item }
    }
}

# Schedule as currently chosen in the Settings window
function Read-ScheduleFields {
    $s = $script:st
    $hour = [int]$s.HourBox.SelectedItem.Tag % 12
    if ($s.AmPmBox.SelectedItem.Tag -eq 'PM') { $hour += 12 }
    $frequency = [string]$s.SchedBox.SelectedItem.Tag
    return @{
        Frequency = $frequency
        Time      = '{0:00}:{1:00}' -f $hour, [int]$s.MinuteBox.SelectedItem.Tag
        Day       = [string]$s.DayBox.SelectedItem.Tag
        SignedOut = ($frequency -ne 'Manual' -and [bool]$s.SignedOutCheck.IsChecked)
    }
}

# Build the Settings window, filled from config.ini and wired to save back to it
function New-SettingsWindow {
    $win = [Windows.Markup.XamlReader]::Parse($settingsXaml)
    $st = @{ Window = $win }
    foreach ($n in 'DestBox', 'DestBrowse', 'SourcesList', 'SourceAdd', 'SourceRemove', 'ExDirsList', 'ExDirBox', 'ExDirAdd',
                   'ExDirBrowse', 'ExDirRemove', 'ExFilesList', 'ExFileBox', 'ExFileAdd', 'ExFileRemove',
                   'IniCheck', 'SystemCheck', 'JunctionCheck', 'FatCheck', 'RestartCheck', 'ThreadsSlider', 'RetriesSlider',
                   'WaitSlider', 'LogBox', 'ErrorText', 'SettingsCancel', 'SettingsSave', 'SchedBox', 'DayBox',
                   'DayPart', 'WhenPart', 'HourBox', 'MinuteBox', 'AmPmBox', 'SignedOutPart', 'SignedOutCheck',
                   'SignedOutHint', 'PasswordButton', 'Tabs', 'AboutVersion', 'OnemastLink', 'SiteLink', 'GitHubLink', 'LicenseLink') {
        $st[$n] = $win.FindName($n)
    }
    $script:st = $st
    $script:settingsSaved = $false
    if ($window.IsVisible) { $win.Owner = $window }

    # Fill from the saved config, paths left exactly as written
    $cfg = Get-Config -Raw
    $st.DestBox.Text = $cfg.DestRoot
    $st.LogBox.Text = $cfg.LogFile
    if (Test-WindowsDrive $cfg.DestRoot) {
        # Not a backup drive: start empty so a real one gets chosen
        if ($cfg.LogFile -ieq ($cfg.DestRoot.TrimEnd('\') + '\log.txt')) { $st.LogBox.Text = '' }
        $st.DestBox.Text = ''
    }
    foreach ($v in $cfg.Sources) { Add-ListValue $st.SourcesList $v }
    foreach ($v in $cfg.ExcludeDirs) { Add-ListValue $st.ExDirsList $v }
    foreach ($v in $cfg.ExcludeFiles) { Add-ListValue $st.ExFilesList $v }
    $st.IniCheck.IsChecked = $cfg.DesktopIni
    $st.SystemCheck.IsChecked = $cfg.XS
    $st.JunctionCheck.IsChecked = $cfg.XJ
    $st.FatCheck.IsChecked = $cfg.FatTime
    $st.RestartCheck.IsChecked = $cfg.Restartable
    $st.ThreadsSlider.Value = [math]::Max(1, [math]::Min(128, $cfg.Threads))
    $st.RetriesSlider.Value = [math]::Max(0, [math]::Min(10, $cfg.Retries))
    $st.WaitSlider.Value = [math]::Max(0, [math]::Min(60, $cfg.Wait))

    # Schedule: times shown the way Windows shows them, stored as 24h
    $savedHour = [math]::Min(23, [int]$cfg.Schedule.Time.Substring(0, 2))
    $savedMinute = '{0:00}' -f [math]::Min(59, [int]$cfg.Schedule.Time.Substring(3, 2))
    $minutes = @(0..11 | ForEach-Object { '{0:00}' -f ($_ * 5) })
    if ($savedMinute -notin $minutes) { $minutes = @($minutes + $savedMinute | Sort-Object) }
    $shownHour = $(if ($savedHour % 12 -eq 0) { 12 } else { $savedHour % 12 })
    Set-ComboItems $st.HourBox @(1..12) ([string]$shownHour)
    Set-ComboItems $st.MinuteBox $minutes $savedMinute
    Set-ComboItems $st.AmPmBox @('AM', 'PM') $(if ($savedHour -ge 12) { 'PM' } else { 'AM' })
    $st.SavedSchedule = $cfg.Schedule
    $st.SignedOutCheck.IsChecked = $cfg.Schedule.SignedOut
    foreach ($item in $st.SchedBox.Items) { if ($item.Tag -eq $cfg.Schedule.Frequency) { $st.SchedBox.SelectedItem = $item } }
    foreach ($item in $st.DayBox.Items) { if ($item.Tag -eq $cfg.Schedule.Day) { $st.DayBox.SelectedItem = $item } }
    Update-ScheduleFields
    $st.SchedBox.Add_SelectionChanged({ Update-ScheduleFields })
    $st.SignedOutCheck.Add_Click({ Update-ScheduleFields })

    # Register the saved signed-out schedule again, which asks for the current password
    $st.PasswordButton.Add_Click({
        $s = $script:st
        $s.ErrorText.Text = ''
        $script:scheduleBusy = $true
        $s.Window.IsEnabled = $false
        try {
            Invoke-ElevatedSchedule $s.SavedSchedule
            $s.PasswordButton.Content = 'Password updated'
        } catch {
            $s.ErrorText.Text = "Password not updated: " + $_.Exception.Message
        } finally {
            $script:scheduleBusy = $false
            $s.Window.IsEnabled = $true
        }
    })
    # The window stays open while the admin helper is at work
    $win.Add_Closing({ param($sender, $e) if ($script:scheduleBusy) { $e.Cancel = $true } })

    $win.Add_SourceInitialized({
        try {
            if (-not $script:isLight) {
                [SBNative]::DarkTitle((New-Object System.Windows.Interop.WindowInteropHelper $script:st.Window).Handle)
            }
        } catch {}
    })

    # Destination picker keeps the log file alongside it when the log was at its default place
    $st.DestBrowse.Add_Click({
        try {
            $s = $script:st
            $picked = Select-Folder $s.Window "Choose where backups are stored"
            if (-not $picked) { return }
            $oldDest = $s.DestBox.Text.Trim().TrimEnd('\')
            $oldLog = $s.LogBox.Text.Trim()
            if (-not $oldLog -or $oldLog -ieq ($oldDest + '\log.txt')) {
                $s.LogBox.Text = $picked.TrimEnd('\') + '\log.txt'
            }
            $s.DestBox.Text = $picked
        } catch { $script:st.ErrorText.Text = $_.Exception.Message }
    })

    $st.SourceAdd.Add_Click({
        try {
            $picked = Select-Folder $script:st.Window "Choose a folder to back up"
            if ($picked) { Add-ListValue $script:st.SourcesList $picked }
        } catch { $script:st.ErrorText.Text = $_.Exception.Message }
    })
    $st.SourceRemove.Add_Click({ Remove-ListSelection $script:st.SourcesList })

    $st.ExDirBrowse.Add_Click({
        try {
            $picked = Select-Folder $script:st.Window "Choose a folder to exclude"
            if ($picked) { Add-ListValue $script:st.ExDirsList $picked }
        } catch { $script:st.ErrorText.Text = $_.Exception.Message }
    })
    $st.ExDirAdd.Add_Click({
        Add-ListValue $script:st.ExDirsList $script:st.ExDirBox.Text
        $script:st.ExDirBox.Text = ''
    })
    $st.ExDirRemove.Add_Click({ Remove-ListSelection $script:st.ExDirsList })

    $st.ExFileAdd.Add_Click({
        Add-ListValue $script:st.ExFilesList $script:st.ExFileBox.Text
        $script:st.ExFileBox.Text = ''
    })
    $st.ExFileRemove.Add_Click({ Remove-ListSelection $script:st.ExFilesList })

    # Enter in an add box adds the entry
    $st.ExDirBox.Add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq 'Return') { Add-ListValue $script:st.ExDirsList $sender.Text; $sender.Text = '' }
    })
    $st.ExFileBox.Add_KeyDown({
        param($sender, $e)
        if ($e.Key -eq 'Return') { Add-ListValue $script:st.ExFilesList $sender.Text; $sender.Text = '' }
    })

    # About tab
    $st.AboutVersion.Text = "Version $appVersion"
    $st.OnemastLink.Add_Click({ Open-Link 'https://onemast.com' })
    $st.SiteLink.Add_Click({ Open-Link 'https://evencopy.com' })
    $st.GitHubLink.Add_Click({ Open-Link 'https://github.com/onemast/evencopy' })
    $st.LicenseLink.Add_Click({ Open-Link 'https://github.com/onemast/evencopy/blob/main/LICENSE' })

    $st.SettingsCancel.Add_Click({ $script:st.Window.Close() })

    $st.SettingsSave.Add_Click({
        $s = $script:st
        try {
            $dest = $s.DestBox.Text.Trim().Trim('"')
            if (-not $dest) { $s.Tabs.SelectedIndex = 0; throw "Choose a backup destination." }
            if (Test-WindowsDrive $dest) { $s.Tabs.SelectedIndex = 0; throw "The backup has to go on another drive, not the one Windows is on." }
            if ($s.SourcesList.Items.Count -eq 0) { $s.Tabs.SelectedIndex = 0; throw "Add at least one folder to back up." }
            $log = $s.LogBox.Text.Trim().Trim('"')
            if (-not $log) { $log = $dest.TrimEnd('\') + '\log.txt' }

            $newCfg = @{
                DestRoot     = $dest
                LogFile      = $log
                Sources      = @($s.SourcesList.Items | ForEach-Object { [string]$_ })
                ExcludeDirs  = @($s.ExDirsList.Items | ForEach-Object { [string]$_ })
                ExcludeFiles = @($s.ExFilesList.Items | ForEach-Object { [string]$_ })
                Threads      = [int]$s.ThreadsSlider.Value
                Retries      = [int]$s.RetriesSlider.Value
                Wait         = [int]$s.WaitSlider.Value
                Restartable  = [bool]$s.RestartCheck.IsChecked
                FatTime      = [bool]$s.FatCheck.IsChecked
                XJ           = [bool]$s.JunctionCheck.IsChecked
                XS           = [bool]$s.SystemCheck.IsChecked
                DesktopIni   = [bool]$s.IniCheck.IsChecked
            }

            $newCfg.Schedule = Read-ScheduleFields
            if ($newCfg.Schedule.SignedOut) {
                # Mapped drive letters belong to a signed-in session, so these would silently be missing
                foreach ($path in (@($dest) + $newCfg.Sources)) {
                    if ($path -notmatch '^[A-Za-z]:') { continue }
                    if ((New-Object System.IO.DriveInfo $path.Substring(0, 1)).DriveType -eq 'Network') {
                        $s.Tabs.SelectedIndex = 0
                        throw "$path is on a mapped network drive, which is not there when nobody is signed in. Use its \\server\share path instead."
                    }
                }
            }

            # Remembered backup drive: kept when the destination is unchanged, re-read when it was changed here
            $oldCfg = Get-Config -Raw
            if ($dest -ieq [string]$oldCfg.DestRoot) {
                $newCfg.DriveId = $oldCfg.DriveId
            } elseif ($dest -match '^[A-Za-z]:') {
                $newCfg.DriveId = [string](Get-DriveId $dest)
            } else {
                $newCfg.DriveId = ''
            }

            Save-Config $newCfg
            $script:settingsSaved = $true
            $task = Get-BackupTask
            if (Test-ScheduleChange $oldCfg.Schedule $newCfg.Schedule $task) {
                $script:scheduleBusy = $true
                $s.Window.IsEnabled = $false
                try {
                    Update-BackupSchedule $oldCfg.Schedule $newCfg.Schedule $task
                } catch {
                    # The Windows task is unchanged, so keep the saved schedule in step with it
                    $why = $_.Exception.Message
                    $newCfg.Schedule = $oldCfg.Schedule
                    Save-Config $newCfg
                    $s.Tabs.SelectedIndex = 1
                    throw ("Everything else was saved, but the schedule was not changed: " + $why)
                } finally {
                    $script:scheduleBusy = $false
                    $s.Window.IsEnabled = $true
                }
            }
            $s.Window.Close()
        } catch {
            $s.ErrorText.Text = $_.Exception.Message
        }
    })

    return $win
}

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [timespan]::FromMilliseconds(250)
$timer.Add_Tick({
    try { Step-Run } catch { Stop-WithError $_.Exception.Message }
})

$ui.StartButton.Add_Click({ Start-Backup })
$script:lastErrors = @()
$ui.ErrorsButton.Add_Click({ try { Show-ErrorsDialog } catch { Set-Status $_.Exception.Message 'Red' } })

# Destination dropdown: the list is refreshed each time it opens, picking a drive saves it
$script:destLoading = $false
$ui.DestBox.Add_DropDownOpened({
    try { Update-Dest (Get-ConfigLoose) } catch {}
})
$ui.DestBox.Add_SelectionChanged({
    if ($script:destLoading -or $script:run) { return }
    $picked = $ui.DestBox.SelectedItem
    if (-not $picked) { return }
    try {
        $letter = [string]$picked.Tag
        if (-not (Get-DriveId $letter)) {
            Set-Status "$($letter): is not connected." 'Yellow'
            Update-Dest (Get-ConfigLoose)
            return
        }
        Set-Destination $letter
        $cfg = Get-ConfigLoose
        Update-Dest $cfg
        Update-Info
        Set-Status "Backup drive set to $($letter):" 'Text'
    } catch { Set-Status $_.Exception.Message 'Red' }
})
$ui.CancelButton.Add_Click({ Stop-Backup })

$ui.ConfigButton.Add_Click({
    try {
        $settings = New-SettingsWindow
        [void]$settings.ShowDialog()
        if ($script:settingsSaved) {
            $cfg = Get-Config
            Reset-Rows $cfg
            Update-Dest $cfg
            Reset-Progress
            $ui.ErrorsButton.Visibility = 'Collapsed'
            Set-Status ("Settings saved. " + $cfg.Sources.Count + " folder(s) to back up.")
            Update-Info
        }
    } catch { Set-Status $_.Exception.Message 'Red' }
})

$ui.LogButton.Add_Click({
    try {
        $log = $script:lastLog
        if (-not $log) { $log = (Get-Config).LogFile }
        if ($log -and (Test-Path -LiteralPath $log)) {
            Start-Process notepad.exe -ArgumentList ('"' + $log + '"')
        } else {
            Set-Status "No log yet. It is created after the first backup." 'Dim'
        }
    } catch { Set-Status $_.Exception.Message 'Red' }
})

# Dark title bar and window icon
$window.Add_SourceInitialized({
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $window).Handle
        if (-not $script:isLight) { [SBNative]::DarkTitle($hwnd) }
    } catch {}
    try {
        $iconFile = Join-Path $script:appDir "icon.ico"
        if ($script:exePath) {
            $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($script:exePath)
        } elseif (Test-Path -LiteralPath $iconFile) {
            $ico = New-Object System.Drawing.Icon $iconFile
        }
        if ($ico) {
            $window.Icon = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
                $ico.Handle, [System.Windows.Int32Rect]::Empty,
                [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
        }
    } catch {}
})

# Open at the size the window had when it was last closed, kept within the screen
try {
    $savedSize = Get-WindowSize
    if ($savedSize) {
        $area = [System.Windows.SystemParameters]::WorkArea
        $window.Width = [math]::Max($window.MinWidth, [math]::Min($area.Width, $savedSize.Width))
        $window.Height = [math]::Max($window.MinHeight, [math]::Min($area.Height, $savedSize.Height))
    }
} catch {}

# Remember the size on close. A maximized window stores the size it restores to
$window.Add_Closed({
    try {
        if ($window.WindowState -eq 'Normal') {
            $w = $window.ActualWidth; $h = $window.ActualHeight
        } else {
            $w = $window.RestoreBounds.Width; $h = $window.RestoreBounds.Height
        }
        if ($w -gt 0 -and $h -gt 0 -and -not [double]::IsInfinity($w) -and -not [double]::IsInfinity($h)) {
            Set-WindowSize ([int][math]::Round($w)) ([int][math]::Round($h))
        }
    } catch {}
})

# Closing mid-run asks first, then cancels cleanly
$window.Add_Closing({
    param($sender, $e)
    if ($script:run) {
        $answer = [System.Windows.MessageBox]::Show($window, "A backup is running. Cancel it and close?", "Evencopy", 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { $e.Cancel = $true; return }
        Stop-Backup
    }
})

# Initial state from config.ini
try {
    $startCfg = Get-Config
    $startNote = ''
    if (-not $script:autoMode -and -not $script:helperMode) {
        # Same drive under a new letter: follow it before anything is shown
        $startState = Sync-Destination $startCfg
        if ($startState.State -eq 'moved') {
            $startCfg = Get-Config
            $startNote = " Your backup drive is now $($startState.NewLetter): (was $($startState.Letter):)."
        }
    }
    Reset-Rows $startCfg
    Update-Dest $startCfg
    if ((Get-DestState $startCfg).State -eq 'none') {
        Set-Status "Choose a backup drive at the top right, then add your folders in Settings."
    } else {
        Set-Status ("Ready. " + $startCfg.Sources.Count + " folder(s) to back up." + $startNote)
    }
} catch {
    Set-Status $_.Exception.Message 'Red'
}

# Last / next backup line is filled in once the window is on screen, so opening stays instant
$window.Add_ContentRendered({ Update-Info })

# Tray notification for scheduled runs, clicking it opens the app
function Show-Notice {
    param([string]$title, [string]$text)
    # Nobody is signed in: there is no desktop to notify
    if (-not [System.Environment]::UserInteractive) { return }
    $tray = New-Object System.Windows.Forms.NotifyIcon
    try {
        if ($script:exePath) {
            $tray.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($script:exePath)
        } else {
            $tray.Icon = [System.Drawing.SystemIcons]::Warning
        }
        $tray.Text = 'Evencopy'
        $tray.Visible = $true
        $script:noticeClicked = $false
        $tray.Add_BalloonTipClicked({ $script:noticeClicked = $true })
        $tray.ShowBalloonTip(15000, $title, $text, [System.Windows.Forms.ToolTipIcon]::Warning)
        # Keep the icon alive long enough for the notification to be seen and clicked
        $until = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $until -and -not $script:noticeClicked) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }
        if ($script:noticeClicked -and $script:exePath) { Start-Process -FilePath $script:exePath }
    } finally {
        $tray.Visible = $false
        $tray.Dispose()
    }
}

# Scheduled run: back up with no window, stay silent unless something went wrong
function Invoke-AutoRun {
    Start-Backup
    if ($script:run) {
        $script:autoLoop = $true
        [System.Windows.Threading.Dispatcher]::Run()
    } elseif (-not $script:lastOutcome) {
        # Never started. A missing drive or an overlapping run is normal and stays quiet
        if ($script:startFailure -in @('nodrive', 'locked', 'wrongdrive')) { return }
        Show-Notice "Backup could not start" $ui.StatusText.Text
        return
    }
    switch ($script:lastOutcome) {
        'errors'   { Show-Notice "Backup finished with errors" $script:lastMessage }
        'mismatch' { Show-Notice "Backup finished with warnings" $script:lastMessage }
        'stopped'  { Show-Notice "Backup stopped" $script:lastMessage }
    }
}

# The window is skipped by scheduled runs, and when a test harness loads the script
if ($env:EVENCOPY_NOUI) { }
elseif ($script:helperMode) { [System.Environment]::Exit([int](@(Invoke-ScheduleHelper $script:startArgs)[-1])) }
elseif ($script:autoMode) { Invoke-AutoRun }
else { [void]$window.ShowDialog() }
