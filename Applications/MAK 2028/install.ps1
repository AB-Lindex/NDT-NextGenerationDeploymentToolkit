$ErrorActionPreference = 'Stop'

# Public and official keys for Server 2028 editions, keyed by EditionID
# (Server Core and Desktop Experience report the same EditionID).
$keys = @{
    'ServerStandard'   = 'MFY9F-XBN2F-TYFMP-CCV49-RMYVH'
    'ServerDatacenter' = '2KNJJ-33Y9H-2GXGX-KMQWH-G6H67'
}
$windowsAppId = '55c92734-d682-4d71-983e-d6ec3f16059f'

# OS details come from the OS section of settings.json (written by Gather2026.ps1 at first boot).
$deployDir = if ($env:NDT_DEPLOYDIR) { $env:NDT_DEPLOYDIR } else { 'C:\Windows\Temp\DeploymentLogs' }
$settingsPath = Join-Path $deployDir 'settings.json'
try {
    $osInfo = (Get-Content -Path $settingsPath -Raw | ConvertFrom-Json).OS
} catch {
    Write-Error "Could not read ${settingsPath}: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}
if (-not $osInfo -or -not $osInfo.ProductName) {
    Write-Error "No OS section in $settingsPath (Gather2026.ps1 has not run)." -ErrorAction Continue
    exit 1
}

$editionId = [string]$osInfo.EditionID
Write-Host "OS: $($osInfo.ProductName) ($editionId, build $($osInfo.Build))"

if ($osInfo.ProductName -notmatch '\b2028\b') {
    Write-Host "Not Windows Server 2028 - skipping." -ForegroundColor Yellow
    exit 0
}

$key = $keys[$editionId]
if (-not $key) {
    Write-Warning "No product key defined for edition '$editionId' (only Standard/Datacenter) - skipping."
    exit 0
}

$partial = $key.Substring($key.Length - 5)
Write-Host "Installing product key *****-$partial"
try {
    $service = Get-CimInstance -ClassName SoftwareLicensingService
    Invoke-CimMethod -InputObject $service -MethodName InstallProductKey -Arguments @{ ProductKey = $key } | Out-Null
    Invoke-CimMethod -InputObject $service -MethodName RefreshLicenseStatus | Out-Null
} catch {
    Write-Error "Installing the product key failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}

$product = Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ApplicationID='$windowsAppId' AND PartialProductKey='$partial'"
if (-not $product) {
    Write-Error "Product key installed but no matching license found." -ErrorAction Continue
    exit 1
}

# Online activation needs internet. Without it the key stays installed and activation is left for later
# (any other activation error still fails the step).
$probeUrl     = 'http://www.msftconnecttest.com/connecttest.txt'
$fallbackDns  = '8.8.8.8'
$tcpipIfKey   = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'

function Test-Internet {
    try {
        return (Invoke-WebRequest -Uri $probeUrl -UseBasicParsing -TimeoutSec 15).Content -like 'Microsoft Connect Test*'
    } catch {
        return $false
    }
}

# Put the IPv4 DNS of the NIC(s) carrying the default route back as recorded: static servers in their
# original order, DHCP-supplied DNS back to DHCP (so it is not frozen as static).
function Restore-Dns {
    param($Saved)
    foreach ($s in $Saved) {
        try {
            if ($s.Static) {
                Set-DnsClientServerAddress -InterfaceIndex $s.IfIndex -ServerAddresses $s.Servers
            } else {
                netsh interface ipv4 set dnsservers name="$($s.IfIndex)" source=dhcp | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "netsh exited with code $LASTEXITCODE" }
            }
            Write-Host "DNS restored on $($s.Alias): $(if ($s.Static) { $s.Servers -join ', ' } else { 'DHCP' })"
        } catch {
            Write-Warning "Could not restore DNS on $($s.Alias) (was $(if ($s.Static) { $s.Servers -join ', ' } else { 'DHCP' })): $($_.Exception.Message)"
        }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
}

$savedDns = @()
$exitCode = 0
try {
    $online = Test-Internet
    if (-not $online) {
        # Often not offline, only without a working DNS: retry through a public DNS server.
        $ifIndexes = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty InterfaceIndex -Unique
        foreach ($i in $ifIndexes) {
            $adapter = Get-NetAdapter -InterfaceIndex $i -ErrorAction SilentlyContinue
            if (-not $adapter -or $adapter.Status -ne 'Up') { continue }
            $staticList = [string](Get-ItemProperty -Path "$tcpipIfKey\$($adapter.InterfaceGuid)" -Name NameServer -ErrorAction SilentlyContinue).NameServer
            $servers = @((Get-DnsClientServerAddress -InterfaceIndex $i -AddressFamily IPv4).ServerAddresses)
            $savedDns += [PSCustomObject]@{
                IfIndex = $i
                Alias   = $adapter.Name
                Static  = -not [string]::IsNullOrWhiteSpace($staticList)
                Servers = $servers
            }
        }
        if ($savedDns.Count -gt 0) {
            foreach ($s in $savedDns) {
                Write-Host "Probe failed - DNS on $($s.Alias) is $(if ($s.Static) { 'static' } else { 'DHCP' }): $($s.Servers -join ', '); temporarily using $fallbackDns"
                Set-DnsClientServerAddress -InterfaceIndex $s.IfIndex -ServerAddresses $fallbackDns
            }
            Clear-DnsClientCache -ErrorAction SilentlyContinue
            $online = Test-Internet
        } else {
            Write-Warning 'No connected NIC with an IPv4 default route found - DNS not changed.'
        }
    }

    if (-not $online) {
        Write-Warning "No internet access ($probeUrl not reachable, also not with DNS $fallbackDns) - product key installed but Windows is NOT activated. Activate later with: slmgr.vbs /ato"
    } else {
        Write-Host "Activating $($product.Name)"
        try {
            Invoke-CimMethod -InputObject $product -MethodName Activate | Out-Null
            $product = Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ID='$($product.ID)'"
            if ($product.LicenseStatus -ne 1) {
                Write-Error "Activation did not complete (LicenseStatus $($product.LicenseStatus))." -ErrorAction Continue
                $exitCode = 1
            } else {
                Write-Host "Windows activated ($($product.Name))" -ForegroundColor Green
            }
        } catch {
            Write-Error "Activation failed: $($_.Exception.Message)" -ErrorAction Continue
            $exitCode = 1
        }
    }
} catch {
    Write-Error "Activation step failed: $($_.Exception.Message)" -ErrorAction Continue
    $exitCode = 1
} finally {
    if ($savedDns.Count -gt 0) { Restore-Dns -Saved $savedDns }
}
exit $exitCode
