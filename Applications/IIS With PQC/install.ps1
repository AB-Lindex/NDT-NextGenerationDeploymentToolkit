<#
.SYNOPSIS
    Hardens the HTTPS bindings of an existing IIS: TLS 1.3 only, AEAD cipher suites only,
    and post-quantum (ML-KEM hybrid) key exchange when the OS exposes it.

.DESCRIPTION
    PREREQUISITES - checked first; when one fails the script logs the reason and exits 1
    WITHOUT changing anything (the deployment stops at this step):
    - Windows PowerShell 5.1 (Desktop edition). Configure the action with
      "PowerShell": "powershell5" in DeploymentActions.json: the WebAdministration module and
      its IIS: drive (IIS:\SslBindings) do not work in PowerShell 7.
    - An OS whose Schannel supports ML-KEM: build 26100/26200 with KB5099536 (UBR 33158,
      July 2026) or later, or any newer build. Patch the server (or deploy from a patched
      reference image) and re-run the action. Enable-TlsEccCurve accepts the group name on
      any build, but an unpatched Schannel then resets every handshake that carries an ML-KEM
      key share (Edge/Chrome/Firefox send one by default), which is why the build is checked
      up front instead of trusting the cmdlet.

    HTTP.sys per-binding flags (disablelegacytls, disabletls12) are set on every certificate
    binding. Machine-wide changes:
    - the TLS 1.3 cipher suites below are enabled in the Schannel cipher list (additive);
    - TLS 1.0 and TLS 1.1 are disabled on the Schannel SERVER side (Enabled=0,
      DisabledByDefault=1), because Server 2025 still negotiates them for inbound connections
      despite disablelegacytls. This also applies to other inbound Schannel services (RDP,
      WinRM, SQL). The Client side (outbound connections) is NOT touched.

    REBOOT: Schannel reads the protocol keys, the cipher suite order and the group (ECC curve)
    order at boot only. When any of them is changed the log ends with REBOOT REQUIRED; add a
    Reboot step after this action in DeploymentGroups.json. Until the reboot, PQC is not offered.

    PQC: the ML-KEM hybrid group X25519_MLKEM768 (Schannel name; the IETF/OpenSSL spelling
    X25519MLKEM768 is NOT recognised by Schannel and is removed if an earlier run added it) is
    enabled explicitly at priority 0. Any other ML-KEM groups already enabled are kept.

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

$ubr = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).UBR
$build = [Environment]::OSVersion.Version.Build
Write-Log "Starting IIS TLS 1.3 / PQC hardening (PowerShell $($PSVersionTable.PSVersion), build $build, UBR $ubr)"

# 0. Prerequisites. Nothing is changed when one fails.
# 0a. Windows PowerShell 5.1: WebAdministration's IIS: drive is not available in PowerShell 7
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    Write-Log "ERROR: prerequisite not met - running under PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)). Requires Windows PowerShell 5.1: set `"PowerShell`": `"powershell5`" on this action in DeploymentActions.json. Nothing was changed."
    exit 1
}

# 0b. Schannel with ML-KEM support. 26100 (Server 2025) and 26200 share servicing
#     and the UBR; newer builds ship with it.
$minUbr = 33158
$pqcSupported = ($build -gt 26200) -or ($build -in 26100, 26200 -and $ubr -ge $minUbr)
if (-not $pqcSupported) {
    Write-Log "ERROR: prerequisite not met - build $build.$ubr does not support PQC (ML-KEM) in Schannel. Requires build 26100 with KB5099536 (UBR $minUbr, July 2026) or later. Patch the server or deploy from a patched reference image, then re-run this action. Nothing was changed."
    exit 1
}
Write-Log "Prerequisites met: Windows PowerShell $($PSVersionTable.PSVersion); build $build.$ubr supports PQC (ML-KEM) in Schannel"

$rebootRequired = $false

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
        $rebootRequired = $true
    }
}

# 1b. Disable TLS 1.0 / 1.1 for inbound connections (Schannel server side, machine-wide)
$schannelProtocols = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols'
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

# 2. PQC key exchange (support verified in step 0)
$pqcGroup = 'X25519_MLKEM768'
$wrongPqcName = 'X25519MLKEM768'
try {
    $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    Write-Log "Schannel groups before: $($curves -join ', ')"

    # Earlier versions of this script added the IETF spelling, which Schannel ignores
    if ($curves -contains $wrongPqcName) {
        Disable-TlsEccCurve -Name $wrongPqcName
        Write-Log "Removed unrecognised group name: $wrongPqcName"
        $rebootRequired = $true
        $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    }

    if ($curves.Count -gt 0 -and $curves[0] -eq $pqcGroup) {
        Write-Log "PQC hybrid group already at priority 0: $pqcGroup"
    } else {
        # Already enabled lower in the list: remove first so it can be re-added at position 0
        if ($curves -contains $pqcGroup) { Disable-TlsEccCurve -Name $pqcGroup }
        Enable-TlsEccCurve -Name $pqcGroup -Position 0
        $rebootRequired = $true
    }

    $curves = @(foreach ($c in (Get-TlsEccCurve)) { [string]$c })
    Write-Log "Schannel groups after: $($curves -join ', ')"
    if ($curves.Count -gt 0 -and $curves[0] -eq $pqcGroup) {
        Write-Log "PQC hybrid group configured at priority 0: $pqcGroup (offered after the next reboot if changed now)"
    } else {
        Write-Log "PQC: $pqcGroup could not be placed at priority 0 (Group Policy ECC Curve Order?). TLS 1.3 hardening continues."
    }
} catch {
    Write-Log "PQC: $pqcGroup could not be configured, $($_.Exception.Message). TLS 1.3 hardening continues."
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
    Write-Log 'Done. REBOOT REQUIRED: Schannel reads the protocol keys, cipher suite order and group order (PQC) only at boot. HTTP.sys binding flags apply to new connections immediately.'
} else {
    Write-Log 'Done. HTTP.sys applies the flags to new connections immediately; no IIS restart or reboot is required.'
}
exit 0
