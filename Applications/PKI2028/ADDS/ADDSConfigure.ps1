<#
.SYNOPSIS
    Creates the PKI2028 forest (new forest, integrated DNS) on this server.

.DESCRIPTION
    Idempotent: does nothing when the server is already a domain controller. No reboot here; the
    deployment group has a Reboot step after this action. Windows Server 2025 and later create the forest
    with LDAP signing required by default; Set-ADHardening.ps1 makes that and the rest explicit by policy.

.PARAMETER DomainDNSName
    DNS name of the new forest root domain (e.g. ad28.corp).
.PARAMETER DomainNetBiosName
    NetBIOS name (e.g. AD28).
.PARAMETER DomainLevel
    Domain functional level. Default 10 (Windows Server 2025).
.PARAMETER ForestLevel
    Forest functional level. Default 10 (Windows Server 2025).
.PARAMETER SafeModeAdminPwd
    DSRM (safe mode) administrator password.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DomainDNSName,
    [Parameter(Mandatory)][string]$DomainNetBiosName,
    [int]$DomainLevel = 10,
    [int]$ForestLevel = 10,
    [Parameter(Mandatory)][string]$SafeModeAdminPwd
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ADDS'

try {
    Assert-PkiElevated
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.DomainRole -ge 4) {
        Write-PkiLog "Already a domain controller of $($cs.Domain) - nothing to do"
        exit 0
    }
    Write-PkiLog "Creating forest $DomainDNSName ($DomainNetBiosName), domain level $DomainLevel, forest level $ForestLevel"
    $result = Install-ADDSForest -DomainName $DomainDNSName -DomainNetbiosName $DomainNetBiosName `
        -DomainMode $DomainLevel -ForestMode $ForestLevel `
        -SafeModeAdministratorPassword (ConvertTo-PkiSecureString $SafeModeAdminPwd) `
        -InstallDns -NoRebootOnCompletion -Force
    if ($result.Status -ne 'Success') { throw "Install-ADDSForest: $($result.Status) - $($result.Message)" }
    Write-PkiLog "Forest $DomainDNSName created; reboot pending"
    exit 0
} catch {
    Write-PkiLog "Forest creation failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
