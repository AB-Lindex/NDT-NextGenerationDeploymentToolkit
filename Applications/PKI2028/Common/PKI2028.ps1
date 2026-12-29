<#
.SYNOPSIS
    Shared helpers for the PKI2028 scripts. Dot-sourced, not a deployment action.

.DESCRIPTION
    Dot-source from a PKI2028 script:

        . (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')

    Works in Windows PowerShell 5.1 and PowerShell 7. Output goes through Write-Information, so the
    NDT step engine logs it and functions that return values are not polluted by log lines.

    PQC capability levels (verified against Microsoft documentation and probed on real builds):
    - ML-DSA certification authorities (AD CS): Server 2025 with KB5087539 (build 26100, UBR 32860)
      or later, or any newer build (Server 2028).
    - Hybrid ML-KEM key exchange in Schannel (x25519_mlkem768, secp384r1_mlkem1024, ...): Server 2025
      with KB5099536 (UBR 33158) or later, or any newer build.
    - ML-DSA certificates in Schannel TLS: not on Server 2025 (server credential is refused and the
      client rejects ML-DSA signed server certificates), works on Server 2028 with TLS 1.3 only.
      Test-PkiSchannelMLDSA probes this at runtime instead of trusting the build number.
#>

$script:PkiLogFile = $null

function Initialize-PkiLog {
    # Log file in the deployment folder (SYSTEM + Administrators only), else in TEMP.
    param([Parameter(Mandatory)][string]$Name)
    $dir = if ($env:NDT_DEPLOYDIR -and (Test-Path -LiteralPath $env:NDT_DEPLOYDIR)) { $env:NDT_DEPLOYDIR } else { $env:TEMP }
    $script:PkiLogFile = Join-Path $dir "PKI2028-$Name.log"
}

function Write-PkiLog {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $prefix = switch ($Level) { 'WARN' { 'WARNING: ' } 'ERROR' { 'ERROR: ' } default { '' } }
    $line = '{0} {1}{2}' -f (Get-Date -Format 'HH:mm:ss'), $prefix, $Message
    if ($script:PkiLogFile) { Add-Content -LiteralPath $script:PkiLogFile -Value $line -ErrorAction SilentlyContinue }
    Write-Information $line -InformationAction Continue
}

function Assert-PkiElevated {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Must run elevated.' }
}

function Get-PkiOsInfo {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = [Environment]::OSVersion.Version.Build
    [pscustomobject]@{
        Build            = $build
        UBR              = [int]$cv.UBR
        ProductName      = [string]$cv.ProductName
        InstallationType = [string]$cv.InstallationType
        IsServerCore     = ([string]$cv.InstallationType -eq 'Server Core')
        Display          = '{0} build {1}.{2} ({3})' -f $cv.ProductName, $build, $cv.UBR, $cv.InstallationType
    }
}

function Test-PkiMLDSACaSupport {
    # AD CS ML-DSA CAs: Server 2025 KB5087539 (UBR 32860) or later, or any newer build.
    $os = Get-PkiOsInfo
    ($os.Build -gt 26200) -or ($os.Build -in 26100, 26200 -and $os.UBR -ge 32860)
}

function Test-PkiHybridTlsSupport {
    # Schannel ML-KEM hybrid groups: Server 2025 KB5099536 (UBR 33158) or later, or any newer build.
    # Enable-TlsEccCurve accepts the names on older builds too, but Schannel then resets handshakes.
    $os = Get-PkiOsInfo
    ($os.Build -gt 26200) -or ($os.Build -in 26100, 26200 -and $os.UBR -ge 33158)
}

function Get-PkiMLDSAProvider {
    # Provider string and fixed key length (public key size in bits) for Install-AdcsCertificationAuthority.
    param([Parameter(Mandatory)][ValidateSet('44', '65', '87')][string]$ParameterSet)
    $keyLength = @{ '44' = 10496; '65' = 15616; '87' = 20736 }[$ParameterSet]
    [pscustomobject]@{
        Algorithm = "ML-DSA:$ParameterSet"
        Provider  = "ML-DSA:$ParameterSet#Microsoft Software Key Storage Provider"
        KeyLength = $keyLength
    }
}

function ConvertTo-PkiSecureString {
    # SecureString from a plain value (the lab passwords arrive as plain parameters from the MAC block).
    param([Parameter(Mandatory)][string]$ClearPWD)
    (New-Object System.Net.NetworkCredential('', $ClearPWD)).SecurePassword
}

function Invoke-PkiNative {
    # Runs a native command with stderr merged; never throws on stderr output (Windows PowerShell 5.1
    # turns stderr into a terminating error when ErrorActionPreference is Stop).
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @()
    )
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $eap
    }
    [pscustomobject]@{ ExitCode = $code; Output = $out; Text = ($out -join "`n") }
}

function Wait-PkiCondition {
    # Polls a script block until it returns $true or the timeout passes. Returns $true / $false.
    param(
        [Parameter(Mandatory)][scriptblock]$Condition,
        [Parameter(Mandatory)][string]$Activity,
        [int]$TimeoutMinutes = 240,
        [int]$IntervalSeconds = 15
    )
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $nextReport = Get-Date
    while ($true) {
        $ok = $false
        try { $ok = [bool](& $Condition) } catch { $ok = $false }
        if ($ok) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        if ((Get-Date) -ge $nextReport) {
            Write-PkiLog "Waiting for $Activity (timeout $TimeoutMinutes min)..."
            $nextReport = (Get-Date).AddMinutes(5)
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Connect-PkiShare {
    # Maps a UNC path with explicit credentials, retrying until it works or the timeout passes.
    # The peer may still be deploying (DNS, AD or the share not there yet). Returns $true / $false.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$ClearPWD,
        [int]$TimeoutMinutes = 240
    )
    $null = Invoke-PkiNative 'net.exe' @('use', $Path, '/delete', '/y')
    $netArgs = @('use', $Path, "/user:$User", $ClearPWD, '/persistent:no')
    Wait-PkiCondition -Activity "share $Path" -TimeoutMinutes $TimeoutMinutes -IntervalSeconds 10 -Condition {
        Clear-DnsClientCache -ErrorAction SilentlyContinue
        $r = Invoke-PkiNative 'net.exe' $netArgs
        $r.ExitCode -eq 0
    }
}

function Disconnect-PkiShare {
    param([Parameter(Mandatory)][string]$Path)
    $null = Invoke-PkiNative 'net.exe' @('use', $Path, '/delete', '/y')
}

function Get-PkiCaConfig {
    # "COMPUTER\CA name" of the CA installed on this machine, or $null.
    $cfg = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -ErrorAction SilentlyContinue
    if ($cfg -and $cfg.Active) { return "$env:COMPUTERNAME\$($cfg.Active)" }
    $null
}

function Start-PkiCaService {
    <#
        (Re)starts CertSvc and waits until the CA answers on its admin interface (certutil -pingadmin).
        The service reports Running before the CA's RPC interface is up, so certutil -crl right after a
        start fails with 0x800706ba (RPC server unavailable). When CertSvc stops again by itself - often
        because the revocation status of the CA's own chain cannot be checked (CDP unreachable) - the
        last CertificationAuthority events are put into the error.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$TimeoutMinutes = 3)
    if (-not $PSCmdlet.ShouldProcess('CertSvc', 'Restart and wait for the CA')) { return }
    $started = Get-Date
    Set-Service -Name CertSvc -StartupType Automatic
    Restart-Service -Name CertSvc
    $ready = Wait-PkiCondition -Activity 'the CA to answer (certutil -pingadmin)' -TimeoutMinutes $TimeoutMinutes -IntervalSeconds 3 -Condition {
        if ((Get-Service CertSvc).Status -ne 'Running') { return $false }
        (Invoke-PkiNative 'certutil.exe' @('-pingadmin')).ExitCode -eq 0
    }
    if ($ready) {
        Write-PkiLog "CA is up and answering ($([int]((Get-Date) - $started).TotalSeconds) s after the restart)"
        return
    }
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-CertificationAuthority'; StartTime = $started } -MaxEvents 5 -ErrorAction SilentlyContinue |
        Where-Object { $_.Level -le 3 } | ForEach-Object { "event $($_.Id): $(($_.Message -split "`r?`n")[0])" })
    $state = (Get-Service CertSvc).Status
    throw "The CA did not come up within $TimeoutMinutes minutes (CertSvc $state). $(if ($events) { $events -join ' | ' } else { 'No CertificationAuthority error events.' })"
}

function Get-PkiSelfSignedCertificate {
    # The self-signed (root) certificates among the .crt files in a folder.
    param([Parameter(Mandatory)][string]$Folder)
    foreach ($file in @(Get-ChildItem -Path $Folder -Filter '*.crt' -File -ErrorAction SilentlyContinue)) {
        try {
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($file.FullName)
            if ($cert.Subject -eq $cert.Issuer) { [pscustomobject]@{ File = $file.FullName; Certificate = $cert } }
        } catch {
            Write-PkiLog "Could not read $($file.FullName): $($_.Exception.Message)" -Level WARN
        }
    }
}

function Remove-PkiCertificateAndKey {
    # Deletes a LocalMachine certificate (every store it was copied to) and its KSP key container.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Thumbprint)
    if (-not $PSCmdlet.ShouldProcess("LocalMachine certificate $Thumbprint", 'Delete certificate and private key')) { return }
    $dump = Invoke-PkiNative 'certutil.exe' @('-store', 'My', $Thumbprint)
    $container = $null
    foreach ($line in $dump.Output) { if ($line -match 'Key Container = (.+)$') { $container = $Matches[1].Trim() } }
    foreach ($store in 'My', 'CA', 'Root') {
        if (Test-Path "Cert:\LocalMachine\$store\$Thumbprint") { $null = Invoke-PkiNative 'certutil.exe' @('-delstore', $store, $Thumbprint) }
    }
    if ($container) { $null = Invoke-PkiNative 'certutil.exe' @('-csp', 'Microsoft Software Key Storage Provider', '-delkey', $container) }
}

$pkiTlsProbeSource = @'
using System;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Tasks;

public static class PkiTlsProbe
{
    static bool AcceptAny(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors) { return true; }

    static string Describe(Task task)
    {
        if (task.Exception == null) { return task.Status.ToString(); }
        Exception e = task.Exception;
        while (e.InnerException != null) { e = e.InnerException; }
        return e.Message;
    }

    // Loopback TLS 1.3 handshake through Schannel with the given server certificate.
    public static string Run(X509Certificate2 certificate, int timeoutMs)
    {
        TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        TcpClient client = new TcpClient();
        TcpClient server = null;
        try
        {
            int port = ((IPEndPoint)listener.LocalEndpoint).Port;
            Task connect = client.ConnectAsync(IPAddress.Loopback, port);
            server = listener.AcceptTcpClient();
            try { connect.Wait(timeoutMs); } catch (AggregateException) { return "loopback connection failed"; }
            SslStream serverStream = new SslStream(server.GetStream(), false);
            SslStream clientStream = new SslStream(client.GetStream(), false, new RemoteCertificateValidationCallback(AcceptAny));
            SslProtocols tls13 = (SslProtocols)12288;
            Task serverTask = serverStream.AuthenticateAsServerAsync(certificate, false, tls13, false);
            Task clientTask = clientStream.AuthenticateAsClientAsync("localhost", null, tls13, false);
            try { Task.WaitAll(new Task[] { serverTask, clientTask }, timeoutMs); } catch (AggregateException) { }
            if (serverTask.Status == TaskStatus.RanToCompletion && clientTask.Status == TaskStatus.RanToCompletion) { return "OK"; }
            return "server: " + Describe(serverTask) + "; client: " + Describe(clientTask);
        }
        finally
        {
            if (server != null) { server.Close(); }
            client.Close();
            listener.Stop();
        }
    }
}
'@

function Test-PkiSchannelMLDSA {
    <#
        Can Schannel on this machine run TLS 1.3 with an ML-DSA server certificate? Creates a throwaway
        self-signed ML-DSA certificate in LocalMachine\My, runs a loopback handshake (server and client
        are both Schannel) and deletes the certificate and its key. Returns Supported + Detail.
    #>
    param([ValidateSet('44', '65', '87')][string]$ParameterSet = '87')
    $result = [pscustomobject]@{ Supported = $false; Detail = '' }
    if (-not ('PkiTlsProbe' -as [type])) { Add-Type -TypeDefinition $pkiTlsProbeSource }

    $tag = 'NDT-PKI2028-SchannelProbe-' + [guid]::NewGuid().ToString('N')
    $work = Join-Path $env:TEMP $tag
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $inf = @(
        '[Version]', 'Signature="$Windows NT$"', '[NewRequest]', 'Subject = "CN=localhost"', 'KeyUsage = 0x80',
        'Keyspec = AT_SIGNATURE', 'ProviderName = "Microsoft Software Key Storage Provider"', 'ProviderType = 0',
        'HashAlgorithm = NoHash', "KeyAlgorithm = `"ML-DSA:$ParameterSet`"", 'Exportable = FALSE', 'MachineKeySet = TRUE',
        'RequestType = Cert', 'ValidityPeriod = Days', 'ValidityPeriodUnits = 1', "FriendlyName = `"$tag`"",
        '[EnhancedKeyUsageExtension]', 'OID=1.3.6.1.5.5.7.3.1', '[Extensions]', '2.5.29.17 = "{text}dns=localhost"'
    )
    Set-Content -Path (Join-Path $work 'probe.inf') -Value $inf -Encoding ASCII
    try {
        $r = Invoke-PkiNative 'certreq.exe' @('-q', '-machine', '-new', (Join-Path $work 'probe.inf'), (Join-Path $work 'probe.cer'))
        $cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq $tag } | Select-Object -First 1
        if (-not $cert) {
            $result.Detail = "could not create an ML-DSA:$ParameterSet test certificate: $($r.Text)"
            return $result
        }
        $outcome = [PkiTlsProbe]::Run($cert, 20000)
        $result.Supported = ($outcome -eq 'OK')
        $result.Detail = if ($result.Supported) { "TLS 1.3 handshake with an ML-DSA:$ParameterSet certificate succeeded" } else { "TLS 1.3 handshake with an ML-DSA:$ParameterSet certificate failed ($outcome)" }
        return $result
    } finally {
        foreach ($c in @(Get-ChildItem Cert:\LocalMachine\My, Cert:\LocalMachine\CA | Where-Object { $_.FriendlyName -eq $tag })) {
            Remove-PkiCertificateAndKey -Thumbprint $c.Thumbprint
        }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
