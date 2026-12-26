<#
.SYNOPSIS
    Opt-in: gives the PKI2028 domain controller an ML-DSA certificate for LDAPS (TLS 1.3 on TCP/636).

.DESCRIPTION
    Schannel accepts ML-DSA certificates only on Windows Server 2028 (TLS 1.3); on Server 2025 the server
    credential is refused and 2025 clients reject ML-DSA signed server certificates. So the script first
    runs a loopback TLS 1.3 probe with a throwaway ML-DSA certificate (Test-PkiSchannelMLDSA). When that
    fails it logs the reason and exits 1 WITHOUT enrolling: an unusable certificate would make LDAPS fail
    instead of simply being absent.

    Then it waits until the issuing CA publishes the template (TimeoutMinutes), enrolls the DC
    (certreq -enroll -machine), tells AD DS to load the new certificate (rootDSE renewServerCertificate) and
    checks a TLS 1.3 handshake on port 636. Idempotent: an existing valid certificate from the template is
    reused.

    LDAP on port 389 (Kerberos signed and sealed with AES) is unaffected either way. LDAPS clients must
    themselves support ML-DSA in TLS 1.3 (Server 2028, or a recent Windows 11).

.PARAMETER TemplateName
    Template created by Create-PQCTemplates.ps1. Default PQC-DomainController.
.PARAMETER MLDSAParameterSet
    Parameter set used for the Schannel probe. Default 87.
.PARAMETER TimeoutMinutes
    How long to wait for the published template. Default 240.
#>
[CmdletBinding()]
param(
    [string]$TemplateName = 'PQC-DomainController',
    [ValidateSet('44', '65', '87')][string]$MLDSAParameterSet = '87',
    [int]$TimeoutMinutes = 240
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'LDAPS'

$ldapsProbeSource = @'
using System;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;

public static class PkiLdapsProbe
{
    static bool AcceptAny(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors) { return true; }

    public static string Connect(string host, int port, int timeoutMs)
    {
        using (TcpClient client = new TcpClient())
        {
            try
            {
                if (!client.ConnectAsync(host, port).Wait(timeoutMs)) { return "FAIL: no TCP connection"; }
            }
            catch (AggregateException ae)
            {
                Exception e = ae;
                while (e.InnerException != null) { e = e.InnerException; }
                return "FAIL: no TCP connection (" + e.Message + ")";
            }
            using (SslStream ssl = new SslStream(client.GetStream(), false, new RemoteCertificateValidationCallback(AcceptAny)))
            {
                try
                {
                    if (!ssl.AuthenticateAsClientAsync(host, null, (SslProtocols)12288, false).Wait(timeoutMs)) { return "FAIL: handshake timeout"; }
                }
                catch (AggregateException ae)
                {
                    Exception e = ae;
                    while (e.InnerException != null) { e = e.InnerException; }
                    return "FAIL: " + e.Message;
                }
                X509Certificate2 remote = new X509Certificate2(ssl.RemoteCertificate);
                return "OK " + ssl.SslProtocol + ", server certificate " + remote.SignatureAlgorithm.FriendlyName + " " + remote.Thumbprint;
            }
        }
    }
}
'@

function Get-PkiTemplateCertificate([string[]]$Names, [string]$Oid) {
    # Valid machine certificates whose Certificate Template Information extension names the template.
    # The extension shows "Template=<display name>(<OID>)" when the name resolves, else only the OID.
    foreach ($c in @(Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date).AddDays(7) })) {
        $ext = $c.Extensions | Where-Object { $_.Oid.Value -eq '1.3.6.1.4.1.311.21.7' }
        if (-not $ext) { continue }
        $text = $ext.Format($false)
        $byName = @($Names | Where-Object { $_ -and $text -match "Template=$([regex]::Escape($_))\(" }).Count -gt 0
        if ($byName -or ($Oid -and $text -match "$([regex]::Escape($Oid))(\D|$)")) { $c }
    }
}

try {
    Assert-PkiElevated
    $os = Get-PkiOsInfo
    Write-PkiLog "PQC LDAPS on $($os.Display)"

    $probe = Test-PkiSchannelMLDSA -ParameterSet $MLDSAParameterSet
    if (-not $probe.Supported) {
        Write-PkiLog "Schannel on this build cannot use ML-DSA certificates: $($probe.Detail). ML-DSA in TLS needs Windows Server 2028 (TLS 1.3). Nothing was enrolled; LDAP on 389 is unaffected. Remove this group from the machine or run it on Server 2028." -Level ERROR
        exit 1
    }
    Write-PkiLog "Schannel probe: $($probe.Detail)"

    $configNC = ([ADSI]'LDAP://RootDSE').configurationNamingContext
    $pkiPath = "CN=Public Key Services,CN=Services,$configNC"
    $templateOid = $null
    $tplSearch = New-Object System.DirectoryServices.DirectorySearcher([ADSI]"LDAP://CN=Certificate Templates,$pkiPath", "(&(objectClass=pKICertificateTemplate)(cn=$TemplateName))")
    $templateNames = @($TemplateName)
    $tpl = $tplSearch.FindOne()
    if ($tpl) {
        $templateOid = [string]$tpl.Properties['mspki-cert-template-oid'][0]
        $templateNames += [string]$tpl.Properties['displayname'][0]
    }

    $cert = Get-PkiTemplateCertificate -Names $templateNames -Oid $templateOid | Sort-Object NotAfter -Descending | Select-Object -First 1
    if ($cert) {
        Write-PkiLog "Certificate from $TemplateName already present: $($cert.Thumbprint), valid to $($cert.NotAfter.ToString('yyyy-MM-dd'))"
    } else {
        $published = Wait-PkiCondition -Activity "template $TemplateName on an issuing CA" -TimeoutMinutes $TimeoutMinutes -IntervalSeconds 30 -Condition {
            $searcher = New-Object System.DirectoryServices.DirectorySearcher([ADSI]"LDAP://CN=Enrollment Services,$pkiPath", "(&(objectClass=pKIEnrollmentService)(certificateTemplates=$TemplateName))")
            $null -ne $searcher.FindOne()
        }
        if (-not $published) { throw "Template $TemplateName was not published on any CA within $TimeoutMinutes minutes (run Create-PQCTemplates.ps1 on the issuing CA)." }
        if (-not $templateOid) {
            $tpl = $tplSearch.FindOne()
            if ($tpl) {
                $templateOid = [string]$tpl.Properties['mspki-cert-template-oid'][0]
                $templateNames += [string]$tpl.Properties['displayname'][0]
            }
        }

        $null = Invoke-PkiNative 'certutil.exe' @('-pulse')
        $r = Invoke-PkiNative 'certreq.exe' @('-enroll', '-machine', '-q', $TemplateName)
        if ($r.ExitCode -ne 0) { throw "certreq -enroll $TemplateName failed: $($r.Text)" }
        $cert = Get-PkiTemplateCertificate -Names $templateNames -Oid $templateOid | Sort-Object NotAfter -Descending | Select-Object -First 1
        if (-not $cert) { throw "Enrollment reported success but no $TemplateName certificate is in LocalMachine\My." }
        Write-PkiLog "Enrolled $TemplateName`: $($cert.Subject), $($cert.SignatureAlgorithm.FriendlyName), $($cert.Thumbprint)"
    }

    # AD DS picks the certificate up without a restart
    $rootDse = [ADSI]'LDAP://localhost/RootDSE'
    $rootDse.Put('renewServerCertificate', 1)
    $rootDse.SetInfo()
    Write-PkiLog 'AD DS told to reload its server certificate (renewServerCertificate)'

    if (-not ('PkiLdapsProbe' -as [type])) { Add-Type -TypeDefinition $ldapsProbeSource }
    $fqdn = [System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
    $ok = $false
    $result = ''
    for ($i = 0; $i -lt 6 -and -not $ok; $i++) {
        if ($i -gt 0) { Start-Sleep -Seconds 10 }
        $result = [PkiLdapsProbe]::Connect($fqdn, 636, 15000)
        $ok = $result.StartsWith('OK')
    }
    if (-not $ok) { throw "LDAPS check on ${fqdn}:636 failed: $result" }
    Write-PkiLog "LDAPS check ${fqdn}:636: $result"
    exit 0
} catch {
    Write-PkiLog "PQC LDAPS failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
