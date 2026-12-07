# Get OS WIM path based on MAC address configuration
param(
    [Parameter(Mandatory=$true)]
    [string]$MACAddress,

    [string]$ShareRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..')),

    # install.ps1 already holds these and passes them on; omitted ones are loaded from the share (standalone use)
    $Machine,
    $SectionCatalog
)

try { . (Join-Path $PSScriptRoot 'Import-NDTModule.ps1') }
catch { Write-Error $_.Exception.Message; exit 1 }

Write-Host "Using MAC Address: $MACAddress" -ForegroundColor Yellow

# Machine config = CustomSettings.json merged with Control\Projects
$machineConfig = $Machine
if (-not $machineConfig) {
    try { $customSettings = Get-NDTMachine -LocalPath $ShareRoot }
    catch { Write-Error $_.Exception.Message; exit 1 }
    $machineConfig = $customSettings.$MACAddress
    if (-not $machineConfig) {
        Write-Error "No configuration found for MAC address: $MACAddress"
        exit 1
    }
}
$sections = $SectionCatalog
if (-not $sections) {
    $sections = Get-Content -Path (Join-Path $ShareRoot 'Control\Sections.json') -Raw | ConvertFrom-Json
}

# OS from the MAC block first, then from the first referenced section that sets one; WIM path and index from OS.json
$osImage = Resolve-NDTOsImage -Machine $machineConfig -SectionCatalog $sections -LocalPath $ShareRoot
if (-not $osImage) {
    Write-Error "No OS specified in configuration for MAC address: $MACAddress"
    exit 1
}
if ($osImage.Source -ne 'machine') {
    Write-Host "OS resolved from $($osImage.Source): $($osImage.OsKey)" -ForegroundColor Cyan
}
Write-Host "OS Reference: $($osImage.OsKey)" -ForegroundColor Cyan
if ($osImage.Error) {
    Write-Error $osImage.Error
    exit 1
}

Write-Host "WIM Path: $($osImage.WimPath)" -ForegroundColor Green
Write-Host "WIM Index: $($osImage.Index)" -ForegroundColor Green

# Return path, index, and resolved OS key as object
return [PSCustomObject]@{
    OsKey = $osImage.OsKey
    Path  = $osImage.WimPath
    Index = $osImage.Index
}
