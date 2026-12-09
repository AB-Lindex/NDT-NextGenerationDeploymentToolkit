<#
.SYNOPSIS
    Hardens the HTTPS bindings of an existing IIS: TLS 1.3 only, AEAD cipher suites only,
    and post-quantum (ML-KEM hybrid) key exchange when the OS exposes it.

.DESCRIPTION
    Run as a PowerShell 5.1 action ("PowerShell": "powershell5" in DeploymentActions.json);
    IIS and the WebAdministration module are unreliable in PowerShell 7.

    HTTP.sys per-binding flags (disablelegacytls, disabletls12) are set on every certificate
    binding. Machine-wide changes:
    - the TLS 1.3 cipher suites below are enabled in the Schannel cipher list (additive);
    - TLS 1.0 and TLS 1.1 are disabled on the Schannel SERVER side (Enabled=0,
      DisabledByDefault=1), because Server 2025 still negotiates them for inbound connections
      despite disablelegacytls. This also applies to other inbound Schannel services (RDP,
      WinRM, SQL). The Client side (outbound connections) is NOT touched. Schannel reads these
      keys at boot: a reboot is required before they take effect (logged when changed).

    PQC: the ML-KEM hybrid group X25519_MLKEM768 (Schannel name; the IETF/OpenSSL spelling
    X25519MLKEM768 is NOT recognised by Schannel and is removed if an earlier run added it) is
    enabled explicitly at priority 0. Server 2025 needs KB5099536 (build 26100.33158, July 2026)
    or later; the UBR is logged. No OS version check is made - support is detected by
    capability, so the same script runs on any build that has the group. Get-TlsEccCurve lists only enabled
    groups, so it cannot be used to detect support beforehand; success is verified by reading
    the list back afterwards. PQC is best effort and never fails the step: on a build without
    ML-KEM this is logged and the TLS 1.3 hardening continues. Any other ML-KEM groups already
    enabled are kept.

    Note: `netsh http update sslcert` replaces the binding record, so other per-binding
    HTTP.sys flags (client cert negotiation, etc.) revert to defaults. Re-run this script
    after anyone re-creates or edits an HTTPS binding in IIS Manager.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$LogDir  = if ($env:NDT_DEPLOYDIR) { $env:NDT_DEPLOYDIR } else { $env:TEMP }
$LogFile = Join-Path $LogDir 'IIS-TLS13-PQC.log'

function Write-Log {
    param([Parameter(Mandatory)][string]$Value)
    $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Value
    Add-Content -Path $LogFile -Value $line -Force
    Write-Output $line
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Must run elevated.' }

$ubr = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).UBR
Write-Log "Starting IIS TLS 1.3 / PQC hardening (PowerShell $($PSVersionTable.PSVersion), build $([Environment]::OSVersion.Version), UBR $ubr)"

# 1. TLS 1.3 cipher suites (all AEAD). Enabled in the Schannel list; legacy suites are left alone
#    because TLS 1.2 and older are refused per binding below.
$tls13Suites = 'TLS_AES_256_GCM_SHA384', 'TLS_AES_128_GCM_SHA256', 'TLS_CHACHA20_POLY1305_SHA256'
# The TLS cmdlets return a single List object, so enumerate with foreach, not the pipeline.
$enabled = @(foreach ($s in (Get-TlsCipherSuite)) { $s.Name })
foreach ($suite in $tls13Suites) {
    if ($enabled -contains $suite) {
        Write-Log "Cipher suite already enabled: $suite"
    } else {
        Enable-TlsCipherSuite -Name $suite
        Write-Log "Cipher suite enabled: $suite"
    }
}

# 1b. Disable TLS 1.0 / 1.1 for inbound connections (Schannel server side, machine-wide)
$schannelProtocols = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'
$rebootRequired = $false
foreach ($protocol in 'TLS 1.0', 'TLS 1.1') {
    $key = Join-Path $schannelProtocols "$protocol\Server"
    $current = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
    if ($current -and $current.Enabled -eq 0 -and $current.DisabledByDefault -eq 1) {
        Write-Log "Schannel $protocol server side already disabled"
        continue
    }
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty -Path $key -Name 'Enabled' -Value 0 -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $key -Name 'DisabledByDefault' -Value 1 -PropertyType DWord -Force | Out-Null
    Write-Log "Schannel $protocol server side disabled"
    $rebootRequired = $true
}

# 2. PQC key exchange - best effort
$pqcGroup = 'X25519_MLKEM768'
$wrongPqcName = 'X25519MLKEM768'
try {
    $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    Write-Log "Schannel groups before: $($curves -join ', ')"

    # Earlier versions of this script added the IETF spelling, which Schannel ignores
    if ($curves -contains $wrongPqcName) {
        Disable-TlsEccCurve -Name $wrongPqcName
        Write-Log "Removed unrecognised group name: $wrongPqcName"
        $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    }

    if ($curves.Count -gt 0 -and $curves[0] -eq $pqcGroup) {
        Write-Log "PQC hybrid group already at priority 0: $pqcGroup"
    } else {
        # Already enabled lower in the list: remove first so it can be re-added at position 0
        if ($curves -contains $pqcGroup) { Disable-TlsEccCurve -Name $pqcGroup }
        Enable-TlsEccCurve -Name $pqcGroup -Position 0
    }

    $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    Write-Log "Schannel groups after: $($curves -join ', ')"
    if ($curves.Count -gt 0 -and $curves[0] -eq $pqcGroup) {
        Write-Log "PQC hybrid group enabled at priority 0: $pqcGroup"
    } else {
        Write-Log "PQC: $pqcGroup is not active on this build. Server 2025 needs KB5099536 (UBR 33158) or later - install it and re-run; TLS 1.3 hardening continues."
    }
} catch {
    Write-Log "PQC: $pqcGroup could not be enabled, $($_.Exception.Message). TLS 1.3 hardening continues."
}

# 3. Per-binding HTTP.sys flags on every IIS certificate binding
Import-Module WebAdministration
$iisAppId = '{4dc3e181-e14b-4a21-b022-59fc669b0914}'
$bindings = @(Get-ChildItem IIS:\SslBindings)
if ($bindings.Count -eq 0) { throw 'No HTTPS certificate bindings found in IIS:\SslBindings.' }

foreach ($b in $bindings) {
    if (-not $b.Thumbprint) {
        Write-Log "WARNING: binding $($b.PSChildName) has no certificate hash (central certificate store?) - skipped"
        continue
    }
    $store = if ($b.Store) { $b.Store } else { 'MY' }
    if ($b.Host) {
        $target = "hostnameport=$($b.Host):$($b.Port)"
    } else {
        $ip = $b.IPAddress.ToString()
        if ($ip.Contains(':')) { $ip = "[$ip]" }
        $target = "ipport=${ip}:$($b.Port)"
    }

    $netshArgs = @('http', 'update', 'sslcert', $target,
        "certhash=$($b.Thumbprint)", "appid=$iisAppId", "certstorename=$store",
        'disablelegacytls=enable', 'disabletls12=enable')
    $out = & netsh @netshArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Log "ERROR: netsh $($netshArgs -join ' ') -> $($out.Trim())"
        throw "Failed to update $target"
    }
    Write-Log "TLS 1.3 only applied: $target"
}

if ($rebootRequired) {
    Write-Log 'Done. REBOOT REQUIRED: the Schannel TLS 1.0/1.1 server-side changes take effect only after a restart. HTTP.sys binding flags apply to new connections immediately.'
} else {
    Write-Log 'Done. HTTP.sys applies the flags to new connections immediately; no IIS restart or reboot is required.'
}
exit 0
