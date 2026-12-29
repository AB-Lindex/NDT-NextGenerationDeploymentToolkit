# NDT  - Next Deployment Tool for 2026 Unattended Deployment.
# This script runs in Windows PE after PXE boot (or ISO boot), and performs the following steps:
# 1. Maps the deployment share using credentials from settings file
# 2. Checks for capture mode (if DeployCapture.flag exists on any drive) and runs capture script if in capture mode
# 3. Partitions and formats the disk using diskpart script
# 4. Validates MAC address against CustomSettings.json and retrieves machine configuration
# 5. Applies the OS image to C: drive using Dism
# 6. Copies install2026.ps1 to C:\ and prepares unattend.xml based on machine configuration
# 7. Applies unattend.xml to the offline image
# Check if this is a capture operation (reference image creation)
# Must be checked BEFORE diskpart to avoid wiping the reference system

# ------------------------------------------------------------------
# Logging. The target disk does not exist yet (it is not partitioned), so we start
# logging to the WinPE RAM drive (X:) and copy the log into the deployment folder once the
# image is applied (see "DeploymentLogs" below). This mirrors the Write-Log used
# by install2026.ps1 / Install-NDT.ps1 so all three phases log the same way.
# ------------------------------------------------------------------
$script:LogPath = 'X:\install.log'
function Write-Log {
    param(
        [string]$Message,
        [string]$ForegroundColor = 'White',
        [string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    if ($script:LogPath) {
        try { Add-Content -Path $script:LogPath -Value "$ts [$Level] $Message" -ErrorAction Stop } catch { }
    }
    switch ($Level) {
        'WARN'  { Write-Warning $Message }
        'ERROR' { Write-Host $Message -ForegroundColor Red }
        default { Write-Host $Message -ForegroundColor $ForegroundColor }
    }
}

# Read by Copy-Install.ps1 so the FinishAction prompt can show total deployment duration.
$env:NDT_DEPLOY_START = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

# The one place the deployment folder is defined: everything NDT keeps on the target (install2026.ps1,
# settings.json, logs, step state, flags) lives here, never in C:\temp. install2026.ps1 uses its own
# folder, Install-NDT.ps1 gets it as -DeployDir and steps see $env:NDT_DEPLOYDIR.
$deployDirRel = 'Windows\Temp\DeploymentLogs'
# Plain string, not Join-Path: Join-Path throws when C: does not exist yet (blank disk on new hardware).
$deployDir    = "C:\$deployDirRel"

# The share root is where this script lives (Scripts\unattend2026 on the share), so no script needs to know the
# drive letter; the launcher maps Z: unless NDTDeployDrive in Sections.json says otherwise. $shareDrive is only
# needed to remap the drive when the machine's deploy section names another share. Steps see $env:NDT_SHAREROOT.
$shareRoot  = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$shareDrive = if ($shareRoot -match '^([A-Za-z]:)') { $Matches[1].ToUpper() } else { 'Z:' }
$env:NDT_SHAREROOT = $shareRoot

$sysIP = & "$PSScriptRoot\Get-IPAddress.ps1"
if (-not $sysIP) { $sysIP = 'unknown' }
Write-Log 'install.ps1 (WinPE) started' -ForegroundColor Cyan
Write-Log '-----------------------------------' -ForegroundColor Cyan
Write-Log "Hostname : $env:COMPUTERNAME"
Write-Log "User     : $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Write-Log "PS Ver   : $($PSVersionTable.PSVersion)"
Write-Log "IP       : $sysIP"
Write-Log "Log file : $script:LogPath (WinPE RAM drive - copied to C:\$deployDirRel after the image is applied)"
Write-Log "DeployStart  : $env:NDT_DEPLOY_START" -ForegroundColor Gray
Write-Log "DeployDirRel : $deployDirRel" -ForegroundColor Gray
Write-Log "DeployDir    : $deployDir" -ForegroundColor Gray
Write-Log "ScriptRoot   : $PSScriptRoot" -ForegroundColor Gray
Write-Log '-----------------------------------' -ForegroundColor Cyan

# ------------------------------------------------------------------
# WinPE progress reporting to the NDT Monitor (best-effort, never blocks).
# $script:MonitorUrl / PEMac / PEComputername are populated after the MAC is
# validated below. Until then these calls are no-ops.
# ------------------------------------------------------------------
$script:MonitorUrl     = $null
$script:PEMac          = $null
$script:PEComputername = $null
function Send-PEProgress {
    param(
        [string]$Description,
        [int]$Percent = 0,
        [string]$Status = 'WinPE',
        [int]$Completed = 0,
        [int]$Total = 0
    )
    if (-not $script:MonitorUrl) { return }
    # Non-critical: a monitor outage is logged (last attempt only) and never blocks deployment.
    $null = Send-NDTMonitorProgress -MonitorUrl $script:MonitorUrl -Computername ([string]$script:PEComputername) -MAC ([string]$script:PEMac) `
        -Phase WinPE -Status $Status -Description $Description -Group 'WinPE' -Percent $Percent -Completed $Completed -Total $Total `
        -MaxAttempts 2 -Log { param($Message, $Level) Write-Log $Message -Level $Level }
}

Write-Log "Checking for capture mode..." -ForegroundColor Cyan
$captureMode = $false
$referenceDrive = $null

$volumes = Get-Volume | Where-Object {$_.DriveLetter -and $_.FileSystemLabel -ne "System Reserved"}
Write-Log "Volumes to scan : $(if ($volumes) { ($volumes | ForEach-Object { "$($_.DriveLetter):" }) -join ' ' } else { '(none - blank disk)' })" -ForegroundColor Gray
foreach ($vol in $volumes) {
    $flagFile = "$($vol.DriveLetter):\DeployCapture.flag"
    Write-Log "  Checking $flagFile" -ForegroundColor Gray
    if (Test-Path $flagFile) {
        Write-Log "Capture mode detected on drive $($vol.DriveLetter):" -ForegroundColor Yellow
        $referenceDrive = $vol.DriveLetter
        $captureMode = $true
        break
    }
}

if ($captureMode) {
    # CreateReference\Install.ps1 (the sysprep step) wrote the flag just before rebooting into this WinPE.
    # The rest of the reference session (capture, move, wipe) is not built in here: it is the machine's
    # own DeploymentGroups steps marked "Phase": "WinPE", run after the configuration is validated below.
    Write-Log "Reference session: DeployCapture.flag on drive ${referenceDrive}: - the WinPE steps of the machine's deployment groups continue here" -ForegroundColor Green
} else {
    Write-Log "Running normal deployment..." -ForegroundColor Cyan
}
# read-host "Press Enter to start deployment..."

# Detect firmware type: 1 = BIOS (Gen 1), 2 = UEFI (Gen 2)
# Done early so we can report it, but disk is NOT touched until all validations pass.
$firmwareType = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control" -Name "PEFirmwareType" -ErrorAction SilentlyContinue).PEFirmwareType
$isUEFI = ($firmwareType -eq 2)
Write-Log "Firmware type: $(if ($isUEFI) { 'UEFI (Gen 2)' } else { 'BIOS (Gen 1)' }) (PEFirmwareType=$firmwareType)" -ForegroundColor Cyan

# Detect hardware (physical/virtual, vendor, model) and show it alongside the other
# pre-flight info. Best-effort - never blocks deployment.
$hardware = & (Join-Path $PSScriptRoot 'Get-Hardware.ps1')
if ($hardware) {
    Write-Log "Hardware  : $(if ($hardware.IsVM) { "Virtual ($($hardware.Platform))" } else { 'Physical' })" -ForegroundColor Cyan
    Write-Log "  Vendor  : $($hardware.Make)" -ForegroundColor Gray
    Write-Log "  Model   : $($hardware.Model)" -ForegroundColor Gray
    Write-Log "  Serial  : $($hardware.SerialNumber)" -ForegroundColor Gray
    Write-Log "  BIOS    : $($hardware.BiosVersion)" -ForegroundColor Gray
    Write-Log "  Detected: $($hardware.DetectionMethod)$(if ($hardware.CpuidHypervisor) { " (CPUID: $($hardware.CpuidHypervisor))" })" -ForegroundColor Gray
}

# ------------------------------------------------------------------
# STEP 1 - Validate MAC address
# ------------------------------------------------------------------
$macAddress = & (Join-Path $PSScriptRoot 'Get-MACAddress.ps1')
Write-Log "MAC address : $macAddress" -ForegroundColor Cyan

# Machine config = CustomSettings.json merged with Control\Projects\**\*.json on the share
# currently mapped. A duplicate MAC, an invalid JSON file or an unknown MAC is reported here,
# before the disk is touched, and retried after the operator fixes the file. The lookup code
# lives in the NDT module on the share (install\NDT), not in the PE image.
function Get-PEMachineConfig {
    while ($true) {
        $source = @{}
        try {
            $all = Get-NDTMachine -LocalPath $shareRoot -SourceMap $source
        } catch {
            Write-Log "ERROR: $($_.Exception.Message)" -Level ERROR
            $null = Read-Host "Fix the configuration on the share, then press Enter to retry"
            continue
        }

        if ($all.$macAddress) {
            Write-Log "Machine config source: Control\$($source[$macAddress.ToUpper()])" -ForegroundColor Gray
            return $all.$macAddress
        }

        Write-Log "ERROR: MAC address '$macAddress' not found in CustomSettings.json or Control\Projects" -Level ERROR
        Write-Log "Available MAC addresses in configuration:" -ForegroundColor Yellow
        $all.PSObject.Properties | ForEach-Object {
            Write-Log "  $($_.Name)  ($($source[$_.Name]))" -ForegroundColor Gray
        }
        # Read-Host returns the typed text; inside a function that would leak into the return value
        # and turn the machine object into an array (which silently defeats the Install:NO check).
        $null = Read-Host "Press Enter to retry"
    }
}

# SAFETY CHECK - Install:NO prevents accidental disk wipe
function Stop-IfInstallDisabled {
    param($Machine)
    if (Test-NDTInstallDisabled -Machine $Machine) {
        Write-Log "Install is set to NO for MAC: $macAddress ($($Machine.Computername))" -ForegroundColor Yellow
        Write-Log "Deployment is disabled for this machine. Rebooting in 10 seconds..." -ForegroundColor Yellow
        Start-Sleep -Seconds 10
        $null = & (Join-Path $PSScriptRoot 'Wait-F8Shell.ps1') -Log { param($Message, $Level) Write-Log $Message -Level $Level }
        wpeutil Reboot
        exit 0
    }
}

# The machine's deploy section (its "Deploy" key, else 'Deploy') from Sections.json on the share.
# It decides the share for the rest of the deployment, so it must exist and have a Share. The catalog is kept
# in $script:PESections for the later steps, which are handed it instead of reading Sections.json again.
$script:PESections = $null
function Get-PEDeploySection {
    param($Machine)
    $sectionsFile = Join-Path $shareRoot 'Control\Sections.json'
    while ($true) {
        try {
            $script:PESections = Get-Content $sectionsFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $resolved = Resolve-NDTDeploySection -Machine $Machine -SectionCatalog $script:PESections
            if ($resolved.Settings -and $resolved.Settings.Share) { return $resolved }
            $why = if ($resolved.Settings) { 'has no Share' } else { 'was not found' }
            Write-Log "ERROR: deploy section '$($resolved.Name)' $why in $sectionsFile" -Level ERROR
        } catch {
            Write-Log "ERROR: could not read ${sectionsFile}: $($_.Exception.Message)" -Level ERROR
        }
        $null = Read-Host "Fix Sections.json on the share, then press Enter to retry"
    }
}

# UNC path the share drive is mapped to (the PE launcher maps it from X:\Deploy\settings.json).
function Get-PEShareRoot {
    try {
        $unc = (Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$shareDrive'" -ErrorAction Stop).ProviderName
        if ($unc) { return $unc.TrimEnd('\') }
    } catch { }
    try { return ([string](Get-Content 'X:\Deploy\settings.json' -Raw | ConvertFrom-Json).Share).TrimEnd('\') } catch { return $null }
}

# Remap the share drive to another share. The new share is proven reachable first (connection without a
# drive letter), so a failure leaves the drive on the current share; retried until it works.
function Switch-PEShare {
    param([string]$Share, [string]$Username, [string]$ClearPWD)
    while ($true) {
        net use "$Share" /user:"$Username" "$ClearPWD" 2>&1 | Out-Null
        $netExit = $LASTEXITCODE
        if (Test-Path "$Share\Control\CustomSettings.json") {
            net use $shareDrive /delete /yes 2>&1 | Out-Null
            net use $shareDrive "$Share" /user:"$Username" "$ClearPWD" /persistent:no 2>&1 | Out-Null
            $netExit = $LASTEXITCODE
            if (Test-Path (Join-Path $shareRoot 'Control\CustomSettings.json')) {
                Write-Log "$shareDrive remapped to $Share" -ForegroundColor Green
                return
            }
            Write-Log "ERROR: could not map $shareDrive to $Share (net use exit $netExit)" -Level ERROR
        } else {
            Write-Log "ERROR: deploy share $Share is not reachable as $Username (net use exit $netExit)" -Level ERROR
        }
        Write-Log 'The disk has not been touched.' -ForegroundColor Yellow
        $null = Read-Host "Fix the network or the share, then press Enter to retry"
    }
}

try { . "$PSScriptRoot\Import-NDTModule.ps1" }
catch {
    Write-Log "ERROR: $($_.Exception.Message)" -Level ERROR
    Read-Host "Press Enter to exit"
    exit 1
}

$machineConfig = Get-PEMachineConfig
Stop-IfInstallDisabled -Machine $machineConfig
$deployResolved = Get-PEDeploySection -Machine $machineConfig

# ------------------------------------------------------------------
# Deploy share switch (poor man's load balancing). WinPE boots from the share in its boot image;
# when the machine's deploy section names another share, the share drive is remapped to it here - before the
# disk is touched - so the WIM, drivers, PostPEScript, unattend and the first-boot files all come
# from that share. Its own copy of the configuration is then validated again. One hop only.
# ------------------------------------------------------------------
$bootShare   = Get-PEShareRoot
$deployShare = ([string]$deployResolved.Settings.Share).TrimEnd('\')
Write-Log "Boot share     : $(if ($bootShare) { $bootShare } else { '(unknown)' })" -ForegroundColor Gray
Write-Log "Deploy section : $($deployResolved.Name)" -ForegroundColor Gray
Write-Log "Deploy share   : $deployShare" -ForegroundColor Gray

if ($deployShare -ne $bootShare) {
    Write-Log "Deploy share will be $deployShare - switching $shareDrive" -ForegroundColor Cyan
    Switch-PEShare -Share $deployShare -Username $deployResolved.Settings.Username -ClearPWD $deployResolved.Settings.Password

    # Use the module and configuration of the new share from here on.
    while ($true) {
        try {
            Remove-Module -Name ndt -Force -ErrorAction SilentlyContinue
            . "$PSScriptRoot\Import-NDTModule.ps1"
            break
        } catch {
            Write-Log "ERROR: $($_.Exception.Message)" -Level ERROR
            Read-Host "Fix the share, then press Enter to retry"
        }
    }
    Write-Log "Re-validating the configuration on $deployShare..." -ForegroundColor Cyan
    $machineConfig = Get-PEMachineConfig
    Stop-IfInstallDisabled -Machine $machineConfig
    $deployResolved = Get-PEDeploySection -Machine $machineConfig
    $nextShare = ([string]$deployResolved.Settings.Share).TrimEnd('\')
    Write-Log "Deploy section : $($deployResolved.Name) (on $deployShare)" -ForegroundColor Gray
    if ($nextShare -ne $deployShare) {
        # No second switch in WinPE; first boot maps whatever this section says.
        Write-Log "On $deployShare the machine's deploy section '$($deployResolved.Name)' points to $nextShare - first boot will use that share" -Level WARN
    }
} else {
    Write-Log 'Deploy share is the boot share - no switch' -ForegroundColor Gray
}

# The drive letter is site-wide (NDTDeployDrive in the default 'Deploy' section) and was set by the launcher in
# the boot image. Say so when Sections.json asks for something else (e.g. the boot image predates the setting).
foreach ($driveSectionName in @('Deploy', $deployResolved.Name) | Select-Object -Unique) {
    $driveSection = $script:PESections.PSObject.Properties[$driveSectionName]
    if (-not $driveSection) { continue }
    $driveRes = Resolve-NDTDeployDrive -Section $driveSection.Value
    if (-not $driveRes.Valid) {
        Write-Log "Deploy section '$driveSectionName': $($driveRes.Error)" -Level WARN
    } elseif ($driveRes.Raw -and $driveSectionName -ne 'Deploy') {
        Write-Log "Deploy section '$driveSectionName' sets NDTDeployDrive, which is only read from the default 'Deploy' section - ignored" -Level WARN
    } elseif ($driveRes.Raw -and $driveRes.Drive -ne $shareDrive) {
        Write-Log "NDTDeployDrive is $($driveRes.Drive) in Sections.json but this session maps the share to $shareDrive - rebuild the PE boot image (New-NDTPEImage) to apply it" -Level WARN
    }
}

# ------------------------------------------------------------------
# NDT Monitor URL for WinPE-phase progress reporting (best-effort), from the final deploy section.
# ------------------------------------------------------------------
$script:PEMac          = $macAddress
$script:PEComputername = $machineConfig.Computername
Write-Log "Computername   : $script:PEComputername" -ForegroundColor Gray
if ($deployResolved.Settings.MonitorUrl) {
    $script:MonitorUrl = ([string]$deployResolved.Settings.MonitorUrl).TrimEnd('/')
    Write-Log "NDT Monitor    : $script:MonitorUrl" -ForegroundColor Gray
} else {
    Write-Log 'NDT Monitor    : (no MonitorUrl - progress reporting disabled)' -ForegroundColor Gray
}

# ------------------------------------------------------------------
# Running DeploymentGroups steps in WinPE. Shared by the reference-image session below and by the
# PostPEScript group entries; the runner itself (Invoke-NDTPEGroup / Invoke-NDTPEScript) lives in the
# NDT module on the share.
# ------------------------------------------------------------------
$peLog = { param($Message, $Level) Write-Log $Message -Level $Level }

function Get-PECatalog {
    param($Machine)
    try {
        [pscustomobject]@{
            Groups   = Get-Content (Join-Path $shareRoot 'Control\DeploymentGroups.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            Actions  = Get-Content (Join-Path $shareRoot 'Control\DeploymentActions.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            Settings = (Get-NDTEffectiveSetting -Machine $Machine -SectionCatalog $script:PESections).Settings
        }
    } catch {
        Write-Log "ERROR: could not load the group catalogs from ${shareRoot}Control: $($_.Exception.Message)" -Level ERROR
        $null
    }
}

# ------------------------------------------------------------------
# Reference-image session (DeployCapture.flag, written by CreateReference\Install.ps1 right before it
# rebooted into this WinPE): walk the machine's DeploymentGroups again and run the steps whose action
# has "Phase": "WinPE" (capture, move the WIM, wipe the disk). Progress is read from and written to the
# reference disk's install-steps.json, the same file the first-boot step engine used, so the walk
# continues where Windows stopped. The disk is never partitioned or re-imaged from here.
# ------------------------------------------------------------------
if ($captureMode) {
    $env:NDT_TARGETDRIVE  = "${referenceDrive}:"
    $env:NDT_COMPUTERNAME = [string]$machineConfig.Computername
    $stateFile            = "${referenceDrive}:\$deployDirRel\install-steps.json"
    Write-Log "Reference drive : $env:NDT_TARGETDRIVE" -ForegroundColor Cyan
    Write-Log "Step state file : $stateFile $(if (Test-Path $stateFile) { '' } else { '(not found)' })" -ForegroundColor Gray

    $refSteps = 0
    $refStop  = $false
    if (@($machineConfig.PostPEScript | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not ([string]$_).StartsWith('_') }).Count -gt 0) {
        Write-Log 'PostPEScript is not run in a reference session (it runs after an image is applied). Use a DeploymentGroups group with "Phase": "WinPE" actions instead.' -ForegroundColor Yellow
    }
    $refCat   = Get-PECatalog -Machine $machineConfig
    if ($refCat) {
        # Progress is reported over the whole deployment (Windows steps + WinPE steps) so the bar continues
        # where the first-boot engine left it and ends at 100 %. The last WinPE step (wipe) shuts WinPE down,
        # so "Done" is posted before it starts.
        $refGroups = @($machineConfig.DeploymentGroups | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not ([string]$_).StartsWith('_') })
        $refTotal  = 0
        foreach ($rg in $refGroups) {
            $rgDef = $refCat.Groups.PSObject.Properties[[string]$rg]
            if ($rgDef) { $refTotal += @($rgDef.Value.PSObject.Properties | Where-Object { -not $_.Name.StartsWith('_') }).Count }
        }
        foreach ($refGroup in $refGroups) {
            $isLastGroup = ([string]$refGroup -eq [string]$refGroups[-1])
            $refResult = Invoke-NDTPEGroup -GroupName ([string]$refGroup) -GroupCatalog $refCat.Groups -ActionCatalog $refCat.Actions `
                -Settings $refCat.Settings -StateFile $stateFile -WinPEOnly -StopOnFailure -ShareRoot $shareDrive -Log $peLog `
                -OnStep {
                    param($Description, $Done, $Total)
                    $refDone = 0
                    try { $refDone = @((Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json).CompletedSteps | Where-Object { $_ }).Count } catch { $refDone = 0 }
                    $refTotalNow = [Math]::Max($refTotal, $refDone + 1)
                    if ($isLastGroup -and $Done -ge ($Total - 1)) {
                        Send-PEProgress -Description "Reference image captured - $Description" -Status 'Done' -Percent 100 -Completed $refTotalNow -Total $refTotalNow
                    } else {
                        Send-PEProgress -Description $Description -Percent ([int][Math]::Min(99, [Math]::Round(100 * $refDone / $refTotalNow))) -Completed $refDone -Total $refTotalNow
                    }
                } |
                Select-Object -Last 1
            $refSteps += $refResult.Ran + $refResult.Skipped
            if ($refResult.Stopped) { $refStop = $true; break }
        }
    }

    if ($refStop) {
        Send-PEProgress -Description 'A WinPE step failed - the reference disk has NOT been wiped' -Status 'Failed' -Percent 0
        Write-Log 'A WinPE step failed - the reference disk has NOT been wiped. Fix the cause, then reboot to run the remaining steps again.' -Level ERROR
        Read-Host 'Press Enter to exit'
        exit 1
    }
    if ($refSteps -eq 0) {
        Send-PEProgress -Description 'No WinPE step found in the deployment groups' -Status 'Failed' -Percent 0
        Write-Log "DeployCapture.flag is present but no step with Phase WinPE was found in the deployment groups of $macAddress." -Level ERROR
        Write-Log 'Nothing was captured and the disk is untouched. Add the WinPE steps (capture, move, wipe) - the "PE steps" group - to the machine''s DeploymentGroups, after its preparation group.' -Level ERROR
        Read-Host 'Press Enter to exit'
        exit 1
    }
    Send-PEProgress -Description 'Reference image captured' -Status 'Done' -Percent 100 -Completed $refTotal -Total $refTotal
    Write-Log 'Reference session finished' -ForegroundColor Green
    exit 0
}

# ------------------------------------------------------------------
# STEP 2 - Resolve and validate OS / WIM
# ------------------------------------------------------------------
while ($true) {
    $osInfo = & (Join-Path $PSScriptRoot 'Get-OS.ps1') -MACAddress $macAddress -ShareRoot $shareRoot -Machine $machineConfig -SectionCatalog $script:PESections
    if ($osInfo -and $osInfo.Path -and $osInfo.Index) { break }

    Write-Log "ERROR: Could not resolve OS for MAC address: $macAddress" -Level ERROR
    Write-Log "Ensure an OS key is set in the MAC block or a referenced section, and exists in OS.json" -ForegroundColor Yellow
    Write-Log 'The disk has not been touched.' -ForegroundColor Yellow
    Read-Host "Fix the configuration on the share, then press Enter to retry"

    # The MAC block or a section may have been edited (OS, Computername, Install:NO), so reload them.
    $machineConfig = Get-PEMachineConfig
    Stop-IfInstallDisabled -Machine $machineConfig
    $deployResolved = Get-PEDeploySection -Machine $machineConfig
    $script:PEComputername = $machineConfig.Computername
}

$wimPath  = $osInfo.Path
$wimIndex = $osInfo.Index
$osKey    = $osInfo.OsKey

Write-Log "Configuration validated for MAC: $macAddress" -ForegroundColor Green
Write-Log "  OS          : $osKey" -ForegroundColor Cyan
Write-Log "  Computername: $($machineConfig.Computername)" -ForegroundColor Cyan

if (-not (Test-Path $wimPath)) {
    Write-Log "ERROR: WIM file not found at: $wimPath" -Level ERROR
    Write-Log "  OS key   : $osKey" -ForegroundColor Yellow
    Write-Log "  Path     : $wimPath" -ForegroundColor Yellow
    Write-Log "  Index    : $wimIndex" -ForegroundColor Yellow
    Read-Host "Press Enter to exit"
    exit 1
}

Write-Log "  WIM Path : $wimPath" -ForegroundColor Cyan
Write-Log "  WIM Index: $wimIndex" -ForegroundColor Cyan

Send-PEProgress -Description 'Configuration validated' -Percent 5

# ------------------------------------------------------------------
# STEP 3 - All validations passed - safe to wipe and partition disk
# ------------------------------------------------------------------
Write-Log "All pre-flight checks passed - partitioning disk 0..." -ForegroundColor Green
Send-PEProgress -Description 'Partitioning disk' -Percent 10

if ($isUEFI) {
    $diskpartScript = @"
select disk 0
clean
convert gpt
create partition efi size=100
format quick fs=fat32 label="System"
assign letter=S
create partition msr size=16
create partition primary
format quick fs=ntfs label="Windows"
assign letter=C
exit
"@
} else {
    # Gen 1 / BIOS: MBR with single active primary partition
    $diskpartScript = @"
select disk 0
clean
convert mbr
create partition primary
format quick fs=ntfs label="Windows"
assign letter=C
active
exit
"@
}

Write-Log "Diskpart script ($(if ($isUEFI) { 'GPT/UEFI' } else { 'MBR/BIOS' })):" -ForegroundColor Gray
foreach ($line in ($diskpartScript -split "`r?`n")) { Write-Log "  $line" -ForegroundColor Gray }
$diskpartScript | diskpart
Write-Log "Diskpart exit code: $LASTEXITCODE" -ForegroundColor Gray


<# Storage-module equivalent - kept for reference only; we stay on diskpart (above).
   The cmdlets work in WinPE but are less forgiving than diskpart, so if you ever
   switch, mind these points learned the hard way:
     - Assign the drive letter directly on New-Partition (-DriveLetter S / C) instead
       of -AssignDriveLetter + Set-Partition. Reassigning to C: fails if C: is taken.
     - Format-Volume is the fragile step in WinPE (races the storage stack right after
       New-Partition). Add a short retry if it throws.
     - MBR/BIOS needs Set-Partition -IsActive $true to replace diskpart's "active".
     - Clear-Disk -RemoveOEM also wipes recovery/OEM partitions (diskpart "clean" does).

if ($isUEFI) {
    Clear-Disk -Number 0 -RemoveData -RemoveOEM -Confirm:$false -ErrorAction SilentlyContinue
    Initialize-Disk -Number 0 -PartitionStyle GPT

    $efi = New-Partition -DiskNumber 0 -Size 100MB -DriveLetter S -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    Format-Volume -Partition $efi -FileSystem FAT32 -NewFileSystemLabel "System" -Confirm:$false

    New-Partition -DiskNumber 0 -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null  # MSR - not formatted

    $win = New-Partition -DiskNumber 0 -UseMaximumSize -DriveLetter C
    Format-Volume -Partition $win -FileSystem NTFS -NewFileSystemLabel "Windows" -Confirm:$false
} else {
    # Gen 1 / BIOS: MBR with a single active primary partition
    Clear-Disk -Number 0 -RemoveData -RemoveOEM -Confirm:$false -ErrorAction SilentlyContinue
    Initialize-Disk -Number 0 -PartitionStyle MBR

    $win = New-Partition -DiskNumber 0 -UseMaximumSize -DriveLetter C
    Format-Volume -Partition $win -FileSystem NTFS -NewFileSystemLabel "Windows" -Confirm:$false
    Set-Partition -DriveLetter C -IsActive $true
}
#>

# ------------------------------------------------------------------
# STEP 4 - Apply OS image
# ------------------------------------------------------------------
Send-PEProgress -Description 'Applying OS image' -Percent 20
Dism.exe /Apply-Image /ImageFile:"$wimPath" /Index:$wimIndex /ApplyDir:C:\
if ($LASTEXITCODE -ne 0) {
    Write-Log "ERROR: DISM /Apply-Image failed with exit code $LASTEXITCODE" -Level ERROR
    Write-Log "  WIM Path : $wimPath" -ForegroundColor Yellow
    Write-Log "  WIM Index: $wimIndex" -ForegroundColor Yellow
    Read-Host "Press Enter to exit"
    exit $LASTEXITCODE
}
Send-PEProgress -Description 'OS image applied' -Percent 45

# C:\temp - a Microsoft WIM does not contain it, but application scripts expect it (a reference
# image may already have it). Inherits the ACL of C:\ from the applied image.
if (-not (Test-Path 'C:\temp')) {
    $null = New-Item -ItemType Directory -Path 'C:\temp' -Force
    Write-Log 'Created C:\temp on the target (not present in the image)' -ForegroundColor Gray
}

# ------------------------------------------------------------------
# DeploymentLogs - the deployment folder on the target, created before anything else is written there.
# A captured image can carry the folder of the machine it came from; its deploy-complete.flag would
# make first boot skip the whole deployment, so it is deleted first. Only SYSTEM and Administrators
# may use it (settings.json holds passwords during deployment).
# ------------------------------------------------------------------
Write-Log "Creating deployment folder: $deployDir$(if (Test-Path $deployDir) { ' (stale copy from the image removed first)' })" -ForegroundColor Gray
Remove-Item -Path $deployDir -Recurse -Force -ErrorAction SilentlyContinue
$null = New-Item -ItemType Directory -Path $deployDir -Force
icacls.exe $deployDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Log "WARNING: could not restrict permissions on $deployDir (icacls exit $LASTEXITCODE)" -Level WARN }
try {
    $newLogPath = Join-Path $deployDir 'install.log'
    Copy-Item -Path $script:LogPath -Destination $newLogPath -Force -ErrorAction Stop
    $script:LogPath = $newLogPath
    Write-Log "Log copied to $newLogPath" -ForegroundColor Gray
} catch {
    Write-Log "Could not copy the log to $deployDir - continuing on $script:LogPath" -Level WARN
}

# ------------------------------------------------------------------
# STEP 4a - Inject OS drivers into the offline image (NOT the PE image).
# Storage / NIC drivers the applied image may lack to boot or reach the
# network. Folders live in Drivers\OS\<Platform> (e.g. VMware, Dell, HP) and
# are auto-selected by matching the folder name against the detected hardware
# (Get-Hardware Platform + Make + Model + BaseBoard). Best-effort: a missing
# root, empty folder, or no match is skipped and never blocks deployment.
# ------------------------------------------------------------------
$osDriverRoot = Join-Path $shareRoot 'Drivers\OS'
Write-Log "OS driver root : $osDriverRoot" -ForegroundColor Gray
if ((Test-Path $osDriverRoot) -and $hardware) {
    $hwString = "$($hardware.Platform) $($hardware.Make) $($hardware.Model) $($hardware.BaseBoardProduct)".ToUpper()
    Write-Log "Hardware match string: $hwString" -ForegroundColor Gray
    $driverFolders = @(Get-ChildItem -Path $osDriverRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -and $hwString -like "*$($_.Name.ToUpper())*" })

    if ($driverFolders.Count -gt 0) {
        Write-Log "Matched OS driver folder(s) for '$($hardware.Platform)' / '$($hardware.Make)': $($driverFolders.Name -join ', ')" -ForegroundColor Cyan
        Send-PEProgress -Description 'Injecting OS drivers' -Percent 47
        foreach ($folder in $driverFolders) {
            # Skip folders with no .inf so DISM does not error on nothing to do.
            $hasInf = Get-ChildItem -Path $folder.FullName -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $hasInf) {
                Write-Log "No .inf under $($folder.FullName) - skipping" -ForegroundColor Gray
                continue
            }
            Write-Log "Injecting OS drivers from: $($folder.Name)" -ForegroundColor Cyan
            # /ForceUnsigned: boot-critical storage/NIC drivers must apply even if the
            # offline image would otherwise reject them (matches the PE injection).
            Dism.exe /Image:C:\ /Add-Driver /Driver:"$($folder.FullName)" /Recurse /ForceUnsigned
            if ($LASTEXITCODE -ne 0) {
                Write-Log "WARNING: DISM /Add-Driver failed for $($folder.FullName) (exit $LASTEXITCODE)" -Level WARN
            } else {
                Write-Log "OS drivers injected from $($folder.Name)" -ForegroundColor Green
            }
        }
    } else {
        Write-Log "No matching OS driver folder under $osDriverRoot for '$($hardware.Platform)' / '$($hardware.Make)' - skipping OS driver injection" -ForegroundColor Gray
    }
} else {
    Write-Log "OS driver root ($osDriverRoot) not present - skipping OS driver injection" -ForegroundColor Gray
}

# ------------------------------------------------------------------
# STEP 4b - Run optional PostPEScript (PS5) after image apply
# ------------------------------------------------------------------
# PostPEScript is a single entry or an array, run in order. An entry starting with \ or the share drive (Z:\) is a
# share script; anything else is a DeploymentGroups.json group name whose Script steps run here
# (Reboot/AutoLogon/WindowsUpdate/Pause steps are skipped - they only make sense on first boot).
# A missing script or a non-zero exit code is logged and the next entry still runs.
$postEntries = @($machineConfig.PostPEScript | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$postCat     = $null
foreach ($entry in $postEntries) {
    $entry = ([string]$entry).Trim()
    if ($entry -match ('^(' + [regex]::Escape($shareDrive) + ')?\\')) {
        Write-Log "PostPEScript script: $entry" -ForegroundColor Cyan
        $null = Invoke-NDTPEScript -Path $entry -ShareRoot $shareDrive -Log $peLog
        continue
    }
    if ($entry.StartsWith('_')) {
        Write-Log "Ignored (comment): PostPEScript '$entry'" -ForegroundColor Gray
        continue
    }

    # Group name: load the catalogs once, on first use.
    if (-not $postCat) { $postCat = Get-PECatalog -Machine $machineConfig }
    if (-not $postCat) { continue }
    Write-Log "PostPEScript group: $entry" -ForegroundColor Cyan
    $postResult = Invoke-NDTPEGroup -GroupName $entry -GroupCatalog $postCat.Groups -ActionCatalog $postCat.Actions `
        -Settings $postCat.Settings -ShareRoot $shareDrive -Log $peLog | Select-Object -Last 1
    if (-not $postResult.Found) {
        Write-Log "WARNING: PostPEScript '$entry' is not a script path and not found in DeploymentGroups.json" -Level WARN
    }
}
# Copy and prepare install2026.ps1 with deployment share mapping
& (Join-Path $PSScriptRoot 'Copy-Install.ps1') -DeployDir $deployDir -MACAddress $macAddress -Machine $machineConfig -DeploySection $deployResolved -Hardware $hardware

# Setup unattended.xml with settings from the machine's block (MAC address) and its sections
$unattendTemp = Join-Path ([System.IO.Path]::GetTempPath()) 'unattend.xml'
Write-Log "Unattend temp  : $unattendTemp" -ForegroundColor Gray
& (Join-Path $PSScriptRoot 'Get-Settings.ps1') -MACAddress $macAddress -DeployDir $deployDir -OutputPath $unattendTemp -Machine $machineConfig -SectionCatalog $script:PESections

New-Item -ItemType Directory -Path "C:\Windows\Panther" -Force
Copy-Item $unattendTemp "C:\Windows\Panther\unattend.xml"
Dism.exe /Image:C:\ /Apply-Unattend:"C:\Windows\Panther\unattend.xml"
Remove-Item $unattendTemp

Write-Log "BCDBoot target : $(if ($isUEFI) { 'S: (UEFI)' } else { 'C: (BIOS)' })" -ForegroundColor Gray
if ($isUEFI) {
    BCDBoot.exe C:\windows /l en-US /s S: /f UEFI
} else {
    # Gen 1 / BIOS: boot store goes on the Windows partition
    BCDBoot.exe C:\windows /l en-US /s C: /f BIOS
}

BCDEdit.exe /timeout 0

Write-Log "Rebooting..." -ForegroundColor Green
Send-PEProgress -Description 'Rebooting to Windows' -Percent 50
# An open F8 command prompt holds the reboot (MDT / ConfigMgr behaviour).
$null = & (Join-Path $PSScriptRoot 'Wait-F8Shell.ps1') -Log $peLog -OnWait {
    Send-PEProgress -Description 'Waiting for the F8 command prompt to be closed before rebooting' -Percent 50
}
wpeutil Reboot
