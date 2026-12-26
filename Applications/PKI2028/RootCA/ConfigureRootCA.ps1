<#
.SYNOPSIS
    Configures this workgroup server as the PKI2028 standalone root CA with an ML-DSA key (default ML-DSA-87).

.DESCRIPTION
    - Installs a standalone root CA with "ML-DSA:<set>#Microsoft Software Key Storage Provider" and the fixed
      ML-DSA key length (public key size in bits), hash NoHash (ML-DSA hashes internally). CAPolicy.inf from
      this folder is copied to C:\Windows first (no CDP/AIA on the root certificate, path length 1).
    - Sets the HTTP CDP/AIA (http://<CdpHost>/CertEnroll/...) that go into the certificates this root issues,
      a long CRL period for an offline root, no delta CRLs, full CA auditing, and publishes the first CRL.
    - Prepares WinRM so the issuing CA can submit its request (install-ECA.ps1 remotes in with the local
      administrator account): listener on TCP/5985, firewall rule (limited to IssuingCAIP when set) and
      LocalAccountTokenFilterPolicy=1. Keep this server running until the issuing CA has its certificate.

    Idempotent: an existing CA is left in place (its key is never replaced); the settings are re-applied.
    Requires Server 2025 with KB5087539 (UBR 32860) or later, or Server 2028.

.PARAMETER CACommonName
    Common name of the root CA. Default PKI2028-MLDSA-Root.
.PARAMETER MLDSAParameterSet
    44, 65 or 87. Default 87 (NIST level 5, CNSA 2.0).
.PARAMETER CADistinguishedNameSuffix
    Optional DN suffix, e.g. "O=Lab,C=SE". Default none.
.PARAMETER ValidityYears
    Validity of the root certificate. Default 20.
.PARAMETER IssuedValidityYears
    Maximum validity of the certificates this root issues (the issuing CA certificate). Default 10.
.PARAMETER CRLPeriodDays
    Root CRL validity. Default 400 (yearly publication with a month of slack).
.PARAMETER CRLOverlapDays
    CRL overlap. Default 30.
.PARAMETER CdpHost
    Host name of the HTTP CDP/AIA web server (the issuing CA serves http://<CdpHost>/CertEnroll).
.PARAMETER IssuingCAIP
    Optional IP address of the issuing CA; the WinRM firewall rule is limited to it.
#>
[CmdletBinding()]
param(
    [string]$CACommonName = 'PKI2028-MLDSA-Root',
    [ValidateSet('44', '65', '87')][string]$MLDSAParameterSet = '87',
    [string]$CADistinguishedNameSuffix = '',
    [ValidateRange(1, 50)][int]$ValidityYears = 20,
    [ValidateRange(1, 25)][int]$IssuedValidityYears = 10,
    [ValidateRange(7, 1000)][int]$CRLPeriodDays = 400,
    [ValidateRange(1, 180)][int]$CRLOverlapDays = 30,
    [Parameter(Mandatory)][string]$CdpHost,
    [string]$IssuingCAIP = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'RootCA'

try {
    Assert-PkiElevated
    $os = Get-PkiOsInfo
    Write-PkiLog "Configure ML-DSA root CA on $($os.Display)"
    if (-not (Test-PkiMLDSACaSupport)) {
        Write-PkiLog "Prerequisite not met - build $($os.Build).$($os.UBR) cannot host an ML-DSA CA (needs KB5087539, UBR 32860, or Server 2028). Nothing was changed." -Level ERROR
        exit 1
    }
    if ($IssuedValidityYears -ge $ValidityYears) { throw "IssuedValidityYears ($IssuedValidityYears) must be shorter than ValidityYears ($ValidityYears)." }

    $mldsa = Get-PkiMLDSAProvider -ParameterSet $MLDSAParameterSet
    $certEnroll = Join-Path $env:SystemRoot 'System32\CertSrv\CertEnroll'

    # 1. CA (only when not installed yet)
    $config = Get-PkiCaConfig
    if ($config) {
        Write-PkiLog "CA already installed ($config) - key and certificate left as they are"
    } else {
        Copy-Item -Path (Join-Path $PSScriptRoot 'CAPolicy.inf') -Destination (Join-Path $env:SystemRoot 'CAPolicy.inf') -Force
        $install = @{
            CAType              = 'StandaloneRootCA'
            CACommonName        = $CACommonName
            CryptoProviderName  = $mldsa.Provider
            KeyLength           = $mldsa.KeyLength
            HashAlgorithmName   = 'NoHash'
            ValidityPeriod      = 'Years'
            ValidityPeriodUnits = $ValidityYears
            Force               = $true
        }
        if ($CADistinguishedNameSuffix) { $install.CADistinguishedNameSuffix = $CADistinguishedNameSuffix }
        Write-PkiLog "Installing standalone root CA '$CACommonName' with $($mldsa.Provider), key length $($mldsa.KeyLength), NoHash, $ValidityYears years"
        $null = Install-AdcsCertificationAuthority @install
        $config = Get-PkiCaConfig
        if (-not $config) { throw 'The CA configuration was not found after Install-AdcsCertificationAuthority.' }
    }

    # 2. CDP / AIA for the certificates this root issues (keep only the local CertEnroll publication paths)
    foreach ($cdp in @(Get-CACrlDistributionPoint | Where-Object { $_.Uri -notmatch '^[A-Za-z]:\\' })) {
        $null = Remove-CACrlDistributionPoint -Uri $cdp.Uri -Force
    }
    foreach ($aia in @(Get-CAAuthorityInformationAccess | Where-Object { $_.Uri -notmatch '^[A-Za-z]:\\' })) {
        $null = Remove-CAAuthorityInformationAccess -Uri $aia.Uri -Force
    }
    $cdpUri = "http://$CdpHost/CertEnroll/<CaName><CRLNameSuffix><DeltaCRLAllowed>.crl"
    $aiaUri = "http://$CdpHost/CertEnroll/<ServerDNSName>_<CaName><CertificateName>.crt"
    $null = Add-CACrlDistributionPoint -Uri $cdpUri -AddToCertificateCdp -Force
    $null = Add-CAAuthorityInformationAccess -Uri $aiaUri -AddToCertificateAia -Force
    Write-PkiLog "CDP: $cdpUri"
    Write-PkiLog "AIA: $aiaUri"

    # 3. CA settings
    $settings = [ordered]@{
        'CA\CRLPeriodUnits'      = $CRLPeriodDays
        'CA\CRLPeriod'           = 'Days'
        'CA\CRLOverlapUnits'     = $CRLOverlapDays
        'CA\CRLOverlapPeriod'    = 'Days'
        'CA\CRLDeltaPeriodUnits' = 0
        'CA\ValidityPeriodUnits' = $IssuedValidityYears
        'CA\ValidityPeriod'      = 'Years'
        'CA\AuditFilter'         = 127
    }
    foreach ($name in $settings.Keys) {
        $r = Invoke-PkiNative 'certutil.exe' @('-setreg', $name, [string]$settings[$name])
        if ($r.ExitCode -ne 0) { throw "certutil -setreg $name failed: $($r.Text)" }
    }
    Write-PkiLog "CRL $CRLPeriodDays days (+$CRLOverlapDays overlap), no delta CRL, issued certificates max $IssuedValidityYears years, audit all CA events"
    $null = Invoke-PkiNative 'auditpol.exe' @('/set', '/subcategory:{0CCE9221-69AE-11D9-BED3-505054503030}', '/success:enable', '/failure:enable')

    Restart-Service -Name CertSvc
    if (-not (Wait-PkiCondition -Activity 'CertSvc running' -TimeoutMinutes 2 -IntervalSeconds 2 -Condition { (Get-Service CertSvc).Status -eq 'Running' })) {
        throw 'CertSvc did not start.'
    }
    $r = Invoke-PkiNative 'certutil.exe' @('-crl')
    if ($r.ExitCode -ne 0) { throw "certutil -crl failed: $($r.Text)" }
    $published = Wait-PkiCondition -Activity 'root certificate and CRL in CertEnroll' -TimeoutMinutes 2 -IntervalSeconds 2 -Condition {
        @(Get-ChildItem $certEnroll -Filter '*.crl').Count -ge 1 -and @(Get-ChildItem $certEnroll -Filter '*.crt').Count -ge 1
    }
    if (-not $published) { throw "Root certificate or CRL not found in $certEnroll." }

    $root = @(Get-PkiSelfSignedCertificate -Folder $certEnroll) | Select-Object -First 1
    if ($root) {
        $sig = $root.Certificate.SignatureAlgorithm.FriendlyName
        Write-PkiLog "Root certificate: $($root.Certificate.Subject), $sig, thumbprint $($root.Certificate.Thumbprint), valid to $($root.Certificate.NotAfter.ToString('yyyy-MM-dd'))"
        if ($sig -notmatch 'ML-DSA') { Write-PkiLog "The root certificate is signed with $sig, not ML-DSA (CA installed earlier with another key?)." -Level WARN }
    }

    # 4. WinRM for the issuing CA's request (install-ECA.ps1). Workgroup server: local account over NTLM.
    Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
    Set-Service -Name WinRM -StartupType Automatic
    $listener = Get-WSManInstance -ResourceURI winrm/config/Listener -Enumerate | Where-Object { $_.Transport -eq 'HTTP' }
    if (-not $listener) {
        $null = New-WSManInstance -ResourceURI winrm/config/Listener -SelectorSet @{ Transport = 'HTTP'; Address = '*' } -ValueSet @{ Port = '5985'; Enabled = 'true' }
    }
    $remote = if ($IssuingCAIP) { $IssuingCAIP } else { 'Any' }
    Get-NetFirewallRule -Name 'PKI2028_WinRM_HTTP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    $null = New-NetFirewallRule -Name 'PKI2028_WinRM_HTTP' -DisplayName 'PKI2028 WinRM from the issuing CA (TCP-In 5985)' -Enabled True -Direction Inbound -Protocol TCP -LocalPort 5985 -RemoteAddress $remote -Action Allow -Profile Any
    $null = New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name 'LocalAccountTokenFilterPolicy' -Value 1 -PropertyType DWord -Force
    Write-PkiLog "WinRM ready for the issuing CA request (TCP/5985 from $remote)"

    Write-PkiLog "Done. Root CA $config ready."
    exit 0
} catch {
    Write-PkiLog "Root CA configuration failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
