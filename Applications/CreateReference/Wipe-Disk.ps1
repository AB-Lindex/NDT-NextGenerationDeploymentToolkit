<#
.SYNOPSIS
    Wipes disk 0 and shuts down Windows PE.
.DESCRIPTION
    Last WinPE step of the reference-image session, after the capture and the move of the WIM. WinPE runs
    from the RAM disk (X:), so disk 0 is not in use. The next boot from the ISO finds no disk to resume
    and deploys a fresh OS, so the cycle repeats. Refuses to run outside WinPE.
#>

[CmdletBinding()]
param(
    [int]$DiskNumber = 0
)

# HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT exists only in WinPE (same check as Capture-ReferenceImage.ps1).
if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT')) {
    Write-Error 'Not running in WinPE - refusing to wipe a disk'
    exit 1
}

Write-Output "========================================"
Write-Output "  Wiping disk $DiskNumber and shutting down..."
Write-Output "========================================"
Write-Output "  Next boot from the ISO will deploy a fresh OS."

$diskpartScript = "select disk $DiskNumber`nclean`nexit"
$diskpartScript | diskpart
if ($LASTEXITCODE -ne 0) {
    Write-Error "diskpart failed (exit $LASTEXITCODE)"
    exit $LASTEXITCODE
}
Write-Output "  [OK] Disk $DiskNumber wiped"

# An open F8 command prompt holds the shutdown (helper on the share; skipped if this share predates it).
$shareRoot = if ($env:NDT_SHAREROOT) { $env:NDT_SHAREROOT } else { 'Z:\' }
$waitF8    = Join-Path $shareRoot 'Scripts\unattend2026\Wait-F8Shell.ps1'
if (Test-Path -LiteralPath $waitF8) { $null = & $waitF8 }

Write-Output "  Shutting down..."
wpeutil shutdown
exit 0
