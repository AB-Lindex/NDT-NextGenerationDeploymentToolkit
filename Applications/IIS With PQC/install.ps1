<#
.SYNOPSIS
    Hardens the HTTPS bindings of an existing IIS: TLS 1.3 only, AEAD cipher suites only,
    and post-quantum (ML-KEM hybrid) key exchange when the OS exposes it.

.DESCRIPTION
    Run as a PowerShell 5.1 action ("PowerShell": "powershell5" in DeploymentActions.json);
    IIS and the WebAdministration module are unreliable in PowerShell 7.

    Scope is IIS only: HTTP.sys per-binding flags (disablelegacytls, disabletls12) are set on
    every certificate binding. Schannel protocol registry keys (RDP, WinRM, SQL, outbound
    clients) are NOT touched. The only machine-wide change is enabling the TLS 1.3 cipher
    suites below in the Schannel cipher list (additive, nothing is disabled).

    PQC is best effort and never fails the step: if no ML-KEM hybrid group is present in the
    Schannel curve list (Get-TlsEccCurve) this is logged and nothing else changes.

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

Write-Log "Starting IIS TLS 1.3 / PQC hardening (PowerShell $($PSVersionTable.PSVersion), build $([Environment]::OSVersion.Version))"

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

# 2. PQC key exchange - best effort
try {
    $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    $pqcCurves = @($curves | Where-Object { $_ -match 'MLKEM|ML-KEM|Kyber' })
    if ($pqcCurves.Count -gt 0) {
        $pos = 0
        foreach ($curve in $pqcCurves) {
            Enable-TlsEccCurve -Name $curve -Position $pos
            Write-Log "PQC hybrid group enabled at priority ${pos}: $curve"
            $pos++
        }
    } else {
        Write-Log "PQC: no ML-KEM hybrid group is exposed by Schannel on this build (curves: $($curves -join ', ')). Install a newer cumulative update and re-run; TLS 1.3 hardening continues."
    }
} catch {
    Write-Log "PQC: skipped, $($_.Exception.Message)"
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

Write-Log 'Done. HTTP.sys applies the flags to new connections immediately; no IIS restart or reboot is required.'
exit 0
