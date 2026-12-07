# Copy and prepare install2026.ps1 with deployment credentials in separate settings file
param(
    # Deployment folder on the target (defined once, in install.ps1)
    [Parameter(Mandatory)]
    [string]$DeployDir,

    # install.ps1 already knows these and passes them on; each one that is omitted is looked up here
    # (standalone use): the MAC address, the machine's block, its resolved deploy section
    # (Resolve-NDTDeploySection) and the detected hardware (Get-Hardware.ps1).
    [string]$MACAddress,
    $Machine,
    $DeploySection,
    $Hardware
)

try { . "$PSScriptRoot\Import-NDTModule.ps1" }
catch { Write-Error $_.Exception.Message; exit 1 }

# The share root is where this script lives; the drive it is mapped to is recorded for first boot.
$shareRoot  = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$shareDrive = if ($shareRoot -match '^([A-Za-z]:)') { $Matches[1].ToUpper() } else { 'Z:' }

$macAddress = if ($MACAddress) { $MACAddress } else { & (Join-Path $PSScriptRoot 'Get-MACAddress.ps1') }

# Machine block (its AdminPassword is the AutoLogon password)
$machineConfig = $Machine
if (-not $machineConfig) {
    try { $customSettings = Get-NDTMachine -LocalPath $shareRoot }
    catch { Write-Error $_.Exception.Message; exit 1 }
    $machineConfig = $customSettings.$macAddress
    if (-not $machineConfig) {
        Write-Error "No configuration found for MAC address: $macAddress"
        exit 1
    }
}

# The machine block may name its own deploy section in "Deploy"; otherwise the global 'Deploy' section is used.
$deployResolved = $DeploySection
if (-not $deployResolved) {
    $sections = Get-Content -Path (Join-Path $shareRoot 'Control\Sections.json') -Raw | ConvertFrom-Json
    $deployResolved = Resolve-NDTDeploySection -Machine $machineConfig -SectionCatalog $sections
}
$deploySectionName = $deployResolved.Name
$deploySettings = $deployResolved.Settings
Write-Host "Using deploy section: '$deploySectionName'" -ForegroundColor Gray

# Ensure the deployment folder exists
New-Item -ItemType Directory -Path $DeployDir -Force | Out-Null

if ($deploySettings) {
    Write-Host "Configuring deployment share mapping for first boot..." -ForegroundColor Cyan
    Write-Host "  Share: $($deploySettings.Share)" -ForegroundColor Gray
    
    # Create settings.json with deployment credentials and autologon settings.
    # Record the MAC detected in WinPE so later phases key off it - a VM's MAC
    # can change across reboots in a Hyper-V farm.
    $settings = @{
        MAC = $macAddress
        Deploy = @{
            Share = $deploySettings.Share
            Username = $deploySettings.Username
            Password = $deploySettings.Password
            Drive = $shareDrive
        }
        AutoLogon = @{
            Domain = "."
            Username = "Administrator"
            Password = $machineConfig.AdminPassword
        }
    }
    
    # Pass optional MonitorUrl through to settings.json so Install-NDT.ps1 can reach the monitor
    if ($deploySettings.MonitorUrl) {
        $settings.Deploy['MonitorUrl'] = $deploySettings.MonitorUrl
    }

    # Pass optional MapTimeoutSec through so install2026.ps1 can tune the share-map wait per site.
    if ($deploySettings.MapTimeoutSec) {
        $settings.Deploy['MapTimeoutSec'] = $deploySettings.MapTimeoutSec
    }

    # FinishAction: MAC block overrides the deploy section; written normalised (upper case, RESTART -> REBOOT,
    # unknown -> DESKTOP) so install2026.ps1, which cannot use the module, only acts on it.
    $finish = Resolve-NDTFinishAction -Machine $machineConfig -DeploySection $deploySettings
    if (-not $finish.Valid) { Write-Warning "FinishAction '$($finish.Raw)' is not valid - using DESKTOP" }
    if ($finish.Source -ne 'default') {
        $settings['FinishAction'] = $finish.Action
    }

    # Local wall-clock, no offset: WinPE and the installed OS both read the RTC as local time.
    $settings['DeployStart'] = if ($env:NDT_DEPLOY_START) { $env:NDT_DEPLOY_START } else { Get-Date -Format 'yyyy-MM-dd HH:mm:ss' }

    # Hardware (physical/virtual, vendor, model) is persisted for later phases - app installers query it
    # (e.g. VMware Tools) after settings.json exists. install.ps1 has detected it already.
    $hardware = if ($PSBoundParameters.ContainsKey('Hardware')) { $Hardware } else { & (Join-Path $PSScriptRoot 'Get-Hardware.ps1') }
    if ($hardware) {
        $settings['Hardware'] = @{
            Make             = $hardware.Make
            Model            = $hardware.Model
            SerialNumber     = $hardware.SerialNumber
            BiosVersion      = $hardware.BiosVersion
            IsVM             = $hardware.IsVM
            Platform         = $hardware.Platform
            DetectionMethod  = $hardware.DetectionMethod
            IsLaptop         = $hardware.IsLaptop
            IsDesktop        = $hardware.IsDesktop
            IsServer         = $hardware.IsServer
        }
        Write-Host "Detected hardware: $($hardware.Platform) (IsVM=$($hardware.IsVM)) - $($hardware.Make) / $($hardware.Model)" -ForegroundColor Green
    }

    $settings | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $DeployDir 'settings.json') -Encoding UTF8
    Write-Host "Created settings.json with deployment and autologon credentials" -ForegroundColor Green
    
    Write-Host "  Password: $(Format-NDTSecret $settings.Deploy.Password)" -ForegroundColor Gray
} else {
    Write-Warning "Deploy section '$deploySectionName' not found in Sections.json"
}

# Copy install2026.ps1 as-is (it will read settings.json)
Copy-Item (Join-Path $PSScriptRoot 'install2026.ps1') (Join-Path $DeployDir 'install2026.ps1')
Write-Host "Copied install2026.ps1 to $DeployDir" -ForegroundColor Green
