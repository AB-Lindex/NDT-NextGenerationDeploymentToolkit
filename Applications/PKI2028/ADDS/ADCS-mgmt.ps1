<#
.SYNOPSIS
    Installs the AD CS management tools (Certification Authority and Certificate Templates consoles).
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ADDS'

try {
    Assert-PkiElevated
    $result = Install-WindowsFeature -Name 'RSAT-ADCS-Mgmt'
    if (-not $result.Success) { throw "Install-WindowsFeature RSAT-ADCS-Mgmt failed (exit code $($result.ExitCode))" }
    Write-PkiLog 'RSAT-ADCS-Mgmt installed'
    exit 0
} catch {
    Write-PkiLog "AD CS management tools failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
