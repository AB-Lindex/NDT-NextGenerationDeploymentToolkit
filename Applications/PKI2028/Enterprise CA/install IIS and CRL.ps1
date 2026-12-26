<#
.SYNOPSIS
    CDP/AIA web site and publication folder on the PKI2028 issuing CA.

.DESCRIPTION
    - C:\CertEnroll is the publication folder: the issuing CA writes its CRLs there (install-ECA.ps1) and
      its certificate is copied there; the root CA certificate and CRL are copied from the DC's
      CertEnroll$ share (runs as a domain admin after the AutoLogon step).
    - Shared as CertEnroll$ for the local Administrators group only, so a renewed root CRL can be dropped in.
    - IIS virtual directory /CertEnroll on the Default Web Site serves it over plain HTTP (CDP/AIA must not
      be HTTPS: revocation checking of the TLS certificate itself would depend on it). Double escaping is
      allowed on that directory only, for the '+' in delta CRL file names.
    Idempotent. Runs under Windows PowerShell 5.1 (WebAdministration).

.PARAMETER DCName
    Short name of the domain controller (e.g. DC28).
.PARAMETER DomainDNSName
    DNS name of the domain (e.g. ad28.corp).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DCName,
    [Parameter(Mandatory)][string]$DomainDNSName
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ECA'

$folder = 'C:\CertEnroll'
$shareName = 'CertEnroll$'
try {
    Assert-PkiElevated
    Import-Module WebAdministration

    if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    $admins = ([Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value
    if (-not (Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue)) {
        $null = New-SmbShare -Name $shareName -Path $folder -FullAccess $admins -Description 'PKI2028 CDP/AIA publication folder'
        Write-PkiLog "Share $shareName created ($admins only)"
    }

    $source = "\\$DCName.$DomainDNSName\CertEnroll$"
    $files = @(Get-ChildItem -Path $source -File | Where-Object { $_.Extension -in '.crt', '.crl' })
    if ($files.Count -eq 0) { throw "No root certificate or CRL on $source." }
    foreach ($f in $files) {
        Copy-Item -LiteralPath $f.FullName -Destination $folder -Force
        Write-PkiLog "Copied $($f.Name) from $source"
    }

    $site = 'IIS:\Sites\Default Web Site'
    if (-not (Test-Path "$site\CertEnroll")) {
        $null = New-Item "$site\CertEnroll" -Type VirtualDirectory -PhysicalPath $folder
        Write-PkiLog "Virtual directory /CertEnroll -> $folder"
    }
    Set-WebConfigurationProperty -PSPath 'IIS:\' -Location 'Default Web Site/CertEnroll' -Filter '/system.webServer/security/requestFiltering' -Name 'allowDoubleEscaping' -Value $true
    Write-PkiLog 'allowDoubleEscaping enabled on /CertEnroll (delta CRL names)'
    exit 0
} catch {
    Write-PkiLog "CDP/AIA web site setup failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
