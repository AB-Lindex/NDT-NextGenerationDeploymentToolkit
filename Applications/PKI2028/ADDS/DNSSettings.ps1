<#
.SYNOPSIS
    DNS for the PKI2028 domain controller: forwarders, conditional forwarders and the CDP/AIA host record.

.DESCRIPTION
    - Forwarders: replaced by the given list.
    - Conditional forwarders: "zone=ip[|ip]" entries separated by ';' (AD integrated, forest-wide). Lets the
      lab resolve the deploy share's domain.
    - CDP/AIA host (e.g. crl.pkilab28.corp): an A record pointing at the issuing CA web server. The zone
      (everything after the first label) is created as an AD integrated primary zone when no existing zone
      covers the name. A dedicated name keeps the URLs inside every issued certificate independent of the
      AD domain name.
    Idempotent.

.PARAMETER Forwarders
    Comma-separated forwarder IP addresses. Empty = leave forwarders as they are.
.PARAMETER ConditionalForwarders
    e.g. "corp.example=10.0.0.10|10.0.0.11;other.example=10.1.0.10". Empty = none.
.PARAMETER CdpHost
    FQDN used in the CDP/AIA URLs.
.PARAMETER CdpIP
    IP address of the web server that serves /CertEnroll (the issuing CA).
#>
[CmdletBinding()]
param(
    [string]$Forwarders = '',
    [string]$ConditionalForwarders = '',
    [Parameter(Mandatory)][string]$CdpHost,
    [Parameter(Mandatory)][string]$CdpIP
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'DNS'

try {
    Assert-PkiElevated
    Import-Module DnsServer

    # Forwarders
    $fwd = @($Forwarders -split '[,;\s]+' | Where-Object { $_ })
    if ($fwd.Count -gt 0) {
        Set-DnsServerForwarder -IPAddress $fwd -PassThru:$false
        Write-PkiLog "Forwarders: $($fwd -join ', ')"
    }

    # Conditional forwarders
    foreach ($entry in @($ConditionalForwarders -split ';' | Where-Object { $_.Trim() })) {
        $zoneName, $ips = $entry.Split('=', 2)
        $zoneName = $zoneName.Trim()
        $masters = @("$ips" -split '[|,\s]+' | Where-Object { $_ })
        if (-not $zoneName -or $masters.Count -eq 0) { throw "Invalid conditional forwarder '$entry' (expected zone=ip[|ip])." }
        $zone = Get-DnsServerZone -Name $zoneName -ErrorAction SilentlyContinue
        if ($zone -and $zone.ZoneType -ne 'Forwarder') { throw "Zone $zoneName exists as $($zone.ZoneType), not a conditional forwarder." }
        if ($zone) {
            Set-DnsServerConditionalForwarderZone -Name $zoneName -MasterServers $masters
            Write-PkiLog "Conditional forwarder updated: $zoneName -> $($masters -join ', ')"
        } else {
            Add-DnsServerConditionalForwarderZone -Name $zoneName -MasterServers $masters -ReplicationScope Forest
            Write-PkiLog "Conditional forwarder added: $zoneName -> $($masters -join ', ')"
        }
    }

    # CDP/AIA host record
    $CdpHost = $CdpHost.Trim().TrimEnd('.')
    if ($CdpHost.IndexOf('.') -lt 1) { throw "CdpHost '$CdpHost' must be a fully qualified name." }
    $zones = @(Get-DnsServerZone | Where-Object { -not $_.IsReverseLookupZone -and $_.ZoneType -eq 'Primary' })
    $zone = $zones | Where-Object { $CdpHost.EndsWith(".$($_.ZoneName)", [StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object { $_.ZoneName.Length } -Descending | Select-Object -First 1
    if (-not $zone) {
        $zoneName = $CdpHost.Substring($CdpHost.IndexOf('.') + 1)
        Add-DnsServerPrimaryZone -Name $zoneName -ReplicationScope Forest
        Write-PkiLog "Primary zone added: $zoneName"
        $zone = Get-DnsServerZone -Name $zoneName
    }
    $label = $CdpHost.Substring(0, $CdpHost.Length - $zone.ZoneName.Length - 1)
    $existing = @(Get-DnsServerResourceRecord -ZoneName $zone.ZoneName -Name $label -RRType A -ErrorAction SilentlyContinue)
    if ($existing | Where-Object { $_.RecordData.IPv4Address.IPAddressToString -eq $CdpIP }) {
        Write-PkiLog "A record already present: $CdpHost -> $CdpIP"
    } else {
        foreach ($r in $existing) { Remove-DnsServerResourceRecord -ZoneName $zone.ZoneName -InputObject $r -Force }
        Add-DnsServerResourceRecordA -ZoneName $zone.ZoneName -Name $label -IPv4Address $CdpIP
        Write-PkiLog "A record added: $CdpHost -> $CdpIP (zone $($zone.ZoneName))"
    }
    exit 0
} catch {
    Write-PkiLog "DNS configuration failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
