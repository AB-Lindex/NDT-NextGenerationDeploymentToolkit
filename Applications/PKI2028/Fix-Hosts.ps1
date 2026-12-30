<#
.SYNOPSIS
    Adds hosts entries to the freshly applied image (PostPEScript, WinPE).

.DESCRIPTION
    The PKI2028 machines use the lab DC as DNS server, which cannot resolve corp names before its conditional
    forwarder exists. First boot maps the deploy share by name, and every new TLS connection to the NDT
    Monitor may fetch the issuing CA certificate from the certificate's AIA/CDP host, so those names go into
    the hosts file of the applied image (C: in WinPE after the image is applied). Idempotent: an existing
    line for a name is replaced.

.PARAMETER HostsEntries
    Entries as name=ip, comma-separated (e.g. ndt01.corp.dev=10.0.3.16,crl.pkilab.corp=10.0.3.11).
.PARAMETER HostsFile
    Default C:\Windows\System32\drivers\etc\hosts (the applied image while in WinPE).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$HostsEntries,
    [string]$HostsFile = 'C:\Windows\System32\drivers\etc\hosts'
)

$ErrorActionPreference = 'Stop'
try {
    $wanted = [ordered]@{}
    foreach ($pair in @($HostsEntries -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $name, $ip = @($pair -split '=', 2 | ForEach-Object { $_.Trim() })
        if (-not $name -or -not $ip) { throw "HostsEntries entry '$pair' is not name=ip" }
        $wanted[$name] = $ip
    }
    if ($wanted.Count -eq 0) { throw 'HostsEntries is empty' }

    $lines = @()
    if (Test-Path -LiteralPath $HostsFile) { $lines = @(Get-Content -LiteralPath $HostsFile) }
    $changed = $false
    foreach ($name in $wanted.Keys) {
        $pattern = '^\s*[0-9a-fA-F:.]+\s+' + [regex]::Escape($name) + '(\s|$)'
        $entry = "$($wanted[$name]) $name"
        $current = @($lines | Where-Object { $_ -match $pattern })
        if ($current.Count -eq 1 -and $current[0].Trim() -eq $entry) {
            Write-Output "hosts: $entry already present"
        } else {
            $lines = @($lines | Where-Object { $_ -notmatch $pattern }) + $entry
            $changed = $true
            Write-Output "hosts: $entry ($HostsFile)"
        }
    }
    if ($changed) { Set-Content -LiteralPath $HostsFile -Value $lines -Encoding ASCII }
    exit 0
} catch {
    Write-Output "ERROR: could not update $HostsFile : $($_.Exception.Message)"
    exit 1
}
