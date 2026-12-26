<#
.SYNOPSIS
    Installs the PKI2028 enterprise issuing CA with an ML-DSA key (default ML-DSA-87) and has the root CA
    sign its certificate.

.DESCRIPTION
    1. Trusts the root CA (self-signed .crt in C:\CertEnroll, copied there by "install IIS and CRL.ps1") in
       LocalMachine\Root.
    2. Installs an enterprise subordinate CA with "ML-DSA:<set>#Microsoft Software Key Storage Provider",
       hash NoHash, and writes the certificate request to the deployment folder. CAPolicy.inf from this
       folder: no default (RSA) templates, path length 0.
    3. CDP/AIA: CRLs (base + delta) are published to C:\CertEnroll and announced as
       http://<CdpHost>/CertEnroll/...; LDAP and the default HTTP locations are removed. Issued certificates
       are limited to IssuedValidityYears; full CA auditing.
    4. Sends the request to the root CA over WinRM (HTTP 5985, NTLM, the root's local Administrator; the
       root IP is added to TrustedHosts). On the root it is submitted, issued and retrieved through the CA's
       COM interfaces (ICertRequest / ICertAdmin) - no PSPKI and no internet access needed on the root.
    5. Installs the certificate (certutil -installcert), starts the CA, publishes the first CRL and copies
       the CA certificate to C:\CertEnroll.
    Idempotent: an installed CA keeps its key; the hand-off only runs while the CA has no certificate.
    Requires Server 2025 with KB5087539 (UBR 32860) or later, or Server 2028. Runs under Windows PowerShell
    5.1 as an Enterprise Admin.

.PARAMETER CACommonName
    Common name of the issuing CA. Default PKI2028-MLDSA-Issuing.
.PARAMETER MLDSAParameterSet
    44, 65 or 87. Default 87.
.PARAMETER CdpHost
    Host name in the CDP/AIA URLs (A record pointing at this server, see DNSSettings.ps1).
.PARAMETER RootCAName
    Computer name of the root CA (for the ROOTCA\Administrator account).
.PARAMETER RootCAIP
    IP address of the root CA (WinRM target).
.PARAMETER RootCAAdminPwd
    Password of the root CA's local Administrator.
.PARAMETER IssuedValidityYears
    Maximum validity of the certificates this CA issues. Default 2 (templates set the actual value).
.PARAMETER CRLPeriodDays
    Base CRL validity. Default 7.
.PARAMETER DeltaCRLPeriodDays
    Delta CRL validity, 0 = no delta CRLs. Default 1.
#>
[CmdletBinding()]
param(
    [string]$CACommonName = 'PKI2028-MLDSA-Issuing',
    [ValidateSet('44', '65', '87')][string]$MLDSAParameterSet = '87',
    [Parameter(Mandatory)][string]$CdpHost,
    [Parameter(Mandatory)][string]$RootCAName,
    [Parameter(Mandatory)][string]$RootCAIP,
    [Parameter(Mandatory)][string]$RootCAAdminPwd,
    [ValidateRange(1, 10)][int]$IssuedValidityYears = 2,
    [ValidateRange(1, 90)][int]$CRLPeriodDays = 7,
    [ValidateRange(0, 7)][int]$DeltaCRLPeriodDays = 1
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ECA'

$publish = 'C:\CertEnroll'
$work = if ($env:NDT_DEPLOYDIR -and (Test-Path -LiteralPath $env:NDT_DEPLOYDIR)) { $env:NDT_DEPLOYDIR } else { $env:TEMP }
$reqFile = Join-Path $work "$env:COMPUTERNAME-IssuingCA.req"
$cerFile = Join-Path $work "$env:COMPUTERNAME-IssuingCA.cer"

# Runs on the root CA (Windows PowerShell 5.1 over WinRM): submit, issue and retrieve the request through
# the CA's COM interfaces (ICertRequest / ICertAdmin) - numeric dispositions, no localised tool output to parse.
$signOnRoot = {
    param([string]$ReqText)
    $ErrorActionPreference = 'Stop'
    $active = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -ErrorAction SilentlyContinue).Active
    if (-not $active) { throw "No CA is configured on $env:COMPUTERNAME." }
    $config = "$env:COMPUTERNAME\$active"
    $request = New-Object -ComObject CertificateAuthority.Request
    # CR_IN_ENCODEANY | CR_IN_FORMATANY; dispositions: 3 = issued, 5 = under submission (pending)
    $disposition = $request.Submit(0xff, $ReqText, '', $config)
    $id = $request.GetRequestId()
    if ($disposition -eq 5) {
        # Standalone root: the request is pending until an officer issues it
        $admin = New-Object -ComObject CertificateAuthority.Admin
        $null = $admin.ResubmitRequest($config, $id)
        $disposition = $request.RetrievePending($id, $config)
    }
    if ($disposition -ne 3) { throw "Request $id was not issued by $config (disposition $disposition): $($request.GetDispositionMessage())" }
    # CR_OUT_BASE64 (no header)
    $base64 = ($request.GetCertificate(1)) -replace '\s', ''
    [pscustomobject]@{ RequestId = $id; Config = $config; Base64 = $base64 }
}

try {
    Assert-PkiElevated
    $os = Get-PkiOsInfo
    Write-PkiLog "Issuing CA on $($os.Display)"
    if (-not (Test-PkiMLDSACaSupport)) {
        Write-PkiLog "Prerequisite not met - build $($os.Build).$($os.UBR) cannot host an ML-DSA CA (needs KB5087539, UBR 32860, or Server 2028). Nothing was changed." -Level ERROR
        exit 1
    }
    $mldsa = Get-PkiMLDSAProvider -ParameterSet $MLDSAParameterSet

    # 1. Trust the root CA
    $roots = @(Get-PkiSelfSignedCertificate -Folder $publish)
    if ($roots.Count -eq 0) { throw "No root CA certificate in $publish (run 'install IIS and CRL.ps1' first)." }
    foreach ($root in $roots) {
        $c = $root.Certificate
        if (-not (Test-Path "Cert:\LocalMachine\Root\$($c.Thumbprint)")) {
            $null = Import-Certificate -FilePath $root.File -CertStoreLocation Cert:\LocalMachine\Root
        }
        Write-PkiLog "Root trusted: $($c.Subject), $($c.SignatureAlgorithm.FriendlyName), $($c.Thumbprint)"
    }

    # 2. CA configuration and request
    $config = Get-PkiCaConfig
    if ($config) {
        Write-PkiLog "CA already installed ($config) - key left as it is"
    } else {
        Copy-Item -Path (Join-Path $PSScriptRoot 'CAPolicy.inf') -Destination (Join-Path $env:SystemRoot 'CAPolicy.inf') -Force
        Write-PkiLog "Installing enterprise subordinate CA '$CACommonName' with $($mldsa.Provider), key length $($mldsa.KeyLength), NoHash"
        $null = Install-AdcsCertificationAuthority -CAType EnterpriseSubordinateCA -CACommonName $CACommonName `
            -CryptoProviderName $mldsa.Provider -KeyLength $mldsa.KeyLength -HashAlgorithmName NoHash `
            -OutputCertRequestFile $reqFile -Force
        $config = Get-PkiCaConfig
        if (-not $config) { throw 'The CA configuration was not found after Install-AdcsCertificationAuthority.' }
        Write-PkiLog "Request written to $reqFile"
    }
    $caName = $config.Split('\', 2)[1]
    $caKey = "HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration\$caName"
    $hasCert = [bool](Get-ItemProperty -Path $caKey -ErrorAction SilentlyContinue).CACertHash

    # 3. CDP / AIA and CA settings (registry; in place before the first CRL)
    foreach ($cdp in @(Get-CACrlDistributionPoint | Where-Object { $_.Uri -notmatch '^[A-Za-z]:\\' })) {
        $null = Remove-CACrlDistributionPoint -Uri $cdp.Uri -Force
    }
    foreach ($aia in @(Get-CAAuthorityInformationAccess | Where-Object { $_.Uri -notmatch '^[A-Za-z]:\\' })) {
        $null = Remove-CAAuthorityInformationAccess -Uri $aia.Uri -Force
    }
    $localCdp = "$publish\<CaName><CRLNameSuffix><DeltaCRLAllowed>.crl"
    if (-not (Get-CACrlDistributionPoint | Where-Object { $_.Uri -eq $localCdp })) {
        $null = Add-CACrlDistributionPoint -Uri $localCdp -PublishToServer -PublishDeltaToServer -Force
    }
    $httpCdp = "http://$CdpHost/CertEnroll/<CaName><CRLNameSuffix><DeltaCRLAllowed>.crl"
    $httpAia = "http://$CdpHost/CertEnroll/<ServerDNSName>_<CaName><CertificateName>.crt"
    $null = Add-CACrlDistributionPoint -Uri $httpCdp -AddToCertificateCdp -AddToFreshestCrl -Force
    $null = Add-CAAuthorityInformationAccess -Uri $httpAia -AddToCertificateAia -Force
    Write-PkiLog "CDP: $httpCdp (published to $publish)"
    Write-PkiLog "AIA: $httpAia"

    $settings = [ordered]@{
        'CA\ValidityPeriodUnits'    = $IssuedValidityYears
        'CA\ValidityPeriod'         = 'Years'
        'CA\CRLPeriodUnits'         = $CRLPeriodDays
        'CA\CRLPeriod'              = 'Days'
        'CA\CRLDeltaPeriodUnits'    = $DeltaCRLPeriodDays
        'CA\CRLDeltaPeriod'         = 'Days'
        'CA\AuditFilter'            = 127
    }
    foreach ($name in $settings.Keys) {
        $r = Invoke-PkiNative 'certutil.exe' @('-setreg', $name, [string]$settings[$name])
        if ($r.ExitCode -ne 0) { throw "certutil -setreg $name failed: $($r.Text)" }
    }
    $null = Invoke-PkiNative 'auditpol.exe' @('/set', '/subcategory:{0CCE9221-69AE-11D9-BED3-505054503030}', '/success:enable', '/failure:enable')
    Write-PkiLog "Issued certificates max $IssuedValidityYears years; CRL $CRLPeriodDays days, delta $DeltaCRLPeriodDays days; audit all CA events"

    # 4. CA certificate from the root CA
    if ($hasCert) {
        Write-PkiLog 'CA certificate already installed'
    } else {
        if (-not (Test-Path -LiteralPath $reqFile)) { throw "The CA has no certificate and the request $reqFile is missing; remove the CA role configuration and re-run." }
        $trusted = @(((Get-Item WSMan:\localhost\Client\TrustedHosts).Value -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($trusted -notcontains $RootCAIP -and $trusted -notcontains '*') {
            Set-Item WSMan:\localhost\Client\TrustedHosts -Value $RootCAIP -Concatenate -Force
            Write-PkiLog "Added $RootCAIP to WinRM TrustedHosts"
        }
        $cred = New-Object System.Management.Automation.PSCredential("$RootCAName\Administrator", (ConvertTo-PkiSecureString $RootCAAdminPwd))
        Write-PkiLog "Submitting the request to the root CA $RootCAName ($RootCAIP) over WinRM"
        $reply = Invoke-Command -ComputerName $RootCAIP -Credential $cred -ScriptBlock $signOnRoot -ArgumentList (Get-Content -LiteralPath $reqFile -Raw)
        [IO.File]::WriteAllBytes($cerFile, [Convert]::FromBase64String($reply.Base64))
        $issued = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($cerFile)
        Write-PkiLog "Root CA $($reply.Config) issued request $($reply.RequestId): $($issued.Subject), signature $($issued.SignatureAlgorithm.FriendlyName), key $($issued.PublicKey.Oid.FriendlyName)"
        $r = Invoke-PkiNative 'certutil.exe' @('-installcert', $cerFile)
        if ($r.ExitCode -ne 0) { throw "certutil -installcert failed: $($r.Text)" }
        Write-PkiLog 'CA certificate installed'
    }

    # 5. Start the CA, publish the CRL and the CA certificate
    Set-Service -Name CertSvc -StartupType Automatic
    Restart-Service -Name CertSvc
    if (-not (Wait-PkiCondition -Activity 'CertSvc running' -TimeoutMinutes 3 -IntervalSeconds 2 -Condition { (Get-Service CertSvc).Status -eq 'Running' })) {
        throw 'CertSvc did not start.'
    }
    $r = Invoke-PkiNative 'certutil.exe' @('-crl')
    if ($r.ExitCode -ne 0) { throw "certutil -crl failed: $($r.Text)" }
    $certEnroll = Join-Path $env:SystemRoot 'System32\CertSrv\CertEnroll'
    foreach ($crt in @(Get-ChildItem -Path $certEnroll -Filter '*.crt' -File)) {
        Copy-Item -LiteralPath $crt.FullName -Destination $publish -Force
        Write-PkiLog "Published $($crt.Name) to $publish"
    }
    if (-not (Wait-PkiCondition -Activity "CRL in $publish" -TimeoutMinutes 2 -IntervalSeconds 2 -Condition { @(Get-ChildItem -Path $publish -Filter "$caName*.crl").Count -gt 0 })) {
        Write-PkiLog "No CRL of $caName found in $publish - check the CDP configuration." -Level WARN
    }
    Write-PkiLog "Done. Issuing CA $config is running."
    exit 0
} catch {
    Write-PkiLog "Issuing CA setup failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
