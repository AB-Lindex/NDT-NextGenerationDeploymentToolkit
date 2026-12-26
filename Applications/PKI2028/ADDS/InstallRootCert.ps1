<#
.SYNOPSIS
    Root certificate hand-over point on the PKI2028 domain controller.

.DESCRIPTION
    1. Creates C:\CertEnroll shared as CertEnroll$ for the local Administrators group only (the root CA
       connects with the domain Administrator account; the issuing CA reads it as a domain admin). No
       Everyone access.
    2. Waits until the root CA has copied its self-signed certificate (and CRL) there (TimeoutMinutes).
    3. Imports the root certificate into LocalMachine\Root and publishes it to Active Directory
       (certutil -dspublish ... RootCA), so every domain member trusts the ML-DSA root through Group Policy.
       Needs Enterprise Admins (the forest's Administrator account).

.PARAMETER TimeoutMinutes
    How long to wait for the root certificate. Default 240.
#>
[CmdletBinding()]
param(
    [int]$TimeoutMinutes = 240
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'RootCert'

$folder = 'C:\CertEnroll'
$shareName = 'CertEnroll$'
try {
    Assert-PkiElevated
    # Names from well-known SIDs: the account names are localised on a non-English OS
    $admins = ([Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value
    $everyone = ([Security.Principal.SecurityIdentifier]'S-1-1-0').Translate([Security.Principal.NTAccount]).Value
    if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    $share = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue
    if (-not $share) {
        $null = New-SmbShare -Name $shareName -Path $folder -FullAccess $admins -Description 'PKI2028 root certificate and CRL hand-over'
        Write-PkiLog "Share $shareName created ($admins only)"
    } else {
        foreach ($ace in @(Get-SmbShareAccess -Name $shareName | Where-Object { $_.AccountName -eq $everyone })) {
            $null = Revoke-SmbShareAccess -Name $shareName -AccountName $ace.AccountName -Force
            Write-PkiLog "Removed $everyone from share $shareName"
        }
        if (-not (Get-SmbShareAccess -Name $shareName | Where-Object { $_.AccountName -eq $admins })) {
            $null = Grant-SmbShareAccess -Name $shareName -AccountName $admins -AccessRight Full -Force
        }
    }

    $found = Wait-PkiCondition -Activity "the root CA certificate in $folder" -TimeoutMinutes $TimeoutMinutes -Condition {
        @(Get-PkiSelfSignedCertificate -Folder $folder).Count -gt 0
    }
    if (-not $found) { throw "No root certificate arrived in $folder within $TimeoutMinutes minutes." }

    foreach ($root in @(Get-PkiSelfSignedCertificate -Folder $folder)) {
        $c = $root.Certificate
        Write-PkiLog "Root certificate: $($c.Subject), $($c.SignatureAlgorithm.FriendlyName), thumbprint $($c.Thumbprint)"
        if (-not (Test-Path "Cert:\LocalMachine\Root\$($c.Thumbprint)")) {
            $null = Import-Certificate -FilePath $root.File -CertStoreLocation Cert:\LocalMachine\Root
            Write-PkiLog 'Imported into LocalMachine\Root'
        }
        $r = Invoke-PkiNative 'certutil.exe' @('-f', '-dspublish', $root.File, 'RootCA')
        if ($r.ExitCode -ne 0) { throw "certutil -dspublish RootCA failed: $($r.Text)" }
        Write-PkiLog 'Published to Active Directory (Certification Authorities container)'
    }
    exit 0
} catch {
    Write-PkiLog "Root certificate hand-over failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
