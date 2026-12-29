<#
.SYNOPSIS
    DHCP for the PKI2028 lab on the domain controller: authorization in AD, one IPv4 scope and the PXE
    options that send clients to the NDT boot server.

.DESCRIPTION
    Same settings as the classical PKI lab (Applications\PKI\ADDS\DHCPSettings.ps1), but idempotent: every
    item is checked first, so the step can be re-run.
    - Authorizes this server in AD (Add-DhcpServerInDC), creates the DHCP security groups and marks the
      DHCP post-install configuration as done in Server Manager.
    - Server options: 60 (PXEClient, with its option definition), 66 (boot server) and 67 (boot file).
      Skipped when BootServerIp is empty.
    - Scope DHCPScopes0IP (StartIP-EndIP, mask, lease) with the options DNS domain, DNS server and router.
    Only one DHCP server may answer on a subnet: AD authorization does not stop a DHCP server of another
    forest on the same subnet (e.g. the classical PKI lab's DC) from answering too.

.PARAMETER Computername
    Short name of this server (with DomainDNSName it forms the FQDN that is authorized in AD).
.PARAMETER DomainDNSName
    DNS name of the domain.
.PARAMETER DHCPServerIP
    IP address of this server, authorized in AD.
.PARAMETER BootServerIp
    PXE / WDS boot server (option 66). Empty = no PXE options.
.PARAMETER BootFile
    Boot file (option 67). Default boot\x86\wdsnbp.com.
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory)][string]$Computername,
    [Parameter(Mandatory)][string]$DomainDNSName,
    [Parameter(Mandatory)][string]$DHCPServerIP,
    [string]$BootServerIp = '',
    [string]$BootFile = 'boot\x86\wdsnbp.com',
    [Parameter(Mandatory)][string]$DHCPScopes0Name,
    [Parameter(Mandatory)][string]$DHCPScopes0StartIP,
    [Parameter(Mandatory)][string]$DHCPScopes0EndIP,
    [Parameter(Mandatory)][string]$DHCPScopes0SubnetMask,
    [Parameter(Mandatory)][string]$DHCPScopes0IP,
    [Parameter(Mandatory)][string]$DHCPScopes0OptionDNSDomainName,
    [Parameter(Mandatory)][string]$DHCPScopes0OptionDNSServer,
    [Parameter(Mandatory)][int]$DHCPScopes0OptionLease,
    [Parameter(Mandatory)][string]$DHCPScopes0OptionRouter
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'DHCP'

try {
    Assert-PkiElevated
    Import-Module DhcpServer
    $fqdn = "$Computername.$DomainDNSName"

    # Authorization and security groups
    if (Get-DhcpServerInDC | Where-Object { $_.IPAddress.IPAddressToString -eq $DHCPServerIP -or $_.DnsName -eq $fqdn }) {
        Write-PkiLog "Already authorized in AD: $fqdn ($DHCPServerIP)"
    } else {
        Add-DhcpServerInDC -DnsName $fqdn -IPAddress $DHCPServerIP
        Write-PkiLog "Authorized in AD: $fqdn ($DHCPServerIP)"
    }
    try {
        Add-DhcpServerSecurityGroup
        Restart-Service -Name DHCPServer
        Write-PkiLog 'DHCP security groups present; DHCP service restarted'
    } catch {
        Write-PkiLog "DHCP security groups: $($_.Exception.Message)" -Level WARN
    }
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\ServerManager\Roles\12' -Name 'ConfigurationState' -Value 2

    # PXE options (server level)
    if ($BootServerIp) {
        if (-not (Get-DhcpServerv4OptionDefinition -OptionId 60 -ErrorAction SilentlyContinue)) {
            Add-DhcpServerv4OptionDefinition -Name 'PXEClient' -OptionId 60 -Type String
            Write-PkiLog 'Option definition 60 (PXEClient) added'
        }
        Set-DhcpServerv4OptionValue -OptionId 66 -Value $BootServerIp
        Set-DhcpServerv4OptionValue -OptionId 67 -Value $BootFile
        Set-DhcpServerv4OptionValue -OptionId 60 -Value 'PXEClient'
        Write-PkiLog "PXE options: 66 = $BootServerIp, 67 = $BootFile, 60 = PXEClient"
    } else {
        Write-PkiLog 'No BootServerIp - PXE options not set'
    }

    # Scope
    $scope = Get-DhcpServerv4Scope -ScopeId $DHCPScopes0IP -ErrorAction SilentlyContinue
    if ($scope) {
        Set-DhcpServerv4Scope -ScopeId $DHCPScopes0IP -Name $DHCPScopes0Name -StartRange $DHCPScopes0StartIP -EndRange $DHCPScopes0EndIP
        Write-PkiLog "Scope $DHCPScopes0IP updated: $DHCPScopes0StartIP - $DHCPScopes0EndIP"
    } else {
        Add-DhcpServerv4Scope -Name $DHCPScopes0Name -StartRange $DHCPScopes0StartIP -EndRange $DHCPScopes0EndIP -SubnetMask $DHCPScopes0SubnetMask -State Active
        Write-PkiLog "Scope $DHCPScopes0IP added: $DHCPScopes0StartIP - $DHCPScopes0EndIP / $DHCPScopes0SubnetMask"
    }
    Set-DhcpServerv4Scope -ScopeId $DHCPScopes0IP -LeaseDuration (New-TimeSpan -Seconds $DHCPScopes0OptionLease)
    # -Force skips the check that the DNS server answers (it may still be starting)
    Set-DhcpServerv4OptionValue -ScopeId $DHCPScopes0IP -DnsDomain $DHCPScopes0OptionDNSDomainName -DnsServer $DHCPScopes0OptionDNSServer -Router $DHCPScopes0OptionRouter -Force
    Write-PkiLog "Scope options: DNS domain $DHCPScopes0OptionDNSDomainName, DNS server $DHCPScopes0OptionDNSServer, router $DHCPScopes0OptionRouter, lease $DHCPScopes0OptionLease s"
    exit 0
} catch {
    Write-PkiLog "DHCP configuration failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
