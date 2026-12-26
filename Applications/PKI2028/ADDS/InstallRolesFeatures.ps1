<#
.SYNOPSIS
    Installs the AD DS, DNS and DHCP roles plus management tools on the PKI2028 domain controller.

.DESCRIPTION
    DHCP is installed but not configured (no scope, no PXE options) so the lab can share a subnet with
    another DHCP server; DHCPSettings.ps1 (action "Configure DHCP 2028") configures it when needed.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ADDS'

$features = @(
    'AD-Domain-Services',
    'DHCP',
    'DNS',
    'GPMC',
    'RSAT-AD-PowerShell',
    'RSAT-AD-AdminCenter',
    'RSAT-ADDS-Tools',
    'RSAT-DHCP',
    'RSAT-DNS-Server'
)

try {
    Assert-PkiElevated
    Write-PkiLog "AD DS roles on $((Get-PkiOsInfo).Display)"
    $result = Install-WindowsFeature -Name $features -IncludeManagementTools
    if (-not $result.Success) { throw "Install-WindowsFeature failed (exit code $($result.ExitCode))" }
    Write-PkiLog "Installed: $($features -join ', ') (restart needed: $($result.RestartNeeded))"
    exit 0
} catch {
    Write-PkiLog "AD DS role installation failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
