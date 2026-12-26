<#
.SYNOPSIS
    Machine-wide Schannel hardening for the PKI2028 lab: hybrid post-quantum (ML-KEM) key exchange first,
    TLS 1.3 AEAD cipher suites enabled, TLS 1.0 / 1.1 refused for inbound connections.

.DESCRIPTION
    Covers every Schannel service on the machine (LDAPS on a DC, RDP, WinRM HTTPS, IIS, SQL). Unlike
    Applications\IIS With PQC\install.ps1 it does not touch IIS bindings.

    PREREQUISITE - checked first; when it fails the script logs the reason and exits 1 WITHOUT changing
    anything: Schannel with ML-KEM, i.e. Server 2025 (build 26100) with KB5099536 (UBR 33158) or later, or
    any newer build (Server 2028). Enable-TlsEccCurve accepts the group names on older builds, but an
    unpatched Schannel then resets every handshake that carries an ML-KEM key share.

    GROUP POLICY WINS: when the SSL Configuration Settings policy (HKLM\SOFTWARE\Policies\Microsoft\
    Cryptography\Configuration\SSL\00010002) sets EccCurves or Functions - a GPO, or the secure-by-default
    baseline of Windows Server 2028 Server Core - the local list is ignored by Schannel. The script then
    only reports the policy value (and warns when it offers no ML-KEM group) instead of fighting it.

    Group names are the Schannel spellings (x25519_mlkem768, not the IETF X25519MLKEM768, which Schannel
    ignores and which is removed if present). The order is applied exactly; groups not in the list are
    disabled. Keep at least one classical group for TLS 1.2 peers: the hybrid groups are TLS 1.3 only.

    REBOOT: the TLS 1.0 / 1.1 protocol keys are read at boot. Put a Reboot step after this action.

.PARAMETER TlsGroups
    Comma-separated group order. Default: x25519_mlkem768 (what browsers send), secp384r1_mlkem1024
    (CNSA 2.0 level), then the classical curve25519, NistP384, NistP256.
#>
[CmdletBinding()]
param(
    [string]$TlsGroups = 'x25519_mlkem768,secp384r1_mlkem1024,curve25519,NistP384,NistP256'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PKI2028.ps1')
Initialize-PkiLog -Name 'SchannelPQC'

try {
    Assert-PkiElevated
    $os = Get-PkiOsInfo
    Write-PkiLog "Schannel PQC hardening on $($os.Display), PowerShell $($PSVersionTable.PSVersion)"

    # Schannel group names (Microsoft: TLS Supported Groups in Windows 11 24H2, Server 2025 and later)
    $knownGroups = @(
        'x25519_mlkem768', 'secp256r1_mlkem768', 'secp384r1_mlkem1024', 'mlkem512', 'mlkem768', 'mlkem1024',
        'curve25519', 'NistP256', 'NistP384', 'NistP521', 'brainpoolP256r1', 'brainpoolP384r1', 'brainpoolP512r1'
    )
    $classicalGroups = @('curve25519', 'NistP256', 'NistP384', 'NistP521', 'brainpoolP256r1', 'brainpoolP384r1', 'brainpoolP512r1')
    $desired = @($TlsGroups -split '[,;\s]+' | Where-Object { $_ })
    $unknown = @($desired | Where-Object { $knownGroups -notcontains $_ })
    if ($desired.Count -eq 0 -or $unknown.Count -gt 0) {
        Write-PkiLog "Invalid TlsGroups '$TlsGroups' (unknown: $($unknown -join ', ')). Valid names: $($knownGroups -join ', '). Nothing was changed." -Level ERROR
        exit 1
    }
    if (-not ($desired | Where-Object { $_ -match 'mlkem' })) {
        Write-PkiLog "TlsGroups contains no ML-KEM group - the result is not post-quantum. Nothing was changed." -Level ERROR
        exit 1
    }
    if (-not ($desired | Where-Object { $classicalGroups -contains $_ })) {
        Write-PkiLog 'TlsGroups contains no classical group: TLS 1.2 peers will not be able to connect.' -Level WARN
    }

    if (-not (Test-PkiHybridTlsSupport)) {
        Write-PkiLog "Prerequisite not met - build $($os.Build).$($os.UBR) has no ML-KEM in Schannel. Requires build 26100 with KB5099536 (UBR 33158, July 2026) or later, or Server 2028. Patch the server and re-run this action. Nothing was changed." -Level ERROR
        exit 1
    }

    $rebootRequired = $false
    $sslPolicy = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Cryptography\Configuration\SSL\00010002' -ErrorAction SilentlyContinue
    $policyCurves = @($sslPolicy.EccCurves | Where-Object { $_ })
    $policySuites = [string]$sslPolicy.Functions

    # 1. TLS 1.3 cipher suites (all AEAD); additive, unless a policy owns the cipher suite order
    $tls13Suites = 'TLS_AES_256_GCM_SHA384', 'TLS_AES_128_GCM_SHA256', 'TLS_CHACHA20_POLY1305_SHA256'
    if ($policySuites) {
        Write-PkiLog "Cipher suite order is set by policy - left as it is: $policySuites"
        $missing = @($tls13Suites | Where-Object { $policySuites -notmatch $_ })
        if ($missing.Count -gt 0) { Write-PkiLog "The cipher suite policy does not list: $($missing -join ', ')" -Level WARN }
    } else {
        # The TLS cmdlets return a single List object, so enumerate with foreach, not the pipeline.
        $enabled = @(foreach ($s in (Get-TlsCipherSuite)) { $s.Name })
        foreach ($suite in $tls13Suites) {
            if ($enabled -contains $suite) { continue }
            Enable-TlsCipherSuite -Name $suite
            Write-PkiLog "Cipher suite enabled: $suite"
            $rebootRequired = $true
        }
        Write-PkiLog "TLS 1.3 cipher suites enabled: $($tls13Suites -join ', ')"
    }

    # 2. TLS 1.0 / 1.1 off for inbound connections (Schannel server side). Outbound (Client) is not touched.
    $schannelProtocols = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'
    foreach ($protocol in 'TLS 1.0', 'TLS 1.1') {
        $key = Join-Path $schannelProtocols "$protocol\Server"
        $current = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
        if ($current -and $current.Enabled -eq 0 -and $current.DisabledByDefault -eq 1) {
            Write-PkiLog "Schannel $protocol server side already disabled"
            continue
        }
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
        New-ItemProperty -Path $key -Name 'Enabled' -Value 0 -PropertyType DWord -Force | Out-Null
        New-ItemProperty -Path $key -Name 'DisabledByDefault' -Value 1 -PropertyType DWord -Force | Out-Null
        Write-PkiLog "Schannel $protocol server side disabled"
        $rebootRequired = $true
    }

    # 3. Key exchange groups
    if ($policyCurves.Count -gt 0) {
        Write-PkiLog "Group order is set by policy (GPO or the Server 2028 hardened baseline) - local list not changed: $($policyCurves -join ', ')"
        if (-not ($policyCurves | Where-Object { $_ -match 'mlkem' })) {
            Write-PkiLog 'The policy offers no ML-KEM group, so TLS on this machine is not post-quantum. Add x25519_mlkem768 at the top of the ECC Curve Order policy.' -Level WARN
        } elseif ($policyCurves[0] -notmatch 'mlkem') {
            Write-PkiLog "The policy lists an ML-KEM group but not first ($($policyCurves[0]) is first); put it at the top so it is negotiated." -Level WARN
        }
    } else {
        $getGroups = { @(foreach ($c in (Get-TlsEccCurve)) { [string]$c }) }
        $before = & $getGroups
        Write-PkiLog "Schannel groups before: $($before -join ', ')"

        # Earlier scripts added the IETF spelling, which Schannel ignores
        foreach ($wrong in @($before | Where-Object { $_ -eq 'X25519MLKEM768' })) {
            Disable-TlsEccCurve -Name $wrong
            Write-PkiLog "Removed unrecognised group name: $wrong"
            $rebootRequired = $true
        }

        if (((& $getGroups) -join ',') -eq ($desired -join ',')) {
            Write-PkiLog 'Group order already as configured'
        } else {
            for ($i = 0; $i -lt $desired.Count; $i++) {
                $current = & $getGroups
                if ($current.Count -gt $i -and $current[$i] -eq $desired[$i]) { continue }
                $existing = @($current | Where-Object { $_ -eq $desired[$i] })
                foreach ($e in $existing) { Disable-TlsEccCurve -Name $e }
                Enable-TlsEccCurve -Name $desired[$i] -Position $i
            }
            foreach ($extra in @(& $getGroups | Where-Object { $desired -notcontains $_ })) {
                Disable-TlsEccCurve -Name $extra
                Write-PkiLog "Group disabled (not in TlsGroups): $extra"
            }
            $rebootRequired = $true
        }

        $after = & $getGroups
        Write-PkiLog "Schannel groups after: $($after -join ', ')"
        if (($after -join ',') -ne ($desired -join ',')) {
            Write-PkiLog "The group order did not stick (expected $($desired -join ', ')). A policy may be overriding it." -Level ERROR
            exit 1
        }
    }

    if ($rebootRequired) {
        Write-PkiLog 'Done. REBOOT REQUIRED: the TLS 1.0 / 1.1 protocol keys are read at boot; the group and cipher suite order apply to new handshakes, a reboot makes sure every service picks them up.'
    } else {
        Write-PkiLog 'Done. Nothing changed.'
    }
    exit 0
} catch {
    Write-PkiLog "Schannel PQC hardening failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
