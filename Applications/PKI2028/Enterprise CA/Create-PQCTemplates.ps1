#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Creates the PKI2028 ML-DSA certificate templates and publishes them on this (issuing) CA.

.DESCRIPTION
    Run on the enterprise issuing CA as an Enterprise Admin (templates live in the forest Configuration
    partition). Every template follows Microsoft's ML-DSA template requirements:
    - schema version 3 (CA compatibility Windows Server 2008, recipient Windows Vista / Server 2008) so a
      CNG Key Storage Provider can be used; provider Microsoft Software Key Storage Provider;
    - algorithm ML-DSA:<set> (minimum key size = the fixed public key size in bits), request hash NoHash;
    - purpose Signature (AT_SIGNATURE, private key usage "signing" only); key usage Digital Signature only
      (no key encipherment / key agreement); no EFS or Secure E-mail EKU; private key not exportable.

    Templates (default ML-DSA-87, validity ValidityYears):
      PQC-Computer          Client Authentication, DNS name from AD. Enroll + Autoenroll: Domain Computers.
                            The only autoenrolled template (domain members get it through the AEPolicy GPO
                            from Set-ADHardening.ps1).
      PQC-WinRM             Server Authentication, DNS name from AD. Enroll: Domain Computers.
      PQC-WebServer         Server Authentication, subject supplied in the request. Enroll: Domain Admins.
      PQC-CodeSigning       Code Signing, subject and UPN from AD. Enroll: Domain Admins.
      PQC-DomainController  Server Authentication for LDAPS, DNS + domain DNS name from AD.
                            Enroll: Domain Controllers, Enterprise Domain Controllers (opt-in:
                            Enroll-LDAPSCertificate.ps1).
    The TLS templates (WinRM, WebServer, DomainController) only work where Schannel accepts ML-DSA, i.e. on
    Windows Server 2028 with TLS 1.3 at both ends; nothing enrolls them automatically.

    Groups are resolved by well-known RID/SID, so localised group names do not matter. Idempotent: an
    existing template is left as it is; publishing on the CA is (re)checked.

.PARAMETER TemplateMLDSAParameterSet
    ML-DSA parameter set of the issued (leaf) certificates: 44, 65 or 87. Default 87.
.PARAMETER ValidityYears
    Certificate validity in years, 1-2. Default 1.
.PARAMETER PublishTimeoutMinutes
    How long to wait for the CA itself to list the published templates (certutil -CATemplates) after its
    restart. Publishing writes the CA's Enrollment Services object in AD directly, which clients read;
    a CA that is slower to list them only gives a warning. Default 10.
#>
[CmdletBinding()]
param(
    [ValidateSet('44', '65', '87')][string]$TemplateMLDSAParameterSet = '87',
    [ValidateRange(1, 2)][int]$ValidityYears = 1,
    [ValidateRange(1, 60)][int]$PublishTimeoutMinutes = 10
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'Templates'

$serverAuth = '1.3.6.1.5.5.7.3.1'
$clientAuth = '1.3.6.1.5.5.7.3.2'
$codeSigning = '1.3.6.1.5.5.7.3.3'
$enrollRight = [guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'
$autoEnrollRight = [guid]'a05b8cc2-17bc-4802-a710-e7c15ab866a2'

# msPKI-Certificate-Name-Flag
$nameSuppliedInRequest = 0x00000001
$nameDnsAsCnPlusDnsSan = 0x18000000          # SUBJECT_REQUIRE_DNS_AS_CN | SUBJECT_ALT_REQUIRE_DNS
$nameDcLdaps = 0x18400000                    # + SUBJECT_ALT_REQUIRE_DOMAIN_DNS
$nameUserDnPlusUpn = [int]-2113929216        # 0x82000000 SUBJECT_REQUIRE_DIRECTORY_PATH | SUBJECT_ALT_REQUIRE_UPN

# flags (general): IS_MODIFIED | ADD_TEMPLATE_NAME | AUTO_ENROLLMENT, + MACHINE_TYPE for computer templates
$flagsMachine = 0x20260
$flagsUser = 0x20220

function New-PqcTemplate {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][hashtable]$Definition,
        [Parameter(Mandatory)]$TemplatesEntry,
        [Parameter(Mandatory)][string]$TemplatesDN,
        [Parameter(Mandatory)]$OidEntry,
        [Parameter(Mandatory)][string]$ForestOid,
        [Parameter(Mandatory)]$MLDSA
    )
    $name = $Definition.Name
    if (-not $PSCmdlet.ShouldProcess("CN=$name,$TemplatesDN", 'Create certificate template')) { return }

    # A template needs its own OID object in the forest OID container (same layout the console creates)
    $oidSearcher = New-Object System.DirectoryServices.DirectorySearcher($OidEntry, '(objectClass=msPKI-Enterprise-Oid)', @('msPKI-Cert-Template-OID'))
    $usedOids = @($oidSearcher.FindAll() | ForEach-Object { [string]$_.Properties['mspki-cert-template-oid'][0] })
    do {
        $part1 = Get-Random -Minimum 1000000 -Maximum 9999999
        $part2 = Get-Random -Minimum 10000000 -Maximum 99999999
        $templateOid = "$ForestOid.$part1.$part2"
    } while ($usedOids -contains $templateOid)
    $oidObject = $OidEntry.Create('msPKI-Enterprise-Oid', ('CN={0}.{1}' -f $part2, ([guid]::NewGuid().ToString('N').ToUpper())))
    $null = $oidObject.Put('msPKI-Cert-Template-OID', $templateOid)
    $null = $oidObject.Put('flags', 1)
    $null = $oidObject.Put('displayName', $Definition.DisplayName)
    $null = $oidObject.SetInfo()

    $expiration = [BitConverter]::GetBytes([int64](-($ValidityYears * 365 * 24 * 3600 * 10000000L)))
    $overlap = [BitConverter]::GetBytes([int64](-(42 * 24 * 3600 * 10000000L)))
    # CNG settings of a schema 3 template: Name`Type`Value` triplets (MS-CRTD 2.23.2)
    $cng = 'msPKI-Asymmetric-Algorithm`PZPWSTR`{0}`msPKI-Hash-Algorithm`PZPWSTR`NoHash`msPKI-Key-Usage`DWORD`2`msPKI-Symmetric-Algorithm`PZPWSTR`3DES`msPKI-Symmetric-Key-Length`DWORD`168`' -f $MLDSA.Algorithm

    $template = $TemplatesEntry.Create('pKICertificateTemplate', "CN=$name")
    $null = $template.Put('displayName', $Definition.DisplayName)
    $null = $template.Put('flags', $Definition.Flags)
    $null = $template.Put('revision', 100)
    $null = $template.Put('msPKI-Template-Schema-Version', 3)
    $null = $template.Put('msPKI-Template-Minor-Revision', 0)
    $null = $template.Put('msPKI-Cert-Template-OID', $templateOid)
    $null = $template.Put('msPKI-Certificate-Name-Flag', $Definition.NameFlag)
    $null = $template.Put('msPKI-Enrollment-Flag', $Definition.EnrollmentFlag)
    $null = $template.Put('msPKI-Private-Key-Flag', 0x02020000)        # compatibility CA 2008 / client Vista; not exportable
    $null = $template.Put('msPKI-Minimal-Key-Size', $MLDSA.KeyLength)
    $null = $template.Put('msPKI-RA-Signature', 0)
    $null = $template.Put('msPKI-RA-Application-Policies', $cng)
    $null = $template.Put('pKIDefaultKeySpec', 2)                      # AT_SIGNATURE (purpose: Signature)
    $null = $template.Put('pKIDefaultCSPs', '1,Microsoft Software Key Storage Provider')
    $null = $template.Put('pKIKeyUsage', [byte[]](0x80, 0x00))         # digital signature only
    $null = $template.Put('pKIMaxIssuingDepth', 0)
    $null = $template.Put('pKIExpirationPeriod', [byte[]]$expiration)
    $null = $template.Put('pKIOverlapPeriod', [byte[]]$overlap)
    $null = $template.Put('pKICriticalExtensions', '2.5.29.15')
    $null = $template.PutEx(2, 'pKIExtendedKeyUsage', [object[]]$Definition.EKU)
    $null = $template.PutEx(2, 'msPKI-Certificate-Application-Policy', [object[]]$Definition.EKU)
    $null = $template.SetInfo()

    $template = [ADSI]"LDAP://CN=$name,$TemplatesDN"
    $security = $template.psbase.ObjectSecurity
    foreach ($sid in $Definition.Enroll) {
        $security.AddAccessRule((New-Object System.DirectoryServices.ActiveDirectoryAccessRule($sid, 'GenericRead', 'Allow')))
        $security.AddAccessRule((New-Object System.DirectoryServices.ActiveDirectoryAccessRule($sid, 'ExtendedRight', 'Allow', $enrollRight)))
    }
    foreach ($sid in $Definition.AutoEnroll) {
        $security.AddAccessRule((New-Object System.DirectoryServices.ActiveDirectoryAccessRule($sid, 'ExtendedRight', 'Allow', $autoEnrollRight)))
    }
    $template.psbase.ObjectSecurity = $security
    $template.psbase.CommitChanges()
    $templateOid
}

try {
    Assert-PkiElevated
    $config = Get-PkiCaConfig
    if (-not $config) { throw 'No CA is installed on this server - run install-ECA.ps1 first.' }
    $mldsa = Get-PkiMLDSAProvider -ParameterSet $TemplateMLDSAParameterSet
    Write-PkiLog "ML-DSA templates ($($mldsa.Algorithm), key size $($mldsa.KeyLength), $ValidityYears year(s)) for $config"

    $rootDse = [ADSI]'LDAP://RootDSE'
    $configNC = [string]$rootDse.Properties['configurationNamingContext'].Value
    $domainNC = [string]$rootDse.Properties['defaultNamingContext'].Value
    $pkiPath = "CN=Public Key Services,CN=Services,$configNC"
    $templatesDN = "CN=Certificate Templates,$pkiPath"
    $templatesEntry = [ADSI]"LDAP://$templatesDN"
    $oidEntry = [ADSI]"LDAP://CN=OID,$pkiPath"
    $forestOid = [string]$oidEntry.Properties['msPKI-Cert-Template-OID'].Value
    if (-not $forestOid) { throw "Forest OID base not found on CN=OID,$pkiPath." }

    $domainSid = (New-Object System.Security.Principal.SecurityIdentifier([byte[]]([ADSI]"LDAP://$domainNC").Properties['objectSid'][0], 0)).Value
    $sidDomainAdmins = New-Object System.Security.Principal.SecurityIdentifier("$domainSid-512")
    $sidDomainComputers = New-Object System.Security.Principal.SecurityIdentifier("$domainSid-515")
    $sidDomainControllers = New-Object System.Security.Principal.SecurityIdentifier("$domainSid-516")
    $sidEnterpriseDCs = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-9')

    $definitions = @(
        @{ Name = 'PQC-Computer'; DisplayName = 'PQC Computer (ML-DSA)'; EKU = @($clientAuth); NameFlag = $nameDnsAsCnPlusDnsSan
           Flags = $flagsMachine; EnrollmentFlag = 0x20; Enroll = @($sidDomainComputers); AutoEnroll = @($sidDomainComputers) },
        @{ Name = 'PQC-WinRM'; DisplayName = 'PQC WinRM (ML-DSA)'; EKU = @($serverAuth); NameFlag = $nameDnsAsCnPlusDnsSan
           Flags = $flagsMachine; EnrollmentFlag = 0; Enroll = @($sidDomainComputers); AutoEnroll = @() },
        @{ Name = 'PQC-WebServer'; DisplayName = 'PQC Web Server (ML-DSA)'; EKU = @($serverAuth); NameFlag = $nameSuppliedInRequest
           Flags = $flagsMachine; EnrollmentFlag = 0; Enroll = @($sidDomainAdmins); AutoEnroll = @() },
        @{ Name = 'PQC-CodeSigning'; DisplayName = 'PQC Code Signing (ML-DSA)'; EKU = @($codeSigning); NameFlag = $nameUserDnPlusUpn
           Flags = $flagsUser; EnrollmentFlag = 0; Enroll = @($sidDomainAdmins); AutoEnroll = @() },
        @{ Name = 'PQC-DomainController'; DisplayName = 'PQC Domain Controller LDAPS (ML-DSA)'; EKU = @($serverAuth); NameFlag = $nameDcLdaps
           Flags = $flagsMachine; EnrollmentFlag = 0; Enroll = @($sidDomainControllers, $sidEnterpriseDCs); AutoEnroll = @() }
    )

    foreach ($d in $definitions) {
        $searcher = New-Object System.DirectoryServices.DirectorySearcher($templatesEntry, "(&(objectClass=pKICertificateTemplate)(cn=$($d.Name)))")
        $existing = $searcher.FindOne()
        if ($existing) {
            $existingCng = [string]$existing.Properties['mspki-ra-application-policies'][0]
            Write-PkiLog "Template $($d.Name) already exists - not changed ($existingCng)"
            if ($existingCng -notmatch [regex]::Escape($mldsa.Algorithm)) { Write-PkiLog "Template $($d.Name) does not use $($mldsa.Algorithm)." -Level WARN }
            continue
        }
        $oid = New-PqcTemplate -Definition $d -TemplatesEntry $templatesEntry -TemplatesDN $templatesDN -OidEntry $oidEntry -ForestOid $forestOid -MLDSA $mldsa
        Write-PkiLog "Created $($d.Name) ($($d.DisplayName)), OID $oid"
    }

    # Publish on this CA by adding the names to certificateTemplates of the CA's Enrollment Services object
    # in AD - the attribute certutil -SetCATemplates writes. certutil itself first checks each name against
    # the machine's template cache (HKLM\SOFTWARE\Microsoft\Cryptography\CertificateTemplateCache), which
    # refreshes on its own schedule; for a template created moments ago it returns 0x80070490
    # (ERROR_NOT_FOUND) until then, which can take hours.
    $caName = $config.Split('\', 2)[1]
    $esSearch = New-Object System.DirectoryServices.DirectorySearcher([ADSI]"LDAP://CN=Enrollment Services,$pkiPath", "(&(objectClass=pKIEnrollmentService)(cn=$caName))")
    $esResult = $esSearch.FindOne()
    if (-not $esResult) { throw "Enrollment Services object for '$caName' not found in CN=Enrollment Services,$pkiPath." }
    $enrollment = [ADSI]$esResult.Path
    $names = @($definitions | ForEach-Object { $_.Name })
    $published = @($enrollment.Properties['certificateTemplates'] | ForEach-Object { [string]$_ })
    $missing = @($names | Where-Object { $published -notcontains $_ })
    if ($missing.Count -gt 0) {
        # .NET property collection + CommitChanges; ADSI PutEx(ADS_PROPERTY_APPEND) fails here with "Unspecified error"
        foreach ($n in $missing) { $null = $enrollment.Properties['certificateTemplates'].Add([string]$n) }
        $enrollment.psbase.CommitChanges()
        Write-PkiLog "Published on $config (AD): $($missing -join ', ')"
    } else {
        Write-PkiLog "All templates already published on $config"
    }
    $enrollment.psbase.RefreshCache()
    $published = @($enrollment.Properties['certificateTemplates'] | ForEach-Object { [string]$_ })
    $notInAD = @($names | Where-Object { $published -notcontains $_ })
    if ($notInAD.Count -gt 0) { throw "Not in certificateTemplates of $($enrollment.Properties['distinguishedName'][0]) after the update: $($notInAD -join ', ')" }

    # Let the local template cache reload from AD and the CA reload its template list
    $cacheKey = 'HKLM:\SOFTWARE\Microsoft\Cryptography\CertificateTemplateCache'
    foreach ($v in 'Timestamp', 'TimestampAfter') { Remove-ItemProperty -Path $cacheKey -Name $v -ErrorAction SilentlyContinue }
    $null = Invoke-PkiNative 'certutil.exe' @('-pulse')
    Start-PkiCaService

    # The CA's own view (certutil -CATemplates). Clients read the AD attribute set above, so a lag here is only reported.
    $listed = Wait-PkiCondition -Activity 'the CA to list the new templates (certutil -CATemplates)' -TimeoutMinutes $PublishTimeoutMinutes -IntervalSeconds 20 -Condition {
        $text = (Invoke-PkiNative 'certutil.exe' @('-CATemplates')).Text
        @($names | Where-Object { $text -notmatch "(?m)^$([regex]::Escape($_))\s*:" }).Count -eq 0
    }
    if ($listed) {
        Write-PkiLog "The CA lists all templates: $($names -join ', ')"
    } else {
        Write-PkiLog "The templates are published in AD, but certutil -CATemplates does not list all of them yet after $PublishTimeoutMinutes minutes; the CA picks them up when its template cache refreshes (or restart CertSvc)." -Level WARN
    }
    Write-PkiLog 'Done. Verify one template in certtmpl.msc: Cryptography tab = Key Storage Provider, ML-DSA, request hash NoHash.'
    exit 0
} catch {
    Write-PkiLog "ML-DSA template setup failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
