<#
.SYNOPSIS
    SMB hardening for the PKI2028 lab: signing required, encryption required with AES-256 ciphers.

.DESCRIPTION
    Server side (shares on this machine, e.g. CertEnroll$ on the DC and the issuing CA, SYSVOL/NETLOGON):
    signing required, every share encrypted (EncryptData), unencrypted access rejected, only the
    AES-256 ciphers offered. AES-256 keeps a 128-bit margin against Grover's algorithm, which is why
    AES-128 is left out on the server.

    Client side (this machine connecting to other servers): signing required and AES-256 preferred,
    but AES-128 stays allowed as a fallback so the NDT deploy share and other servers outside the lab
    still work. Client encryption is not forced for the same reason.

    SMB encryption and signing keys come from the Kerberos/NTLM session key (symmetric), so this is the
    "quantum-resistant symmetric" part of the lab, next to the ML-KEM key exchange of TLS.

    Policy wins: on Windows Server 2028 Server Core the secure-by-default baseline may already own some
    of these settings by policy; a setting refused by policy is reported, not forced. The changes apply
    to new SMB sessions; no reboot is needed.

.PARAMETER ServerCiphers
    Comma-separated SMB server ciphers. Default: AES_256_GCM,AES_256_CCM.

.PARAMETER ClientCiphers
    Comma-separated SMB client ciphers in preference order. Default: AES_256_GCM,AES_256_CCM,AES_128_GCM,AES_128_CCM.
#>
[CmdletBinding()]
param(
    [string]$ServerCiphers = 'AES_256_GCM,AES_256_CCM',
    [string]$ClientCiphers = 'AES_256_GCM,AES_256_CCM,AES_128_GCM,AES_128_CCM'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PKI2028.ps1')
Initialize-PkiLog -Name 'SmbHardening'

function ConvertTo-CipherList([string]$Value) {
    $list = @($Value -split '[,;\s]+' | Where-Object { $_ } | ForEach-Object { $_.ToUpper() })
    $valid = 'AES_256_GCM', 'AES_256_CCM', 'AES_128_GCM', 'AES_128_CCM'
    $bad = @($list | Where-Object { $valid -notcontains $_ })
    if ($list.Count -eq 0 -or $bad.Count -gt 0) { throw "Invalid cipher list '$Value'. Valid: $($valid -join ', ')" }
    $list -join ', '
}

try {
    Assert-PkiElevated
    Write-PkiLog "SMB hardening on $((Get-PkiOsInfo).Display)"
    $serverList = ConvertTo-CipherList $ServerCiphers
    $clientList = ConvertTo-CipherList $ClientCiphers

    $failed = 0
    $serverWanted = [ordered]@{
        RequireSecuritySignature = $true
        EncryptData              = $true
        RejectUnencryptedAccess  = $true
        EncryptionCiphers        = $serverList
    }
    $clientWanted = [ordered]@{
        RequireSecuritySignature = $true
        EncryptionCiphers        = $clientList
    }

    foreach ($side in 'Server', 'Client') {
        $wanted = if ($side -eq 'Server') { $serverWanted } else { $clientWanted }
        $current = if ($side -eq 'Server') { Get-SmbServerConfiguration } else { Get-SmbClientConfiguration }
        foreach ($name in $wanted.Keys) {
            $value = $wanted[$name]
            if ([string]$current.$name -eq [string]$value) {
                Write-PkiLog "SMB $side $name already $value"
                continue
            }
            $splat = @{ $name = $value; Confirm = $false; ErrorAction = 'Stop' }
            try {
                if ($side -eq 'Server') { Set-SmbServerConfiguration @splat -Force } else { Set-SmbClientConfiguration @splat -Force }
                Write-PkiLog "SMB $side $name = $value (was $($current.$name))"
            } catch {
                Write-PkiLog "SMB $side $name could not be set to $value (policy?): $($_.Exception.Message)" -Level WARN
            }
        }
        $after = if ($side -eq 'Server') { Get-SmbServerConfiguration } else { Get-SmbClientConfiguration }
        foreach ($name in $wanted.Keys) {
            if ([string]$after.$name -ne [string]$wanted[$name]) {
                Write-PkiLog "SMB $side $name is $($after.$name), expected $($wanted[$name])" -Level ERROR
                $failed++
            }
        }
    }

    if ($failed -gt 0) {
        Write-PkiLog "SMB hardening incomplete: $failed setting(s) not as expected (see above)." -Level ERROR
        exit 1
    }
    Write-PkiLog 'Done. SMB signing and AES-256 encryption required on this server; applies to new SMB sessions.'
    exit 0
} catch {
    Write-PkiLog "SMB hardening failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
