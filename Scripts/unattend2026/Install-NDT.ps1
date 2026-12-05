# NDT  - Next Deployment Tool for 2026 Unattended Deployment.
# This script is designed to run on the deployed machine after the initial Windows PE phase, and will execute deployment steps defined in DeploymentActions.json based on the machine's MAC address.
# It supports executing scripts, configuring autologon, and handling reboots as part of the deployment process.

param(
    # Deployment folder on the machine (passed by install2026.ps1): settings.json, logs and step state live there.
    [Parameter(Mandatory)]
    [string]$DeployDir
)

# Steps (PowerShell 5/7 scripts and cmd files) inherit this, e.g. to read settings.json.
$env:NDT_DEPLOYDIR = $DeployDir

$LogPath      = Join-Path $DeployDir 'install-NDT.log'
$settingsPath = Join-Path $DeployDir 'settings.json'
$progressPath = Join-Path $DeployDir 'install-steps.json'

# Control file paths (single source of truth)
$deploymentGroupsPath = 'Z:\Control\DeploymentGroups.json'    # groups → ordered steps with References
$deploymentActionsPath = 'Z:\Control\DeploymentActions.json'  # actions → scripts / Reboot / AutoLogon entries

function Write-Log {
    param(
        [string]$Message,
        [string]$ForegroundColor = 'White',
        [string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    # Silent on failure: a step (e.g. CreateReference) may wipe the deployment folder before sysprep.
    Add-Content -Path $LogPath -Value "$ts [$Level] $Message" -ErrorAction SilentlyContinue
    # The console can vanish mid-step (sysprep removes the Windows Terminal package that hosts it); a failed
    # Write-Host then throws and would stop the running step. The line is already in the log file above.
    try {
        switch ($Level) {
            'WARN'  { Write-Warning $Message }
            'ERROR' { Write-Host $Message -ForegroundColor Red }
            default { Write-Host $Message -ForegroundColor $ForegroundColor }
        }
    } catch { }
}

# Pipeline sink: writes every output/error/warning record from a step script to the log.
function Write-ScriptOutput {
    process {
        $level = 'INFO'
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $level = 'ERROR' }
        elseif ($_ -is [System.Management.Automation.WarningRecord]) { $level = 'WARN' }
        $text = if ($level -eq 'ERROR') { $_.Exception.Message } else { ($_ | Out-String).TrimEnd() }
        if ($text) { Write-Log "  | $text" -Level $level }
    }
}

# Runs a script in its own console window hosted by conhost.exe instead of the shared (Windows Terminal) console.
# Sysprep removes the Windows Terminal package, which kills every process attached to its console; a step that
# runs sysprep (reference image creation) survives when it owns its console. conhost.exe passes neither output
# nor the exit code back, so the child tees its output to a file (read here while it runs) and writes its exit
# code to another. Parameters travel as JSON in an environment variable (simple values and arrays only).
# Sets $global:LASTEXITCODE; a child that ends without writing an exit code counts as failed.
function Invoke-ConhostScript {
    param(
        [Parameter(Mandatory)][string]$HostExe,
        [Parameter(Mandatory)][string]$ScriptPath,
        [hashtable]$ScriptParams = @{}
    )
    $id       = [guid]::NewGuid().ToString('N')
    $outFile  = Join-Path $DeployDir "conhost-$id.out"
    $codeFile = Join-Path $DeployDir "conhost-$id.code"
    $env:NDT_CH_SCRIPT = $ScriptPath
    $env:NDT_CH_OUT    = $outFile
    $env:NDT_CH_CODE   = $codeFile
    $env:NDT_CH_PARAMS = if ($ScriptParams.Count -gt 0) { $ScriptParams | ConvertTo-Json -Compress } else { '' }

    # No double quotes inside: the whole thing is passed as one quoted -Command argument.
    $childCommand = '$p=@{}; if($env:NDT_CH_PARAMS){ (ConvertFrom-Json $env:NDT_CH_PARAMS).PSObject.Properties | ForEach-Object { $p[$_.Name]=$_.Value } }; ' +
                    '$global:LASTEXITCODE=0; & $env:NDT_CH_SCRIPT @p *>&1 | Tee-Object -FilePath $env:NDT_CH_OUT -Append; ' +
                    'Set-Content -Path $env:NDT_CH_CODE -Value $LASTEXITCODE'
    $conhostArgs = @($HostExe, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('"' + $childCommand + '"'))

    $state = @{ Seen = 0 }
    $drain = {
        if (Test-Path -LiteralPath $outFile) {
            $lines = @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue)
            for ($i = $state.Seen; $i -lt $lines.Count; $i++) {
                if ("$($lines[$i])".Trim()) { Write-Log "  | $($lines[$i])" }
            }
            $state.Seen = $lines.Count
        }
    }
    try {
        $proc = Start-Process -FilePath "$env:SystemRoot\System32\conhost.exe" -ArgumentList $conhostArgs -PassThru
        while (-not $proc.HasExited) {
            & $drain
            Start-Sleep -Milliseconds 500
        }
        & $drain
        if (Test-Path -LiteralPath $codeFile) {
            $global:LASTEXITCODE = [int](Get-Content -LiteralPath $codeFile -Raw).Trim()
        } else {
            Write-Log 'The conhost window ended without reporting an exit code (the process was killed).' -Level ERROR
            $global:LASTEXITCODE = 1
        }
    } finally {
        'NDT_CH_SCRIPT', 'NDT_CH_OUT', 'NDT_CH_CODE', 'NDT_CH_PARAMS' | ForEach-Object { Remove-Item -Path "Env:$_" -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $outFile, $codeFile -Force -ErrorAction SilentlyContinue
    }
}

# Send a progress update to the NDT Monitor HTTP service.
# Silently ignored if the monitor is unavailable — never blocks deployment.
function Send-NDTProgress {
    param(
        [string]$Status,
        [string]$Description = '',
        [string]$Group       = '',
        [string]$StepId      = '',
        [int]   $Completed   = 0,
        [int]   $Total       = 0,
        [int]   $MaxAttempts = 3
    )
    if (-not $script:MonitorUrl) { return }
    $pct  = if ($Total -gt 0) { [int][Math]::Round(($Completed / $Total) * 100) } else { 0 }
    $uri  = "$script:MonitorUrl/progress"
    $body = [ordered]@{
        Computername = $env:COMPUTERNAME
        MAC          = $macAddress
        Phase        = 'Windows'
        Status       = $Status
        Description  = $Description
        Group        = $Group
        StepId       = $StepId
        Completed    = $Completed
        Total        = $Total
        Percent      = $pct
        Timestamp    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    } | ConvertTo-Json -Compress
    Write-Log "Monitor POST -> $uri | Status=$Status Percent=$pct% ($Completed/$Total) Step='$StepId'" -ForegroundColor DarkGray
    # Retry on failure: the first post after an idle gap often times out while a
    # cold TCP/TLS connection and the IIS handler warm up; the next attempt reuses
    # the now-warm connection and succeeds. Best-effort - never blocks deployment.
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Invoke-RestMethod -Uri $uri -Method Post `
                -Body $body -ContentType 'application/json' -TimeoutSec 5 -ErrorAction Stop `
                -SkipCertificateCheck
            $sw.Stop()
            $onAttempt = if ($attempt -gt 1) { " on attempt $attempt/$MaxAttempts" } else { '' }
            Write-Log "Monitor POST OK <- Status=$Status Percent=$pct% ($([int]$sw.ElapsedMilliseconds) ms)$onAttempt" -ForegroundColor DarkGray
            return
        } catch {
            Write-Log "Monitor POST FAILED (attempt $attempt/$MaxAttempts) <- Status=$Status Percent=$pct% : $($_.Exception.Message)" -Level WARN
            if ($attempt -lt $MaxAttempts) { Start-Sleep -Milliseconds 500 }
        }
    }
}

try { $sysIP = (Get-NetIPAddress -AddressFamily IPv4 -Type Unicast | Where-Object { $_.InterfaceAlias -notmatch 'Loopback|Tunnel' } | Select-Object -First 1 -ExpandProperty IPAddress) } catch { $sysIP = 'unknown' }

# Get the MAC recorded in WinPE from settings.json (written fresh by Copy-Install.ps1).
# A VM's live MAC can change across reboots in a Hyper-V farm, so the stored value
# is authoritative rather than re-detecting the adapter here.
$macAddress = (Get-Content -Path $settingsPath -Raw | ConvertFrom-Json).MAC

Write-Log 'Install-NDT.ps1 started' -ForegroundColor Cyan
Write-Log '-----------------------------------' -ForegroundColor Cyan
Write-Log "Hostname : $env:COMPUTERNAME"
Write-Log "User     : $(whoami)"
Write-Log "Domain   : $env:USERDOMAIN"
Write-Log "PS Ver   : $($PSVersionTable.PSVersion)"
Write-Log "IP       : $sysIP"
Write-Log "MAC      : $macAddress (from settings.json)"
Write-Log '-----------------------------------' -ForegroundColor Cyan

# Load machine config: CustomSettings.json merged with Control\Projects\**\*.json
# (lookup code comes from the NDT module on the share, install\NDT)
$machineSource = @{}
try {
    . "$PSScriptRoot\Import-NDTModule.ps1"
    $customSettings = Get-NDTMachine -LocalPath 'Z:\' -SourceMap $machineSource
} catch {
    Write-Log "Could not load machine configuration: $($_.Exception.Message)" -Level ERROR
    exit 1
}

# Load Sections.json (shared named sections)
$sectionsPath = "Z:\Control\Sections.json"
$sections = Get-Content -Path $sectionsPath -Raw | ConvertFrom-Json

# Load DeploymentGroups.json (groups → ordered steps with References)
$deploymentGroups = Get-Content -Path $deploymentGroupsPath -Raw | ConvertFrom-Json

# Load DeploymentActions.json (actions → scripts / Reboot / AutoLogon entries)
$deployment = Get-Content -Path $deploymentActionsPath -Raw | ConvertFrom-Json

# Get machine configuration by MAC address
$machineConfig = $customSettings.$macAddress
if (-not $machineConfig) {
    Write-Log "No configuration found for MAC address: $macAddress" -Level ERROR
    exit 1
}
Write-Log "Machine config source: Control\$($machineSource[$macAddress.ToUpper()])" -ForegroundColor Gray

# Resolve the NDT Monitor URL early (from settings.json, written by Copy-Install.ps1)
# so that even early-exit paths below can report a final status to the monitor.
$script:MonitorUrl = $null
if (Test-Path $settingsPath) {
    try {
        $earlySettings = Get-Content -Path $settingsPath -Raw | ConvertFrom-Json
        if ($earlySettings.Deploy -and $earlySettings.Deploy.MonitorUrl) {
            $script:MonitorUrl = $earlySettings.Deploy.MonitorUrl.TrimEnd('/')
        }
    } catch {
        # settings.json unreadable - monitor reporting stays disabled.
    }
}

# Check if DeploymentGroups reference exists
if (-not $machineConfig.DeploymentGroups) {
    Write-Log 'No deployment steps defined for this machine' -ForegroundColor Yellow
    # OS-only deployment - nothing further to run. Report complete so the monitor
    # does not stay stuck on the last WinPE update.
    Send-NDTProgress -Status 'Done' -Description 'OS deployment complete (no steps)' -Completed 1 -Total 1
    exit 0
}

# Build a flat effective-settings hashtable: direct machine properties first,
# then any properties from referenced Sections (machine-level values take precedence).
# This allows script Parameters to be resolved from shared sections (e.g. SQLAO).
$effective = Get-NDTEffectiveSetting -Machine $machineConfig -SectionCatalog $sections
$effectiveSettings = $effective.Settings
foreach ($note in $effective.Notes | Where-Object { $_ -like 'Resolved reference*' -or $_ -like 'Ignored (comment)*' }) { Write-Log $note -ForegroundColor Gray }
foreach ($warning in $effective.Warnings) { Write-Log $warning -Level WARN }

Write-Log "Effective settings keys: $($effectiveSettings.Keys -join ', ')" -ForegroundColor Gray

# Get the deployment group reference(s) - can be string or array
$deploymentGroupRefs = $machineConfig.DeploymentGroups
if ($deploymentGroupRefs -is [string]) {
    $deploymentGroupRefs = @($deploymentGroupRefs)
}

Write-Log "Deployment groups: $($deploymentGroupRefs -join ', ')" -ForegroundColor Cyan

# Load settings.json for autologon credentials
if (Test-Path $settingsPath) {
    $settings = Get-Content -Path $settingsPath -Raw | ConvertFrom-Json
    $autoLogonSettings = $settings.AutoLogon
} else {
    Write-Log "Settings file not found: $settingsPath" -Level WARN
    $autoLogonSettings = $null
}

# Resolve NDT Monitor URL from settings.json (populated by Copy-Install.ps1 from Deploy section).
# Already resolved early above; re-affirm here and log it once for the main run.
if (-not $script:MonitorUrl -and $settings -and $settings.Deploy -and $settings.Deploy.MonitorUrl) {
    $script:MonitorUrl = $settings.Deploy.MonitorUrl.TrimEnd('/')
}
if ($script:MonitorUrl) {
    Write-Log "NDT Monitor : $script:MonitorUrl" -ForegroundColor Gray
}

# Load or create install progress tracker
if (Test-Path $progressPath) {
    $progress = Get-Content -Path $progressPath -Raw | ConvertFrom-Json
    $completedSteps = @($progress.CompletedSteps)
    [object[]]$completedStepDetails = if ($progress.StepDetails) { @($progress.StepDetails) } else { @() }
} else {
    $completedSteps = @()
    [object[]]$completedStepDetails = @()
}

# Count total steps across all groups for percent-complete tracking
$totalStepCount = 0
foreach ($g in $deploymentGroupRefs) {
    if (([string]$g).StartsWith('_')) { continue }
    $grp = $deploymentGroups.$g
    if ($grp) { $totalStepCount += @($grp.PSObject.Properties | Where-Object { -not $_.Name.StartsWith('_') }).Count }
}
$failedSteps = @()
Write-Log "Total deployment steps: $totalStepCount  |  Already completed: $($completedSteps.Count)" -ForegroundColor Gray
Send-NDTProgress -Status 'Starting' -Completed $completedSteps.Count -Total $totalStepCount

Write-Log "`nExecuting Deployment Steps..." -ForegroundColor Green
Write-Log '=============================' -ForegroundColor Green

# Process each deployment group
foreach ($deploymentGroupName in $deploymentGroupRefs) {
    # Entries starting with _ are comments (parked groups/steps).
    if (([string]$deploymentGroupName).StartsWith('_')) {
        Write-Log "Ignored (comment): group '$deploymentGroupName'" -ForegroundColor Gray
        continue
    }
    $deploymentGroup = $deploymentGroups.$deploymentGroupName

    if (-not $deploymentGroup) {
        Write-Log "Deployment group '$deploymentGroupName' not found in DeploymentGroups.json" -Level WARN
        continue
    }
    
    Write-Log "`nProcessing group: $deploymentGroupName" -ForegroundColor Yellow

    # Execute each deployment step from the deployment group
    foreach ($stepProperty in $deploymentGroup.PSObject.Properties) {
    $stepName = $stepProperty.Name
    if ($stepName.StartsWith('_')) {
        Write-Log "Ignored (comment): step '$stepName' in group '$deploymentGroupName'" -ForegroundColor Gray
        continue
    }
    $stepInfo = $stepProperty.Value
    
    # Create unique step identifier including group name
    $uniqueStepId = "${deploymentGroupName}_${stepName}"
    
    $description = $stepInfo.Description
    $stepReference = $stepInfo.Reference
    
    # Check if step already completed
    if ($completedSteps -contains $uniqueStepId) {
        Write-Log "`n[$stepName] $description" -ForegroundColor Gray
        Write-Log 'Already completed - skipping' -ForegroundColor Gray
        continue
    }
    
    Write-Log "`n[$stepName] $description" -ForegroundColor Cyan
    Send-NDTProgress -Status 'Running' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
    
    # Get the referenced section from DeploymentActions.json
    $stepSection = $deployment.$stepReference
    if (-not $stepSection) {
        Write-Log "Step reference '$stepReference' not found in DeploymentActions.json" -Level WARN
        continue
    }
    
    # A step whose action says "Phase": "WinPE" is run by WinPE (install.ps1) after the reboot that the
    # previous step (CreateReference\Install.ps1: sysprep + DeployCapture.flag) already started. Windows
    # stops here and waits for it; without the flag nothing is rebooting into WinPE, so fail loudly.
    if ($stepSection.Phase -eq 'WinPE') {
        $peFlag = Join-Path $env:SystemDrive 'DeployCapture.flag'
        if (-not (Test-Path -LiteralPath $peFlag)) {
            Write-Log "Step '$stepName' runs in WinPE, but $peFlag is missing - the previous step did not prepare the reboot into WinPE" -Level ERROR
            Send-NDTProgress -Status 'Failed' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
            exit 1
        }
        Write-Log "Step '$stepName' continues in WinPE - waiting for the reboot (exit 3010)" -ForegroundColor Yellow
        Send-NDTProgress -Status 'Rebooting' -Description 'Continuing in WinPE' -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
        exit 3010
    }

    # Check if this is a Pause action
    if ($stepSection.Type -eq 'Pause') {
        Write-Log 'Pausing deployment...' -ForegroundColor Yellow

        # Run Pause.ps1 to create the desktop shortcut
        $pauseScript = 'Z:\Applications\Pause\Pause.ps1'
        if (Test-Path $pauseScript) {
            & $pauseScript
        } else {
            Write-Log "Pause.ps1 not found at: $pauseScript" -Level WARN
        }

        # Mark this step as completed so resuming via the shortcut skips past it
        $completedSteps += $uniqueStepId
        $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference }
        @{ CompletedSteps = $completedSteps; StepDetails = $completedStepDetails; LastUpdated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
            ConvertTo-Json | Set-Content -Path $progressPath -Encoding UTF8

        # Exit 3011 — signals install2026.ps1 that deployment is paused (not a reboot).
        # install2026.ps1 will remove RunOnce\Deploy2026 so that rebooting while paused
        # does NOT auto-resume deployment.  The operator must double-click the desktop
        # shortcut to continue; that shortcut re-runs install2026.ps1 which re-registers
        # RunOnce and then continues from the next pending step.
        Send-NDTProgress -Status 'Paused' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
        Write-Log 'Exiting with code 3011 (deployment paused - RunOnce will be removed)' -ForegroundColor Yellow
        exit 3011
    }

    # Check if this is a WindowsUpdate action
    # The WU script exits 3010 when a reboot is required, 0 when fully patched.
    # We deliberately do NOT mark the step complete on a 3010 exit so that the
    # engine re-runs Windows Update after the reboot, iterating until no more
    # patches require a restart.
    if ($stepSection.Type -eq 'WindowsUpdate') {
        $wuScript = "Z:$($stepSection.Script)"
        if (-not (Test-Path $wuScript)) {
            Write-Log "Windows Update script not found: $wuScript" -Level WARN
            continue
        }

        Write-Log 'Running Windows Update...' -ForegroundColor Yellow
        & $wuScript
        $wuExitCode = $LASTEXITCODE
        Write-Log "Windows Update script exited with code $wuExitCode"

        if ($wuExitCode -eq 3010) {
            # Reboot required — do NOT add to completedSteps so this step reruns after reboot.
            Write-Log 'Windows Update requires a reboot - initiating restart...' -ForegroundColor Yellow

            # Configure AutoLogon so deployment resumes automatically after the reboot.
            $winlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            Set-ItemProperty -Path $winlogonPath -Name AutoAdminLogon -Value '1' -Type String -Force
            if ($autoLogonSettings -and $autoLogonSettings.Username) {
                Set-ItemProperty -Path $winlogonPath -Name DefaultUserName  -Value $autoLogonSettings.Username -Type String -Force
            }
            if ($autoLogonSettings -and $autoLogonSettings.Password) {
                Set-ItemProperty -Path $winlogonPath -Name DefaultPassword   -Value $autoLogonSettings.Password -Type String -Force
            }
            if ($autoLogonSettings -and $autoLogonSettings.Domain) {
                Set-ItemProperty -Path $winlogonPath -Name DefaultDomainName -Value $autoLogonSettings.Domain  -Type String -Force
            } else {
                Remove-ItemProperty -Path $winlogonPath -Name DefaultDomainName -ErrorAction SilentlyContinue
            }
            Write-Log "AutoLogon set for user: $($autoLogonSettings.Username)" -ForegroundColor Green

            Write-Log 'Shutdown initiated - system will restart in 10 seconds' -ForegroundColor yellow
            shutdown.exe /r /t 10 /c "Windows Update requires restart"
            Send-NDTProgress -Status 'Rebooting' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
            Write-Log 'Exiting with code 3010 (WU reboot pending)' -ForegroundColor yellow
            exit 3010
        } else {
            # Exit 0 (or anything other than 3010): no reboot needed, patching complete.
            Write-Log 'Windows Update complete - no further reboots required' -ForegroundColor Green
            $completedSteps += $uniqueStepId
            $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference }
            @{ CompletedSteps = $completedSteps; StepDetails = $completedStepDetails; LastUpdated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
                ConvertTo-Json | Set-Content -Path $progressPath -Encoding UTF8
            Send-NDTProgress -Status 'Completed' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
            continue
        }
    }

    # Check if this is a reboot action
    if ($stepSection.Type -eq "Reboot") {
        Write-Log 'Rebooting system...' -ForegroundColor Yellow
        
        # Mark this step as completed before rebooting
        $completedSteps += $uniqueStepId
        $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference }
        $progressData = @{
            CompletedSteps = $completedSteps
            StepDetails    = $completedStepDetails
            LastUpdated    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
        $progressData | ConvertTo-Json | Set-Content -Path $progressPath -Encoding UTF8

        # Write AutoLogon credentials directly to the Winlogon registry.
        # RunOnce\Deploy2026 was already registered by install2026.ps1 at startup.
        $winlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        Set-ItemProperty -Path $winlogonPath -Name AutoAdminLogon -Value '1' -Type String -Force
        if ($autoLogonSettings -and $autoLogonSettings.Username) {
            Set-ItemProperty -Path $winlogonPath -Name DefaultUserName -Value $autoLogonSettings.Username -Type String -Force
        }
        if ($autoLogonSettings -and $autoLogonSettings.Password) {
            Set-ItemProperty -Path $winlogonPath -Name DefaultPassword -Value $autoLogonSettings.Password -Type String -Force
        }
        if ($autoLogonSettings -and $autoLogonSettings.Domain) {
            Set-ItemProperty -Path $winlogonPath -Name DefaultDomainName -Value $autoLogonSettings.Domain -Type String -Force
        } else {
            Remove-ItemProperty -Path $winlogonPath -Name DefaultDomainName -ErrorAction SilentlyContinue
        }
        Write-Log "AutoLogon set for user: $($autoLogonSettings.Username)" -ForegroundColor Green

        # Schedule reboot then exit 0.
        # exit 0 called inside a script invoked with & terminates the entire
        # powershell.exe host process immediately - this is intentional.
        # exit 3010 (standard "reboot required" code) signals install2026.ps1 to skip
        # end-of-deployment cleanup.  install2026.ps1 calls this script via pwsh.exe -File
        # so exit here terminates the child pwsh.exe process; $LASTEXITCODE in the
        # parent powershell.exe is set to 3010.
        Write-Log 'Shutdown initiated - system will restart in 120 seconds' -ForegroundColor Red
        shutdown.exe /r /t 10 /c "Deployment step requires restart"
        Send-NDTProgress -Status 'Rebooting' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
        Write-Log 'Exiting with code 3010 (reboot pending)' -ForegroundColor Red
        exit 3010
    }
    
    # Check if this is an AutoLogon configuration change
    if ($stepSection.Type -eq "AutoLogon") {
        Write-Log 'Configuring new AutoLogon credentials...' -ForegroundColor Yellow

        # Look up credentials from Sections.json using the step reference as the key
        $autoLogonConfig = $sections.$stepReference
        if (-not $autoLogonConfig) {
            Write-Log "AutoLogon section '$stepReference' not found in Sections.json - skipping" -Level WARN
            continue
        }

        # Parse Domain\Username or UPN format
        $fullUsername = $autoLogonConfig.Username
        $autoLogonPassword = $autoLogonConfig.Password

        if ($fullUsername -match '^(.+)\\(.+)$') {
            $autoLogonDomain = $Matches[1]
            $autoLogonUser   = $Matches[2]
        } elseif ($fullUsername -match '^(.+)@(.+)$') {
            $autoLogonUser   = $Matches[1]
            $autoLogonDomain = $Matches[2]
        } else {
            $autoLogonDomain = '.'
            $autoLogonUser   = $fullUsername
        }

        Write-Log "  Domain  : $autoLogonDomain" -ForegroundColor Gray
        Write-Log "  Username: $autoLogonUser" -ForegroundColor Gray

        # Write directly to the Winlogon registry - this is the authoritative write.
        # The Reboot step that follows will call exit 0 (killing the process), so we
        # cannot rely on any in-memory state surviving. The registry IS the state.
        $winlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        Set-ItemProperty -Path $winlogonPath -Name AutoAdminLogon    -Value '1'              -Type String -Force
        Set-ItemProperty -Path $winlogonPath -Name DefaultUserName   -Value $autoLogonUser   -Type String -Force
        Set-ItemProperty -Path $winlogonPath -Name DefaultPassword   -Value $autoLogonPassword -Type String -Force
        if ($autoLogonDomain -and $autoLogonDomain -ne '.') {
            Set-ItemProperty -Path $winlogonPath -Name DefaultDomainName -Value $autoLogonDomain -Type String -Force
        } else {
            Remove-ItemProperty -Path $winlogonPath -Name DefaultDomainName -ErrorAction SilentlyContinue
        }
        Write-Log "AutoLogon registry written: $autoLogonDomain\$autoLogonUser" -ForegroundColor Green

        # Also update settings.json and $autoLogonSettings so a subsequent Reboot step
        # in the same run uses the correct credentials (belt and braces).
        if (Test-Path $settingsPath) {
            $s = Get-Content $settingsPath -Raw | ConvertFrom-Json
            $s.AutoLogon.Domain   = $autoLogonDomain
            $s.AutoLogon.Username = $autoLogonUser
            $s.AutoLogon.Password = $autoLogonPassword
            $s | ConvertTo-Json -Depth 3 | Set-Content $settingsPath -Encoding UTF8
            $autoLogonSettings = $s.AutoLogon
        }

        # Mark step completed
        $completedSteps += $uniqueStepId
        $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference }
        @{ CompletedSteps = $completedSteps; StepDetails = $completedStepDetails; LastUpdated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
            ConvertTo-Json | Set-Content -Path $progressPath -Encoding UTF8

        Send-NDTProgress -Status 'Completed' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
        Write-Log 'AutoLogon step completed' -ForegroundColor Green
        continue
    }
    
    $scriptPath = $stepSection.Script
    if (-not $scriptPath) {
        Write-Log "No script path defined in section '$stepReference'" -Level WARN
        continue
    }
    
    # Get PowerShell version preference (default to pwsh/PowerShell 7 if not specified)
    $psVersion = $stepSection.PowerShell
    if (-not $psVersion) {
        $psVersion = "pwsh"
    }

    # Determine the actual runtime from the script extension so the log reflects
    # where the script will really run (cmd.exe for .cmd/.bat, otherwise the PS host).
    $scriptExtension = [System.IO.Path]::GetExtension($scriptPath).ToLower()
    if ($scriptExtension -eq ".cmd" -or $scriptExtension -eq ".bat") {
        $runtime = "cmd.exe"
    } elseif ($psVersion -eq "powershell5-conhost") {
        $runtime = "Windows PowerShell 5.1 (own conhost window)"
    } elseif ($psVersion -eq "pwsh-conhost") {
        $runtime = "PowerShell 7 (own conhost window)"
    } elseif ($psVersion -eq "powershell5") {
        $runtime = "Windows PowerShell 5.1"
    } else {
        $runtime = "PowerShell 7"
    }

    Write-Log "Script: $scriptPath" -ForegroundColor Gray
    Write-Log "Runtime: $runtime" -ForegroundColor Gray
    
    # Build script parameters if defined in DeploymentActions.json.
    # Look up each parameter from $effectiveSettings, which merges the machine's
    # direct properties with all values from its referenced Sections blocks.
    $scriptParams = @{}
    if ($stepSection.Parameters) {
        Write-Log 'Parameters:' -ForegroundColor Gray
        foreach ($paramName in $stepSection.Parameters) {
            if ($effectiveSettings.ContainsKey($paramName)) {
                $paramValue = $effectiveSettings[$paramName]
                $scriptParams[$paramName] = $paramValue
                Write-Log "  $paramName = $paramValue" -ForegroundColor Gray
            } else {
                Write-Log "Parameter '$paramName' not found in machine configuration or any referenced section" -Level WARN
            }
        }
    }
    
    # Build full script path with Z: drive
    $fullScriptPath = "Z:$scriptPath"
    
    if (Test-Path $fullScriptPath) {
        $stepFailed = $false
        $failReason = ''
        try {
            Write-Log 'Executing...' -ForegroundColor Yellow

            # All output streams are merged and written to the log; a non-zero exit code is a failure.
            $global:LASTEXITCODE = 0
            if ($scriptExtension -eq ".cmd" -or $scriptExtension -eq ".bat") {
                # Run with cmd.exe (no parameter support for batch files)
                cmd.exe /c $fullScriptPath *>&1 | Write-ScriptOutput
            } elseif ($psVersion -in 'powershell5-conhost', 'pwsh-conhost') {
                # Own conhost window (see Invoke-ConhostScript); sets $global:LASTEXITCODE
                $hostExe = if ($psVersion -eq 'pwsh-conhost') { [System.Environment]::ProcessPath } else { 'powershell.exe' }
                Invoke-ConhostScript -HostExe $hostExe -ScriptPath $fullScriptPath -ScriptParams $scriptParams
            } elseif ($psVersion -eq "powershell5") {
                # Run with Windows PowerShell 5.1
                if ($scriptParams.Count -gt 0) {
                    powershell.exe -ExecutionPolicy Bypass -File $fullScriptPath @scriptParams *>&1 | Write-ScriptOutput
                } else {
                    powershell.exe -ExecutionPolicy Bypass -File $fullScriptPath *>&1 | Write-ScriptOutput
                }
            } else {
                # Run with PowerShell 7 (default)
                if ($scriptParams.Count -gt 0) {
                    & $fullScriptPath @scriptParams *>&1 | Write-ScriptOutput
                } else {
                    & $fullScriptPath *>&1 | Write-ScriptOutput
                }
            }
            $stepExitCode = $global:LASTEXITCODE

            # 3010 / 1641 = success, reboot required (not acted on here; use a Reboot step)
            if ($stepExitCode -notin 0, 3010, 1641) {
                $stepFailed = $true
                $failReason = "Script exited with code $stepExitCode"
            }
        } catch {
            $stepFailed = $true
            $stepExitCode = 1
            $failReason = "Script threw: $_"
        }

        if ($stepFailed) {
            Write-Log "Step failed: $failReason ($scriptPath)" -Level ERROR
            Send-NDTProgress -Status 'Failed' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount

            # ContinueOnError defaults to true; only an explicit false stops the deployment.
            if ($stepSection.ContinueOnError -eq $false) {
                # 3010/3011 are reserved engine exit codes, never pass them through as a failure code
                $stopCode = if ($stepExitCode -in 0, 3010, 3011) { 1 } else { $stepExitCode }
                Write-Log "ContinueOnError is false for '$stepReference' - stopping deployment (exit $stopCode)" -Level ERROR
                exit $stopCode
            }

            Write-Log "Continuing with next step (ContinueOnError is not false for '$stepReference')" -Level WARN
            $failedSteps += $uniqueStepId
            # Recorded as processed (flagged Failed) so it is not re-run after a later reboot
            $completedSteps += $uniqueStepId
            $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference; Failed = $true }
        } else {
            Write-Log 'Completed successfully' -ForegroundColor Green

            # Add to completed steps (with group name for uniqueness)
            $completedSteps += $uniqueStepId
            $completedStepDetails += @{ StepId = $uniqueStepId; Application = $stepReference }
        }

        $progressData = @{
            CompletedSteps = $completedSteps
            StepDetails    = $completedStepDetails
            LastUpdated    = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }
        $progressData | ConvertTo-Json | Set-Content -Path $progressPath -Encoding UTF8
        if (-not $stepFailed) {
            Send-NDTProgress -Status 'Completed' -Description $description -Group $deploymentGroupName -StepId $uniqueStepId -Completed $completedSteps.Count -Total $totalStepCount
        }
    } else {
        Write-Log "Script not found: $fullScriptPath" -Level WARN
    }
    }
}

Write-Log "`n=============================" -ForegroundColor Green
if ($failedSteps.Count -gt 0) {
    Write-Log "All deployment steps processed, $($failedSteps.Count) failed: $($failedSteps -join ', ')" -Level WARN
} else {
    Write-Log 'All deployment steps completed' -ForegroundColor Green
}
Send-NDTProgress -Status 'Done' -Completed $totalStepCount -Total $totalStepCount

# Clean up AutoLogon and RunOnce registry entries
Write-Log "`nCleaning up deployment registry entries..." -ForegroundColor Cyan

try {
    $winlogonPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
    
    # Disable AutoLogon
    if (Get-ItemProperty -Path $winlogonPath -Name "AutoAdminLogon" -ErrorAction SilentlyContinue) {
        Set-ItemProperty -Path $winlogonPath -Name "AutoAdminLogon" -Value "0" -Type String
        Write-Log '- Disabled AutoAdminLogon' -ForegroundColor Gray
    }
    
    # Remove AutoLogonCount
    if (Get-ItemProperty -Path $winlogonPath -Name "AutoLogonCount" -ErrorAction SilentlyContinue) {
        Remove-ItemProperty -Path $winlogonPath -Name "AutoLogonCount" -ErrorAction SilentlyContinue
        Write-Log '- Removed AutoLogonCount' -ForegroundColor Gray
    }
    
    # Remove DefaultPassword (if exists)
    if (Get-ItemProperty -Path $winlogonPath -Name "DefaultPassword" -ErrorAction SilentlyContinue) {
        Remove-ItemProperty -Path $winlogonPath -Name "DefaultPassword" -ErrorAction SilentlyContinue
        Write-Log '- Removed DefaultPassword' -ForegroundColor Gray
    }
    
    # Remove DefaultDomainName (if exists)
    if (Get-ItemProperty -Path $winlogonPath -Name "DefaultDomainName" -ErrorAction SilentlyContinue) {
        Remove-ItemProperty -Path $winlogonPath -Name "DefaultDomainName" -ErrorAction SilentlyContinue
        Write-Log '- Removed DefaultDomainName' -ForegroundColor Gray
    }
    
    Write-Log 'Registry cleanup completed successfully' -ForegroundColor Green
} catch {
    Write-Log "Error during registry cleanup: $_" -Level WARN
}

Write-Log 'Installation complete' -ForegroundColor Green
# read-host "Installation complete. Press Enter to continue..."
