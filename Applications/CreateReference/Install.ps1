<#
.SYNOPSIS
    Creates a reference image by running sysprep and preparing for capture
.DESCRIPTION
    This script prepares a Windows installation as a reference image by:
    1. Running sysprep to generalize the system
    2. System will shutdown and boot into WinPE for capture
    3. (Capture will be performed from WinPE environment)
#>

[CmdletBinding()]
param(
    [string]$SysprepAnswerFile = "$PSScriptRoot\unattend-sysprep.xml",
    [string]$CaptureScriptPath = (Join-Path $(if ($env:NDT_SHAREROOT) { $env:NDT_SHAREROOT } else { 'Z:\' }) 'Applications\CreateReference\Capture-ReferenceImage.ps1')
)

# Transcript + copies of the sysprep logs go to the deployment log folder, which Step 1 below keeps when it wipes
# Windows\Temp. The capture excludes this folder from the WIM.
$logDir = 'C:\Windows\Temp\DeploymentLogs'
$null = New-Item -Path $logDir -ItemType Directory -Force -ErrorAction SilentlyContinue
try { Start-Transcript -Path (Join-Path $logDir 'CreateReference-Install.log') -Append -Force | Out-Null } catch { Write-Warning "Could not start transcript: $_" }

function Save-SysprepLog {
    # .NET copy inside try/catch: once sysprep has removed the console host, Copy-Item throws a host error
    # that -ErrorAction SilentlyContinue does not suppress.
    $panther = "$env:SystemRoot\System32\Sysprep\Panther"
    foreach ($name in 'setupact.log', 'setuperr.log') {
        try { [System.IO.File]::Copy((Join-Path $panther $name), (Join-Path $logDir "sysprep-$name"), $true) } catch { }
    }
}

# File log that does not depend on the console: sysprep removes the Windows Terminal package, which can take
# the console (and with it the transcript and every Write-Output) down mid-run. Never throws.
$stepLog = Join-Path $logDir 'CreateReference-Steps.log'
function Write-RefLog {
    param([string]$Message)
    try { Add-Content -Path $stepLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message" -ErrorAction SilentlyContinue } catch { }
    try { Write-Output $Message } catch { }
}

# Runs bcdedit without PowerShell's native-command launch: after sysprep the console is gone and `& bcdedit`
# fails with 0xE9 (getting the console mode). A .NET Process with redirected handles does not need a console.
function Invoke-Bcdedit {
    param([string[]]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = "$env:SystemRoot\System32\bcdedit.exe"
    $psi.Arguments              = ($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $text = $proc.StandardOutput.ReadToEnd() + $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return $text.Trim()
    } catch {
        return "bcdedit failed to run: $_"
    }
}

Write-Output "========================================"
Write-Output "Reference Image Creation Script"
Write-Output "========================================"
Write-Output ""

# Verify running as Administrator
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Error "This script must be run as Administrator"
    exit 1
}

# Display current system information
Write-Output "Current System Information:"
Write-Output "  Computer Name: $env:COMPUTERNAME"
Write-Output "  OS Version: $((Get-CimInstance Win32_OperatingSystem).Caption)"
Write-Output "  Build Number: $((Get-CimInstance Win32_OperatingSystem).BuildNumber)"
Write-Output ""

# Confirm before proceeding
Write-Warning "This script will generalize this system and reboot it into WinPE automatically."
Write-Warning "WinPE will capture the image unattended. No manual interaction is required."
Write-Output ""

# Step 1: Prepare for sysprep
Write-Output ""
Write-Output "Step 1: Preparing for Sysprep..."
Write-Output "--------------------------------------"

# Clean up temporary files
Write-Output "Cleaning temporary files (keeping $logDir)..."
try {
    # $env:TEMP can be C:\Windows\Temp itself (e.g. when run as SYSTEM), so the log folder is skipped in both.
    foreach ($tempDir in @($env:TEMP, 'C:\Windows\Temp') | Select-Object -Unique) {
        Get-ChildItem -Path $tempDir -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $logDir } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Output "  [OK] Temporary files cleaned"
} catch {
    Write-Warning "  Some temporary files could not be removed: $_"
}

# Clear event logs (optional). Output is discarded: wevtutil printed a blank line per log into the transcript, and
# protected logs (e.g. LiveId) are expected to refuse, so only a count of those is reported.
Write-Output "Clearing event logs..."
try {
    $evtFailed = 0
    foreach ($evtLog in @(wevtutil.exe el)) {
        wevtutil.exe cl $evtLog 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { $evtFailed++ }
    }
    Write-Output "  [OK] Event logs cleared ($evtFailed protected logs skipped)"
} catch {
    Write-Warning "  Could not clear all event logs: $_"
}

# Step 2: Prepare the automation flag for PE capture
Write-Output ""
Write-Output "Step 2: Preparing automation flag..."
Write-Output "--------------------------------------"

# The flag file marks "continue in WinPE": WinPE (install.ps1) sees it on the reference disk and runs the
# deployment group's WinPE steps (capture, move, wipe) instead of deploying. It is only written right
# before the reboot (Step 7) so a failure in any earlier step cannot leave a stale flag behind
# that would hijack the next WinPE boot of this machine.
$captureFlagFile = "C:\DeployCapture.flag"
$captureFlagContent = @{
    Action = "ContinueInWinPE"
    CreatedDate = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
}

# Remove a stale flag from a previously failed run
Remove-Item -Path $captureFlagFile -Force -ErrorAction SilentlyContinue
Write-Output "  [OK] Capture flag prepared (written just before reboot)"

# Step 3: Extract WinPE files from ISO (done BEFORE sysprep so we can validate early)
# BCD is configured AFTER sysprep completes - sysprep's generalize pass resets custom
# BCD entries on Vista+, so writing BCD before sysprep would be wiped on reboot.
Write-Output ""
Write-Output "Step 3: Extracting WinPE files from ISO..."
Write-Output "--------------------------------------"

$bootDrive  = $env:SystemDrive          # C:
$wimDest    = "$bootDrive\sources\boot.wim"
$sdiDest    = "$bootDrive\Boot\boot.sdi"
$guidFile   = "$bootDrive\WinPE-BCD-GUID.txt"

# Firmware: 1 = BIOS (Gen 1), 2 = UEFI (Gen 2). Decides which WinPE loader the BCD entry points at.
# The PEFirmwareType registry value and %firmware_type% only exist inside WinPE, so ask the kernel (Windows 8 / 2012 and later).
if (-not ('NDT.FirmwareInfo' -as [type])) {
    Add-Type -Namespace NDT -Name FirmwareInfo -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool GetFirmwareType(out uint firmwareType);'
}
[uint32]$firmwareType = 0
if (-not [NDT.FirmwareInfo]::GetFirmwareType([ref]$firmwareType) -or $firmwareType -notin 1, 2) {
    Write-Error "Could not detect firmware type (GetFirmwareType returned $firmwareType)"
    exit 1
}
$isUEFI = ($firmwareType -eq 2)
Write-Output "  Firmware: $(if ($isUEFI) { 'UEFI (Gen 2)' } else { 'BIOS (Gen 1)' })"

# The ISO matching the firmware: it is also the media the VM needs for the unattended boot into WinPE after the capture
# (boot2026-uefi.iso has no "press any key" prompt). boot.wim and boot.sdi are the same in both.
$shareRoot = if ($env:NDT_SHAREROOT) { $env:NDT_SHAREROOT } else { 'Z:\' }
$isoPath = Join-Path $shareRoot $(if ($isUEFI) { 'Boot\boot2026-uefi.iso' } else { 'Boot\boot2026.iso' })
Write-Output "  Boot ISO: $isoPath"

if (-not (Test-Path $isoPath)) {
    Write-Error "ISO not found at $isoPath (build it with New-NDTPEImage)"
    exit 1
}
try {
    $null = Mount-DiskImage -ImagePath $isoPath -ErrorAction Stop

    # The drive letter can be assigned a moment after Mount-DiskImage returns (Get-Volume then reports an empty
    # letter, which made the path ":\Boot\boot.sdi"). Wait for it; fall back to the volume GUID path, which works
    # for Test-Path/Copy-Item without a letter.
    $isoRoot = $null
    for ($try = 0; $try -lt 30 -and -not $isoRoot; $try++) {
        $isoVol = Get-DiskImage -ImagePath $isoPath | Get-Volume
        if ($isoVol -and [int][char]$isoVol.DriveLetter -ne 0) { $isoRoot = "$($isoVol.DriveLetter):\" }
        elseif ($try -ge 10 -and $isoVol -and $isoVol.Path) { $isoRoot = $isoVol.Path }
        else { Start-Sleep -Seconds 1 }
    }
    if (-not $isoRoot) {
        Write-Error "The mounted ISO $isoPath has no drive letter or volume path after 30 s"
        exit 1
    }
    Write-Output "  ISO mounted at: $isoRoot"

    $sdiSource = Join-Path $isoRoot 'Boot\boot.sdi'
    $wimSource = Join-Path $isoRoot 'sources\boot.wim'
    foreach ($f in @($sdiSource, $wimSource)) {
        if (-not (Test-Path $f)) {
            Write-Error "Expected file not found inside ISO: $f"
            Dismount-DiskImage -ImagePath $isoPath | Out-Null
            exit 1
        }
    }

    New-Item -ItemType Directory -Force -Path "$bootDrive\Boot"    | Out-Null
    New-Item -ItemType Directory -Force -Path "$bootDrive\sources" | Out-Null

    Copy-Item -Path $sdiSource -Destination $sdiDest -Force
    Write-Output "  [OK] boot.sdi copied to $sdiDest"

    Copy-Item -Path $wimSource -Destination $wimDest -Force
    Write-Output "  [OK] boot.wim copied to $wimDest ($([math]::Round((Get-Item $wimDest).Length/1MB)) MB)"

} catch {
    Write-Error "Failed to extract WinPE files from ISO: $_"
    exit 1
} finally {
    Dismount-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue | Out-Null
}

# Step 4: Pre-flight checks
Write-Output ""
Write-Output "Step 4: Pre-flight checks..."
Write-Output "--------------------------------------"

# Verify capture script exists
if (Test-Path $CaptureScriptPath) {
    Write-Output "  [OK] Capture script: $CaptureScriptPath"
} else {
    Write-Error "  [ERROR] Capture script not found!"
    Write-Error "  PE environment will not be able to run capture!"
    exit 1
}

# Step 5: Run Sysprep with /quit
# /quit generalizes the OS (same as /reboot or /shutdown) but exits sysprep
# WITHOUT rebooting. This lets us configure the BCD AFTER generalize completes
# so sysprep cannot wipe our custom boot entry.
Write-Output ""
Write-Output "Step 5: Running Sysprep (/quit - no reboot yet)..."
Write-Output "--------------------------------------"

$sysprepPath = "$env:SystemRoot\System32\Sysprep\sysprep.exe"
if (-not (Test-Path $sysprepPath)) {
    Write-Error "Sysprep not found at: $sysprepPath"
    exit 1
}

$sysprepArgs = @("/generalize", "/oobe", "/quit")

if (Test-Path $SysprepAnswerFile) {
    Write-Output "  Using sysprep answer file: $SysprepAnswerFile"
    $sysprepArgs += "/unattend:$SysprepAnswerFile"
} else {
    Write-Warning "  No sysprep answer file found at: $SysprepAnswerFile"
}

Write-Output "  Sysprep command: $sysprepPath $($sysprepArgs -join ' ')"
Write-Output ""

Write-Output "========================================"
Write-Output "FULLY AUTOMATED CAPTURE - MDT Style!"
Write-Output "========================================"
Write-Output ""
Write-Output "The system will:"
Write-Output "  1. Generalize with Sysprep (/quit - no reboot yet)"
Write-Output "  2. Configure BCD after sysprep so nothing can wipe it"
Write-Output "  3. Reboot - Windows Boot Manager boots WinPE from local disk"
Write-Output "  4. WinPE sees DeployCapture.flag and continues the group's WinPE steps (DeploymentGroups.json)"
Write-Output "  5. Capture, move the WIM to Operating Systems, wipe the disk and shut down"
Write-Output ""
Write-Output "NO MANUAL INTERVENTION REQUIRED."
Write-Output ""

Start-Sleep -Seconds 3

try {
    Write-RefLog "Starting sysprep..."
    # Start-Process does not set $LASTEXITCODE (it would hold a stale wevtutil/bcdedit value), so read the process exit code.
    # Not -Wait: while sysprep runs, its latest setupact.log line is logged every 15 s, so a stall shows where it stopped.
    $sysprepProc = Start-Process -FilePath $sysprepPath -ArgumentList $sysprepArgs -NoNewWindow -PassThru
    $null = $sysprepProc.Handle   # keeps ExitCode readable after exit
    $sysprepLog  = "$env:SystemRoot\System32\Sysprep\Panther\setupact.log"
    $lastLogLine = ''
    while (-not $sysprepProc.HasExited) {
        Start-Sleep -Seconds 15
        $tail = if (Test-Path $sysprepLog) { Get-Content -Path $sysprepLog -Tail 1 -ErrorAction SilentlyContinue }
        if ($tail -and $tail -ne $lastLogLine) {
            Write-RefLog "  [sysprep] $tail"
            $lastLogLine = $tail
        }
    }
    Save-SysprepLog
    Write-RefLog "  Sysprep exited with code $($sysprepProc.ExitCode)"
    if ($sysprepProc.ExitCode -ne 0) {
        Write-RefLog "Sysprep failed - see $logDir\sysprep-setuperr.log (copy of $env:SystemRoot\System32\Sysprep\Panther\setuperr.log)"
        exit 1
    }
    Write-RefLog "  [OK] Sysprep generalise complete (system NOT yet rebooted)"
} catch {
    Save-SysprepLog
    Write-RefLog "Sysprep failed: $_ - see $logDir\sysprep-setuperr.log"
    exit 1
}

# Step 6: Configure BCD now - AFTER sysprep has finished generalising
# Writing BCD here means sysprep can no longer touch it before the reboot.
# From here on only Write-RefLog is used (the console may be gone after sysprep).
Write-RefLog ""
Write-RefLog "Step 6: Configuring BCD for WinPE boot..."

# Always delete and recreate {ramdiskoptions} to avoid stale data from previous runs
$null = Invoke-Bcdedit '/delete', '{ramdiskoptions}'
$out = Invoke-Bcdedit '/create', '{ramdiskoptions}', '/d', 'Ramdisk Options'                    ; Write-RefLog "  create ramdiskoptions: $out"
$out = Invoke-Bcdedit '/set', '{ramdiskoptions}', 'ramdisksdidevice', "partition=$bootDrive"  ; Write-RefLog "  set ramdisksdidevice : $out"
$out = Invoke-Bcdedit '/set', '{ramdiskoptions}', 'ramdisksdipath', '\Boot\boot.sdi'          ; Write-RefLog "  set ramdisksdipath   : $out"

$createOut = Invoke-Bcdedit '/create', '/d', 'WinPE Capture', '/application', 'OSLOADER'
Write-RefLog "  create OSLOADER      : $createOut"
$winpeGuid = [regex]::Match($createOut, '\{[0-9a-fA-F-]{36}\}').Value
if (-not $winpeGuid) {
    Write-RefLog "bcdedit /create failed: $createOut"
    exit 1
}

$ramdisk = "ramdisk=[$bootDrive]\sources\boot.wim,{ramdiskoptions}"
# UEFI boots winload.efi (inside boot.wim); the BIOS path is the one the Gen 1 version of this script used.
$winload = if ($isUEFI) { '\Windows\System32\Boot\winload.efi' } else { '\Windows\System32\winload.exe' }
Write-RefLog "  firmware      : $(if ($isUEFI) { 'UEFI' } else { 'BIOS' }) -> loader $winload"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'device',     $ramdisk                    ; Write-RefLog "  set device    : $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'path',       $winload                    ; Write-RefLog "  set path      : $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'osdevice',   $ramdisk                    ; Write-RefLog "  set osdevice  : $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'systemroot', '\Windows'                  ; Write-RefLog "  set systemroot: $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'detecthal',  'Yes'                       ; Write-RefLog "  set detecthal : $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'winpe',      'Yes'                       ; Write-RefLog "  set winpe     : $out"
$out = Invoke-Bcdedit '/set', $winpeGuid, 'nx',         'OptIn'                     ; Write-RefLog "  set nx        : $out"

$out = Invoke-Bcdedit '/displayorder', $winpeGuid, '/addfirst' ; Write-RefLog "  displayorder  : $out"
$out = Invoke-Bcdedit '/default', $winpeGuid                   ; Write-RefLog "  set default   : $out"
$out = Invoke-Bcdedit '/timeout', '5'                          ; Write-RefLog "  set timeout   : $out"

Set-Content -Path $guidFile -Value $winpeGuid -Force
Write-RefLog "  [OK] BCD entry $winpeGuid set as default"
Write-RefLog "  [OK] GUID saved to $guidFile"
Invoke-Bcdedit '/enum', 'all' | Set-Content -Path (Join-Path $logDir 'bcdedit-enum-all.txt') -ErrorAction SilentlyContinue

# Step 7: Write the capture flag, then reboot - BCD is now set, nothing left to wipe it
Write-RefLog ""
Write-RefLog "Step 7: Writing capture flag and rebooting into WinPE..."

try {
    $captureFlagContent | ConvertTo-Json | Set-Content -Path $captureFlagFile -Force -ErrorAction Stop
    Write-RefLog "  [OK] Capture flag created: $captureFlagFile"
} catch {
    Write-RefLog "Could not create capture flag file: $_"
    exit 1
}
Write-RefLog "  Rebooting in 10 seconds. WinPE continues with the capture steps automatically."
Start-Sleep -Seconds 10
try { Stop-Transcript | Out-Null } catch { }
Restart-Computer -Force
