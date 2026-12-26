<#
.SYNOPSIS
    Installs the Certification Authority role and the IIS features for the CDP/AIA web site on the PKI2028
    issuing CA.

.DESCRIPTION
    Checks first that this build can host an ML-DSA CA (Server 2025 with KB5087539, UBR 32860, or later,
    or Server 2028); otherwise it exits 1 without installing anything.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ECA'

$features = @(
    'Web-Server', 'ADCS-Cert-Authority', 'RSAT-ADCS-Mgmt',
    'Web-Http-Redirect', 'Web-ISAPI-Ext', 'Web-Log-Libraries',
    'Web-Request-Monitor', 'Web-Http-Tracing', 'Web-Mgmt-Console', 'Web-Metabase'
)

try {
    Assert-PkiElevated
    $os = Get-PkiOsInfo
    Write-PkiLog "Issuing CA roles on $($os.Display)"
    if (-not (Test-PkiMLDSACaSupport)) {
        Write-PkiLog "Prerequisite not met - build $($os.Build).$($os.UBR) cannot host an ML-DSA CA. Requires build 26100 with KB5087539 (UBR 32860, May 2026) or later, or Server 2028. Nothing was installed." -Level ERROR
        exit 1
    }
    $result = Install-WindowsFeature -Name $features
    if (-not $result.Success) { throw "Install-WindowsFeature failed (exit code $($result.ExitCode))" }
    Write-PkiLog "Installed: $($features -join ', ') (restart needed: $($result.RestartNeeded))"
    exit 0
} catch {
    Write-PkiLog "Issuing CA role installation failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
