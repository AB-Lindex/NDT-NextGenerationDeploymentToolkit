<#
.SYNOPSIS
    Adds a hosts entry for the NDT deploy server to the freshly applied image (PostPEScript, WinPE).

.DESCRIPTION
    The PKI2028 machines use the lab DC as DNS server, which cannot resolve the deploy server's name before
    its conditional forwarder exists; first boot maps the deploy share by name, so the name goes into the
    hosts file of the applied image (C: in WinPE after the image is applied). Idempotent: an existing line
    for the name is replaced.

.PARAMETER NDTName
    FQDN of the deploy server.
.PARAMETER NDTIP
    Its IP address.
.PARAMETER HostsFile
    Default C:\Windows\System32\drivers\etc\hosts (the applied image while in WinPE).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$NDTName,
    [Parameter(Mandatory)][string]$NDTIP,
    [string]$HostsFile = 'C:\Windows\System32\drivers\etc\hosts'
)

$ErrorActionPreference = 'Stop'
try {
    $lines = @()
    if (Test-Path -LiteralPath $HostsFile) { $lines = @(Get-Content -LiteralPath $HostsFile) }
    $pattern = '^\s*[0-9a-fA-F:.]+\s+' + [regex]::Escape($NDTName) + '(\s|$)'
    $entry = "$NDTIP $NDTName"
    $current = @($lines | Where-Object { $_ -match $pattern })
    if ($current.Count -eq 1 -and $current[0].Trim() -eq $entry) {
        Write-Output "hosts: $entry already present"
    } else {
        $kept = @($lines | Where-Object { $_ -notmatch $pattern })
        Set-Content -LiteralPath $HostsFile -Value ($kept + $entry) -Encoding ASCII
        Write-Output "hosts: $entry ($HostsFile)"
    }
    exit 0
} catch {
    Write-Output "ERROR: could not update $HostsFile : $($_.Exception.Message)"
    exit 1
}
