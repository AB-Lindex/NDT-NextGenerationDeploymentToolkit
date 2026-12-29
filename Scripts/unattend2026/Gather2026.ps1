# Gather2026.ps1
# Gather information about the running OS (full OS only, not WinPE) and store it as the "OS"
# section of settings.json in the deployment folder. -PassThru returns the object instead of
# writing it. PS 5.1-compatible; needs administrator rights (the folder is SYSTEM + Administrators).

[CmdletBinding()]
param(
    [string]$DeployDir = 'C:\Windows\Temp\DeploymentLogs',
    [switch]$PassThru
)

$cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1

# Win32_OperatingSystem.Caption is used for the name: the registry ProductName still says
# "Windows 10" on Windows 11.
$productName = if ($os.Caption) { ($os.Caption -replace '^Microsoft\s+', '').Trim() } else { [string]$cv.ProductName }

$build = [string]$cv.CurrentBuild
if ($null -ne $cv.UBR) { $build = "$build.$($cv.UBR)" }

$osInfo = [PSCustomObject]@{
    ProductName      = $productName
    EditionID        = [string]$cv.EditionID
    InstallationType = [string]$cv.InstallationType   # 'Server', 'Server Core' or 'Client'
    DisplayVersion   = [string]$cv.DisplayVersion
    Build            = $build
    Version          = [string]$os.Version
    Architecture     = [string]$os.OSArchitecture
    ProductType      = if ($null -ne $os.ProductType) { [int]$os.ProductType } else { $null }   # 1 workstation, 2 domain controller, 3 server
}

if ($PassThru) {
    return $osInfo
}

$settingsPath = Join-Path $DeployDir 'settings.json'
if (-not (Test-Path $settingsPath)) {
    Write-Error "settings.json not found: $settingsPath" -ErrorAction Continue
    exit 1
}

try {
    $settings = Get-Content -Path $settingsPath -Raw | ConvertFrom-Json
    $settings | Add-Member -NotePropertyName 'OS' -NotePropertyValue $osInfo -Force
    $settings | ConvertTo-Json -Depth 4 | Set-Content -Path $settingsPath -Encoding UTF8
} catch {
    Write-Error "Could not update ${settingsPath}: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

Write-Host "OS section written to ${settingsPath}: $($osInfo.ProductName) ($($osInfo.InstallationType)), build $($osInfo.Build)" -ForegroundColor Green
