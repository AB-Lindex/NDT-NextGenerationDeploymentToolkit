<#
.SYNOPSIS
    AD DS hardening for the PKI2028 forest by Group Policy: Kerberos AES-256 only, LDAP signing and
    channel binding required, certificate autoenrollment on.

.DESCRIPTION
    Kerberos and LDAP sessions are protected with symmetric keys (AES) derived from Kerberos; quantum
    computers halve symmetric key strength at most (Grover), so AES-256 keeps a 128-bit margin. RC4, DES and
    (by default) AES-128 are refused. AD DS itself has no PQC switch: TLS to the DC (LDAPS) gets the hybrid
    ML-KEM key exchange from Set-SchannelPQC.ps1, and a PQC (ML-DSA) LDAPS certificate is the opt-in
    Enroll-LDAPSCertificate.ps1 (Server 2028 only).

    GPO "PKI2028 Domain Security" (linked to the domain, so it also applies to the DCs):
      - Network security: Configure encryption types allowed for Kerberos = KerberosEncTypes
        (HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Kerberos\Parameters\SupportedEncryptionTypes)
      - Network security: LDAP client signing requirements = Require signing (LDAPClientIntegrity = 2)
      - Certificate Services Client - Auto-Enrollment = enabled, renew and update (AEPolicy = 7); domain
        members then enroll the autoenroll templates of the issuing CA (PQC-Computer).
    GPO "PKI2028 Domain Controller Security" (linked to the Domain Controllers OU):
      - Domain controller: LDAP server signing requirements = Require signing (LDAPServerIntegrity = 2)
      - Domain controller: LDAP server channel binding token requirements = LdapChannelBinding (default 2, Always)
      - KDC DefaultDomainSupportedEncTypes = KerberosEncTypes (accounts without msDS-SupportedEncryptionTypes)

    The values are written with Set-GPRegistryValue, so GPMC shows them under "Extra Registry Settings"
    (Administrative Templates for the AEPolicy value). Idempotent: existing GPOs and links are reused and
    the values re-applied. Runs on the domain controller as a Domain Admin.

.PARAMETER KerberosEncTypes
    AES256 (default) or AES128,AES256.
.PARAMETER LdapChannelBinding
    0 = never, 1 = when supported, 2 = always (default).
#>
[CmdletBinding()]
param(
    [string]$KerberosEncTypes = 'AES256',
    [ValidateSet('0', '1', '2')][string]$LdapChannelBinding = '2',
    [string]$DomainGpoName = 'PKI2028 Domain Security',
    [string]$DcGpoName = 'PKI2028 Domain Controller Security'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ADHardening'

function Get-PkiGpo([string]$Name, [string]$Comment) {
    $gpo = Get-GPO -Name $Name -ErrorAction SilentlyContinue
    if (-not $gpo) {
        $gpo = New-GPO -Name $Name -Comment $Comment
        Write-PkiLog "GPO created: $Name"
    }
    $gpo
}

function Add-PkiGpoLink($Gpo, [string]$Target) {
    $links = @((Get-GPInheritance -Target $Target).GpoLinks)
    if ($links | Where-Object { $_.GpoId -eq $Gpo.Id }) {
        Write-PkiLog "GPO '$($Gpo.DisplayName)' already linked to $Target"
    } else {
        $null = New-GPLink -Guid $Gpo.Id -Target $Target -LinkEnabled Yes
        Write-PkiLog "GPO '$($Gpo.DisplayName)' linked to $Target"
    }
}

function Set-PkiGpoDword {
    [CmdletBinding(SupportsShouldProcess)]
    param($Gpo, [string]$Key, [string]$Name, [int]$Value)
    if ($PSCmdlet.ShouldProcess("$($Gpo.DisplayName): $Key\$Name", "Set DWORD $Value")) {
        $null = Set-GPRegistryValue -Guid $Gpo.Id -Key $Key -ValueName $Name -Type DWord -Value $Value
        Write-PkiLog ("  {0}\{1} = {2} (0x{2:X})" -f $Key, $Name, $Value)
    }
}

try {
    Assert-PkiElevated
    $mask = 0
    foreach ($t in @($KerberosEncTypes -split '[,;\s]+' | Where-Object { $_ })) {
        switch ($t.ToUpper()) {
            'AES128' { $mask = $mask -bor 0x8 }
            'AES256' { $mask = $mask -bor 0x10 }
            default { throw "Unsupported Kerberos encryption type '$t' (allowed: AES128, AES256)." }
        }
    }
    if ($mask -eq 0) { throw 'KerberosEncTypes is empty.' }

    Import-Module GroupPolicy, ActiveDirectory
    $domain = Get-ADDomain
    Write-PkiLog "AD hardening for $($domain.DNSRoot): Kerberos $KerberosEncTypes (0x$('{0:X}' -f $mask)), LDAP signing required, channel binding $LdapChannelBinding"

    $domainGpo = Get-PkiGpo -Name $DomainGpoName -Comment 'PKI2028: Kerberos AES only, LDAP client signing, certificate autoenrollment'
    Write-PkiLog "Settings in '$DomainGpoName':"
    Set-PkiGpoDword -Gpo $domainGpo -Key 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Kerberos\Parameters' -Name 'SupportedEncryptionTypes' -Value $mask
    Set-PkiGpoDword -Gpo $domainGpo -Key 'HKLM\System\CurrentControlSet\Services\LDAP' -Name 'LDAPClientIntegrity' -Value 2
    Set-PkiGpoDword -Gpo $domainGpo -Key 'HKLM\Software\Policies\Microsoft\Cryptography\AutoEnrollment' -Name 'AEPolicy' -Value 7
    Add-PkiGpoLink $domainGpo $domain.DistinguishedName

    $dcGpo = Get-PkiGpo -Name $DcGpoName -Comment 'PKI2028: LDAP signing and channel binding required, KDC AES only'
    Write-PkiLog "Settings in '$DcGpoName':"
    Set-PkiGpoDword -Gpo $dcGpo -Key 'HKLM\System\CurrentControlSet\Services\NTDS\Parameters' -Name 'LDAPServerIntegrity' -Value 2
    Set-PkiGpoDword -Gpo $dcGpo -Key 'HKLM\System\CurrentControlSet\Services\NTDS\Parameters' -Name 'LdapEnforceChannelBinding' -Value ([int]$LdapChannelBinding)
    Set-PkiGpoDword -Gpo $dcGpo -Key 'HKLM\System\CurrentControlSet\Services\KDC' -Name 'DefaultDomainSupportedEncTypes' -Value $mask
    Add-PkiGpoLink $dcGpo $domain.DomainControllersContainer

    $r = Invoke-PkiNative 'gpupdate.exe' @('/target:computer', '/force')
    if ($r.ExitCode -ne 0) { Write-PkiLog "gpupdate returned $($r.ExitCode): $($r.Text)" -Level WARN } else { Write-PkiLog 'gpupdate /target:computer done' }
    Write-PkiLog 'Done. Existing Kerberos tickets keep their encryption type until they expire (klist purge or reboot).'
    exit 0
} catch {
    Write-PkiLog "AD hardening failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
