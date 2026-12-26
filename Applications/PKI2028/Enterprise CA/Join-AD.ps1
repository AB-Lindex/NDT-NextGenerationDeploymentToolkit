<#
.SYNOPSIS
    Joins the PKI2028 issuing CA to the lab domain once the domain controller and the root CA are ready.

.DESCRIPTION
    The machines deploy in parallel, so this waits (TimeoutMinutes) until the DC's CertEnroll$ share is
    reachable with the domain Administrator account AND holds the root CA certificate - the sign that the
    forest exists and the root CA is configured. Then it joins the domain (Add-Computer, Windows PowerShell
    5.1). No reboot here: the deployment group continues with an AutoLogon step and a Reboot step.
    Idempotent: does nothing when the computer is already in the domain.

.PARAMETER DomainDNSName
    DNS name of the domain (e.g. ad28.corp).
.PARAMETER DomainNetBiosName
    NetBIOS name of the domain (e.g. AD28).
.PARAMETER DCName
    Short name of the domain controller (e.g. DC28).
.PARAMETER DCAdminPwd
    Password of the domain Administrator account.
.PARAMETER TimeoutMinutes
    How long to wait for the DC and the root certificate. Default 240.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DomainDNSName,
    [Parameter(Mandatory)][string]$DomainNetBiosName,
    [Parameter(Mandatory)][string]$DCName,
    [Parameter(Mandatory)][string]$DCAdminPwd,
    [int]$TimeoutMinutes = 240
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\PKI2028.ps1')
Initialize-PkiLog -Name 'ECA'

try {
    Assert-PkiElevated
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.PartOfDomain -and $cs.Domain -eq $DomainDNSName) {
        Write-PkiLog "Already a member of $DomainDNSName - nothing to do"
        exit 0
    }

    $user = "$DomainNetBiosName\Administrator"
    $share = "\\$DCName.$DomainDNSName\CertEnroll$"
    Write-PkiLog "Waiting for $share (domain controller) as $user"
    if (-not (Connect-PkiShare -Path $share -User $user -ClearPWD $DCAdminPwd -TimeoutMinutes $TimeoutMinutes)) {
        throw "$share not reachable within $TimeoutMinutes minutes."
    }
    try {
        $rootReady = Wait-PkiCondition -Activity "the root CA certificate on $share" -TimeoutMinutes $TimeoutMinutes -Condition {
            @(Get-PkiSelfSignedCertificate -Folder $share).Count -gt 0
        }
        if (-not $rootReady) { throw "No root CA certificate on $share within $TimeoutMinutes minutes." }
    } finally {
        Disconnect-PkiShare -Path $share
    }

    $cred = New-Object System.Management.Automation.PSCredential($user, (ConvertTo-PkiSecureString $DCAdminPwd))
    $joined = $false
    for ($attempt = 1; $attempt -le 10 -and -not $joined; $attempt++) {
        try {
            Add-Computer -DomainName $DomainDNSName -Credential $cred -Force
            $joined = $true
        } catch {
            if ($attempt -eq 10) { throw }
            Write-PkiLog "Add-Computer attempt $attempt failed ($($_.Exception.Message)); retrying in 30 seconds" -Level WARN
            Start-Sleep -Seconds 30
        }
    }
    Write-PkiLog "Joined $DomainDNSName; reboot pending"
    exit 0
} catch {
    Write-PkiLog "Domain join failed: $($_.Exception.Message)" -Level ERROR
    exit 1
}
