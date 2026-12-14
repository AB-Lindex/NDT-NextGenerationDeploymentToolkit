# Load deployment credentials from settings.json
$settingsPath = "X:\Deploy\settings.json"

if (-not (Test-Path $settingsPath)) {
    Write-Error "Settings file not found: $settingsPath"
    Read-Host "Press Enter to exit"
    exit 1
}

$settings = Get-Content -Path $settingsPath -Raw | ConvertFrom-Json

# Drive letter for the share: NDTDeployDrive in the default 'Deploy' section of Sections.json (default Z:).
# Normalised like Resolve-NDTDeployDrive in the NDT module, which is not usable here yet (it lives on the share).
# A, B, C, S and X are refused: WinPE is X:, the install uses C: and S:.
function Get-DriveFromSections {
    param([string]$Share)
    $drive = 'Z:'
    try {
        $sections = Get-Content -Path (Join-Path $Share 'Control\Sections.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $raw = [string]$sections.Deploy.NDTDeployDrive
        if ($raw.Trim()) {
            if ($raw.Trim() -match '^([A-Za-z]):?\\?$' -and $Matches[1].ToUpper() -notin 'A', 'B', 'C', 'S', 'X') {
                $drive = "$($Matches[1].ToUpper()):"
            } else {
                Write-Host "WARNING: NDTDeployDrive '$raw' in Sections.json is not usable - using Z:" -ForegroundColor Yellow
            }
        }
    } catch {
        Write-Host "WARNING: could not read NDTDeployDrive from Sections.json - using Z: ($($_.Exception.Message))" -ForegroundColor Yellow
    }
    $drive
}

# Map deployment share using credentials from settings - retry loop.
# The share is connected without a drive letter first so Sections.json can be read to learn the letter.
Write-Host "Mapping deployment share: $($settings.Share)" -ForegroundColor Cyan
$drive  = 'Z:'
$mapped = $false
while (-not $mapped) {
    net use "$($settings.Share)" /user:"$($settings.Username)" "$($settings.Password)" | Out-Null
    $netExit = $LASTEXITCODE
    if ($netExit -eq 0) {
        $drive = Get-DriveFromSections -Share $settings.Share
        net use $drive "$($settings.Share)" /user:"$($settings.Username)" "$($settings.Password)"
        $netExit = $LASTEXITCODE
        if ($netExit -eq 0) { $mapped = $true; continue }
    }
    Write-Host ""
    Write-Host "ERROR: Failed to map $drive to $($settings.Share) (exit code $netExit)" -ForegroundColor Red
    Write-Host "Common causes:" -ForegroundColor Yellow
    Write-Host "  - Network not ready yet (wpeinit/DHCP still starting)" -ForegroundColor Yellow
    Write-Host "  - Wrong share path, username or password in settings.json" -ForegroundColor Yellow
    Write-Host "  - Server $($settings.Share) is unreachable from this network" -ForegroundColor Yellow
    Write-Host "  - The deploy share SMB service is down" -ForegroundColor Yellow
    Write-Host "  - Drive letter $drive is already in use" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "settings.json values in use:" -ForegroundColor Cyan
    Write-Host "  Share   : $($settings.Share)" -ForegroundColor Cyan
    Write-Host "  Username: $($settings.Username)" -ForegroundColor Cyan
    Write-Host ""
    $choice = Read-Host "Press R to retry, or X to exit to debug shell"
    if ($choice -match '^[Xx]') {
        Write-Host "Exiting to the debug shell. F8 opens more prompts; typing EXIT there restarts WinPE." -ForegroundColor Yellow
        exit 1
    }
    # Clean up any partial mapping before retrying
    net use $drive /D /Y 2>&1 | Out-Null
    net use "$($settings.Share)" /D /Y 2>&1 | Out-Null
}

& (Join-Path "$drive\" 'Scripts\Unattend2026\install.ps1')

# read-host "press enter to continue with unmapping deployment share..."

net use $drive /D /Y
