#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Enables IIS remote management (Web Management Service, WMSvc) on TCP/8172 with a self-signed certificate.

.DESCRIPTION
    - Installs the IIS role (Web-Server) and the Management Service (Web-Mgmt-Service) if missing.
    - Reuses a valid server-authentication certificate with CN = FQDN from LocalMachine\My (e.g. the one
      created by Applications\WinRMPS7\install.ps1), otherwise creates a self-signed one (5 years).
    - Binds the certificate to WMSvc (registry SslCertificateHash + http.sys binding 0.0.0.0:8172).
    - Enables remote connections and allows Windows credentials only.
    - Sets WMSvc to Automatic, (re)starts it when the configuration changed.
    - Creates/enables the firewall rule 'NDT IIS Remote Management (TCP-In)' for TCP/8172, all profiles.
    - Safe to re-run: settings that are already correct are left alone and WMSvc is not restarted.

    Place this step after the domain join (and any rename) so the certificate carries the final FQDN.
    Connect from a client with IIS Manager (Windows Server, or Windows client with
    "IIS Manager for Remote Administration"): File -> Connect to a Server -> <fqdn>:8172. The certificate
    is self-signed, so IIS Manager asks to accept it on the first connection.
#>

$ErrorActionPreference = 'Stop'
$port = 8172
$certValidityYears = 5
$ruleName = 'NDT IIS Remote Management (TCP-In)'
$wmsvcAppId = '{d7d72267-fcf9-4424-9eec-7e1d8dcec9a9}'
$wmsvcKey = 'HKLM:\SOFTWARE\Microsoft\WebManagement\Server'
$httpBindingKey = "HKLM:\SYSTEM\CurrentControlSet\Services\HTTP\Parameters\SslBindingInfo\0.0.0.0:$port"

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    & $Exe @Arguments | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "$Exe $($Arguments -join ' ') failed with exit code $LASTEXITCODE" }
}

function ConvertTo-HexString {
    param([byte[]]$Bytes)
    if (-not $Bytes) { return '' }
    ([BitConverter]::ToString($Bytes) -replace '-', '').ToUpper()
}

function Get-RegValue {
    param([string]$Path, [string]$Name)
    $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    if ($item) { $item.$Name }
}

try {
    # 1. Roles and features
    $features = @('Web-Server', 'Web-Mgmt-Service')
    $missing = @(Get-WindowsFeature -Name $features | Where-Object { -not $_.Installed } | ForEach-Object { $_.Name })
    if ($missing.Count -gt 0) {
        Write-Host "Installing Windows features: $($missing -join ', ')..."
        $result = Install-WindowsFeature -Name $missing
        if (-not $result.Success) { throw "Install-WindowsFeature failed for: $($missing -join ', ')" }
        if ("$($result.RestartNeeded)" -eq 'Yes') { Write-Warning 'The feature installation reports that a restart is needed.' }
    }
    else {
        Write-Host "Windows features already installed: $($features -join ', ')."
    }
    if (-not (Test-Path $wmsvcKey)) { throw "$wmsvcKey not found after installing Web-Mgmt-Service." }

    # 2. Certificate (CN = FQDN, server authentication, valid for at least 30 more days)
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $fqdn = if ($cs.PartOfDomain -and $cs.Domain) { "$($cs.DNSHostName).$($cs.Domain)".ToLower() } else { $cs.DNSHostName.ToLower() }
    $subject = "CN=$fqdn"

    $cert = Get-ChildItem -Path Cert:\LocalMachine\My |
        Where-Object { $_.Subject -eq $subject -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date).AddDays(30) -and $_.EnhancedKeyUsageList.ObjectId -contains '1.3.6.1.5.5.7.3.1' } |
        Sort-Object NotAfter -Descending | Select-Object -First 1
    if ($cert) {
        Write-Host "Reusing certificate $($cert.Thumbprint) ($subject, expires $($cert.NotAfter))."
    }
    else {
        $dnsNames = @($fqdn, $cs.DNSHostName.ToLower()) | Select-Object -Unique
        $cert = New-SelfSignedCertificate -DnsName $dnsNames -Subject $subject -CertStoreLocation Cert:\LocalMachine\My `
            -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears($certValidityYears) -FriendlyName 'NDT IIS Remote Management'
        Write-Host "Created self-signed certificate $($cert.Thumbprint) ($subject, expires $($cert.NotAfter))."
    }
    $thumbprint = $cert.Thumbprint.ToUpper()
    $thumbBytes = [byte[]]($thumbprint -split '(..)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) })

    # 3. Work out what differs from the wanted state
    $wantedDword = [ordered]@{
        EnableRemoteManagement     = 1
        Port                       = $port
        RequiresWindowsCredentials = 1
    }
    $dwordChanges = @($wantedDword.Keys | Where-Object { (Get-RegValue $wmsvcKey $_) -ne $wantedDword[$_] })
    $regCertOk = (ConvertTo-HexString (Get-RegValue $wmsvcKey 'SslCertificateHash')) -eq $thumbprint
    $bindingExists = Test-Path $httpBindingKey
    $bindingOk = $bindingExists -and (ConvertTo-HexString (Get-RegValue $httpBindingKey 'SslCertHash')) -eq $thumbprint
    $configChanged = $dwordChanges.Count -gt 0 -or -not $regCertOk -or -not $bindingOk

    # 4. Apply (WMSvc reads its configuration at start, so it is stopped while changing it)
    $service = Get-Service -Name WMSvc
    if ($configChanged) {
        if ($service.Status -ne 'Stopped') {
            Write-Host 'Stopping WMSvc to apply the configuration...'
            Stop-Service -Name WMSvc -Force
        }
        foreach ($name in $dwordChanges) {
            Set-ItemProperty -Path $wmsvcKey -Name $name -Value $wantedDword[$name] -Type DWord
            Write-Host "Set $name = $($wantedDword[$name])."
        }
        if (-not $regCertOk) {
            Set-ItemProperty -Path $wmsvcKey -Name SslCertificateHash -Value $thumbBytes -Type Binary
            Write-Host "Set SslCertificateHash = $thumbprint."
        }
        if (-not $bindingOk) {
            if ($bindingExists) { Invoke-Native netsh.exe @('http', 'delete', 'sslcert', "ipport=0.0.0.0:$port") }
            Invoke-Native netsh.exe @('http', 'add', 'sslcert', "ipport=0.0.0.0:$port", "certhash=$thumbprint", "appid=$wmsvcAppId", 'certstorename=MY')
            Write-Host "Bound certificate $thumbprint to 0.0.0.0:$port."
        }
    }
    else {
        Write-Host 'WMSvc configuration already correct (remote management on, Windows credentials only, certificate bound).'
    }

    if ($service.StartType -ne 'Automatic') {
        Set-Service -Name WMSvc -StartupType Automatic
        Write-Host 'Set WMSvc startup type to Automatic.'
    }
    if ((Get-Service -Name WMSvc).Status -ne 'Running') {
        Start-Service -Name WMSvc
        Write-Host 'Started WMSvc.'
    }

    # 5. Firewall
    $rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
    if (-not $rule) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow -Profile Any | Out-Null
        Write-Host "Created firewall rule '$ruleName'."
    }
    else {
        Enable-NetFirewallRule -DisplayName $ruleName
        Write-Host "Firewall rule '$ruleName' already exists (enabled)."
    }

    # 6. Verify
    if (-not (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { throw "Nothing is listening on TCP/$port after configuration." }
    Write-Host "IIS remote management is listening on https://$($fqdn):$port (Windows credentials only)."
}
catch {
    Write-Error "IIS remote management setup failed: $($_.Exception.Message)"
    exit 1
}
