# Moves ONE captured reference WIM (Reference\ref-<name>.wim) to Operating Systems\ref-<name>\<name>.wim
# Only the WIM named by -OutputPath is moved; other WIMs in Reference\ may still be captured right now.
# Runs as a WinPE step after the capture; without -OutputPath it uses the capture's default,
# <share>\Reference\<computername>.wim ($env:NDT_COMPUTERNAME and $env:NDT_SHAREROOT are set by install.ps1).
param(
    [string]$OutputPath = $(if ($env:NDT_COMPUTERNAME) { Join-Path $(if ($env:NDT_SHAREROOT) { $env:NDT_SHAREROOT } else { 'Z:\' }) "Reference\$($env:NDT_COMPUTERNAME.ToLower()).wim" } else { "" })
)

if (-not $OutputPath) {
    Write-Error 'No -OutputPath given and NDT_COMPUTERNAME is not set'
    exit 1
}

$DeployRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$RefPath    = Join-Path $DeployRoot 'Reference'
$OSPath     = Join-Path $DeployRoot 'Operating Systems'

if (-not (Test-Path -LiteralPath $OutputPath -PathType Leaf)) {
    Write-Error "Captured WIM not found: $OutputPath"
    exit 1
}

$wim = Get-Item -LiteralPath $OutputPath
if ($wim.DirectoryName.TrimEnd('\') -ne $RefPath.TrimEnd('\')) {
    Write-Error "Refusing to move $($wim.FullName): it is not directly in $RefPath"
    exit 1
}

$osName  = $wim.BaseName                             # ref-w2025dcg
$newName = ($osName -replace '^ref-', '') + '.wim'   # w2025dcg.wim
$osDir   = Join-Path $OSPath $osName

if (-not (Test-Path $osDir)) {
    Write-Output "Creating OS folder: $osDir"
    New-Item -Path $osDir -ItemType Directory -Force | Out-Null
}

$dest = Join-Path $osDir $newName
Write-Output "Moving $($wim.FullName) -> $dest"
# Move-Item -Force does not reliably overwrite an existing file on an SMB share in WinPE PowerShell 5
if (Test-Path -LiteralPath $dest) {
    Write-Output "Replacing existing image: $dest"
    Remove-Item -LiteralPath $dest -Force -ErrorAction Stop
}
Move-Item -LiteralPath $wim.FullName -Destination $dest -ErrorAction Stop
