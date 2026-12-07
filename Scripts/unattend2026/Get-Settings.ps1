# Read the JSON configuration
param(
    [Parameter(Mandatory=$true)]
    [string]$MACAddress,

    # Deployment folder on the target (defined once, in install.ps1); fills the !DEPLOYDIR! token
    [Parameter(Mandatory=$true)]
    [string]$DeployDir,

    # Where the generated answer file is written (the caller applies it to the offline image)
    [string]$OutputPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'unattend.xml'),

    # install.ps1 already holds these and passes them on; omitted ones are loaded from the share (standalone use)
    $Machine,
    $SectionCatalog
)

try { . "$PSScriptRoot\Import-NDTModule.ps1" }
catch { Write-Error $_.Exception.Message; exit 1 }
$defaultTemplatePath = "Z:\Scripts\unattend2026\unattend.xml"
$outputPath = $OutputPath

Write-Host "Using MAC Address: $MACAddress" -ForegroundColor Yellow

# Machine config = CustomSettings.json merged with Control\Projects
$machineConfig = $Machine
if (-not $machineConfig) {
    try { $config = Get-NDTMachine -LocalPath 'Z:\' }
    catch { Write-Error $_.Exception.Message; exit 1 }
    $machineConfig = $config.$MACAddress
    if (-not $machineConfig) {
        Write-Error "No configuration found for MAC address: $MACAddress"
        exit 1
    }
}
$sectionsCatalog = $SectionCatalog
if (-not $sectionsCatalog) {
    $sectionsCatalog = Get-Content -Path 'Z:\Control\Sections.json' -Raw | ConvertFrom-Json
}

# Resolve the unattend template. The machine's OS entry in OS.json (the OS may come from the
# MAC block or a referenced section) can point at an OS-specific template via its 'Unattend'
# key (share-relative, backslash-rooted, like PostPEScript); otherwise the default template is
# used. The override is OS-bound, not per-machine, so every machine of that OS gets the same
# answer file automatically.
$templatePath = $defaultTemplatePath
$osImage = Resolve-NDTOsImage -Machine $machineConfig -SectionCatalog $sectionsCatalog -LocalPath 'Z:\'
if ($osImage -and $osImage.UnattendPath) {
    if (-not (Test-Path $osImage.UnattendPath)) {
        Write-Warning "Unattend template '$($osImage.UnattendPath)' not found - falling back to default."
    } else {
        $templatePath = $osImage.UnattendPath
        Write-Host "Using unattend template: $templatePath" -ForegroundColor Cyan
    }
}

# Effective settings: machine config wins over the referenced sections (first section wins on
# overlap), then @-prefixed cross-references are resolved (e.g. "SafeNodeAdminPwd": "@AdminPassword").
$effective = Get-NDTEffectiveSetting -Machine $machineConfig -SectionCatalog $sectionsCatalog
$sections = $effective.Sections
$effectiveSettings = $effective.Settings
foreach ($note in $effective.Notes) { Write-Host $note -ForegroundColor Gray }
foreach ($warning in $effective.Warnings) { Write-Warning $warning }

# Read the template
$unattendContent = Get-Content -Path $templatePath -Raw

# Expand DNSServers (comma/semicolon separated) into one <IpAddress> element per
# server before the generic placeholder pass runs. The template ships a single
# keyValue="1" entry holding !DNSSERVERS!; rebuild that line for any server count.
if ($effectiveSettings.ContainsKey('DNSServers')) {
    $dnsList = @($effectiveSettings['DNSServers'] -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($dnsList.Count -gt 0) {
        $indent = '                        '
        $dnsLines = for ($i = 0; $i -lt $dnsList.Count; $i++) {
            "<IpAddress wcm:action=`"add`" wcm:keyValue=`"$($i + 1)`">$($dnsList[$i])</IpAddress>"
        }
        $dnsBlock = $dnsLines -join "`r`n$indent"
        $unattendContent = $unattendContent -replace '<IpAddress wcm:action="add" wcm:keyValue="1">!DNSSERVERS!</IpAddress>', $dnsBlock
        # Value already substituted; drop the key so the generic pass skips it.
        $effectiveSettings.Remove('DNSServers')
    }
}

# The deployment folder is not a machine setting: it is passed in by install.ps1.
$unattendContent = $unattendContent.Replace('!DEPLOYDIR!', $DeployDir)

# Replace placeholders from effective settings
foreach ($entry in $effectiveSettings.GetEnumerator()) {
    $propertyName = $entry.Key.ToUpper()
    $propertyValue = $entry.Value
    $placeholder = "!$propertyName!"

    if ($unattendContent -match [regex]::Escape($placeholder)) {
        $unattendContent = $unattendContent -replace [regex]::Escape($placeholder), $propertyValue

        $displayValue = if ($entry.Key -match 'Password') {
            $visibleChars = [Math]::Min(3, $propertyValue.Length)
            $propertyValue.Substring(0, $visibleChars) + ('*' * [Math]::Max(0, $propertyValue.Length - $visibleChars))
        } else {
            $propertyValue
        }
        Write-Host "Replaced $placeholder with $displayValue" -ForegroundColor Gray
    }
}

# Blank any placeholders that had no matching setting so a missing key (e.g. OU)
# never leaves a literal !TOKEN! in the answer file. Matches !UPPERCASE_TOKENS!.
$leftover = [regex]::Matches($unattendContent, '!([A-Z0-9_]+)!') | ForEach-Object { $_.Value } | Select-Object -Unique
foreach ($token in $leftover) {
    $esc = [regex]::Escape($token)
    # Drop any element whose entire value was the unresolved placeholder (e.g. <TimeZone>!TIMEZONE!</TimeZone>).
    # An empty element like <TimeZone></TimeZone> is a hard schema violation that fails the oobeSystem pass.
    $unattendContent = $unattendContent -replace "<([A-Za-z0-9:_.-]+)(\s[^>]*)?>\s*$esc\s*</\1>", ''
    # Blank any remaining occurrences (e.g. inside attribute values or reg command strings).
    $unattendContent = $unattendContent -replace $esc, ''
    Write-Host "Cleared unmatched placeholder $token" -ForegroundColor DarkYellow
}

# Post-process unattend.xml for special configurations
# $needsPostProcessing = $false

# DHCP is used when IPAddress is explicitly "DHCP" or absent entirely (no static IP configured).
# $effectiveSettings already merges machine config over referenced sections (machine wins).
$effectiveIP = if ($effectiveSettings.ContainsKey('IPAddress')) { $effectiveSettings['IPAddress'] } else { $null }
$isDHCP = [string]::IsNullOrWhiteSpace($effectiveIP) -or $effectiveIP -eq "DHCP"

# Workgroup is used when JoinDomain is explicitly "WORKGROUP" or absent entirely (no domain join).
# $effectiveSettings already merges machine config over referenced sections (machine wins).
$joinDomain = if ($effectiveSettings.ContainsKey('JoinDomain')) { $effectiveSettings['JoinDomain'] } else { $null }
$isWorkgroup = [string]::IsNullOrWhiteSpace($joinDomain) -or $joinDomain -eq "WORKGROUP"

# Load as XML for manipulation
if ($isDHCP -or $isWorkgroup) {
    Write-Host "`nPost-processing unattend.xml..." -ForegroundColor Cyan
    
    [xml]$xmlDoc = $unattendContent
    $nsmgr = New-Object System.Xml.XmlNamespaceManager($xmlDoc.NameTable)
    $nsmgr.AddNamespace("u", "urn:schemas-microsoft-com:unattend")
    
    # Handle DHCP configuration
    if ($isDHCP) {
        Write-Host "  Configuring for DHCP..." -ForegroundColor Yellow
        
        # Find the Microsoft-Windows-TCPIP component in specialize pass
        $tcpipComponent = $xmlDoc.SelectSingleNode("//u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-TCPIP']", $nsmgr)
        
        if ($tcpipComponent) {
            # Remove the static IP configuration - remove the entire Interfaces node
            $interfaces = $tcpipComponent.SelectSingleNode("u:Interfaces", $nsmgr)
            if ($interfaces) {
                $tcpipComponent.RemoveChild($interfaces) | Out-Null
                Write-Host "    Removed static IP configuration" -ForegroundColor Gray
            }
        }
        
        # Find and remove the DNS client component
        $dnsComponent = $xmlDoc.SelectSingleNode("//u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-DNS-Client']", $nsmgr)
        if ($dnsComponent) {
            $dnsComponent.ParentNode.RemoveChild($dnsComponent) | Out-Null
            Write-Host "    Removed static DNS configuration" -ForegroundColor Gray
        }
    }
    
    # Handle workgroup configuration
    if ($isWorkgroup) {
        Write-Host "  Configuring for workgroup (no domain join)..." -ForegroundColor Yellow
        
        # Find and remove the Microsoft-Windows-UnattendedJoin component
        $joinComponent = $xmlDoc.SelectSingleNode("//u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-UnattendedJoin']", $nsmgr)
        if ($joinComponent) {
            $joinComponent.ParentNode.RemoveChild($joinComponent) | Out-Null
            Write-Host "    Removed domain join configuration" -ForegroundColor Gray
        }
    }
    
    # Save modified XML
    $unattendContent = $xmlDoc.OuterXml
}

# Save the modified unattend.xml
$unattendContent | Set-Content -Path $outputPath -Encoding UTF8

Write-Host "`nUnattend.xml created successfully at $outputPath" -ForegroundColor Green
Write-Host "`nApplied settings:" -ForegroundColor Cyan
Write-Host "  MAC Address: $MACAddress"

# Display machine config settings
Write-Host "`n  Machine Configuration:" -ForegroundColor Yellow
foreach ($property in $machineConfig.PSObject.Properties) {
    if ($property.Name -eq 'Sections') {
        continue
    }
    
    # Mask password in display output
    $displayValue = if ($property.Name -match 'Password') {
        $visibleChars = [Math]::Min(3, $property.Value.Length)
        $property.Value.Substring(0, $visibleChars) + ('*' * [Math]::Max(0, $property.Value.Length - $visibleChars))
    } else {
        $property.Value
    }
    
    Write-Host "    $($property.Name): $displayValue"
}

# Display settings from all sections dynamically
foreach ($section in $sections.GetEnumerator()) {
    Write-Host "`n  $($section.Key) Settings:" -ForegroundColor Yellow
    foreach ($property in $section.Value.PSObject.Properties) {
        # Mask password fields
        $displayValue = if ($property.Name -match 'Password') {
            $visibleChars = [Math]::Min(3, $property.Value.Length)
            $property.Value.Substring(0, $visibleChars) + ('*' * [Math]::Max(0, $property.Value.Length - $visibleChars))
        } else {
            $property.Value
        }
        Write-Host "    $($property.Name): $displayValue"
    }
}

# Display all loaded sections
Write-Host "`nLoaded sections:" -ForegroundColor Cyan
foreach ($section in $sections.GetEnumerator()) {
    # Create a copy of the section data to mask sensitive info
    $sectionData = $section.Value | ConvertTo-Json -Compress | ConvertFrom-Json
    
    # Mask password fields if they exist
    if ($sectionData.Password) {
        $visibleChars = [Math]::Min(3, $sectionData.Password.Length)
        $sectionData.Password = $sectionData.Password.Substring(0, $visibleChars) + ('*' * [Math]::Max(0, $sectionData.Password.Length - $visibleChars))
    }
    
    Write-Host "  $($section.Key): $($sectionData | ConvertTo-Json -Compress)"
}
