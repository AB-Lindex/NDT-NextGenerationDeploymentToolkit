# Get the first usable IPv4 address of this computer (WinPE, Windows PowerShell 5.1 and PowerShell 7).
# Skips adapters that are down, loopback, tunnels and APIPA (169.254.x.x). Returns the address as a string,
# or $null when there is none.
# .NET is used on purpose: Get-NetIPAddress (NetTCPIP) is missing in WinPE PS 5.1 and Get-WmiObject is missing
# in PS 7. install2026.ps1 keeps its own copy of this logic because it runs before the share is mapped.
$ip = $null
try {
    $ip = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object {
            $_.OperationalStatus -eq 'Up' -and
            $_.NetworkInterfaceType -ne 'Loopback' -and
            $_.NetworkInterfaceType -ne 'Tunnel'
        } |
        ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
        ForEach-Object { $_.Address.ToString() } |
        Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -notmatch '^169\.254\.' } |
        Select-Object -First 1
} catch { }

return $ip
