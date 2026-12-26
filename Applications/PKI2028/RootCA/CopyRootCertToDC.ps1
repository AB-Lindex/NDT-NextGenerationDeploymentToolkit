<#
.SYNOPSIS
    Copies the root CA certificate and CRL to the CertEnroll$ share on the PKI2028 domain controller.

.DESCRIPTION
    The domain controller imports the root certificate from there, publishes it to Active Directory, and the
    issuing CA copies the files to its CDP/AIA web folder. The DC may still be deploying, so the share is
    retried until it is reachable (TimeoutMinutes). Connects with the domain administrator account because
    this root CA is not domain joined.

.PARAMETER DCName
    Short name of the domain controller (e.g. DC28).
.PARAMETER DomainDNSName
    DNS name of the domain (e.g. ad28.corp).
.PARAMETER DomainNetBiosName
    NetBIOS name of the domain (e.g. AD28).
.PARAMETER DCAdminPwd
    Password of the domain Administrator account.
.PARAMETER TimeoutMinutes
    How long to wait for the share. Default 240.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DCName,
    [Parameter(Mandatory)][string]$DomainDNSName,
    [Parameter(Mandatory)][string]$DomainNetBiosName,
    [Parameter(Mandatory)][string]$DCAdminPwd,
    [int]$TimeoutMinutes = 240
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'RootCA'

$share = "\\$DCName.$DomainDNSName\CertEnroll$"
try {
    Assert-PkiElevated
    $certEnroll = Join-Path $env:SystemRoot 'System32\CertSrv\CertEnroll'
    $files = @(Get-ChildItem -Path $certEnroll -File | Where-Object { $_.Extension -in '.crt', '.crl' })
    if ($files.Count -eq 0) { throw "No certificate or CRL in $certEnroll - run ConfigureRootCA.ps1 first." }

    Write-PkiLog "Connecting to $share as $DomainNetBiosName\Administrator"
    if (-not (Connect-PkiShare -Path $share -User "$DomainNetBiosName\Administrator" -ClearPWD $DCAdminPwd -TimeoutMinutes $TimeoutMinutes)) {
        throw "$share not reachable within $TimeoutMinutes minutes."
    }
    try {
        foreach ($f in $files) {
            Copy-Item -LiteralPath $f.FullName -Destination $share -Force
            Write-PkiLog "Copied $($f.Name)"
        }
    } finally {
        Disconnect-PkiShare -Path $share
    }
    Write-PkiLog "Done. Root certificate and CRL are on $share."
    exit 0
} catch {
    Write-PkiLog "Copy to the domain controller failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
