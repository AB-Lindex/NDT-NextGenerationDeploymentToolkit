function ConvertTo-NDTJson {
    # Private helper (not exported). Windows PowerShell 5.1 ConvertTo-Json pads nested
    # values with huge indentation, double spaces after ':' and \u0027/\u003c/\u003e/\u0026
    # escapes; re-emit with 2-space indent and those characters unescaped.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        $InputObject,
        [int]$Depth = 10
    )
    process {
        $json = ConvertTo-Json -InputObject $InputObject -Depth $Depth
        if ($PSVersionTable.PSVersion.Major -ge 7) { return $json }

        $sb       = New-Object System.Text.StringBuilder
        $indent   = 0
        $inString = $false
        $n        = $json.Length
        for ($i = 0; $i -lt $n; $i++) {
            $c = $json[$i]
            if ($inString) {
                if ($c -eq '\') {
                    if ($i + 5 -lt $n -and $json[$i + 1] -eq 'u' -and $json.Substring($i + 2, 4) -match '^(0027|003[cCeE]|0026)$') {
                        [void]$sb.Append([char][Convert]::ToInt32($json.Substring($i + 2, 4), 16))
                        $i += 5
                    } else {
                        [void]$sb.Append($c).Append($json[$i + 1])
                        $i++
                    }
                } else {
                    [void]$sb.Append($c)
                    if ($c -eq '"') { $inString = $false }
                }
                continue
            }
            switch ($c) {
                '"' { $inString = $true; [void]$sb.Append($c) }
                { $_ -eq '{' -or $_ -eq '[' } {
                    $j = $i + 1
                    while ($j -lt $n -and [char]::IsWhiteSpace($json[$j])) { $j++ }
                    $close = if ($c -eq '{') { '}' } else { ']' }
                    if ($j -lt $n -and $json[$j] -eq $close) {
                        [void]$sb.Append($c).Append($close)   # empty object/array stays on one line
                        $i = $j
                    } else {
                        $indent++
                        [void]$sb.Append($c).Append("`r`n").Append(' ' * (2 * $indent))
                    }
                }
                { $_ -eq '}' -or $_ -eq ']' } {
                    $indent--
                    [void]$sb.Append("`r`n").Append(' ' * (2 * $indent)).Append($c)
                }
                ',' { [void]$sb.Append(",`r`n").Append(' ' * (2 * $indent)) }
                ':' { [void]$sb.Append(': ') }
                default { if (-not [char]::IsWhiteSpace($c)) { [void]$sb.Append($c) } }
            }
        }
        $sb.ToString()
    }
}

function Remove-NDTBootstrapArtefact {
    # Private helper (not exported). Publish-NDT.ps1 is developer-only tooling and must not
    # live on a deployment share. install\NDT is KEPT: the deploy scripts import the module
    # from there. install\NDTMonitor is KEPT too (Install-NDTMonitor deploys its site content).
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [string]$LocalPath
    )

    $artefact = Join-Path $LocalPath 'install\Publish-NDT.ps1'
    if (Test-Path $artefact) {
        if ($PSCmdlet.ShouldProcess($artefact, 'Remove developer-only artefact from share')) {
            Remove-Item -Path $artefact -Force -ErrorAction SilentlyContinue
            Write-Verbose "  Removed developer-only artefact: $artefact"
        }
    }
}

function Get-NDTAdkRoot {
    # Private helper (not exported). The '...\Assessment and Deployment Kit' folder from KitsRoot10,
    # else the default install path (which may not exist).
    foreach ($rk in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots',
                    'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots') {
        $kitsRoot = (Get-ItemProperty -Path $rk -Name 'KitsRoot10' -ErrorAction SilentlyContinue).KitsRoot10
        if ($kitsRoot) {
            $adkRoot = Join-Path $kitsRoot 'Assessment and Deployment Kit'
            if (Test-Path -LiteralPath $adkRoot) { return $adkRoot }
        }
    }
    'C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit'
}

function Install-NDTAdkFromShare {
    # Private helper (not exported). Installs the New-NDTPEImage prerequisites (Windows ADK Deployment
    # Tools + WinPE add-on) with <LocalPath>\Applications\ADK\install.ps1, unless copype.cmd and the
    # amd64 WinPE files are already present. Never throws; returns $true when the ADK is ready.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)]
        [string]$LocalPath
    )

    $winPERoot = Join-Path (Get-NDTAdkRoot) 'Windows Preinstallation Environment'
    if ((Test-Path -LiteralPath (Join-Path $winPERoot 'copype.cmd')) -and (Test-Path -LiteralPath (Join-Path $winPERoot 'amd64'))) {
        Write-Host '  [OK] Windows ADK + WinPE add-on already installed - skipping.' -ForegroundColor Gray
        return $true
    }

    $adkScript = Join-Path $LocalPath 'Applications\ADK\install.ps1'
    if (-not (Test-Path -LiteralPath $adkScript)) {
        Write-Warning "ADK installer script not found: $adkScript"
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess($adkScript, 'Install Windows ADK + WinPE add-on')) { return $false }

    Write-Host 'Installing Windows ADK + WinPE add-on (downloaded from Microsoft, takes several minutes)...' -ForegroundColor Cyan
    # Separate Windows PowerShell 5.1 process: the script sets StrictMode/ErrorActionPreference and
    # throws on failure, which then surfaces as a non-zero exit code. Out-Host keeps its output out of
    # the return value.
    $ps5 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    & $ps5 -NoProfile -ExecutionPolicy Bypass -File $adkScript | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Windows ADK installation failed (exit code $LASTEXITCODE). Installer logs: C:\temp\ADK-logs. Retry with New-NDTPEImage -IncludeADK."
        return $false
    }
    $true
}

function Test-NDTWdsReady {
    # Private helper (not exported). $true when the WDS role is installed (WDSServer service) and
    # initialised (wdsutil /get-server exits 0). The WdsInstallState registry value from older guides
    # is not present on all Windows Server versions.
    [OutputType([bool])]
    param ()
    if (-not (Get-Service -Name 'WDSServer' -ErrorAction SilentlyContinue)) { return $false }
    $wdsutil = Join-Path $env:WINDIR 'System32\wdsutil.exe'
    if (-not (Test-Path -LiteralPath $wdsutil)) { return $false }
    & $wdsutil /get-server /show:config 2>&1 | Out-Null
    $LASTEXITCODE -eq 0
}

function Install-NDTWdsFromShare {
    # Private helper (not exported). Installs and initialises WDS with <LocalPath>\Applications\WDS\install.ps1
    # unless WDS is already initialised. Never throws; returns $true when WDS is ready.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)]
        [string]$LocalPath
    )

    if (Test-NDTWdsReady) {
        Write-Host '  [OK] WDS already installed and initialised - skipping.' -ForegroundColor Gray
        return $true
    }

    $wdsScript = Join-Path $LocalPath 'Applications\WDS\install.ps1'
    if (-not (Test-Path -LiteralPath $wdsScript)) {
        Write-Warning "WDS installer script not found: $wdsScript"
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess($wdsScript, 'Install and initialise WDS (RemoteInstall: C:\RemoteInstall)')) { return $false }

    Write-Host 'Installing and initialising WDS...' -ForegroundColor Cyan
    # The script does not stop on wdsutil errors, so the result is judged by Test-NDTWdsReady afterwards.
    $ps5 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    & $ps5 -NoProfile -ExecutionPolicy Bypass -File $wdsScript | Out-Host
    if (-not (Test-NDTWdsReady)) {
        Write-Warning 'WDS installation failed: WDS is not initialised (wdsutil /get-server failed). Check the output above. Retry with New-NDTPEImage -IncludeWDS.'
        return $false
    }
    Write-Host '  [OK] WDS installed and initialised' -ForegroundColor Green
    $true
}

function Test-NDTModuleImport {
    # Private helper (not exported). Imports the module manifest in fresh Windows PowerShell 5.1
    # and PowerShell 7 processes (WinPE and first boot run 5.1, the step engine runs 7) and throws
    # if either fails, so a broken module is caught before it replaces the one on the share.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "Module manifest not found in the downloaded repository: $ManifestPath"
    }

    $hosts = [ordered]@{}
    $ps5 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $ps5) { $hosts['Windows PowerShell 5.1'] = $ps5 }

    $pwsh = $null
    if ($PSVersionTable.PSVersion.Major -ge 7) { $pwsh = (Get-Process -Id $PID).Path }
    else {
        $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
        if ($cmd) { $pwsh = $cmd.Source }
        elseif (Test-Path (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe')) { $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe' }
    }
    if ($pwsh) { $hosts['PowerShell 7'] = $pwsh }
    else { Write-Warning 'PowerShell 7 was not found - the new module was not import-tested under PowerShell 7.' }

    $quoted = $ManifestPath -replace "'", "''"
    $probe  = "`$ErrorActionPreference = 'Stop'; Import-Module '$quoted' -Force; Get-Command Get-NDTMachine | Out-Null"
    foreach ($h in $hosts.GetEnumerator()) {
        $out = & $h.Value -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $probe 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "The new NDT module failed to import under $($h.Key); nothing on the share was changed.`n$(($out | Out-String).Trim())"
        }
        Write-Verbose "  Module import OK under $($h.Key)."
    }
}

function Get-NDTRepoVersion {
    # Private helper (not exported). Resolves the "repo version" = the latest commit on
    # the branch referenced by the archive ZIP URL. The project commits a timestamp as the
    # commit message (yy-MM-dd HH:mm:ss), so the commit subject is a readable, monotonically
    # increasing version string. Returns Version (commit subject), Commit (short SHA) and
    # Date (committer date); returns $null if it cannot be resolved (e.g. offline).
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$RepoZipUrl
    )

    # Parse owner/repo/branch from a GitHub archive URL:
    #   https://github.com/<owner>/<repo>/archive/refs/heads/<branch>.zip
    if ($RepoZipUrl -notmatch 'github\.com/([^/]+)/([^/]+)/archive/refs/heads/([^/.]+)\.zip') {
        Write-Verbose "  Could not parse owner/repo/branch from '$RepoZipUrl' - repo version unavailable."
        return $null
    }
    $owner  = $Matches[1]
    $repo   = $Matches[2]
    $branch = $Matches[3]

    $apiUrl = "https://api.github.com/repos/$owner/$repo/commits/$branch"
    try {
        $commit = Invoke-RestMethod -Uri $apiUrl -Headers @{ 'User-Agent' = 'NDT' } -TimeoutSec 15 -ErrorAction Stop
    } catch {
        Write-Verbose "  Could not query GitHub for repo version: $_"
        return $null
    }

    [PSCustomObject]@{
        Version = ($commit.commit.message -split "`n")[0].Trim()
        Commit  = $commit.sha.Substring(0, 7)
        Date    = $commit.commit.committer.date
    }
}

function Install-NDT {
    <#
    .SYNOPSIS
        Installs and configures an NDT deployment share.

    .DESCRIPTION
        Bootstraps an NDT deployment share by downloading the repository ZIP from GitHub,
        extracting it directly into the target LocalPath (preserving the full folder
        structure), stamping the Deploy section of Control\CustomSettings.json with the
        supplied parameters, creating the Windows SMB share, and granting the deploy
        account the required permissions.

    .PARAMETER LocalPath
        Local filesystem path where the deployment share will be created.
        Default: C:\Deploy2026

    .PARAMETER ShareName
        Name of the Windows SMB share to create.
        Default: Deploy2026

    .PARAMETER ShareUNC
        Full UNC path used to access the deployment share (stored in CustomSettings.json).
        Default: \\<current hostname FQDN>\Deploy2026

    .PARAMETER DeployUsername
        Domain account used by clients to connect to the deployment share.
        Mandatory  -  you will be prompted if not supplied.

    .PARAMETER DeployPassword
        Password for the deploy account as a SecureString. Stored in CustomSettings.json.
        Mandatory  -  you will be prompted if not supplied.

    .PARAMETER RepoZipUrl
        URL of the GitHub repository archive ZIP to download seed control files from.
        Default: https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/main.zip

    .PARAMETER SelfSigned
        Passed to Install-NDTMonitor: create a self-signed certificate for the monitor
        when no certificate is found (see Get-Help Install-NDTMonitor -Parameter SelfSigned).

    .PARAMETER IncludeADK
        Also install the New-NDTPEImage prerequisites - Windows ADK (Deployment Tools) and
        the WinPE add-on - with Applications\ADK\install.ps1 from the new share. Skipped when
        they are already installed. Needs internet access (the installers come from Microsoft).
        A failure is reported as a warning; the share is still usable.

    .PARAMETER IncludeWDS
        Also install and initialise Windows Deployment Services with Applications\WDS\install.ps1
        from the new share (RemoteInstall at C:\RemoteInstall, answers all clients, no PXE prompt,
        DHCP coexistence when DHCP runs on this server, Hyper-V friendly TFTP). Skipped when WDS is
        already initialised. A failure is reported as a warning; the share is still usable.

    .EXAMPLE
        Install-NDT

    .EXAMPLE
        Install-NDT -DeployUsername 'Corp\Deploy2026' -SelfSigned -IncludeADK -IncludeWDS
    .EXAMPLE
        Install-NDT -LocalPath D:\Deploy2026 -ShareName Deploy2026 -DeployUsername "Corp\Deploy2026"

    .EXAMPLE
        Install-NDT -RepoZipUrl 'https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/dev.zip'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [string]$ShareName = 'Deploy2026',
        [Parameter()]
        [string]$ShareUNC = "\\$([System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName)\Deploy2026",
        [Parameter(Mandatory)]
        [string]$DeployUsername,
        [Parameter(Mandatory)]
        [SecureString]$DeployPassword,
        [Parameter()]
        [string]$RepoZipUrl = 'https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/main.zip',
        [Parameter()]
        [int]$MonitorPort = 443,
        [Parameter()]
        [string]$CertificatePath,
        [Parameter()]
        [string]$Thumbprint,
        [Parameter()]
        [SecureString]$CertificatePassword,
        [Parameter()]
        [switch]$SelfSigned,
        [Parameter()]
        [switch]$IncludeADK,
        [Parameter()]
        [switch]$IncludeWDS,
        [Parameter()]
        [switch]$SkipMonitor
    )
    #region -- Download and extract repository ZIP into LocalPath ----------------
    $tempZip = Join-Path $env:TEMP 'ndt-repo.zip'
    $tempDir = Join-Path $env:TEMP 'ndt-repo'

    try {
        Write-Verbose "Downloading NDT repository ZIP from '$RepoZipUrl'..."
        if ($PSCmdlet.ShouldProcess($RepoZipUrl, 'Download repository ZIP')) {
            # Per-session TEMP folders (e.g. ...\Temp\4) can be missing; Invoke-WebRequest will not create them.
            if (-not (Test-Path -LiteralPath $env:TEMP)) { $null = New-Item -Path $env:TEMP -ItemType Directory -Force }
            Invoke-WebRequest -Uri $RepoZipUrl -OutFile $tempZip -UseBasicParsing
            Write-Verbose "  Downloaded: $tempZip"
        }

        if ($PSCmdlet.ShouldProcess($tempDir, 'Extract repository ZIP')) {
            if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force }
            Expand-Archive -Path $tempZip -DestinationPath $tempDir -Force
            Write-Verbose "  Extracted to: $tempDir"
        }

        # GitHub archive ZIPs always extract into a single top-level folder
        # (e.g. NDT-NextGenerationDeploymentToolkit-main). Find it.
        $repoRoot = Get-ChildItem -Path $tempDir -Directory | Select-Object -First 1 -ExpandProperty FullName
        if (-not $repoRoot) { throw 'Could not locate repository root in the downloaded ZIP.' }
        Write-Verbose "  Repository root: $repoRoot"

        # The deploy scripts import install\NDT from the share, so prove the module loads
        # before anything is copied.
        Test-NDTModuleImport -ManifestPath (Join-Path $repoRoot 'install\NDT\ndt.psd1')

        # Resolve the repo version being installed (latest commit on the branch).
        $repoInfo   = Get-NDTRepoVersion -RepoZipUrl $RepoZipUrl
        $newVersion = if ($repoInfo) { $repoInfo.Version } else { 'unknown' }
        $newCommit  = if ($repoInfo) { $repoInfo.Commit }  else { $null }

        if ($PSCmdlet.ShouldProcess($LocalPath, 'Copy repository content to LocalPath')) {
            if (-not (Test-Path $LocalPath)) { New-Item -ItemType Directory -Path $LocalPath -Force | Out-Null }
            Copy-Item -Path (Join-Path $repoRoot '*') -Destination $LocalPath -Recurse -Force
            Write-Verbose "  Repository content copied to: $LocalPath"

            # Remove files/folders that belong only in the source repository and
            # must not exist on a live deployment share.
            $repoOnlyItems = @('.github', '.vscode', '.gitignore', 'README.md')
            foreach ($item in $repoOnlyItems) {
                $itemPath = Join-Path $LocalPath $item
                if (Test-Path $itemPath) {
                    Remove-Item -Path $itemPath -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Verbose "  Removed repo-only item: $item"
                }
            }

            # Remove all .gitkeep placeholder files used to preserve empty folders in git
            Get-ChildItem -Path $LocalPath -Filter '.gitkeep' -Recurse -Force -ErrorAction SilentlyContinue |
                ForEach-Object {
                    Remove-Item -Path $_.FullName -Force -ErrorAction SilentlyContinue
                    Write-Verbose "  Removed .gitkeep: $($_.FullName)"
                }

            # Ensure mandatory share folders exist (git does not track empty directories)
            $mandatoryFolders = @('Operating Systems', 'Reference', 'Scratch')
            foreach ($folder in $mandatoryFolders) {
                $folderPath = Join-Path $LocalPath $folder
                if (-not (Test-Path $folderPath)) {
                    New-Item -ItemType Directory -Path $folderPath -Force | Out-Null
                    Write-Verbose "  Created mandatory folder: $folder"
                }
            }

            # Stamp version.json at the share root with the installed version.
            $versionFile = Join-Path $LocalPath 'version.json'
            $versionData = [ordered]@{
                Version = $newVersion
                Commit  = $newCommit
                Updated = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
                Source  = $RepoZipUrl
            }
            $versionData | ConvertTo-Json | Set-Content -Path $versionFile -Encoding UTF8
            Write-Verbose "  version.json stamped: $newVersion"
        }
    } finally {
        if (Test-Path $tempZip) { Remove-Item $tempZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    #endregion

    #region -- Stamp Deploy section of Sections.json with parameters -------------
    $controlDir   = Join-Path $LocalPath 'Control'
    $sectionsDest = Join-Path $controlDir 'Sections.json'

    if (-not (Test-Path $sectionsDest)) {
        Write-Warning "Sections.json not found at '$sectionsDest' - skipping stamp."
    } else {
        if ($PSCmdlet.ShouldProcess($sectionsDest, 'Stamp Deploy section')) {
            # Decode the SecureString to plain text only long enough to write the file.
            $bstr          = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($DeployPassword)
            $plainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

            $settings = Get-Content $sectionsDest -Raw | ConvertFrom-Json
            $settings.Deploy.Share    = $ShareUNC
            $settings.Deploy.Username = $DeployUsername
            $settings.Deploy.Password = $plainPassword

            # Derive the monitor URL from the share host so clients reach it the same
            # way they reach the share (e.g. \\ndt01\Deploy2026 -> https://ndt01:443).
            $shareHost = ($ShareUNC.TrimStart('\') -split '\\')[0]
            $monitorUrl = "https://${shareHost}:$MonitorPort"
            if ($settings.Deploy.PSObject.Properties.Name -contains 'MonitorUrl') {
                $settings.Deploy.MonitorUrl = $monitorUrl
            } else {
                $settings.Deploy | Add-Member -NotePropertyName MonitorUrl -NotePropertyValue $monitorUrl
            }

            $settings | ConvertTo-NDTJson -Depth 10 | Set-Content -Path $sectionsDest -Encoding UTF8
            Write-Verbose 'Deploy section stamped in Sections.json.'

            $plainPassword = $null
        }
    }
    #endregion

    #region -- SMB share ---------------------------------------------------------
    $existingShare = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue

    if ($existingShare) {
        Write-Verbose "SMB share '$ShareName' already exists - skipping creation."
    } else {
        if ($PSCmdlet.ShouldProcess($ShareName, "Create SMB share pointing to '$LocalPath'")) {
            New-SmbShare -Name $ShareName -Path $LocalPath -Description 'NDT Deployment Share' | Out-Null
            Write-Verbose "Created SMB share '$ShareName' -> '$LocalPath'."
        }
    }
    #endregion

    #region -- Share permissions -------------------------------------------------
    # Grant the deploy account Full Access on the share.
    $existingAccess = Get-SmbShareAccess -Name $ShareName -ErrorAction SilentlyContinue |
        Where-Object { $_.AccountName -eq $DeployUsername }

    if (-not $existingAccess) {
        if ($PSCmdlet.ShouldProcess($DeployUsername, "Grant Full access to share '$ShareName'")) {
            Grant-SmbShareAccess -Name $ShareName -AccountName $DeployUsername `
                -AccessRight Full -Force | Out-Null
            Write-Verbose "Granted Full access on '$ShareName' to '$DeployUsername'."
        }
    } else {
        Write-Verbose "Access for '$DeployUsername' on '$ShareName' already configured."
    }

    # Revoke the built-in Everyone read access that New-SmbShare adds by default.
    $everyoneAccess = Get-SmbShareAccess -Name $ShareName -ErrorAction SilentlyContinue |
        Where-Object { $_.AccountName -eq 'Everyone' }

    if ($everyoneAccess) {
        if ($PSCmdlet.ShouldProcess('Everyone', "Revoke access from share '$ShareName'")) {
            Revoke-SmbShareAccess -Name $ShareName -AccountName 'Everyone' -Force | Out-Null
            Write-Verbose "Revoked Everyone access from '$ShareName'."
        }
    }
    #endregion

    #region -- NTFS permissions --------------------------------------------------
    # The share permission alone is not enough: the deploy account needs NTFS Read everywhere, and Modify
    # (incl. delete) where deployments write: 'Operating Systems' and 'Reference' (capture, move/replace a
    # WIM) and 'Logs\progress'. Without this, access depends on who happened to create each folder
    # (CREATOR OWNER inheritance). (OI)(CI) inherits to subfolders; /T also updates existing children,
    # /C continues past files it cannot change.
    $progressFolder = Join-Path $LocalPath 'Logs\progress'
    if (-not (Test-Path -LiteralPath $progressFolder)) {
        New-Item -ItemType Directory -Path $progressFolder -Force | Out-Null
    }
    $ntfsGrants = @(
        @{ Path = $LocalPath;                                  Right = 'RX'; Name = 'Read' }
        @{ Path = (Join-Path $LocalPath 'Operating Systems');  Right = 'M';  Name = 'Modify' }
        @{ Path = (Join-Path $LocalPath 'Reference');          Right = 'M';  Name = 'Modify' }
        @{ Path = $progressFolder;                             Right = 'M';  Name = 'Modify' }
    )
    foreach ($grant in $ntfsGrants) {
        if (-not (Test-Path -LiteralPath $grant.Path)) { continue }
        if ($PSCmdlet.ShouldProcess($grant.Path, "Grant $($grant.Name) (NTFS) to '$DeployUsername'")) {
            $null = & icacls.exe $grant.Path /grant "${DeployUsername}:(OI)(CI)$($grant.Right)" /T /C 2>&1
            if ($LASTEXITCODE -eq 0) {
                Write-Verbose "Granted $($grant.Name) on '$($grant.Path)' (and subfolders) to '$DeployUsername'."
            } else {
                Write-Warning "icacls could not grant $($grant.Name) on '$($grant.Path)' to '$DeployUsername' (exit code $LASTEXITCODE). Set it manually."
            }
        }
    }
    #endregion

    #region -- NDT Monitor (IIS progress web service) ----------------------------
    if ($SkipMonitor) {
        Write-Verbose 'NDT Monitor installation skipped (-SkipMonitor).'
    } else {
        $monitorParams = @{ LocalPath = $LocalPath; Port = $MonitorPort }
        if ($PSBoundParameters.ContainsKey('CertificatePath'))   { $monitorParams['CertificatePath']   = $CertificatePath }
        if ($PSBoundParameters.ContainsKey('Thumbprint'))        { $monitorParams['Thumbprint']        = $Thumbprint }
        if ($PSBoundParameters.ContainsKey('CertificatePassword')) { $monitorParams['CertificatePassword'] = $CertificatePassword }
        if ($SelfSigned)                                         { $monitorParams['SelfSigned']          = $true }
        try {
            Install-NDTMonitor @monitorParams
        } catch {
            Write-Warning "NDT Monitor installation failed: $_"
            Write-Warning 'The deployment share is still usable. Re-run Install-NDTMonitor to retry.'
        }
    }
    #endregion

    #region -- Windows ADK + WinPE add-on (New-NDTPEImage prerequisites) ----------
    if ($IncludeADK) {
        Write-Host "`nEnsuring Windows ADK + WinPE add-on..." -ForegroundColor Cyan
        $null = Install-NDTAdkFromShare -LocalPath $LocalPath
    }
    #endregion

    #region -- WDS (PXE boot; New-NDTPEImage registers the boot image) -----------
    if ($IncludeWDS) {
        Write-Host "`nEnsuring WDS..." -ForegroundColor Cyan
        $null = Install-NDTWdsFromShare -LocalPath $LocalPath
    }
    #endregion

    #region -- Remove developer-only artefacts from the share ---------------------
    Remove-NDTBootstrapArtefact -LocalPath $LocalPath
    #endregion

    Write-Host "NDT deployment share installed successfully." -ForegroundColor Green
    Write-Host "  Local path : $LocalPath"
    Write-Host "  Version    : $newVersion"
    Write-Host "  Share      : \\$(hostname)\$ShareName"
    Write-Host "  UNC (ref)  : $ShareUNC"
    Write-Host "  Deploy user: $DeployUsername"
    Write-Host ""
    Write-Host "Edit Control\CustomSettings.json to match your environment before deploying." -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Next steps:" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1. Build the WinPE boot image (WIM and optionally ISO):" -ForegroundColor White
    Write-Host "       New-NDTPEImage" -ForegroundColor Gray
    Write-Host "     This requires the Windows ADK and WinPE Add-on (New-NDTPEImage -IncludeADK installs them)." -ForegroundColor Gray
    Write-Host "     The resulting Boot\boot2026.wim is registered automatically in WDS." -ForegroundColor Gray
    Write-Host "     Use -SkipISO if you only need a WDS-served WIM (no ISO file)." -ForegroundColor Gray
    Write-Host "     Use -SkipWDS if WDS is not yet configured on this server (-IncludeWDS sets it up)." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  2. Import operating system images (WIM files):" -ForegroundColor White
    Write-Host "       Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\<folder>\install.wim' -Index 1" -ForegroundColor Gray
    Write-Host "     Place WIM files under $LocalPath\Operating Systems\" -ForegroundColor Gray
    Write-Host "     Use Get-NDTOs to list registered entries and Set-NDTOs to update them." -ForegroundColor Gray
    Write-Host "     A captured reference image is moved into Operating Systems\ automatically." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  NOTE: Certain files are not included in the repository and must be added" -ForegroundColor Yellow
    Write-Host "        manually to the deployment share after installation. Examples:" -ForegroundColor Yellow
    Write-Host "          - Certificate files (.pfx, .cer) used by application installers" -ForegroundColor Yellow
    Write-Host "          - WIM files for operating systems and reference images" -ForegroundColor Yellow
    Write-Host "          - Licensed or third-party application installers" -ForegroundColor Yellow
    Write-Host "          - Site-specific content under Applications2026\" -ForegroundColor Yellow
}

function Update-NDT {
    <#
    .SYNOPSIS
        Upgrades an existing NDT deployment share to the latest code without
        touching its live configuration or data.

    .DESCRIPTION
        Refreshes the code of an already-installed NDT deployment share by
        downloading the repository ZIP from GitHub and copying it over the
        existing LocalPath, while PRESERVING everything that is site-specific:

          * Control\*.json  -  per-machine settings, sections, and the stamped
            Deploy credentials are never overwritten. New control files that a
            newer version introduces are added, but existing files are left as-is.
          * Operating Systems\, Reference\, Scratch\, Applications2026\, Logs\,
            Boot\boot2026.wim, and all *.wim / *.pfx / *.cer files are gitignored
            and therefore absent from the repo ZIP, so they are preserved
            automatically.

        Unlike Install-NDT, this command does NOT re-stamp credentials, create
        the SMB share, or change share permissions  -  those already exist. It is
        the safe, repeatable way to roll out new script/module versions to a
        server that is already in production.

        A timestamped backup of Control\ and install\ is taken before any change
        (skip with -NoBackup).

    .PARAMETER LocalPath
        Root of the existing NDT deployment share to upgrade.
        Default: C:\Deploy2026

    .PARAMETER RepoZipUrl
        URL of the GitHub repository archive ZIP to upgrade from.
        Default: https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/main.zip

    .PARAMETER BackupPath
        Folder to write the pre-upgrade backup to.
        Default: <LocalPath>\Backup\ndt-upgrade-<timestamp>

    .PARAMETER NoBackup
        Skip the pre-upgrade backup of Control\ and install\.

    .PARAMETER UpdateMonitor
        Also re-deploy the NDT Monitor site code (runs Install-NDTMonitor). The
        monitor's PFX certificate and log data are preserved. The monitor is
        HTTPS-only: if no certificate can be resolved the refresh aborts and the
        running IIS site is left unchanged (never downgraded to HTTP). Omit if you
        do not want to touch the running IIS site.

    .PARAMETER Thumbprint
        Passed to Install-NDTMonitor to select the HTTPS certificate by thumbprint
        (LocalMachine\My first, then a matching PFX) instead of the host FQDN.
        Only used together with -UpdateMonitor.

    .PARAMETER Preserve
        Additional top-level folder names to protect from being overwritten
        (e.g. 'Applications' if you keep site-customised installers there).
        Control is always preserved.

    .PARAMETER Force
        Re-apply the update even when the share is already on the latest commit
        (by default Update-NDT does nothing in that case).

    .EXAMPLE
        Update-NDT

    .EXAMPLE
        Update-NDT -Force

    .EXAMPLE
        Update-NDT -WhatIf

    .EXAMPLE
        Update-NDT -LocalPath D:\Deploy2026 -UpdateMonitor -Verbose

    .EXAMPLE
        Update-NDT -Preserve 'Applications' -RepoZipUrl 'https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/dev.zip'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [string]$RepoZipUrl = 'https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit/archive/refs/heads/main.zip',
        [Parameter()]
        [string]$BackupPath,
        [Parameter()]
        [switch]$NoBackup,
        [Parameter()]
        [switch]$UpdateMonitor,
        [Parameter()]
        [string]$Thumbprint,
        [Parameter()]
        [string[]]$Preserve,
        [Parameter()]
        [switch]$Force
    )

    #region -- Pre-flight: must be an existing NDT install -----------------------
    $controlDir   = Join-Path $LocalPath 'Control'
    $sectionsDest = Join-Path $controlDir 'Sections.json'
    if (-not (Test-Path $sectionsDest)) {
        throw "No existing NDT installation found at '$LocalPath' (Control\Sections.json is missing). Use Install-NDT for a fresh install."
    }

    # Top-level items that must never be overwritten. Control holds customised
    # JSON (per-machine settings, sections, and the stamped Deploy credentials).
    # Everything else that is site-specific is gitignored and thus not present in
    # the repo ZIP, so it is preserved automatically.
    $preserveItems = @('Control') + ($Preserve | Where-Object { $_ })
    #endregion

    #region -- Read current version (version.json in share root) -----------------
    # version.json records the repo ModuleVersion this share was last updated to.
    $versionFile    = Join-Path $LocalPath 'version.json'
    $currentVersion = 'unknown'
    $currentCommit  = $null
    if (Test-Path $versionFile) {
        try {
            $vj = Get-Content $versionFile -Raw | ConvertFrom-Json
            if ($vj.Version) { $currentVersion = $vj.Version }
            if ($vj.Commit)  { $currentCommit  = $vj.Commit }
        } catch {
            Write-Verbose "  Could not read existing version.json: $_"
        }
    }

    # Resolve the incoming repo version (latest commit on the branch; the project
    # commits a timestamp as the commit message, so it is readable and increasing).
    $repoInfo   = Get-NDTRepoVersion -RepoZipUrl $RepoZipUrl
    $newVersion = if ($repoInfo) { $repoInfo.Version } else { 'unknown' }
    $newCommit  = if ($repoInfo) { $repoInfo.Commit }  else { $null }

    # Already on the latest commit: nothing to do unless -Force. If either side is
    # unknown (offline, no version.json) we cannot prove it, so the update proceeds.
    if (-not $Force -and $newCommit -and $currentCommit -and $newCommit -eq $currentCommit) {
        Write-Host "NDT is already up to date (version $currentVersion, commit $currentCommit). Use -Force to re-apply anyway." -ForegroundColor Green
        return
    }
    #endregion

    #region -- Backup ------------------------------------------------------------
    if (-not $NoBackup) {
        if (-not $BackupPath) {
            $stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
            $BackupPath = Join-Path $LocalPath "Backup\ndt-upgrade-$stamp"
        }
        if ($PSCmdlet.ShouldProcess($BackupPath, 'Back up Control and install before upgrade')) {
            New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null
            Copy-Item -Path $controlDir -Destination (Join-Path $BackupPath 'Control') -Recurse -Force
            $installDir = Join-Path $LocalPath 'install'
            if (Test-Path $installDir) {
                Copy-Item -Path $installDir -Destination (Join-Path $BackupPath 'install') -Recurse -Force
            }
            Write-Host "Backup created: $BackupPath" -ForegroundColor Green
        }
    }
    #endregion

    #region -- Download and extract repository ZIP -------------------------------
    $tempZip = Join-Path $env:TEMP 'ndt-repo-update.zip'
    $tempDir = Join-Path $env:TEMP 'ndt-repo-update'

    try {
        Write-Verbose "Downloading NDT repository ZIP from '$RepoZipUrl'..."
        if ($PSCmdlet.ShouldProcess($RepoZipUrl, 'Download repository ZIP')) {
            # Per-session TEMP folders (e.g. ...\Temp\4) can be missing; Invoke-WebRequest will not create them.
            if (-not (Test-Path -LiteralPath $env:TEMP)) { $null = New-Item -Path $env:TEMP -ItemType Directory -Force }
            Invoke-WebRequest -Uri $RepoZipUrl -OutFile $tempZip -UseBasicParsing
            Write-Verbose "  Downloaded: $tempZip"
        }

        if ($PSCmdlet.ShouldProcess($tempDir, 'Extract repository ZIP')) {
            if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force }
            Expand-Archive -Path $tempZip -DestinationPath $tempDir -Force
            Write-Verbose "  Extracted to: $tempDir"
        }

        # GitHub archive ZIPs always extract into a single top-level folder.
        $repoRoot = Get-ChildItem -Path $tempDir -Directory | Select-Object -First 1 -ExpandProperty FullName
        if (-not $repoRoot) { throw 'Could not locate repository root in the downloaded ZIP.' }
        Write-Verbose "  Repository root: $repoRoot"

        # The deploy scripts import install\NDT from the share, so prove the new module loads
        # before any share file is touched.
        Test-NDTModuleImport -ManifestPath (Join-Path $repoRoot 'install\NDT\ndt.psd1')

        Write-Host "NDT version: $currentVersion -> $newVersion" -ForegroundColor Cyan

        if ($PSCmdlet.ShouldProcess($LocalPath, 'Apply upgrade (refresh code, preserve config)')) {
            # Artefacts that belong only in the source repo and must not land on a
            # live deployment share.
            $repoOnlyItems = @('.github', '.vscode', '.gitignore', 'README.md')

            foreach ($item in (Get-ChildItem -Path $repoRoot -Force)) {
                if ($repoOnlyItems -contains $item.Name) { continue }

                if ($item.Name -eq 'install') {
                    # install\NDT is swapped atomically below and Publish-NDT.ps1 is developer-only.
                    $installDest = Join-Path $LocalPath 'install'
                    if (-not (Test-Path $installDest)) { New-Item -ItemType Directory -Path $installDest -Force | Out-Null }
                    foreach ($child in (Get-ChildItem -Path $item.FullName -Force | Where-Object { $_.Name -notin 'NDT', 'Publish-NDT.ps1' })) {
                        Copy-Item -Path $child.FullName -Destination $installDest -Recurse -Force
                    }
                    Write-Verbose '  Updated: install (except NDT)'
                    continue
                }

                if ($preserveItems -contains $item.Name) {
                    # Preserve existing config. For a preserved folder, still copy in
                    # any NEW files a newer version introduced (add-only), but never
                    # overwrite files that already exist on the live share.
                    if ($item.PSIsContainer) {
                        $destSub = Join-Path $LocalPath $item.Name
                        foreach ($child in (Get-ChildItem -Path $item.FullName -Recurse -File -Force)) {
                            $rel       = $child.FullName.Substring($item.FullName.Length).TrimStart('\')
                            $destChild = Join-Path $destSub $rel
                            if (-not (Test-Path $destChild)) {
                                $destChildDir = Split-Path $destChild -Parent
                                if (-not (Test-Path $destChildDir)) {
                                    New-Item -ItemType Directory -Path $destChildDir -Force | Out-Null
                                }
                                Copy-Item -Path $child.FullName -Destination $destChild -Force
                                Write-Host "  [NEW] $($item.Name)\$rel (added; existing config preserved)" -ForegroundColor Green
                            }
                        }
                    }
                    Write-Verbose "  Preserved: $($item.Name)"
                    continue
                }

                # Code item: overwrite in place.
                Copy-Item -Path $item.FullName -Destination $LocalPath -Recurse -Force
                Write-Verbose "  Updated: $($item.Name)"
            }

            # Swap the module folder through a temp name so a deployment that imports it
            # never sees a half-copied module and files removed from the module do not linger.
            $moduleSrc   = Join-Path $repoRoot 'install\NDT'
            $moduleDest  = Join-Path $LocalPath 'install\NDT'
            $moduleNew   = "$moduleDest.new"
            $moduleOld   = "$moduleDest.old"
            foreach ($leftover in $moduleNew, $moduleOld) {
                if (Test-Path $leftover) { Remove-Item $leftover -Recurse -Force }
            }
            Copy-Item -Path $moduleSrc -Destination $moduleNew -Recurse -Force
            if (Test-Path $moduleDest) { Rename-Item -Path $moduleDest -NewName (Split-Path $moduleOld -Leaf) }
            try {
                Rename-Item -Path $moduleNew -NewName (Split-Path $moduleDest -Leaf)
            } catch {
                if (Test-Path $moduleOld) { Rename-Item -Path $moduleOld -NewName (Split-Path $moduleDest -Leaf) }
                throw
            }
            if (Test-Path $moduleOld) { Remove-Item $moduleOld -Recurse -Force -ErrorAction SilentlyContinue }
            Write-Verbose '  Updated: install\NDT (module)'

            # Belt-and-braces: strip repo-only artefacts if any slipped in.
            foreach ($item in $repoOnlyItems) {
                $itemPath = Join-Path $LocalPath $item
                if (Test-Path $itemPath) {
                    Remove-Item -Path $itemPath -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Verbose "  Removed repo-only item: $item"
                }
            }

            # Remove .gitkeep placeholders that only exist to keep empty folders in git.
            Get-ChildItem -Path $LocalPath -Filter '.gitkeep' -Recurse -Force -ErrorAction SilentlyContinue |
                ForEach-Object {
                    Remove-Item -Path $_.FullName -Force -ErrorAction SilentlyContinue
                    Write-Verbose "  Removed .gitkeep: $($_.FullName)"
                }

            Write-Host 'Code refreshed (Control configuration preserved).' -ForegroundColor Green

            # Stamp version.json with the version we just applied.
            $versionData = [ordered]@{
                Version = $newVersion
                Commit  = $newCommit
                Updated = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
                Source  = $RepoZipUrl
            }
            $versionData | ConvertTo-Json | Set-Content -Path $versionFile -Encoding UTF8
            Write-Host "  version.json stamped: $newVersion" -ForegroundColor Green
        }
    } finally {
        if (Test-Path $tempZip) { Remove-Item $tempZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    #endregion

    #region -- Optionally refresh the NDT Monitor site code ----------------------
    if ($UpdateMonitor) {
        Write-Host "`nRefreshing NDT Monitor site code..." -ForegroundColor Cyan
        try {
            $monitorParams = @{ LocalPath = $LocalPath }
            if ($PSBoundParameters.ContainsKey('Thumbprint')) { $monitorParams['Thumbprint'] = $Thumbprint }
            Install-NDTMonitor @monitorParams
        } catch {
            # HTTPS-only: a missing certificate aborts the refresh - no HTTP fallback.
            Write-Warning "NDT Monitor refresh failed: $_"
            Write-Warning 'The running IIS site was left unchanged (never downgraded to HTTP). The upgraded share is still usable. Provide a certificate and re-run Install-NDTMonitor to retry.'
        }
    }
    #endregion

    #region -- Remove developer-only artefacts from the share ---------------------
    Remove-NDTBootstrapArtefact -LocalPath $LocalPath
    #endregion

    Write-Host "`nNDT upgrade complete." -ForegroundColor Green
    Write-Host "  Local path : $LocalPath"
    Write-Host "  Version    : $currentVersion -> $newVersion"
    if (-not $NoBackup) { Write-Host "  Backup     : $BackupPath" }
    Write-Host ''
    Write-Host 'Post-upgrade notes:' -ForegroundColor Cyan
    Write-Host '  * The deploy scripts import the module from the share (install\NDT, refreshed above).' -ForegroundColor White
    Write-Host '    Update the admin copy of the module from PSGallery as well:' -ForegroundColor White
    Write-Host '      Install-Module NDT -Force -Scope AllUsers' -ForegroundColor Gray
    Write-Host '  * If WinPE scripts changed, rebuild the boot image:' -ForegroundColor White
    Write-Host '      New-NDTPEImage' -ForegroundColor Gray
    if (-not $UpdateMonitor) {
        Write-Host '  * To push updated NDT Monitor code to IIS, re-run with -UpdateMonitor' -ForegroundColor White
        Write-Host '    (or run Install-NDTMonitor). The certificate and logs are preserved.' -ForegroundColor Gray
    }
}

function Install-NDTMonitor {
    <#
    .SYNOPSIS
        Installs the NDT deployment-progress web service in IIS (idempotent).

    .DESCRIPTION
        Provisions an IIS-hosted REST endpoint that receives deployment progress
        updates from each deploying machine (WinPE phase and the post-image step
        engine) - the NDT equivalent of the MDT monitoring web service.

        The function is fully idempotent and performs the following steps:
          1. Installs the required IIS roles/features (Web-Server, ASP.NET 4.x,
             ISAPI, management + scripting tools). Install-WindowsFeature skips
             anything already present.
          2. Creates the progress-log folder.
          3. Deploys the site content (web.config, App_Code\ProgressHandler.cs,
             Default.htm dashboard) from install\NDTMonitor into the site path,
             stamping the real log-folder path into web.config.
          4. Resolves the certificate (by -CertificatePath, -Thumbprint, or the
             host's FQDN) and imports it into LocalMachine\My when it comes from a
             PFX (idempotent by thumbprint). With -SelfSigned, a self-signed
             certificate is created when none is found.
          5. Creates / updates a dedicated application pool (.NET v4.0, Integrated).
          6. Removes the IIS Default Web Site, then creates / updates the monitor
             website with an HTTPS binding on the requested port.
          7. Grants the app-pool identity Modify rights on the log folder.
          8. Opens the inbound firewall port.
          9. Starts the app pool and website.

        A certificate is mandatory: the monitor is HTTPS-only. If no certificate
        for this host's FQDN can be resolved and -SelfSigned is not given, the
        function aborts (no HTTP fallback).

        Deploying machines skip the certificate check when they post progress, so a
        self-signed certificate works for reporting; only browsers will warn.

        Endpoints (served on https://<host>:<Port>):
          POST /progress          receive a progress update (JSON body)
          GET  /progress          all machine states as a JSON array
          GET  /progress?name=..  a single machine's latest state (by computer name)
          GET  /                  live HTML dashboard (Default.htm)

    .PARAMETER LocalPath
        Root of the NDT deployment share (source of the site content).
        Default: C:\Deploy2026

    .PARAMETER Port
        TCP port the monitor website listens on. Default: 443

    .PARAMETER SitePath
        Physical path for the IIS site. Default: C:\inetpub\ndtmonitor

    .PARAMETER LogRoot
        Folder where per-machine progress JSON is stored.
        Default: <LocalPath>\Logs\progress

    .PARAMETER SiteName
        IIS website name. Default: NDTMonitor

    .PARAMETER AppPoolName
        IIS application pool name. Default: NDTMonitor

    .PARAMETER CertificatePath
        Path to a PFX certificate file to bind to the HTTPS site. If omitted, the
        certificate is resolved by -Thumbprint (see below) or by this host's FQDN
        (a PFX named <fqdn>.pfx, or whose subject CN/SAN covers the FQDN, in
        <LocalPath>\install\NDTMonitor, then a valid server certificate with a
        private key in LocalMachine\My whose subject CN/SAN covers the FQDN).
        A certificate is required: if none is found the function aborts unless
        -SelfSigned is given (there is no HTTP fallback).

    .PARAMETER Thumbprint
        Select the certificate by thumbprint instead of FQDN. Matched first against
        LocalMachine\My (an already-imported cert, no PFX needed), then against any
        PFX in <LocalPath>\install\NDTMonitor. Takes precedence over FQDN matching;
        ignored when -CertificatePath is supplied.

    .PARAMETER CertificatePassword
        Password for the PFX certificate as a SecureString.
        If not supplied, uses the standard NDT Monitor certificate password.

    .PARAMETER SelfSigned
        When no certificate is found, create a self-signed one in LocalMachine\My
        (DNS names: FQDN and short host name, RSA 2048, SHA256, valid 5 years).
        Later runs find it again by FQDN, so the switch is only needed once.
        Ignored when a certificate is found.

    .EXAMPLE
        Install-NDTMonitor

    .EXAMPLE
        Install-NDTMonitor -Port 8443 -Verbose

    .EXAMPLE
        Install-NDTMonitor -SelfSigned
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [int]$Port = 443,
        [Parameter()]
        [string]$SitePath = 'C:\inetpub\ndtmonitor',
        [Parameter()]
        [string]$LogRoot,
        [Parameter()]
        [string]$SiteName = 'NDTMonitor',
        [Parameter()]
        [string]$AppPoolName = 'NDTMonitor',
        [Parameter()]
        [string]$CertificatePath,
        [Parameter()]
        [string]$Thumbprint,
        [Parameter()]
        [SecureString]$CertificatePassword = (ConvertTo-SecureString '1q2w3e4r' -AsPlainText -Force),
        [Parameter()]
        [switch]$SelfSigned
    )

    # -- Verify Administrator ----------------------------------------------------
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Install-NDTMonitor must be run as Administrator.' }

    # -- Ensure Windows PowerShell 5.1 -------------------------------------------
    # The WebAdministration IIS: PSDrive provider does not work under PowerShell 7+.
    # When invoked from PS7 (e.g. by Install-NDT running in pwsh), relaunch this
    # command in Windows PowerShell 5.1 and return.
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        Write-Host 'Install-NDTMonitor requires Windows PowerShell 5.1 (IIS provider) - relaunching under powershell.exe...' -ForegroundColor Yellow
        $ps5 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path $ps5)) { throw 'Windows PowerShell 5.1 (powershell.exe) not found - cannot install the IIS monitor.' }
        # Import the module from the location it is ACTUALLY loaded from ($PSScriptRoot -
        # the PSGallery install under Program Files\...\Modules\NDT). The module is never
        # required to live on the deployment share: the PS5 child imports it by full path,
        # so this works regardless of PSModulePath and whether the share holds any copy.
        $manifest = Join-Path $PSScriptRoot 'ndt.psd1'
        if (-not (Test-Path $manifest)) {
            throw "NDT module manifest not found at '$manifest'. Install the module from PSGallery (Install-Module NDT) and re-run."
        }

        $inner = "Import-Module '$manifest' -Force; Install-NDTMonitor -LocalPath '$LocalPath' -Port $Port -SitePath '$SitePath' -SiteName '$SiteName' -AppPoolName '$AppPoolName'"
        if ($PSBoundParameters.ContainsKey('LogRoot') -and $LogRoot) { $inner += " -LogRoot '$LogRoot'" }
        if ($CertificatePath) { $inner += " -CertificatePath '$CertificatePath'" }
        if ($Thumbprint) { $inner += " -Thumbprint '$Thumbprint'" }
        if ($SelfSigned) { $inner += ' -SelfSigned' }
        if ($CertificatePassword) {
            $bstr5 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($CertificatePassword)
            $plain5 = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr5)
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr5)
            $inner += " -CertificatePassword (ConvertTo-SecureString '$plain5' -AsPlainText -Force)"
            $plain5 = $null
        }
        if ($VerbosePreference -eq 'Continue') { $inner += ' -Verbose' }

        & $ps5 -NoProfile -ExecutionPolicy Bypass -Command $inner
        if ($LASTEXITCODE -ne 0) { Write-Warning "Windows PowerShell 5.1 monitor install exited with code $LASTEXITCODE." }
        return
    }

    if (-not $LogRoot) { $LogRoot = Join-Path $LocalPath 'Logs\progress' }
    $sourceDir = Join-Path $LocalPath 'install\NDTMonitor'
    if (-not (Test-Path $sourceDir)) {
        throw "NDT Monitor source content not found at: $sourceDir"
    }

    # -- Resolve the certificate for THIS host -----------------------------------
    # Resolution order:
    #   1. -CertificatePath (explicit PFX file), else
    #   2. -Thumbprint: a cert already in LocalMachine\My, else a PFX on disk whose
    #      thumbprint matches, else
    #   3. FQDN match: <fqdn>.pfx, then any *.pfx whose subject CN or SAN covers the FQDN,
    #      then a valid server cert with a private key in LocalMachine\My covering the FQDN, else
    #   4. -SelfSigned: create a self-signed cert in LocalMachine\My.
    # A certificate is mandatory - the monitor is HTTPS-only and aborts if none is found.
    $localFqdn = [System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
    $storeThumbprint = $null   # set when an already-imported cert is matched (no PFX file needed)
    $getCertNames = {
        param($cert)
        $names = @()
        if ($cert.Subject -match 'CN=([^,]+)') { $names += $Matches[1].Trim() }
        $sanExt = $cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
        if ($sanExt) {
            foreach ($m in [regex]::Matches($sanExt.Format($false), 'DNS Name=([^,]+)')) {
                $names += $m.Groups[1].Value.Trim()
            }
        }
        $names
    }

    if (-not $CertificatePath -and $Thumbprint) {
        $wantTp = ($Thumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        # Prefer a cert already present in LocalMachine\My.
        $storeMatch = Get-ChildItem Cert:\LocalMachine\My |
            Where-Object { $_.Thumbprint -eq $wantTp } |
            Select-Object -First 1
        if ($storeMatch) {
            $storeThumbprint = $storeMatch.Thumbprint
            Write-Verbose "Matched certificate by thumbprint '$wantTp' in LocalMachine\My."
        } else {
            # Fall back to a PFX on disk whose thumbprint matches.
            foreach ($pfx in (Get-ChildItem -Path $sourceDir -Filter '*.pfx' -File -ErrorAction SilentlyContinue)) {
                try {
                    $probe = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                        $pfx.FullName, $CertificatePassword,
                        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::DefaultKeySet)
                } catch { continue }
                $probeTp = $probe.Thumbprint
                $probe.Dispose()
                if ($probeTp -eq $wantTp) {
                    $CertificatePath = $pfx.FullName
                    Write-Verbose "Matched certificate '$($pfx.Name)' by thumbprint '$wantTp'."
                    break
                }
            }
        }
    }

    if (-not $CertificatePath -and -not $storeThumbprint) {
        $candidate = Join-Path $sourceDir "$localFqdn.pfx"
        if (Test-Path $candidate) {
            $CertificatePath = $candidate
        } else {
            foreach ($pfx in (Get-ChildItem -Path $sourceDir -Filter '*.pfx' -File -ErrorAction SilentlyContinue)) {
                try {
                    $probe = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                        $pfx.FullName, $CertificatePassword,
                        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::DefaultKeySet)
                } catch { continue }

                $certNames = & $getCertNames $probe
                $probe.Dispose()

                if ($certNames -contains $localFqdn) {
                    $CertificatePath = $pfx.FullName
                    Write-Verbose "Matched certificate '$($pfx.Name)' to local FQDN '$localFqdn' (subject/SAN)."
                    break
                }
            }
        }
    }

    if (-not $CertificatePath -and -not $storeThumbprint) {
        # A certificate already installed for this host: CA-enrolled, or created by an earlier -SelfSigned run.
        $now = Get-Date
        $storeMatch = Get-ChildItem Cert:\LocalMachine\My |
            Where-Object {
                $_.HasPrivateKey -and $_.NotBefore -le $now -and $_.NotAfter -gt $now -and
                (-not $_.EnhancedKeyUsageList -or (@($_.EnhancedKeyUsageList.ObjectId) -contains '1.3.6.1.5.5.7.3.1')) -and
                ((& $getCertNames $_) -contains $localFqdn)
            } |
            Sort-Object NotAfter -Descending |
            Select-Object -First 1
        if ($storeMatch) {
            $storeThumbprint = $storeMatch.Thumbprint
            Write-Verbose "Matched certificate '$($storeMatch.Subject)' in LocalMachine\My to local FQDN '$localFqdn' (thumbprint: $storeThumbprint)."
        }
    }

    if (-not $CertificatePath -and -not $storeThumbprint -and $SelfSigned) {
        $dnsNames = @($localFqdn, ($localFqdn -split '\.')[0]) | Select-Object -Unique
        if ($PSCmdlet.ShouldProcess(($dnsNames -join ', '), 'Create self-signed certificate in LocalMachine\My')) {
            $newCert = New-SelfSignedCertificate -DnsName $dnsNames -CertStoreLocation 'Cert:\LocalMachine\My' `
                -FriendlyName 'NDT Monitor (self-signed)' -NotAfter (Get-Date).AddYears(5) `
                -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
                -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1') -ErrorAction Stop
            $storeThumbprint = $newCert.Thumbprint
            Write-Host "Created self-signed certificate for $($dnsNames -join ', ') (thumbprint: $storeThumbprint, valid until $($newCert.NotAfter.ToString('yyyy-MM-dd')))." -ForegroundColor Green
            Write-Host '  Deployments report progress with it; browsers warn unless they trust it.' -ForegroundColor Gray
        } else {
            $storeThumbprint = 'SELF-SIGNED (WhatIf)'
        }
    }

    if ($storeThumbprint) {
        Write-Verbose "Using certificate from LocalMachine\My (thumbprint: $storeThumbprint)."
    } elseif ($CertificatePath -and (Test-Path $CertificatePath)) {
        Write-Verbose "Using certificate: $CertificatePath"
    } else {
        $tpHint = if ($Thumbprint) { " with thumbprint '$Thumbprint'" } else { '' }
        throw "No certificate found$tpHint for '$localFqdn' (searched LocalMachine\My and $sourceDir). The NDT Monitor is HTTPS-only and requires a certificate - supply -CertificatePath, -Thumbprint, place '<fqdn>.pfx' (or a PFX whose subject CN/SAN covers the FQDN) in that folder, or add -SelfSigned to create a self-signed certificate."
    }

    Write-Host "`nInstalling NDT Monitor (IIS)..." -ForegroundColor Cyan

    # -- Step 1: Install IIS roles/features (idempotent) -------------------------
    Write-Host 'Step 1: Ensuring IIS roles and features...' -ForegroundColor Cyan
    $features = @(
        'Web-Server',
        'Web-Common-Http',
        'Web-Static-Content',
        'Web-Default-Doc',
        'Web-Http-Errors',
        'Web-Net-Ext45',
        'Web-Asp-Net45',
        'Web-ISAPI-Ext',
        'Web-ISAPI-Filter',
        'Web-Mgmt-Console',
        'Web-Scripting-Tools'
    )
    if ($PSCmdlet.ShouldProcess('IIS', "Install features: $($features -join ', ')")) {
        # Install-WindowsFeature is inherently idempotent - installed features are skipped.
        $result = Install-WindowsFeature -Name $features -IncludeManagementTools -ErrorAction Stop
        if ($result.RestartNeeded -eq 'Yes') {
            Write-Warning '  A restart is required to complete IIS feature installation.'
        }
        Write-Host '  [OK] IIS features present' -ForegroundColor Green
    }

    Import-Module WebAdministration -ErrorAction Stop

    # -- Step 2: Create the progress-log folder ----------------------------------
    Write-Host 'Step 2: Ensuring progress-log folder...' -ForegroundColor Cyan
    if (-not (Test-Path $LogRoot)) {
        New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
        Write-Host "  [OK] Created: $LogRoot" -ForegroundColor Green
    } else {
        Write-Host "  [OK] Exists: $LogRoot" -ForegroundColor Gray
    }

    # -- Step 3: Deploy site content ---------------------------------------------
    Write-Host 'Step 3: Deploying site content...' -ForegroundColor Cyan
    if ($PSCmdlet.ShouldProcess($SitePath, 'Deploy NDT Monitor site content')) {
        if (-not (Test-Path $SitePath)) { New-Item -ItemType Directory -Path $SitePath -Force | Out-Null }

        # Copy App_Code, Default.htm and web.config (overwrite = idempotent).
        Copy-Item -Path (Join-Path $sourceDir '*') -Destination $SitePath -Recurse -Force

        # Stamp the real LogRoot into the deployed web.config appSetting.
        $webConfig = Join-Path $SitePath 'web.config'
        $xml = [xml](Get-Content $webConfig -Raw)
        $node = $xml.configuration.appSettings.add | Where-Object { $_.key -eq 'LogRoot' }
        if ($node) {
            $node.value = $LogRoot
        } else {
            $add = $xml.CreateElement('add')
            $add.SetAttribute('key', 'LogRoot')
            $add.SetAttribute('value', $LogRoot)
            $xml.configuration.appSettings.AppendChild($add) | Out-Null
        }
        $xml.Save($webConfig)
        Write-Host "  [OK] Content deployed to $SitePath (LogRoot -> $LogRoot)" -ForegroundColor Green
    }

    # -- Step 4: Import SSL certificate ------------------------------------------
    Write-Host 'Step 4: Importing SSL certificate...' -ForegroundColor Cyan
    $thumbprint = $null
    if ($storeThumbprint) {
        $thumbprint = $storeThumbprint
        Write-Host "  [OK] Using certificate already in store (thumbprint: $thumbprint)" -ForegroundColor Gray
    } elseif ($PSCmdlet.ShouldProcess($CertificatePath, 'Import PFX certificate into LocalMachine\My store')) {
        # Read the thumbprint from the PFX without importing first so the import is idempotent.
        $certObj = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $CertificatePath,
            $CertificatePassword,
            [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::DefaultKeySet
        )
        $thumbprint = $certObj.Thumbprint
        $certObj.Dispose()

        $existingCert = Get-ChildItem Cert:\LocalMachine\My |
            Where-Object { $_.Thumbprint -eq $thumbprint } |
            Select-Object -First 1

        if ($existingCert) {
            Write-Host "  [OK] Certificate already in store (thumbprint: $thumbprint)" -ForegroundColor Gray
        } else {
            Import-PfxCertificate -FilePath $CertificatePath `
                -Password $CertificatePassword `
                -CertStoreLocation Cert:\LocalMachine\My | Out-Null
            Write-Host "  [OK] Certificate imported (thumbprint: $thumbprint)" -ForegroundColor Green
        }
    }

    # -- Step 5: Application pool -------------------------------------------------
    Write-Host 'Step 5: Configuring application pool...' -ForegroundColor Cyan
    if ($PSCmdlet.ShouldProcess($AppPoolName, 'Create/update IIS application pool')) {
        if (-not (Test-Path "IIS:\AppPools\$AppPoolName")) {
            New-WebAppPool -Name $AppPoolName | Out-Null
            Write-Host "  [OK] Created app pool: $AppPoolName" -ForegroundColor Green
        } else {
            Write-Host "  [OK] App pool exists: $AppPoolName" -ForegroundColor Gray
        }
        Set-ItemProperty "IIS:\AppPools\$AppPoolName" -Name managedRuntimeVersion -Value 'v4.0'
        Set-ItemProperty "IIS:\AppPools\$AppPoolName" -Name managedPipelineMode  -Value 'Integrated'
        Set-ItemProperty "IIS:\AppPools\$AppPoolName" -Name startMode            -Value 'AlwaysRunning'
    }

    # -- Step 6: Website ----------------------------------------------------------
    # HTTPS-only: a certificate is mandatory (resolved above or the function aborted).
    $sitePort  = $Port
    $siteProto = 'https'

    Write-Host "Step 6: Configuring website ($($siteProto.ToUpper()) port $sitePort)..." -ForegroundColor Cyan
    if ($PSCmdlet.ShouldProcess($SiteName, "Create/update website on port $sitePort ($($siteProto.ToUpper()))")) {
        # Stop the app pool before touching the site. On an idempotent redeploy
        # where the site was deleted but the pool left running, the old worker
        # process retains a mapping to the now-deleted site root and ASP.NET
        # throws "Failed to map the path '/'". Stopping it first (and recycling
        # in Step 9) forces a clean reload of the freshly-created site config.
        if ((Get-WebAppPoolState -Name $AppPoolName -ErrorAction SilentlyContinue).Value -eq 'Started') {
            Stop-WebAppPool -Name $AppPoolName -ErrorAction SilentlyContinue
            Write-Host '  [OK] Stopped app pool for reconfiguration' -ForegroundColor Gray
        }

        # Always remove the IIS Default Web Site so it never shadows our bindings.
        $defaultSite = Get-Website -Name 'Default Web Site' -ErrorAction SilentlyContinue
        if ($defaultSite) {
            Remove-Website -Name 'Default Web Site' -ErrorAction SilentlyContinue
            Write-Host '  [OK] Removed IIS Default Web Site' -ForegroundColor Green
        }

        $existingSite = Get-Website -Name $SiteName -ErrorAction SilentlyContinue
        if (-not $existingSite) {
            New-Website -Name $SiteName -Port $sitePort -PhysicalPath $SitePath `
                -ApplicationPool $AppPoolName -Force | Out-Null
            Write-Host "  [OK] Created website: $SiteName" -ForegroundColor Green
        } else {
            Set-ItemProperty "IIS:\Sites\$SiteName" -Name physicalPath    -Value $SitePath
            Set-ItemProperty "IIS:\Sites\$SiteName" -Name applicationPool -Value $AppPoolName
            Write-Host "  [OK] Website updated: $SiteName" -ForegroundColor Green
        }

        # Reset bindings to exactly the one protocol/port we want (idempotent).
        Get-WebBinding -Name $SiteName -ErrorAction SilentlyContinue | Remove-WebBinding -ErrorAction SilentlyContinue

        New-WebBinding -Name $SiteName -Protocol https -Port $sitePort -IPAddress '*' -SslFlags 0 | Out-Null
        Write-Host "  [OK] HTTPS binding added (port $sitePort)" -ForegroundColor Green

        # Bind the SSL certificate to the port (idempotent: replace only if it differs).
        $sslBind = Get-Item "IIS:\SslBindings\0.0.0.0!$sitePort" -ErrorAction SilentlyContinue
        if ($sslBind -and $sslBind.Thumbprint -eq $thumbprint) {
            Write-Host "  [OK] SSL certificate already bound (thumbprint: $thumbprint)" -ForegroundColor Gray
        } else {
            if ($sslBind) { Remove-Item "IIS:\SslBindings\0.0.0.0!$sitePort" -ErrorAction SilentlyContinue }
            $httpsWebBinding = Get-WebBinding -Name $SiteName -Protocol https |
                Where-Object { $_.bindingInformation -like "*:${sitePort}:*" } |
                Select-Object -First 1
            $httpsWebBinding.AddSslCertificate($thumbprint, 'MY')
            Write-Host "  [OK] SSL certificate bound (thumbprint: $thumbprint)" -ForegroundColor Green
        }
    }

    # -- Step 7: Grant app-pool identity write access to the log folder ----------
    Write-Host 'Step 7: Granting log-folder permissions...' -ForegroundColor Cyan
    if ($PSCmdlet.ShouldProcess($LogRoot, "Grant Modify to IIS AppPool\$AppPoolName")) {
        # icacls re-grant is idempotent (updates the existing ACE).
        icacls $LogRoot /grant "IIS AppPool\${AppPoolName}:(OI)(CI)M" /T /C | Out-Null
        Write-Host "  [OK] Modify granted to 'IIS AppPool\$AppPoolName'" -ForegroundColor Green
    }

    # -- Step 8: Firewall rule (idempotent) --------------------------------------
    Write-Host 'Step 8: Ensuring firewall rule...' -ForegroundColor Cyan
    $ruleName = "NDT Monitor $sitePort"
    if ($PSCmdlet.ShouldProcess($ruleName, 'Create inbound firewall rule')) {
        $existingRule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
        if (-not $existingRule) {
            New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow `
                -Protocol TCP -LocalPort $sitePort | Out-Null
            Write-Host "  [OK] Firewall rule created: $ruleName" -ForegroundColor Green
        } else {
            Write-Host "  [OK] Firewall rule exists: $ruleName" -ForegroundColor Gray
        }
    }

    # -- Step 9: Start app pool + site -------------------------------------------
    Write-Host 'Step 9: Starting monitor...' -ForegroundColor Cyan
    if ($PSCmdlet.ShouldProcess($SiteName, 'Start app pool and website')) {
        # WAS reports app-pool state asynchronously: right after Stop-WebAppPool
        # (Step 6) the pool can linger in 'Stopping'/'Starting', and a start/restart
        # issued then fails with 0x80070425 "cannot accept control messages at this
        # time". Wait for a stable state, then start/recycle with a bounded retry.
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-WebAppPoolState -Name $AppPoolName).Value -in @('Starting', 'Stopping') -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
        }

        $started = $false
        for ($attempt = 1; $attempt -le 10 -and -not $started; $attempt++) {
            try {
                # Recycle (never just "start if stopped") so the worker always loads the
                # current site config. This prevents a stale worker from a previously
                # deleted site causing "Failed to map the path '/'" on redeploy.
                if ((Get-WebAppPoolState -Name $AppPoolName).Value -eq 'Started') {
                    Restart-WebAppPool -Name $AppPoolName -ErrorAction Stop
                } else {
                    Start-WebAppPool -Name $AppPoolName -ErrorAction Stop
                }
                $started = $true
            } catch [System.Runtime.InteropServices.COMException] {
                # -2147024347 = 0x80070425 (transient WAS state); wait and retry.
                if ($_.Exception.HResult -eq -2147024347 -and $attempt -lt 10) {
                    Start-Sleep -Milliseconds 750
                } else {
                    throw
                }
            }
        }

        if ((Get-WebsiteState -Name $SiteName).Value -ne 'Started') {
            Start-Website -Name $SiteName
        }
        Write-Host '  [OK] Monitor started (app pool recycled)' -ForegroundColor Green
    }

    $hostName = [System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
    Write-Host "`nNDT Monitor installed." -ForegroundColor Green
    Write-Host "  Dashboard : ${siteProto}://${hostName}:$sitePort/" -ForegroundColor White
    Write-Host "  Endpoint  : ${siteProto}://${hostName}:$sitePort/progress" -ForegroundColor White
    Write-Host "  Log folder: $LogRoot" -ForegroundColor Gray
}

function Add-NDTRootCertToImage {
    # Private helper (not exported). Exports root CA cert(s) whose subject matches -Name
    # from the build host's LocalMachine\Root store into the image's Deploy folder as
    # rootca-<thumbprint>.cer, and writes Import-RootCerts.ps1. That script is run at PE
    # boot to import the certs into the live WinPE Root store via .NET X509Store, so it
    # works under both Windows PowerShell 5.1 and PowerShell 7 (no certutil / PKI module
    # dependency). WinPE is ephemeral, so re-importing on every boot is harmless.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Name,
        [Parameter(Mandatory)]
        [string]$DeployDir
    )

    $certs = Get-ChildItem Cert:\LocalMachine\Root -ErrorAction SilentlyContinue |
        Where-Object { $_.Subject -like "*$Name*" } |
        Sort-Object Thumbprint -Unique
    if (-not $certs) {
        throw "No root certificate matching '$Name' found in Cert:\LocalMachine\Root."
    }

    foreach ($cert in $certs) {
        $cerPath = Join-Path $DeployDir "rootca-$($cert.Thumbprint).cer"
        [System.IO.File]::WriteAllBytes($cerPath, $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        Write-Host "  [OK] Exported root cert: $($cert.Subject) -> $(Split-Path $cerPath -Leaf)" -ForegroundColor Gray
    }

    $importScript = @'
# Imports NDT root CA certificate(s) into the live WinPE machine Root store.
# Uses .NET X509Store directly so it works under Windows PowerShell 5.1 and PowerShell 7
# (no dependency on certutil.exe or the PKI module being present in WinPE).
$store = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'LocalMachine')
$store.Open('ReadWrite')
foreach ($f in (Get-ChildItem -Path (Join-Path $PSScriptRoot 'rootca-*.cer') -ErrorAction SilentlyContinue)) {
    try {
        $store.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($f.FullName))
        Write-Host "Imported root cert: $($f.Name)"
    } catch {
        Write-Warning "Failed to import $($f.Name): $_"
    }
}
$store.Close()
'@
    Set-Content -Path (Join-Path $DeployDir 'Import-RootCerts.ps1') -Value $importScript -Encoding ASCII
    Write-Host '  [OK] Import-RootCerts.ps1 generated -> X:\Deploy\Import-RootCerts.ps1' -ForegroundColor Gray
}

function New-NDTPEImage {
    <#
    .SYNOPSIS
        Builds the NDT WinPE boot WIM and optionally a bootable ISO.

    .DESCRIPTION
        Performs the full PE media build pipeline:
          1. Generates settings.json from the Deploy section of CustomSettings.json
             and writes it into the WindowsPE\Deploy folder.
          2. Creates a fresh WinPE staging tree from the ADK base using copype
             (always builds clean  -  never patches an existing WIM).
          3. Mounts the staging boot.wim with DISM.
          4. Adds required WinPE optional packages in dependency order:
             WinPE-WMI, WinPE-NetFx, WinPE-Scripting, WinPE-PowerShell,
             WinPE-StorageWMI, WinPE-DismCmdlets.
          5. Injects the Deploy folder (install.ps1 + settings.json), the F8
             listener (NDTF8.exe, compiled from WindowsPE\NDTF8.cs with the
             in-box .NET Framework csc.exe) and StartDeploy.cmd / winpeshl.ini
             into the mounted image. F8 in WinPE opens a command prompt and
             WinPE does not restart until every F8 prompt is closed.
          6. Commits the WIM and copies it to Boot\boot2026.wim.
          7. Updates the WDS boot image (unless -SkipWDS is specified) and makes it the
             default boot image for x64 (BIOS) and x64uefi (UEFI) clients (production
             image only, not -PS7).
          8. Creates two bootable ISOs (unless -SkipISO is specified):
               - Boot\boot2026.iso      : hybrid BIOS/EFI via MakeWinPEMedia
                 (Gen 1 VMs and reference-image capture; press-any-key prompt).
               - Boot\boot2026-uefi.iso : UEFI-only, no-prompt via oscdimg with
                 efisys_noprompt.bin (Gen 2 VMs; boots unattended, no keypress).

        Requires the Windows ADK and WinPE Add-on (-IncludeADK installs them):
          https://learn.microsoft.com/windows-hardware/get-started/adk-install

    .PARAMETER LocalPath
        Root of the NDT deployment share on this machine.
        Default: C:\Deploy2026

    .PARAMETER MountDir
        Temporary directory used to mount the WIM during the build.
        Default: C:\WinPE_Mount

    .PARAMETER IsoStagingDir
        Temporary directory used by copype when building the ISO media tree.
        Default: C:\WinPE_ISO_Staging

    .PARAMETER SkipWDS
        Skip the WDS boot-image update step (Step 7). Without -SkipWDS, WDS must be installed
        and initialised (or use -IncludeWDS); otherwise the command stops before building.

    .PARAMETER SkipISO
        Skip ISO creation (Step 8). Useful when only a WDS-served WIM is needed.

    .PARAMETER RegisterOnly
        Skip the full PE build (Steps 1-6) and register the existing Boot\boot2026.wim
        directly in WDS. Implies -SkipISO. Use this when the WIM is already built and
        only the WDS boot-image registration needs to be refreshed.

    .PARAMETER DriverPath
        One or more folders of out-of-box drivers to inject into the boot image with
        DISM /Add-Driver /Recurse (Step 4c). Use this for NIC / mass-storage drivers
        WinPE lacks (e.g. VMware vmxnet3 / pvscsi). Default: <LocalPath>\Drivers\PE.
        A path that is missing or contains no .inf is skipped without failing the build.

    .PARAMETER DeploySection
        Name of the top-level key in Sections.json to read share credentials from.
        Default: Deploy. Use this when the NDT server being built uses an alternate
        deploy section (e.g. DeployDC01).

    .PARAMETER RootCACertName
        Subject-name substring of the internal root CA certificate to inject. When
        supplied, the matching cert is exported from this host's LocalMachine\Root
        store into the image and imported into the WinPE Root store at boot, so PE
        trusts internal HTTPS (e.g. the NDT Monitor) without -SkipCertificateCheck.

    .PARAMETER PS7
        EXPERIMENTAL / proof-of-concept. Additionally inject a self-contained
        PowerShell 7 (win-x64) build into the image so pwsh.exe is available inside
        WinPE. To avoid clobbering the production boot image, this writes to separate
        -ps7 files (Boot\boot2026-ps7.wim / .iso / -uefi.iso) and registers a distinct
        WDS boot image name. PowerShell 7 in WinPE is NOT supported by Microsoft.

    .PARAMETER PS7ZipPath
        Only used with -PS7. Path to a PowerShell-7.x.x-win-x64.zip already on disk.
        If omitted, the zip is downloaded from -PS7ZipUrl (or the latest GitHub release).

    .PARAMETER PS7ZipUrl
        Only used with -PS7. URL of the PowerShell 7 win-x64 zip to download when
        -PS7ZipPath is not supplied. If omitted, the latest release's win-x64.zip asset
        is resolved from the GitHub releases API.

    .PARAMETER IncludeADK
        Before building, install the Windows ADK (Deployment Tools) and WinPE add-on with
        <LocalPath>\Applications\ADK\install.ps1 when they are missing. Needs internet
        access (the installers come from Microsoft). Ignored with -RegisterOnly.

    .PARAMETER IncludeWDS
        Before building, install and initialise WDS with <LocalPath>\Applications\WDS\install.ps1
        when it is not initialised yet. If that fails, the command stops before building.
        Ignored (with a warning) together with -SkipWDS. Can be combined with -IncludeADK.

    .EXAMPLE
        New-NDTPEImage

    .EXAMPLE
        New-NDTPEImage -IncludeADK -IncludeWDS
    .EXAMPLE
        New-NDTPEImage -SkipISO -Verbose

    .EXAMPLE
        New-NDTPEImage -LocalPath D:\Deploy2026 -SkipWDS

    .EXAMPLE
        New-NDTPEImage -RegisterOnly

    .EXAMPLE
        Get-ChildItem Cert:\LocalMachine\Root | Select-Object Subject, Thumbprint
        New-NDTPEImage -RootCACertName 'Contoso Root CA'

        Finds the subject of the internal root CA, then builds the image with that
        certificate injected so WinPE trusts internal HTTPS (e.g. an HTTPS NDT Monitor).

    .EXAMPLE
        New-NDTPEImage -PS7 -SkipWDS -SkipISO -Verbose
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',

        [Parameter()]
        [string]$MountDir = 'C:\WinPE_Mount',

        [Parameter()]
        [string]$IsoStagingDir = 'C:\WinPE_ISO_Staging',

        [Parameter()]
        [string[]]$DriverPath,

        [Parameter()]
        [switch]$SkipWDS,

        [Parameter()]
        [switch]$SkipISO,

        [Parameter()]
        [switch]$RegisterOnly,

        [Parameter()]
        [string]$DeploySection = 'Deploy',

        [Parameter()]
        [string]$RootCACertName,

        [Parameter()]
        [switch]$PS7,

        [Parameter()]
        [string]$PS7ZipPath,

        [Parameter()]
        [string]$PS7ZipUrl,

        [Parameter()]
        [switch]$IncludeADK,

        [Parameter()]
        [switch]$IncludeWDS
    )

    # -- Verify Administrator ----------------------------------------------------
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'New-NDTPEImage must be run as Administrator.' }

    if ($PS7) {
        Write-Host 'New-NDTPEImage -PS7 is an EXPERIMENTAL proof-of-concept (PowerShell 7 in WinPE is unsupported by Microsoft).' -ForegroundColor Yellow
    } elseif ($PS7ZipPath -or $PS7ZipUrl) {
        Write-Warning 'PS7ZipPath / PS7ZipUrl are ignored without -PS7.'
    }

    # -- Pre-flight: verify WDS is configured (skip if -SkipWDS) ----------------
    # Without a working WDS, Step 7 cannot register the image and the run would fail after the
    # WIM is built, before the ISOs. Stop here instead, before anything is built.
    if ($IncludeWDS -and $SkipWDS) {
        Write-Warning '-IncludeWDS is ignored together with -SkipWDS.'
    }
    if (-not $SkipWDS) {
        if ($IncludeWDS) { $null = Install-NDTWdsFromShare -LocalPath $LocalPath }

        if (-not (Test-NDTWdsReady)) {
            $wdsCause = if ($IncludeWDS) { 'WDS setup with -IncludeWDS did not succeed (see the warning above)' } else { 'WDS (Windows Deployment Services) is not installed or not initialised on this server' }
            $wdsMessage = @"
$wdsCause, so the boot image cannot be registered in WDS. Nothing was built.

Choose one and re-run:
    New-NDTPEImage -IncludeWDS    # let NDT install and initialise WDS, then build
    New-NDTPEImage -SkipWDS       # build the WIM and both ISOs only (ISO boot, or WDS on another server)

Or set up WDS by hand first:
    Install-WindowsFeature WDS -IncludeManagementTools
    wdsutil /Initialize-Server /RemInst:"C:\RemoteInstall"
"@
            # -WhatIf previews the rest of the run instead of stopping.
            if ($WhatIfPreference) { Write-Warning $wdsMessage } else { throw $wdsMessage }
        }
    }

    # -- Resolve paths -----------------------------------------------------------
    # -PS7 writes to distinct -ps7 outputs so the production boot image is never clobbered.
    $bootStem       = if ($PS7) { 'boot2026-ps7' } else { 'boot2026' }
    $wimFile        = Join-Path $LocalPath "Boot\$bootStem.wim"
    $isoFile        = Join-Path $LocalPath "Boot\$bootStem.iso"
    $isoFileUefi    = Join-Path $LocalPath "Boot\$bootStem-uefi.iso"
    $sectionsPath   = Join-Path $LocalPath 'Control\Sections.json'
    $winPEScriptDir = Join-Path $LocalPath 'Scripts\unattend2026\WindowsPE'
    $deploySource       = Join-Path $winPEScriptDir 'Deploy'
    $unattendSource     = Join-Path $winPEScriptDir 'Unattend.xml'

    # -- Locate Windows ADK ------------------------------------------------------
    if ($IncludeADK -and -not $RegisterOnly) {
        $null = Install-NDTAdkFromShare -LocalPath $LocalPath
    }
    $adkRoot = Get-NDTAdkRoot

    if (-not $RegisterOnly) {
        $winPERoot = Join-Path $adkRoot 'Windows Preinstallation Environment'
        $copypeCmd = Join-Path $winPERoot 'copype.cmd'
        $winPEArch = Join-Path $winPERoot 'amd64'
        $winPEOCs  = Join-Path $winPERoot 'amd64\WinPE_OCs'

        # Set ADK environment variables required by copype / MakeWinPEMedia.
        # Normally injected by DandISetEnv.bat; must be set manually from a plain PS session.
        $env:WinPERoot   = $winPERoot
        $env:OSCDImgRoot = Join-Path $adkRoot 'Deployment Tools\amd64\Oscdimg'
        $env:DISMRoot    = Join-Path $adkRoot 'Deployment Tools\amd64\DISM'
        if ($env:PATH -notlike "*$($env:OSCDImgRoot)*") {
            $env:PATH = $env:OSCDImgRoot + ';' + $env:PATH
        }

        if (-not (Test-Path $copypeCmd)) {
            throw "copype.cmd not found at: $copypeCmd`nInstall the Windows ADK + WinPE Add-on (New-NDTPEImage -IncludeADK does it): https://learn.microsoft.com/windows-hardware/get-started/adk-install"
        }
        if (-not (Test-Path $winPEArch)) {
            throw "WinPE amd64 files not found at: $winPEArch`nThe WinPE Add-on is a separate download from the ADK (New-NDTPEImage -IncludeADK installs both): https://learn.microsoft.com/windows-hardware/get-started/adk-install"
        }
    } else {
        if (-not (Test-Path $wimFile)) {
            throw "RegisterOnly: boot WIM not found at: $wimFile  -  run New-NDTPEImage first."
        }
        Write-Host 'RegisterOnly: skipping build (Steps 1-6), using existing boot2026.wim.' -ForegroundColor Yellow
    }

    # -- Pre-flight: verify the root CA cert resolves BEFORE the build ------------
    # Fail fast here rather than deep in Step 5 after copype/mount have already run.
    if ($RootCACertName -and -not $RegisterOnly) {
        $rootMatch = @(Get-ChildItem Cert:\LocalMachine\Root -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -like "*$RootCACertName*" })
        if ($rootMatch.Count -eq 0) {
            throw "RootCACertName '$RootCACertName' matched no certificate in Cert:\LocalMachine\Root. Run: Get-ChildItem Cert:\LocalMachine\Root | Select-Object Subject, Thumbprint"
        }
        Write-Host "  [OK] Root CA cert pre-flight: $($rootMatch.Count) match(es) for '$RootCACertName'" -ForegroundColor Green
    }

    # -- Pre-flight: compile the F8 listener (NDTF8.exe) BEFORE the build -------
    # WinPE has no compiler, so the C# source is built here with the in-box .NET Framework csc.exe
    # and injected in Step 5. Fails fast, before copype/mount.
    $f8Exe = $null
    if (-not $RegisterOnly) {
        $f8Source = Join-Path $winPEScriptDir 'NDTF8.cs'
        if (-not (Test-Path $f8Source)) {
            throw "F8 listener source not found at: $f8Source - run Update-NDT to refresh the share."
        }
        $csc = @('Framework64', 'Framework') |
            ForEach-Object { Join-Path $env:WINDIR "Microsoft.NET\$_\v4.0.30319\csc.exe" } |
            Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $csc) { throw 'csc.exe (.NET Framework 4.x) not found on this host - it is needed to build the F8 listener.' }
        $f8Dir = Join-Path $env:TEMP 'ndt-f8'
        if (-not (Test-Path $f8Dir)) { $null = New-Item -Path $f8Dir -ItemType Directory -Force }
        $f8Exe = Join-Path $f8Dir 'NDTF8.exe'
        $cscOut = & $csc /nologo /target:winexe /optimize+ "/out:$f8Exe" $f8Source 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Compiling the F8 listener failed (csc exit $LASTEXITCODE):`n$($cscOut -join "`n")" }
        Write-Host '  [OK] F8 listener compiled (NDTF8.exe)' -ForegroundColor Green
    }

    # -- Resolve the PowerShell 7 zip (only with -PS7; download if no local path) -
    $ps7TempZip = $null
    if ($PS7 -and -not $RegisterOnly) {
        if ($PS7ZipPath) {
            if (-not (Test-Path $PS7ZipPath)) { throw "PS7ZipPath not found: $PS7ZipPath" }
            Write-Host "Using local PowerShell 7 zip: $PS7ZipPath" -ForegroundColor Gray
        } else {
            # No explicit URL: ask the GitHub releases API for the latest win-x64.zip.
            if (-not $PS7ZipUrl) {
                Write-Host 'Resolving latest PowerShell 7 release from GitHub...' -ForegroundColor Gray
                $latest   = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest' -Headers @{ 'User-Agent' = 'NDT' }
                $zipAsset = $latest.assets | Where-Object { $_.name -match 'win-x64\.zip$' } | Select-Object -First 1
                if (-not $zipAsset) { throw 'Could not find a win-x64.zip asset in the latest PowerShell release.' }
                $PS7ZipUrl = $zipAsset.browser_download_url
                Write-Host "  Latest PowerShell 7: $($latest.tag_name) ($($zipAsset.name))" -ForegroundColor Gray
            }

            $ps7TempZip = Join-Path $env:TEMP 'ndt-ps7-winpe.zip'
            Write-Host "Downloading PowerShell 7 zip from: $PS7ZipUrl" -ForegroundColor Gray
            if ($PSCmdlet.ShouldProcess($PS7ZipUrl, 'Download PowerShell 7 zip')) {
                if (-not (Test-Path -LiteralPath $env:TEMP)) { $null = New-Item -Path $env:TEMP -ItemType Directory -Force }
                Invoke-WebRequest -Uri $PS7ZipUrl -OutFile $ps7TempZip -UseBasicParsing
                $PS7ZipPath = $ps7TempZip
            }
        }
    }

    try {
        if (-not $RegisterOnly) {
        # -- Pre-flight: exclude the mount + staging trees from Defender ---------
        # Microsoft Defender real-time scanning of the files DISM writes into the
        # mount tree is the usual cause of unmount error 0xc1420117 (open handle).
        # Add best-effort path exclusions; never fail the build if Defender is not
        # manageable on this host.
        foreach ($excl in @($MountDir, $IsoStagingDir)) {
            try { Add-MpPreference -ExclusionPath $excl -ErrorAction Stop }
            catch { Write-Verbose "  Could not add Defender exclusion for '$excl': $_" }
        }

        # -- Step 1: Generate settings.json -------------------------------------
        Write-Host 'Step 1: Generating settings.json...' -ForegroundColor Cyan

        if (-not (Test-Path $sectionsPath)) {
            throw "Sections.json not found at: $sectionsPath"
        }

        $sections = Get-Content -Path $sectionsPath -Raw | ConvertFrom-Json
        if (-not $sections.$DeploySection) { throw "Deploy section '$DeploySection' not found in Sections.json." }

        $deployCfg = $sections.$DeploySection
        $settingsObj = [ordered]@{
            Share    = $deployCfg.Share
            Username = $deployCfg.Username
            Password = $deployCfg.Password
        }

        # settings.json is injected directly into the WIM in Step 5  -  the source-folder
        # copy (Scripts\unattend2026\WindowsPE\Deploy\settings.json) is intentionally
        # NOT modified so it stays as a safe placeholder in source control.
        Write-Host '  [OK] settings.json prepared (will be written into WIM in Step 5)' -ForegroundColor Green
        Write-Host "  Deploy section : $DeploySection" -ForegroundColor Gray
        Write-Host "  Share          : $($settingsObj.Share)" -ForegroundColor Gray
        Write-Host "  Username       : $($settingsObj.Username)" -ForegroundColor Gray

        # -- Step 2: Create fresh WinPE staging tree with copype -----------------
        # Always build from the clean ADK base  -  never patch an existing WIM.
        Write-Host "`nStep 2: Creating fresh WinPE staging tree..." -ForegroundColor Cyan

        if ($PSCmdlet.ShouldProcess($IsoStagingDir, 'Run copype to create fresh ADK base')) {
            if (Test-Path $IsoStagingDir) {
                Write-Host '  Removing old staging directory...' -ForegroundColor Gray
                Remove-Item -Path $IsoStagingDir -Recurse -Force
            }
            cmd.exe /c "cd /d `"$winPERoot`" && copype.cmd amd64 `"$IsoStagingDir`""
            if ($LASTEXITCODE -ne 0) { throw "copype.cmd failed (exit $LASTEXITCODE)" }
            Write-Host "  [OK] Fresh staging tree created: $IsoStagingDir" -ForegroundColor Green
        }

        $stagingBootWim = Join-Path $IsoStagingDir 'media\sources\boot.wim'

        # -- Step 3: Mount the fresh base WIM ------------------------------------
        Write-Host "`nStep 3: Mounting base WIM..." -ForegroundColor Cyan

        if (-not (Test-Path $MountDir)) {
            New-Item -Path $MountDir -ItemType Directory -Force | Out-Null
        }

        # Pre-flight cleanup: a previous run may have failed to unmount (0xc1420117)
        # and left a stale image mounted at $MountDir, which would make the mount
        # below fail. Clear any orphaned mount points, discard a mount still bound to
        # this dir, and ensure the directory is empty before mounting.
        dism /Cleanup-Mountpoints 2>&1 | Out-Null
        $stale = dism /Get-MountedWimInfo 2>&1 | Select-String -SimpleMatch $MountDir
        if ($stale) {
            Write-Warning "  Stale WIM mount found at $MountDir - discarding before remount..."
            dism /Unmount-Wim /MountDir:"$MountDir" /Discard 2>&1 | Out-Null
            dism /Cleanup-Mountpoints 2>&1 | Out-Null
        }
        if (Get-ChildItem -Path $MountDir -Force -ErrorAction SilentlyContinue) {
            Remove-Item -Path (Join-Path $MountDir '*') -Recurse -Force -ErrorAction SilentlyContinue
        }

        if ($PSCmdlet.ShouldProcess($MountDir, 'Mount staging boot.wim')) {
            dism /Mount-Wim /WimFile:"$stagingBootWim" /Index:1 /MountDir:"$MountDir"
            if ($LASTEXITCODE -ne 0) { throw "DISM mount failed (exit $LASTEXITCODE)" }
            Write-Host "  [OK] WIM mounted at: $MountDir" -ForegroundColor Green
        }

        # -- Step 4: Add required WinPE optional packages -------------------------
        # WinPE-WMI         -  WMI (prerequisite for PowerShell)
        # WinPE-NetFx       -  .NET Framework (prerequisite for PowerShell)
        # WinPE-Scripting   -  scripting support (prerequisite for PowerShell)
        # WinPE-PowerShell  -  powershell.exe in WinPE
        # WinPE-StorageWMI  -  storage management via WMI
        # WinPE-DismCmdlets -  DISM PowerShell cmdlets
        Write-Host "`nStep 4: Adding WinPE optional packages..." -ForegroundColor Cyan

        $packages = @(
            'WinPE-WMI',
            'WinPE-NetFx',
            'WinPE-Scripting',
            'WinPE-PowerShell',
            'WinPE-StorageWMI',
            'WinPE-DismCmdlets'
        )

        if ($PSCmdlet.ShouldProcess($MountDir, 'Add WinPE optional packages')) {
            foreach ($pkg in $packages) {
                $cabPath = Join-Path $winPEOCs "$pkg.cab"
                if (-not (Test-Path $cabPath)) {
                    Write-Warning "  Package not found, skipping: $cabPath"
                    continue
                }
                Write-Host "  Adding $pkg ..." -ForegroundColor Gray
                dism /Image:"$MountDir" /Add-Package /PackagePath:"$cabPath"
                if ($LASTEXITCODE -ne 0) { throw "DISM Add-Package failed for ${pkg} (exit $LASTEXITCODE)" }
                Write-Host "  [OK] $pkg" -ForegroundColor Gray
            }
            Write-Host '  [OK] All optional packages added' -ForegroundColor Green
        }

        # -- Step 4c: Inject out-of-box drivers ---------------------------------
        # DISM /Add-Driver /Recurse stages NIC / mass-storage drivers WinPE lacks
        # (e.g. VMware vmxnet3 / pvscsi). Defaults to <LocalPath>\Drivers\PE; a
        # missing or empty path is skipped so the build never fails on absent drivers.
        $driverPaths = if ($DriverPath) { $DriverPath } else { @(Join-Path $LocalPath 'Drivers\PE') }
        Write-Host "`nStep 4c: Injecting out-of-box drivers..." -ForegroundColor Cyan
        foreach ($dp in $driverPaths) {
            if (-not (Test-Path $dp)) {
                Write-Host "  Driver path not found, skipping: $dp" -ForegroundColor Yellow
                continue
            }
            $infCount = @(Get-ChildItem -Path $dp -Recurse -Filter *.inf -ErrorAction SilentlyContinue).Count
            if ($infCount -eq 0) {
                Write-Host "  No .inf files under: $dp - skipping" -ForegroundColor Yellow
                continue
            }
            if ($PSCmdlet.ShouldProcess($MountDir, "Add $infCount driver(s) from $dp")) {
                Write-Host "  Adding $infCount driver(s) from: $dp" -ForegroundColor Gray
                # /ForceUnsigned: boot-critical storage drivers (e.g. VMware pvscsi) fail
                # DISM's offline signature check because the vendor chain is not in the
                # image's trusted store. WinPE does not enforce driver signing at boot.
                dism /Image:"$MountDir" /Add-Driver /Driver:"$dp" /Recurse /ForceUnsigned
                if ($LASTEXITCODE -ne 0) { throw "DISM Add-Driver failed for '$dp' (exit $LASTEXITCODE)" }
                Write-Host '  [OK] Drivers injected' -ForegroundColor Green
            }
        }

        # -- Step 4b: Inject PowerShell 7 (only with -PS7) -----------------------
        # PS7 is self-contained: extract the win-x64 zip into X:\PowerShell7.
        if ($PS7) {
            Write-Host "`nStep 4b: Injecting PowerShell 7 (POC)..." -ForegroundColor Cyan
            if ($PSCmdlet.ShouldProcess($MountDir, 'Inject PowerShell 7')) {
                $ps7Dest = Join-Path $MountDir 'PowerShell7'
                if (Test-Path $ps7Dest) { Remove-Item -Path $ps7Dest -Recurse -Force }
                New-Item -Path $ps7Dest -ItemType Directory -Force | Out-Null

                Expand-Archive -Path $PS7ZipPath -DestinationPath $ps7Dest -Force
                if (-not (Test-Path (Join-Path $ps7Dest 'pwsh.exe'))) {
                    throw "pwsh.exe not found after extracting '$PS7ZipPath' - is this a PowerShell 7 win-x64 zip?"
                }
                Write-Host '  [OK] PowerShell 7 extracted -> X:\PowerShell7\pwsh.exe' -ForegroundColor Green

                # Copy the VC++ runtime DLLs PS7 may need, best-effort, from this host.
                $sysNative = Join-Path $env:SystemRoot 'System32'
                $peSystem  = Join-Path $MountDir 'Windows\System32'
                foreach ($dll in @('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll')) {
                    $src = Join-Path $sysNative $dll
                    if (Test-Path $src) {
                        Copy-Item -Path $src -Destination $peSystem -Force -ErrorAction SilentlyContinue
                        Write-Host "  [OK] Copied VC++ runtime: $dll" -ForegroundColor Gray
                    } else {
                        Write-Verbose "  VC++ runtime not present on host, skipping: $dll"
                    }
                }
            }
        }

        # -- Step 5: Inject Deploy folder and Unattend.xml -----------------------
        Write-Host "`nStep 5: Injecting Deploy folder into WIM..." -ForegroundColor Cyan

        if ($PSCmdlet.ShouldProcess($MountDir, 'Inject Deploy folder and Unattend.xml')) {
            $wimDeployDir = Join-Path $MountDir 'Deploy'
            if (-not (Test-Path $wimDeployDir)) {
                New-Item -Path $wimDeployDir -ItemType Directory -Force | Out-Null
            }

            foreach ($file in (Get-ChildItem -Path $deploySource -File)) {
                if ($file.Name -eq 'settings.json') {
                    # Skip  -  settings.json is written fresh from CustomSettings.json below
                    # to avoid baking hardcoded placeholder values into the WIM.
                    continue
                }
                Copy-Item -Path $file.FullName -Destination $wimDeployDir -Force
                Write-Host "  [OK] Copied: $($file.Name)" -ForegroundColor Gray
            }

            # Write settings.json directly from the Deploy section of CustomSettings.json.
            # This ensures the WIM always contains the correct share/credentials regardless
            # of what the on-disk source placeholder file contains.
            $settingsDestPath = Join-Path $wimDeployDir 'settings.json'
            $settingsObj | ConvertTo-Json | Set-Content -Path $settingsDestPath -Encoding UTF8
            Write-Host '  [OK] settings.json generated -> X:\Deploy\settings.json (from CustomSettings.json)' -ForegroundColor Gray

            # Optionally export the internal root CA cert(s) into the image and
            # generate Import-RootCerts.ps1 so WinPE trusts internal HTTPS at boot.
            $rootCertImportLine = ''
            if ($RootCACertName) {
                Add-NDTRootCertToImage -Name $RootCACertName -DeployDir $wimDeployDir
                $rootCertImportLine = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File X:\Deploy\Import-RootCerts.ps1'
            }

            # F8 listener (compiled in the pre-flight above).
            if ($f8Exe) {
                Copy-Item -Path $f8Exe -Destination $wimDeployDir -Force
                Write-Host '  [OK] NDTF8.exe (F8 command prompt) -> X:\Deploy\NDTF8.exe' -ForegroundColor Gray
            }

            # Generate StartDeploy.cmd directly into X:\Deploy\ inside the WIM.
            #
            # The MDT / ConfigMgr pattern: the deployment runs in this window and F8
            # opens a command prompt at any time (NDTF8.exe, started first so F8 also
            # works while wpeinit waits for the network). install.ps1 holds the
            # WinPE reboot until every F8 prompt is closed (Wait-F8Shell.ps1).
            # When install.ps1 ends without rebooting (error, X at the launcher's
            # retry prompt) this window drops to a debug shell; EXIT there ends
            # winpeshl, which restarts WinPE.
            #
            # With -PS7 the launcher prepends X:\PowerShell7 to PATH (before NDTF8.exe starts, so
            # F8 prompts inherit it) and prefers
            # pwsh.exe, falling back to Windows PowerShell if pwsh is somehow missing.
            if ($PS7) {
                $startDeployContent = @"
@echo off
title NDT Deploy
set "PATH=X:\PowerShell7;%PATH%"
if exist X:\Deploy\NDTF8.exe start "" X:\Deploy\NDTF8.exe
wpeinit
wpeutil WaitForNetwork
$rootCertImportLine
echo Press F8 for a command prompt - WinPE waits for it to be closed before it restarts.
if exist X:\PowerShell7\pwsh.exe (
    X:\PowerShell7\pwsh.exe -NoLogo -ExecutionPolicy Bypass -File X:\Deploy\install.ps1
) else (
    powershell.exe -NoLogo -ExecutionPolicy Bypass -File X:\Deploy\install.ps1
)
echo.
echo *** NDT debug shell - the deployment script has ended ***
echo pwsh is on PATH (PowerShell 7). F8 opens more prompts. Typing EXIT here restarts WinPE.
cmd.exe /k
"@
            } else {
                $startDeployContent = @"
@echo off
title NDT Deploy
if exist X:\Deploy\NDTF8.exe start "" X:\Deploy\NDTF8.exe
wpeinit
wpeutil WaitForNetwork
$rootCertImportLine
echo Press F8 for a command prompt - WinPE waits for it to be closed before it restarts.
powershell.exe -NoLogo -ExecutionPolicy Bypass -File X:\Deploy\install.ps1
echo.
echo *** NDT debug shell - the deployment script has ended ***
echo F8 opens more prompts. Typing EXIT here restarts WinPE.
cmd.exe /k
"@
            }
            $startDeployDest = Join-Path $wimDeployDir 'StartDeploy.cmd'
            Set-Content -Path $startDeployDest -Value $startDeployContent -Encoding ASCII
            Write-Host '  [OK] StartDeploy.cmd generated -> X:\Deploy\StartDeploy.cmd' -ForegroundColor Gray

            # Generate winpeshl.ini  -  controls what winpeshl.exe runs at PE boot.
            #
            # [LaunchApps] lists what to execute.  startnet.cmd is NOT run when
            # winpeshl.ini is present, so wpeinit must be called from StartDeploy.cmd
            # (which it is).
            #
            # Note: 'DebugShell=Yes' is MDT-specific (requires bddrun.exe) and is NOT
            # a standard WinPE winpeshl.ini option  -  do not add it here.
            $winpeshlContent = @'
[LaunchApps]
%SYSTEMDRIVE%\Deploy\StartDeploy.cmd
'@
            $winpeshlDest = Join-Path $MountDir 'Windows\System32\winpeshl.ini'
            Set-Content -Path $winpeshlDest -Value $winpeshlContent -Encoding ASCII
            Write-Host '  [OK] winpeshl.ini generated -> Windows\System32\winpeshl.ini' -ForegroundColor Gray

            # startnet.cmd fallback  -  only executed when winpeshl.ini is absent.
            # Write a minimal version so that if winpeshl.ini were ever missing the
            # machine still initialises the network; without this it would hang silently.
            $startnetContent = "@echo off`r`nwpeinit`r`n"
            $startnetDest    = Join-Path $MountDir 'Windows\System32\startnet.cmd'
            Set-Content -Path $startnetDest -Value $startnetContent -Encoding ASCII
            Write-Host '  [OK] startnet.cmd (fallback) -> Windows\System32\startnet.cmd' -ForegroundColor Gray

            # Unattend.xml at WIM root  -  display settings only.
            # RunSynchronous is NOT used here; winpeshl.ini is the launcher.
            $unattendDest = Join-Path $MountDir 'Unattend.xml'
            if (Test-Path $unattendSource) {
                Copy-Item -Path $unattendSource -Destination $unattendDest -Force
                Write-Host '  [OK] Unattend.xml -> X:\Unattend.xml (WIM root)' -ForegroundColor Gray
            } else {
                Write-Warning "Unattend.xml not found at: $unattendSource"
            }
        }

        # -- Step 6: Commit WIM and copy to Boot\boot2026.wim --------------------
        Write-Host "`nStep 6: Committing WIM..." -ForegroundColor Cyan

        if ($PSCmdlet.ShouldProcess($MountDir, 'Commit and unmount WIM')) {
            # DISM unmount fails with 0xc1420117 when any process still holds a handle
            # inside the mount directory (antivirus/Search indexer scanning the files
            # just written in Step 5, an open Explorer window, or a lingering .NET
            # file handle). Move the session's working directory out of the mount tree,
            # force a GC to release managed handles, then retry the commit a few times.
            if ((Get-Location).Path -like "$MountDir*") { Set-Location $LocalPath }
            [System.GC]::Collect()
            [System.GC]::WaitForPendingFinalizers()

            $maxAttempts   = 5
            $unmountCommit = $false
            for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
                dism /Unmount-Wim /MountDir:"$MountDir" /Commit
                if ($LASTEXITCODE -eq 0) { $unmountCommit = $true; break }

                if ($attempt -lt $maxAttempts) {
                    Write-Warning "  Unmount attempt $attempt failed (exit $LASTEXITCODE, likely an open handle) - retrying in 10s..."
                    Start-Sleep -Seconds 10
                }
            }
            if (-not $unmountCommit) {
                throw "DISM unmount/commit failed after $maxAttempts attempts (exit $LASTEXITCODE). Close any Explorer window, antivirus scan, or process using '$MountDir' and re-run."
            }
            Write-Host '  [OK] WIM committed and unmounted' -ForegroundColor Green

            $bootDir = Split-Path $wimFile -Parent
            if (-not (Test-Path $bootDir)) { New-Item -Path $bootDir -ItemType Directory -Force | Out-Null }
            Copy-Item -Path $stagingBootWim -Destination $wimFile -Force
            Write-Host "  [OK] boot2026.wim updated: $wimFile" -ForegroundColor Green
        }
        } # end -not RegisterOnly

        # -- Step 7: Update WDS --------------------------------------------------
        if (-not $SkipWDS) {
            Write-Host "`nStep 7: Updating WDS..." -ForegroundColor Cyan

            if ($PSCmdlet.ShouldProcess('WDSServer', 'Stop service, replace boot image, start service')) {
                $wdsImageName = if ($PS7) { 'NDT PE Boot 2026 (PS7 POC)' } else { 'NDT PE Boot 2026' }
                $wimLeaf      = Split-Path $wimFile -Leaf

                # -- Find existing image name via wdsutil output (service must be running) --
                # Get-WdsBootImage is unreliable for FileName matching; parse wdsutil text
                # output instead to get the exact registered display name.
                Write-Host '  Checking for existing boot image...' -ForegroundColor Gray
                $existingImageName = $null
                $wdsRawOutput = (wdsutil /Get-AllImages /ImageType:Boot 2>&1) -join "`n"
                # Each image block starts with "    Image Name:"; split on that boundary.
                foreach ($block in ($wdsRawOutput -split '(?m)(?=^ {4}Image Name:)')) {
                    if ($block -match '(?m)^ {4,}File Name:\s*(\S+)' -and $Matches[1].Trim() -eq $wimLeaf) {
                        if ($block -match '(?m)^ {4}Image Name:\s*(.+)') {
                            $existingImageName = $Matches[1].Trim()
                        }
                    }
                }

                if ($existingImageName) {
                    Write-Host "  Found existing boot image: '$existingImageName' - removing database entry..." -ForegroundColor Gray
                    wdsutil /Remove-Image /Image:"$existingImageName" /ImageType:Boot /Architecture:x64 2>&1 | Out-Null
                } else {
                    Write-Host '  No existing database entry found for this WIM.' -ForegroundColor Gray
                }

                Write-Host '  Stopping WDS service...' -ForegroundColor Gray
                Stop-Service WDSServer -Force
                Write-Host '  [OK] WDS stopped' -ForegroundColor Gray

                # -- Delete physical WIM from WDS image store --------------------------
                # wdsutil /Add-Image copies the WIM to RemoteInstall\Boot\x64\Images\.
                # If that file already exists (even after a Remove-Image) it fails 0x50.
                # Read the RemoteInstall path from the registry; fall back to the default.
                $wdsRoot = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\WDSServer\Parameters' `
                    -Name RootDirectory -ErrorAction SilentlyContinue).RootDirectory
                if (-not $wdsRoot) { $wdsRoot = 'C:\RemoteInstall' }
                $physicalWim = Join-Path $wdsRoot "Boot\x64\Images\$wimLeaf"
                if (Test-Path $physicalWim) {
                    Remove-Item $physicalWim -Force
                    Write-Host "  Deleted physical WIM from store: $physicalWim" -ForegroundColor Gray
                }

                Write-Host '  Adding new boot image...' -ForegroundColor Gray
                $result = wdsutil /Verbose /Add-Image /ImageFile:"$wimFile" /ImageType:Boot /Name:"$wdsImageName" 2>&1
                if ($LASTEXITCODE -ne 0) { throw "wdsutil Add-Image failed: $result" }
                Write-Host '  [OK] Boot image updated in WDS' -ForegroundColor Green

                Write-Host '  Starting WDS service...' -ForegroundColor Gray
                Start-Service WDSServer
                Write-Host '  [OK] WDS started' -ForegroundColor Green

                # Default boot image for BIOS and UEFI clients. Without an x64uefi default, UEFI PXE
                # clients fail with 0xc0000001. The -PS7 POC image never becomes the default.
                if (-not $PS7) {
                    $defaultBootImage = "Boot\x64\Images\$wimLeaf"
                    foreach ($arch in 'x64', 'x64uefi') {
                        $setOut = wdsutil /Set-Server /BootImage:"$defaultBootImage" /Architecture:$arch 2>&1
                        if ($LASTEXITCODE -eq 0) {
                            Write-Host "  [OK] Default boot image ($arch): $defaultBootImage" -ForegroundColor Green
                        } else {
                            Write-Warning "Could not set the WDS default boot image for $arch (exit code $LASTEXITCODE): $(($setOut | Out-String).Trim())"
                        }
                    }
                }
            }
        } else {
            Write-Verbose 'Step 7: WDS update skipped (-SkipWDS).'
        }

        # -- Step 8: Create bootable ISOs ----------------------------------------
        if (-not $SkipISO -and -not $RegisterOnly) {
            Write-Host "`nStep 8: Creating bootable ISOs..." -ForegroundColor Cyan

            if ($PSCmdlet.ShouldProcess($isoFile, 'Build Gen 1 hybrid and Gen 2 UEFI no-prompt ISOs')) {
                # -- 8a: Hybrid BIOS/EFI ISO (Gen 1 + reference-image capture) ----
                # MakeWinPEMedia builds a hybrid ISO whose EFI boot sector
                # (efisys.bin) prompts "Press any key to boot from CD". Fine for
                # interactive Gen 1 boots, but the keypress blocks Gen 2 automation.
                if (Test-Path $isoFile) { Remove-Item -Path $isoFile -Force }

                cmd.exe /c "cd /d `"$winPERoot`" && MakeWinPEMedia.cmd /iso `"$IsoStagingDir`" `"$isoFile`""
                if ($LASTEXITCODE -ne 0) { throw "MakeWinPEMedia.cmd failed (exit $LASTEXITCODE)" }
                Write-Host "  [OK] Gen 1 ISO created: $isoFile" -ForegroundColor Green

                # -- 8b: UEFI-only no-prompt ISO (Gen 2 automation) ---------------
                # Hyper-V Gen 2 is UEFI-only. efisys_noprompt.bin skips the
                # "Press any key to boot from CD" prompt so an unattended Gen 2 VM
                # boots straight into WinPE. Built with oscdimg because
                # MakeWinPEMedia always uses the prompting efisys.bin.
                if (Test-Path $isoFileUefi) { Remove-Item -Path $isoFileUefi -Force }

                $noPromptEfi = Join-Path $env:OSCDImgRoot 'efisys_noprompt.bin'
                if (-not (Test-Path $noPromptEfi)) {
                    throw "efisys_noprompt.bin not found at: $noPromptEfi"
                }
                $oscdimgExe = Join-Path $env:OSCDImgRoot 'oscdimg.exe'
                $mediaRoot  = Join-Path $IsoStagingDir 'media'
                & $oscdimgExe -m -o -u2 -udfver102 "-bootdata:1#pEF,e,b$noPromptEfi" "$mediaRoot" "$isoFileUefi"
                if ($LASTEXITCODE -ne 0) { throw "oscdimg (UEFI no-prompt ISO) failed (exit $LASTEXITCODE)" }
                Write-Host "  [OK] Gen 2 ISO created: $isoFileUefi" -ForegroundColor Green

                Remove-Item -Path $IsoStagingDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host '  [OK] Staging directory cleaned up' -ForegroundColor Gray

                Write-Host ''
                Write-Host '  Gen 1 VM (hybrid ISO, press-any-key prompt):' -ForegroundColor Yellow
                Write-Host "    Set-VMDvdDrive -VMName '<vmname>' -Path '$isoFile'" -ForegroundColor Yellow
                Write-Host '  Gen 2 VM (UEFI no-prompt ISO, unattended):' -ForegroundColor Yellow
                Write-Host "    Set-VMDvdDrive -VMName '<vmname>' -Path '$isoFileUefi'" -ForegroundColor Yellow
            }
        } else {
            Write-Verbose 'Step 8: ISO creation skipped (-SkipISO).'
        }

        Write-Host "`n========================================" -ForegroundColor Green
        Write-Host 'PE build complete!' -ForegroundColor Green
        if ($PS7) {
            Write-Host '  Inside WinPE, pwsh.exe is at X:\PowerShell7\pwsh.exe (and on PATH).' -ForegroundColor Gray
        }
        Write-Host "========================================`n" -ForegroundColor Green

    } catch {
        Write-Error "New-NDTPEImage failed: $_"

        # Attempt to discard a still-mounted WIM. Move out of the mount tree and
        # release managed handles first; if the discard is refused (open handle),
        # fall back to Cleanup-Mountpoints to clear the stale mount registration.
        if (Test-Path $MountDir) {
            if ((Get-Location).Path -like "$MountDir*") { Set-Location $LocalPath }
            [System.GC]::Collect()
            [System.GC]::WaitForPendingFinalizers()

            Write-Warning 'Attempting to discard WIM mount...'
            dism /Unmount-Wim /MountDir:"$MountDir" /Discard 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-Warning 'Discard failed - clearing stale mount points (dism /Cleanup-Mountpoints)...'
                dism /Cleanup-Mountpoints 2>&1 | Out-Null
            }
        }

        throw
    } finally {
        if ($ps7TempZip -and (Test-Path $ps7TempZip)) {
            Remove-Item -Path $ps7TempZip -Force -ErrorAction SilentlyContinue
        }
        if ($f8Exe -and (Test-Path $f8Exe)) {
            Remove-Item -Path $f8Exe -Force -ErrorAction SilentlyContinue
        }
    }
}

#region -- Computer management (CustomSettings.json + Control\Projects) ------

function Get-NDTMachineEntry {
    # Private helper (not exported). Returns every MAC block found in Control\CustomSettings.json
    # plus Control\Projects\**\*.json as objects: MAC (upper case), Key (name as written),
    # SourceFile (relative to Control), Path, Root (parsed file, for write-back) and Value.
    # Duplicates are returned as-is - callers decide. An invalid JSON file throws.
    # Deployment uses Get-NDTMachine (below), which turns duplicates into an error.
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$LocalPath)

    $control = Join-Path $LocalPath 'Control'
    $csPath  = Join-Path $control 'CustomSettings.json'
    if (-not (Test-Path $csPath)) { throw "CustomSettings.json not found at: $csPath" }

    $controlFull = [System.IO.Path]::GetFullPath($control).TrimEnd('\')
    $files = [System.Collections.Generic.List[string]]::new()
    $files.Add([System.IO.Path]::GetFullPath($csPath))
    $projects = Join-Path $controlFull 'Projects'
    if (Test-Path -LiteralPath $projects -PathType Container) {
        Get-ChildItem -LiteralPath $projects -Filter '*.json' -File -Recurse |
            Where-Object { $_.Extension -eq '.json' } |
            Sort-Object FullName |
            ForEach-Object { $files.Add($_.FullName) }
    }

    $macPattern = '^([0-9A-F]{2}:){5}[0-9A-F]{2}$'
    foreach ($file in $files) {
        $rel = $file.Substring($controlFull.Length).TrimStart('\')
        $raw = Get-Content -LiteralPath $file -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        try { $json = $raw | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "Invalid JSON in Control\$rel : $($_.Exception.Message)" }
        if ($null -eq $json -or $json -isnot [System.Management.Automation.PSCustomObject]) {
            throw "Control\$rel must contain a JSON object keyed by MAC address."
        }
        foreach ($prop in $json.PSObject.Properties) {
            if ($prop.Name -notmatch $macPattern) { continue }
            [PSCustomObject]@{
                MAC        = $prop.Name.ToUpper()
                Key        = $prop.Name
                SourceFile = $rel
                Path       = $file
                Root       = $json
                Value      = $prop.Value
            }
        }
    }
}

function Resolve-NDTMachineEntry {
    # Private helper (not exported). The single entry for a MAC; throws if missing or duplicated.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$MAC
    )
    $normalMAC = $MAC.ToUpper()
    $found = @(Get-NDTMachineEntry -LocalPath $LocalPath | Where-Object { $_.MAC -eq $normalMAC })
    if ($found.Count -eq 0) { throw "Computer '$normalMAC' not found in CustomSettings.json or Control\Projects." }
    if ($found.Count -gt 1) {
        throw "Computer '$normalMAC' is defined more than once ($((($found | ForEach-Object { "Control\$($_.SourceFile)" })) -join ', ')). Remove the duplicate first."
    }
    $found[0]
}

function Resolve-NDTProjectFile {
    # Private helper (not exported). Maps a -File value (relative to Control\Projects, .json
    # appended if missing) to a full path; rejects rooted paths and anything escaping Projects.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$File
    )
    $name = $File.Trim()
    if (-not $name) { throw '-File must not be empty.' }
    if ([System.IO.Path]::IsPathRooted($name) -or $name -match '^[\\/]') {
        throw "-File '$File' must be relative to Control\Projects (no drive or leading slash)."
    }
    if ($name -notmatch '\.json$') { $name += '.json' }

    $root = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $LocalPath 'Control') 'Projects')).TrimEnd('\')
    try { $full = [System.IO.Path]::GetFullPath((Join-Path $root $name)) }
    catch { throw "-File '$File' is not a valid path: $($_.Exception.Message)" }
    if (-not $full.StartsWith("$root\", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "-File '$File' resolves outside Control\Projects."
    }
    if ([System.IO.Path]::GetFileName($full) -eq '.json') { throw "-File '$File' has no file name." }
    $full
}

#region -- Runtime lookups (shared with the deploy scripts via install\NDT) ----
# The deploy scripts (WinPE, first boot, step engine) import this module from the share and use
# the functions below, so the rules for finding a machine, its OS, its deploy section and its
# effective settings exist exactly once and Test-NDTDeployment checks what deployment really does.

$script:NDTFinishActions = @('DESKTOP', 'PROMPT', 'REBOOT', 'RESTART', 'SHUTDOWN', 'LOGOFF')

function Get-NDTMemberValue {
    # Private helper (not exported). Reads a named member from a parsed JSON object or a
    # dictionary (a proposed entry); $null when absent.
    param ($InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $p = $InputObject.PSObject.Properties[$Name]
    if ($p) { $p.Value }
}

function Get-NDTMachine {
    <#
    .SYNOPSIS
        All machine blocks of the share as one object keyed by upper-case MAC address.
    .DESCRIPTION
        Merges Control\CustomSettings.json with every Control\Projects\**\*.json. Only MAC-shaped
        keys count. A MAC defined more than once, or an invalid JSON file, is a terminating error:
        deployment must not run on an ambiguous configuration.
    .PARAMETER LocalPath
        Root of the NDT deployment share (Z:\ during deployment). Default: C:\Deploy2026
    .PARAMETER SourceMap
        Optional hashtable filled with MAC -> source file (relative to Control).
    .EXAMPLE
        $src = @{}; $machines = Get-NDTMachine -LocalPath Z:\ -SourceMap $src; $machines.'00:15:5D:02:56:01'
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [hashtable]$SourceMap
    )

    $merged = [ordered]@{}
    $owners = @{}
    $dupes  = [System.Collections.Generic.List[string]]::new()
    foreach ($e in @(Get-NDTMachineEntry -LocalPath $LocalPath)) {
        if ($owners.ContainsKey($e.MAC)) {
            $dupes.Add("  $($e.MAC) in Control\$($owners[$e.MAC]) and Control\$($e.SourceFile)")
            continue
        }
        $owners[$e.MAC] = $e.SourceFile
        $merged[$e.MAC] = $e.Value
    }
    if ($dupes.Count -gt 0) {
        throw "Duplicate MAC address(es) in the machine configuration - each MAC may appear only once:`n$($dupes -join "`n")"
    }
    if ($SourceMap) { foreach ($mac in $owners.Keys) { $SourceMap[$mac] = $owners[$mac] } }

    [PSCustomObject]$merged
}

function Test-NDTInstallDisabled {
    <#
    .SYNOPSIS
        $true when the machine block has "Install": "NO" (WinPE then reboots without touching the disk).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)]$Machine)
    $p = $Machine.PSObject.Properties['Install']
    [bool]($p -and ("$($p.Value)" -eq 'NO'))
}

function Resolve-NDTDeploySection {
    <#
    .SYNOPSIS
        The deploy section (share, credentials, MonitorUrl, FinishAction) that applies to a machine.
    .DESCRIPTION
        A machine block may name its own section in "Deploy"; otherwise the section called 'Deploy'
        is used. Returns Name and Settings (Settings is $null when the section does not exist).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]$Machine,
        [Parameter(Mandatory)]$SectionCatalog
    )
    $override = $Machine.PSObject.Properties['Deploy']
    $name     = if ($override -and $override.Value) { [string]$override.Value } else { 'Deploy' }
    $section  = $SectionCatalog.PSObject.Properties[$name]
    [PSCustomObject]@{ Name = $name; Settings = $(if ($section) { $section.Value } else { $null }) }
}

function Resolve-NDTFinishAction {
    <#
    .SYNOPSIS
        The FinishAction that applies to a machine: its own block, else the deploy section, else DESKTOP.
    .DESCRIPTION
        Upper-cases the value and maps the MDT alias RESTART to REBOOT. An unknown value resolves to
        DESKTOP with Valid = $false (deployment falls back to DESKTOP the same way). Machine is a block
        from Get-NDTMachine or a proposed entry; DeploySection is the Settings of Resolve-NDTDeploySection
        (may be $null). Returns Action, Raw (value as written), Source ('machine', 'deploy section' or
        'default') and Valid.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]$Machine,
        $DeploySection
    )
    $raw = [string](Get-NDTMemberValue $Machine 'FinishAction')
    $source = 'machine'
    if (-not $raw) {
        $raw = [string](Get-NDTMemberValue $DeploySection 'FinishAction')
        $source = 'deploy section'
    }
    if (-not $raw) {
        return [PSCustomObject]@{ Action = 'DESKTOP'; Raw = ''; Source = 'default'; Valid = $true }
    }
    $action = $raw.Trim().ToUpper()
    if ($action -eq 'RESTART') { $action = 'REBOOT' }
    $valid = $action -in $script:NDTFinishActions
    [PSCustomObject]@{ Action = $(if ($valid) { $action } else { 'DESKTOP' }); Raw = $raw; Source = $source; Valid = $valid }
}

function Format-NDTSecret {
    <#
    .SYNOPSIS
        A secret for display: the first 3 characters, the rest as asterisks.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory, Position = 0)][AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    $visible = [Math]::Min(3, $Value.Length)
    $Value.Substring(0, $visible) + ('*' * ($Value.Length - $visible))
}

function New-NDTMonitorHttpClient {
    # PowerShell 7 only. -SkipCertificateCheck only overrides the verdict: Windows still builds the chain
    # first and downloads missing issuers (AIA) and the root list (auto-update). On a machine whose DNS
    # cannot resolve the certificate's AIA host (e.g. an isolated lab before its DNS forwarder exists) each
    # new TLS connection then stalls past the timeout. This client builds the chain from local stores only
    # and accepts any server certificate.
    $chainPolicy = [System.Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
    $chainPolicy.DisableCertificateDownloads = $true
    $chainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck

    # A compiled expression, not a scriptblock: the callback runs on a thread pool thread without a runspace.
    $expr = [System.Linq.Expressions.Expression]
    $parameters = [System.Linq.Expressions.ParameterExpression[]]@(
        $expr::Parameter([object], 'sender'),
        $expr::Parameter([System.Security.Cryptography.X509Certificates.X509Certificate], 'certificate'),
        $expr::Parameter([System.Security.Cryptography.X509Certificates.X509Chain], 'chain'),
        $expr::Parameter([System.Net.Security.SslPolicyErrors], 'errors')
    )
    $acceptAll = $expr::Lambda([System.Net.Security.RemoteCertificateValidationCallback], $expr::Constant($true), $parameters).Compile()

    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.SslOptions.CertificateChainPolicy = $chainPolicy
    $handler.SslOptions.RemoteCertificateValidationCallback = $acceptAll
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(5)
    $client
}

function Send-NDTMonitorProgress {
    <#
    .SYNOPSIS
        Posts one progress update to the NDT Monitor (best-effort; never throws, returns $true when delivered).
    .DESCRIPTION
        Shared by install.ps1 (Phase WinPE, Windows PowerShell 5.1) and Install-NDT.ps1 (Phase Windows,
        PowerShell 7) so the body, the retry and the TLS handling exist once. The monitor commonly uses an
        internal-CA certificate that WinPE does not trust, so for https the certificate check is skipped:
        PS 7 uses one shared HttpClient from New-NDTMonitorHttpClient (no AIA, root auto-update or CRL
        downloads, so a machine without DNS for the certificate's AIA/CDP host does not stall the TLS
        handshake), PS 5.1 the ServicePointManager callback. A cold first connection can still time out,
        so the post is retried. Nothing is posted when MonitorUrl is empty.
        Percent defaults to Completed / Total when not given.
    .PARAMETER Log
        Script block called with (Message, Level). Failures of the last attempt are always reported to it;
        with -LogSuccess every post and every failed attempt is.
    #>
    [CmdletBinding()]
    param (
        [string]$MonitorUrl,
        [string]$Computername = '',
        [string]$MAC = '',
        [Parameter(Mandatory)][ValidateSet('WinPE', 'Windows')][string]$Phase,
        [Parameter(Mandatory)][string]$Status,
        [string]$Description = '',
        [string]$Group = '',
        [string]$StepId = '',
        [int]$Completed = 0,
        [int]$Total = 0,
        [int]$Percent = -1,
        [int]$MaxAttempts = 2,
        [scriptblock]$Log,
        [switch]$LogSuccess
    )
    if ([string]::IsNullOrWhiteSpace($MonitorUrl)) { return $false }
    if ($Percent -lt 0) { $Percent = if ($Total -gt 0) { [int][Math]::Round(($Completed / $Total) * 100) } else { 0 } }
    $uri  = "$($MonitorUrl.TrimEnd('/'))/progress"
    $body = [ordered]@{
        Computername = $Computername
        MAC          = $MAC
        Phase        = $Phase
        Status       = $Status
        Description  = $Description
        Group        = $Group
        StepId       = $StepId
        Completed    = $Completed
        Total        = $Total
        Percent      = $Percent
        Timestamp    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    } | ConvertTo-Json -Compress
    $say = { param([string]$Message, [string]$Level = 'INFO') if ($Log) { $null = & $Log $Message $Level } }

    $usePs7Client = $PSVersionTable.PSVersion.Major -ge 6
    if ($usePs7Client) {
        if (-not $script:NDTMonitorHttpClient) { $script:NDTMonitorHttpClient = New-NDTMonitorHttpClient }
    } else {
        $rest = @{ Uri = $uri; Method = 'Post'; Body = $body; ContentType = 'application/json'; TimeoutSec = 5; ErrorAction = 'Stop' }
        if ($uri -like 'https://*') { [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true } }
    }
    if ($LogSuccess) { & $say "Monitor POST -> $uri | Status=$Status Percent=$Percent% ($Completed/$Total) Step='$StepId'" }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            if ($usePs7Client) {
                $content  = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
                $response = $script:NDTMonitorHttpClient.PostAsync($uri, $content).GetAwaiter().GetResult()
                try { $null = $response.EnsureSuccessStatusCode() } finally { $response.Dispose(); $content.Dispose() }
            } else {
                $null = Invoke-RestMethod @rest
            }
            $sw.Stop()
            if ($LogSuccess) {
                $onAttempt = if ($attempt -gt 1) { " on attempt $attempt/$MaxAttempts" } else { '' }
                & $say "Monitor POST OK <- Status=$Status Percent=$Percent% ($([int]$sw.ElapsedMilliseconds) ms)$onAttempt"
            }
            return $true
        } catch {
            $last = ($attempt -eq $MaxAttempts)
            if ($last -or $LogSuccess) {
                $err = $_.Exception
                if ($err -is [System.Management.Automation.MethodInvocationException] -and $err.InnerException) { $err = $err.InnerException }
                & $say "Monitor POST FAILED (attempt $attempt/$MaxAttempts) <- Status=$Status Percent=$Percent% : $($err.Message)" 'WARN'
            }
            if (-not $last) { Start-Sleep -Milliseconds 500 }
        }
    }
    $false
}

function Resolve-NDTMachineOS {
    <#
    .SYNOPSIS
        The OS key a machine deploys: from its own block, else from the first referenced section that sets one.
    .DESCRIPTION
        Machine is a block from Get-NDTMachine or a proposed entry (dictionary). Returns OsKey and
        Source, or $null when no OS is defined. The key is not checked against OS.json here.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]$Machine,
        [Parameter(Mandatory)]$SectionCatalog
    )
    $os = [string](Get-NDTMemberValue $Machine 'OS')
    if ($os) { return [PSCustomObject]@{ OsKey = $os; Source = 'machine' } }

    $refs = Get-NDTMemberValue $Machine 'Sections'
    if (-not $refs) { return $null }
    $pairs = if ($refs -is [System.Collections.IDictionary]) { @($refs.Keys | ForEach-Object { [PSCustomObject]@{ Name = $_; Value = $refs[$_] } }) } else { @($refs.PSObject.Properties) }
    # Entries starting with _ are comments (parked), as in Test-NDTDeployment.
    $names = @($pairs | Where-Object { -not ([string]$_.Name).StartsWith('_') -and -not ([string]$_.Value).StartsWith('_') } | ForEach-Object { $_.Value })
    foreach ($name in $names) {
        $section = $SectionCatalog.PSObject.Properties[[string]$name]
        $secOs   = if ($section) { [string](Get-NDTMemberValue $section.Value 'OS') } else { '' }
        if ($secOs) { return [PSCustomObject]@{ OsKey = $secOs; Source = "section '$name'" } }
    }
    $null
}

function Resolve-NDTDeployDrive {
    <#
    .SYNOPSIS
        The drive letter the deploy share is mapped to during deployment (default Z:).
    .DESCRIPTION
        Read from the NDTDeployDrive key of the default 'Deploy' section of Sections.json (site-wide: scripts
        derive their paths from the drive they run from, so a per-machine letter is not supported). Accepts
        Z, Z: or Z:\ in any case and returns Z:. Absent = Z:. A, B, C, S and X are refused: WinPE is X:, the
        install puts the Windows partition on C: and the EFI partition on S:. An invalid value resolves to
        Z: with Valid = $false. Section is the deploy section's settings (may be $null).
        Returns Drive, Raw (value as written), Valid and Error.
    #>
    [CmdletBinding()]
    param ($Section)
    $raw = [string](Get-NDTMemberValue $Section 'NDTDeployDrive')
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [PSCustomObject]@{ Drive = 'Z:'; Raw = ''; Valid = $true; Error = '' }
    }
    if ($raw.Trim() -notmatch '^([A-Za-z]):?\\?$') {
        return [PSCustomObject]@{ Drive = 'Z:'; Raw = $raw; Valid = $false; Error = "NDTDeployDrive '$raw' is not a drive letter (use e.g. Z:)." }
    }
    $letter = $Matches[1].ToUpper()
    if ($letter -in 'A', 'B', 'C', 'S', 'X') {
        return [PSCustomObject]@{ Drive = 'Z:'; Raw = $raw; Valid = $false; Error = "NDTDeployDrive '$raw' is reserved (A, B, C, S and X are used by WinPE and the install)." }
    }
    [PSCustomObject]@{ Drive = "${letter}:"; Raw = $raw; Valid = $true; Error = '' }
}

function Resolve-NDTSharePath {
    <#
    .SYNOPSIS
        Full path of a share-relative path from a control file (e.g. \Applications\App\install.ps1).
    .DESCRIPTION
        Control files hold backslash-rooted share-relative paths; a leading drive letter that is the drive the
        share is mapped to (the root passed in LocalPath when that is a drive root such as Y:\, or the
        default Z:) is accepted and ignored. A path on any other drive is already a full path and is
        returned unchanged. Pure string handling: the drive does not have to exist. Returns $null for an
        empty path.
    .PARAMETER LocalPath
        Root of the NDT deployment share (the mapped drive, Z:\ by default, during deployment). Default: C:\Deploy2026
    .EXAMPLE
        Resolve-NDTSharePath '\Applications\App\install.ps1' -LocalPath Z:\    # Z:\Applications\App\install.ps1
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, Position = 0)][AllowNull()][AllowEmptyString()][string]$Path,
        [string]$LocalPath = 'C:\Deploy2026'
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $p = $Path.Trim()
    $rootDrive = if ($LocalPath -match '^([A-Za-z]:)\\?$') { $Matches[1] } else { $null }
    if ($p -match '^([A-Za-z]:)') {
        $d = $Matches[1]
        if ($d -ine 'Z:' -and -not ($rootDrive -and $d -ieq $rootDrive)) { return $p }
        $p = $p.Substring(2)
    }
    $LocalPath.TrimEnd('\') + '\' + $p.TrimStart('\', '/')
}

function Resolve-NDTOsImage {
    <#
    .SYNOPSIS
        The image a machine deploys: OS key, WIM path, WIM index and optional unattend template.
    .DESCRIPTION
        Builds on Resolve-NDTMachineOS and adds the OS.json lookup. Index defaults to 1 when the entry has
        none. Returns $null when the machine has no OS; otherwise an object whose Error is empty when the
        OS key exists in OS.json and has a Path. WimPath and UnattendPath are full paths under LocalPath;
        UnattendPath is $null when the OS entry has no Unattend key (use the default template then) and is
        not checked for existence. Found is $true when the key exists in OS.json.
    .PARAMETER OsCatalog
        Parsed OS.json. Read from Control\OS.json under LocalPath when omitted.
    .PARAMETER LocalPath
        Root of the NDT deployment share (Z:\ during deployment). Default: C:\Deploy2026
    .OUTPUTS
        PSCustomObject: OsKey, Source, Found, Error, WimRelPath, WimPath, Index, Unattend, UnattendPath.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]$Machine,
        [Parameter(Mandatory)]$SectionCatalog,
        $OsCatalog,
        [string]$LocalPath = 'C:\Deploy2026'
    )
    $os = Resolve-NDTMachineOS -Machine $Machine -SectionCatalog $SectionCatalog
    if (-not $os) { return $null }

    $result = [PSCustomObject]@{
        OsKey = $os.OsKey; Source = $os.Source; Found = $false; Error = ''
        WimRelPath = $null; WimPath = $null; Index = 1; Unattend = $null; UnattendPath = $null
    }
    if ($null -eq $OsCatalog) {
        $osFile = Resolve-NDTSharePath 'Control\OS.json' -LocalPath $LocalPath
        try { $OsCatalog = Get-Content -LiteralPath $osFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch { $result.Error = "Could not read $osFile : $($_.Exception.Message)"; return $result }
    }
    $entry = $OsCatalog.PSObject.Properties[$os.OsKey]
    if (-not $entry) { $result.Error = "OS '$($os.OsKey)' ($($os.Source)) not found in OS.json."; return $result }
    $result.Found = $true

    $wimRel = [string](Get-NDTMemberValue $entry.Value 'Path')
    if (-not $wimRel) { $result.Error = "No Path specified for OS '$($os.OsKey)' in OS.json."; return $result }
    $result.WimRelPath = $wimRel
    $result.WimPath    = Resolve-NDTSharePath $wimRel -LocalPath $LocalPath
    $index = Get-NDTMemberValue $entry.Value 'Index'
    if ($index) { $result.Index = $index }
    $unattend = [string](Get-NDTMemberValue $entry.Value 'Unattend')
    if ($unattend) {
        $result.Unattend     = $unattend
        $result.UnattendPath = Resolve-NDTSharePath $unattend -LocalPath $LocalPath
    }
    $result
}

function Get-NDTEffectiveSetting {
    <#
    .SYNOPSIS
        Flat settings for a machine: its own keys win, then referenced sections in listed order, then @Key references resolved.
    .DESCRIPTION
        Returns Settings (hashtable), Sections (label -> section data, in listed order), Notes and
        Warnings (strings for the caller to log).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]$Machine,
        [Parameter(Mandatory)]$SectionCatalog
    )
    $settings = @{}
    $loaded   = [ordered]@{}
    $notes    = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    foreach ($p in $Machine.PSObject.Properties) {
        if ($p.Name -notin 'Sections', 'DeploymentGroups', 'DeploymentGroups_legacy') { $settings[$p.Name] = $p.Value }
    }

    $refs = $Machine.PSObject.Properties['Sections']
    if ($refs -and $refs.Value) {
        foreach ($sp in $refs.Value.PSObject.Properties) {
            if ($sp.Name.StartsWith('_') -or ([string]$sp.Value).StartsWith('_')) {
                $notes.Add("Ignored (comment): section $($sp.Name) -> $($sp.Value)")
                continue
            }
            $section = $SectionCatalog.PSObject.Properties[[string]$sp.Value]
            if ($section) {
                $loaded[$sp.Name] = $section.Value
                $notes.Add("Loaded section: $($sp.Name) -> $($sp.Value)")
            } else {
                $warnings.Add("Section reference '$($sp.Value)' not found for $($sp.Name)")
            }
        }
    }
    foreach ($section in $loaded.GetEnumerator()) {
        foreach ($p in $section.Value.PSObject.Properties) {
            if (-not $settings.ContainsKey($p.Name)) { $settings[$p.Name] = $p.Value }
        }
    }

    foreach ($key in @($settings.Keys)) {
        $val = $settings[$key]
        if ($val -is [string] -and $val.StartsWith('@')) {
            $refKey = $val.Substring(1)
            if ($settings.ContainsKey($refKey)) {
                $settings[$key] = $settings[$refKey]
                $notes.Add("Resolved reference: $key -> $refKey")
            } else {
                $warnings.Add("Unresolved reference '@$refKey' for key '$key'")
            }
        }
    }

    [PSCustomObject]@{ Settings = $settings; Sections = $loaded; Notes = $notes.ToArray(); Warnings = $warnings.ToArray() }
}

function ConvertTo-NDTProcessArgument {
    # Private helper (not exported). Quotes one value for a Windows command line (Start-Process
    # -ArgumentList joins an array without quoting, so the string is built by hand).
    param([AllowEmptyString()][string]$Value)
    $v = $Value -replace '(\\*)"', '$1$1\"'
    $v = $v -replace '(\\+)$', '$1$1'
    '"' + $v + '"'
}

function Invoke-NDTPEScript {
    <#
    .SYNOPSIS
        Runs one share script in WinPE (Windows PowerShell 5.1, or cmd.exe for .cmd/.bat).
    .DESCRIPTION
        Used by install.ps1 for PostPEScript entries and by Invoke-NDTPEGroup. The script shares the
        console (DISM progress stays visible). Returns the exit code, or $null when the script is not found.
    .PARAMETER Path
        Share-relative path starting with a backslash, or a drive-qualified path (Z:\...).
    .PARAMETER ShareRoot
        Drive the share-relative path is rooted at. Default: Z:
    .PARAMETER ScriptParams
        Named parameters passed to a .ps1 script (values are passed as strings).
    .PARAMETER Log
        Script block called with (Message, Level); default is the console.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$ShareRoot = 'Z:',
        [hashtable]$ScriptParams = @{},
        [scriptblock]$Log
    )
    $say = {
        param([string]$Message, [string]$Level = 'INFO')
        if ($Log) { $null = & $Log $Message $Level } elseif ($Level -eq 'WARN') { Write-Warning $Message } else { Write-Host $Message }
    }
    $full = Resolve-NDTSharePath $Path -LocalPath $ShareRoot
    if (-not (Test-Path -LiteralPath $full)) {
        & $say "WARNING: script not found: $full" 'WARN'
        return $null
    }
    & $say "Running: $full" 'INFO'

    $ext = [System.IO.Path]::GetExtension($full).ToLower()
    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $exe     = 'cmd.exe'
        $cmdArgs = '/c "' + (ConvertTo-NDTProcessArgument $full) + '"'
    } else {
        $exe     = 'powershell.exe'
        $cmdArgs = '-NoProfile -ExecutionPolicy Bypass -File ' + (ConvertTo-NDTProcessArgument $full)
        foreach ($name in $ScriptParams.Keys) {
            $cmdArgs += " -$name " + (ConvertTo-NDTProcessArgument ([string]$ScriptParams[$name]))
        }
    }
    $proc = Start-Process -FilePath $exe -ArgumentList $cmdArgs -NoNewWindow -Wait -PassThru
    $code = [int]$proc.ExitCode
    & $say "Exit code $code ($Path)" 'INFO'
    return $code
}

function Invoke-NDTPEGroup {
    <#
    .SYNOPSIS
        Runs the Script steps of one DeploymentGroups.json group in WinPE (Windows PowerShell 5.1).
    .DESCRIPTION
        Shared by install.ps1 for two things: the PostPEScript group entries (run after the image is
        applied) and the WinPE steps that continue a reference-image session after sysprep (capture,
        move, wipe). Each step's action is looked up in DeploymentActions.json; its Parameters are
        resolved from -Settings (the machine's effective settings). Reboot, AutoLogon, WindowsUpdate
        and Pause steps are skipped with a warning. Output of the scripts goes to the console.

        With -StateFile (install-steps.json of the deployment) completed steps are skipped and each
        finished step is recorded under the same Group_Step id the first-boot step engine uses.
        With -WinPEOnly only steps whose action has "Phase": "WinPE" are run.
        With -StopOnFailure a failing step ends the group (Stopped = $true) unless its action has
        "ContinueOnError": true, so a later destructive step (wipe) never follows a failed capture.
    .OUTPUTS
        PSCustomObject: Found, Ran, Skipped, Failed, Stopped.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$GroupName,
        [Parameter(Mandatory)]$GroupCatalog,
        [Parameter(Mandatory)]$ActionCatalog,
        [Parameter(Mandatory)][hashtable]$Settings,
        [string]$ShareRoot = 'Z:',
        [string]$StateFile,
        [switch]$WinPEOnly,
        [switch]$StopOnFailure,
        [scriptblock]$Log,
        [scriptblock]$OnStep
    )
    $say = {
        param([string]$Message, [string]$Level = 'INFO')
        if ($Log) { $null = & $Log $Message $Level } elseif ($Level -eq 'WARN') { Write-Warning $Message } else { Write-Host $Message }
    }
    $result = [pscustomobject]@{ Found = $false; Ran = 0; Skipped = 0; Failed = 0; Stopped = $false }

    $group = $GroupCatalog.PSObject.Properties[$GroupName]
    if (-not $group) { return $result }
    $result.Found = $true

    $completed = @()
    $details   = @()
    if ($StateFile -and (Test-Path -LiteralPath $StateFile)) {
        try {
            $state     = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            $completed = @($state.CompletedSteps | Where-Object { $_ })
            if ($state.StepDetails) { $details = @($state.StepDetails) }
        } catch {
            & $say "WARNING: could not read $StateFile : $($_.Exception.Message)" 'WARN'
        }
    }

    # Steps this run is responsible for (for the progress counter).
    $candidates = @()
    foreach ($sp in $group.Value.PSObject.Properties) {
        if ($sp.Name.StartsWith('_')) { continue }
        $act = $ActionCatalog.PSObject.Properties[[string]$sp.Value.Reference]
        if ($WinPEOnly -and (-not $act -or (Get-NDTMemberValue -InputObject $act.Value -Name 'Phase') -ne 'WinPE')) { continue }
        $candidates += "${GroupName}_$($sp.Name)"
    }
    $doneCount = @($candidates | Where-Object { $completed -contains $_ }).Count

    & $say "Group: $GroupName" 'INFO'
    foreach ($sp in $group.Value.PSObject.Properties) {
        $stepName = $sp.Name
        if ($stepName.StartsWith('_')) { continue }
        $stepId = "${GroupName}_$stepName"
        $ref    = [string]$sp.Value.Reference
        $desc   = [string]$sp.Value.Description
        $action = $ActionCatalog.PSObject.Properties[$ref]
        if (-not $action) {
            & $say "WARNING: step '$stepName' in group '$GroupName': reference '$ref' not found in DeploymentActions.json" 'WARN'
            continue
        }
        $a = $action.Value
        if ($WinPEOnly -and (Get-NDTMemberValue -InputObject $a -Name 'Phase') -ne 'WinPE') {
            # Not a WinPE step, so it is never run here. Say whether the first-boot engine already did it.
            # Not counted in Skipped: that counter is the number of WinPE steps handled (install.ps1 errors out at 0).
            if ($completed -contains $stepId) {
                & $say "[$stepName] $desc - already completed in Windows (recorded in install-steps.json)" 'INFO'
            } else {
                & $say "[$stepName] $desc - not completed in install-steps.json, but not run in WinPE: action '$ref' has no `"Phase`": `"WinPE`" (it runs on first boot if group '$GroupName' is in DeploymentGroups)" 'INFO'
            }
            continue
        }
        if ($completed -contains $stepId) {
            & $say "[$stepName] $desc - already completed, skipping" 'INFO'
            $result.Skipped++
            continue
        }
        $type = Get-NDTMemberValue -InputObject $a -Name 'Type'
        if ($type -in 'Reboot', 'AutoLogon', 'WindowsUpdate', 'Pause') {
            & $say "WARNING: step '$stepName' in group '$GroupName': '$type' is not supported in WinPE - skipped" 'WARN'
            continue
        }
        $scriptRel = [string](Get-NDTMemberValue -InputObject $a -Name 'Script')
        if (-not $scriptRel) {
            & $say "WARNING: step '$stepName' in group '$GroupName': '$ref' has no Script - skipped" 'WARN'
            continue
        }

        $scriptParams = @{}
        foreach ($paramName in @(Get-NDTMemberValue -InputObject $a -Name 'Parameters')) {
            if (-not $paramName) { continue }
            if ($Settings.ContainsKey($paramName)) { $scriptParams[$paramName] = $Settings[$paramName] }
            else { & $say "  parameter '$paramName' not set in machine configuration or any referenced section - using the script default" 'INFO' }
        }

        & $say "[$stepName] $desc" 'INFO'
        if ($OnStep) { & $OnStep $desc $doneCount $candidates.Count }
        $code   = Invoke-NDTPEScript -Path $scriptRel -ShareRoot $ShareRoot -ScriptParams $scriptParams -Log $Log
        $failed = ($null -eq $code) -or ($code -notin 0, 3010, 1641)
        $result.Ran++

        if ($failed) {
            $result.Failed++
            $continueOnError = Get-NDTMemberValue -InputObject $a -Name 'ContinueOnError'
            if ($StopOnFailure -and $continueOnError -ne $true) {
                & $say "ERROR: step '$stepName' ($ref) failed - stopping group '$GroupName'" 'ERROR'
                $result.Stopped = $true
                return $result
            }
            & $say "Step '$stepName' failed - continuing with the next step" 'WARN'
        }

        $doneCount++
        if ($StateFile) {
            $completed += $stepId
            $details   += @{ StepId = $stepId; Application = $ref }
            try {
                @{ CompletedSteps = $completed; StepDetails = $details; LastUpdated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
                    ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8 -ErrorAction Stop
            } catch {
                # Expected after a step that wiped the disk.
                & $say "Step state not written ($StateFile): $($_.Exception.Message)" 'INFO'
            }
        }
    }
    $result
}

#endregion

function Get-NDTComputer {
    <#
    .SYNOPSIS
        Retrieves computer entries from CustomSettings.json and Control\Projects\**\*.json.
    .DESCRIPTION
        Each entry carries a SourceFile property (path relative to Control) naming the file
        that holds it. A MAC defined more than once is returned for each definition and a
        warning is written - deployment refuses to run until the duplicate is removed.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER MAC
        Return only the entry with this MAC address.
    .PARAMETER Computername
        Return only entries matching this computer name.
    .EXAMPLE
        Get-NDTComputer
    .EXAMPLE
        Get-NDTComputer -MAC '00:15:5D:02:56:01'
    .EXAMPLE
        Get-NDTComputer -Computername srv02
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$MAC,
        [Parameter()]
        [string]$Computername
    )

    $all = @(Get-NDTMachineEntry -LocalPath $LocalPath)
    foreach ($dup in ($all | Group-Object MAC | Where-Object Count -gt 1)) {
        Write-Warning "Duplicate MAC $($dup.Name) in: $(($dup.Group | ForEach-Object { "Control\$($_.SourceFile)" }) -join ', ')"
    }

    $entries = $all | ForEach-Object {
        $obj = [ordered]@{ MAC = $_.MAC; SourceFile = $_.SourceFile }
        foreach ($prop in $_.Value.PSObject.Properties) { $obj[$prop.Name] = $prop.Value }
        [PSCustomObject]$obj
    }

    if ($MAC)          { $entries = $entries | Where-Object { $_.MAC -eq $MAC.ToUpper() } }
    if ($Computername) { $entries = $entries | Where-Object { $_.Computername -eq $Computername } }

    $entries
}

function ConvertTo-NDTMac {
    # Normalises to upper-case colon-separated form; throws on anything that is not 6 hex octets.
    param([Parameter(Mandatory)][string]$MAC)
    $hex = ($MAC.Trim() -replace '[:\-\.]', '').ToUpper()
    if ($hex -notmatch '^[0-9A-F]{12}$') { throw "Invalid MAC address '$MAC'. Expected 6 hex octets, e.g. 00:15:5D:02:56:01." }
    (($hex -split '(.{2})' | Where-Object { $_ }) -join ':')
}

function Add-NDTComputer {
    <#
    .SYNOPSIS
        Adds a new computer entry to CustomSettings.json, or to a file under Control\Projects.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER File
        Target file relative to Control\Projects (e.g. 'ProjectA\web-tier'); '.json' is appended
        if missing and folders/file are created as needed. Rooted paths and paths escaping
        Control\Projects are rejected. Default: Control\CustomSettings.json.
    .PARAMETER MAC
        MAC address of the computer (colon-separated, any case).
    .PARAMETER Computername
        Target computer name.
    .PARAMETER OS
        OS key from OS.json to deploy. May be omitted when a referenced section in -Sections defines OS.
    .PARAMETER IPAddress
        Static IP in CIDR notation (e.g. 10.0.3.22/24), or 'DHCP'.
    .PARAMETER DefaultGateway
        Default gateway IP. Overrides any value from the NetworkSettings section.
    .PARAMETER DNSServers
        DNS server IP(s), comma- or semicolon-separated. Overrides the NetworkSettings section.
    .PARAMETER LocalAdmin
        Local administrator password (stored as plain text in CustomSettings.json).
    .PARAMETER Sections
        Dictionary of section references, e.g. @{ Locale = 'Sweden'; ADSettings = 'ADJoinCorp' }.
        Pass [ordered]@{} to control precedence (first section wins on overlapping keys).
    .PARAMETER DeploymentGroups
        Ordered array of deployment group names from DeploymentGroups.json.
    .PARAMETER FinishAction
        What happens when deployment ends: DESKTOP (default), PROMPT, REBOOT (alias RESTART), SHUTDOWN, LOGOFF.
        Overrides FinishAction in the deploy section of Sections.json.
    .PARAMETER Install
        YES or NO. NO writes "Install": "NO" so WinPE reboots without touching the disk.
    .PARAMETER Properties
        Hashtable of arbitrary extra key-value pairs to include in the entry.
    .PARAMETER InputObject
        An existing entry (as returned by Get-NDTComputer) to clone. All of its
        values are copied to the new entry; any explicitly supplied parameter
        (e.g. -MAC, -Computername, -IPAddress) overrides the cloned value.
    .EXAMPLE
        Add-NDTComputer -MAC '00:15:5D:02:56:05' -Computername srv05 -OS WIN2025DCG `
            -IPAddress '10.0.3.25/24' -DeploymentGroups 'General Settings','SMC' `
            -Sections @{ Locale = 'Sweden'; NetworkSettings = 'NicAuto'; ADSettings = 'ADJoinCorp' }
    .EXAMPLE
        Get-NDTComputer -MAC '00:15:5D:02:40:1C' |
            Add-NDTComputer -MAC '00:15:5D:02:40:99' -Computername NDT03 -IPAddress '10.0.3.99/24'
        Clones the NDT01 entry into a new machine, replacing only the unique fields.
    .EXAMPLE
        Add-NDTComputer -File 'ProjectA\sql01' -MAC '00:15:5D:02:56:06' -Computername sql01 -OS WIN2025DCG
        Writes the entry to Control\Projects\ProjectA\sql01.json instead of CustomSettings.json.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Manual')]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [string]$File,
        [Parameter(Mandatory)]
        [string]$MAC,
        [Parameter(Mandatory, ValueFromPipeline, ParameterSetName = 'Clone')]
        [psobject]$InputObject,
        [Parameter(Mandatory, ParameterSetName = 'Manual')]
        [Parameter(ParameterSetName = 'Clone')]
        [string]$Computername,
        [Parameter(ParameterSetName = 'Manual')]
        [Parameter(ParameterSetName = 'Clone')]
        [string]$OS,
        [Parameter()]
        [string]$IPAddress,
        [Parameter()]
        [string]$DefaultGateway,
        [Parameter()]
        [string]$DNSServers,
        [Parameter()]
        [string]$LocalAdmin,
        [Parameter()]
        [System.Collections.IDictionary]$Sections,
        [Parameter()]
        [string[]]$DeploymentGroups,
        [Parameter()]
        [ValidateSet('DESKTOP', 'PROMPT', 'REBOOT', 'RESTART', 'SHUTDOWN', 'LOGOFF')]
        [string]$FinishAction,
        [Parameter()]
        [ValidateSet('YES', 'NO')]
        [string]$Install,
        [Parameter()]
        [hashtable]$Properties
    )

    process {
        $path = Join-Path $LocalPath 'Control\CustomSettings.json'
        if (-not (Test-Path $path)) { throw "CustomSettings.json not found at: $path" }

        $normalMAC  = ConvertTo-NDTMac $MAC
        $targetPath = if ($PSBoundParameters.ContainsKey('File')) { Resolve-NDTProjectFile -LocalPath $LocalPath -File $File } else { $path }

        # Uniqueness is checked across CustomSettings.json and every Projects file.
        $existing = @(Get-NDTMachineEntry -LocalPath $LocalPath | Where-Object { $_.MAC -eq $normalMAC })
        if ($existing.Count -gt 0) {
            throw "Computer '$normalMAC' already exists (Control\$($existing[0].SourceFile)). Use Set-NDTComputer to update it."
        }

        $settings = $null
        if (Test-Path -LiteralPath $targetPath) {
            $raw = Get-Content -LiteralPath $targetPath -Raw
            if (-not [string]::IsNullOrWhiteSpace($raw)) { $settings = $raw | ConvertFrom-Json }
        }
        if ($null -eq $settings) { $settings = [PSCustomObject]@{} }

        $entry = [ordered]@{}
        if ($InputObject) {
            foreach ($prop in $InputObject.PSObject.Properties) {
                if ($prop.Name -in 'MAC', 'SourceFile') { continue }   # MAC is the key; SourceFile is read-only metadata
                $entry[$prop.Name] = $prop.Value
            }
        }
        if ($PSBoundParameters.ContainsKey('OS') -and $OS)     { $entry.OS              = $OS }
        if ($PSBoundParameters.ContainsKey('Computername'))    { $entry.Computername    = $Computername }
        if ($PSBoundParameters.ContainsKey('IPAddress'))       { $entry.IPAddress       = $IPAddress }
        if ($PSBoundParameters.ContainsKey('DefaultGateway'))  { $entry.DefaultGateway  = $DefaultGateway }
        if ($PSBoundParameters.ContainsKey('DNSServers'))      { $entry.DNSServers      = $DNSServers }
        if ($PSBoundParameters.ContainsKey('LocalAdmin'))      { $entry.AdminPassword   = $LocalAdmin }
        if ($PSBoundParameters.ContainsKey('Sections'))        { $entry.Sections        = $Sections }
        if ($PSBoundParameters.ContainsKey('DeploymentGroups')) { $entry.DeploymentGroups = $DeploymentGroups }
        if ($PSBoundParameters.ContainsKey('FinishAction'))    { $entry.FinishAction    = $FinishAction.ToUpper() }
        if ($PSBoundParameters.ContainsKey('Install'))         { $entry.Install         = $Install.ToUpper() }
        if ($PSBoundParameters.ContainsKey('Properties')) {
            foreach ($kv in $Properties.GetEnumerator()) { $entry[$kv.Key] = $kv.Value }
        }

        $sectionsFile = Join-Path $LocalPath 'Control\Sections.json'
        $sectionCatalog = if (Test-Path $sectionsFile) { Get-Content $sectionsFile -Raw | ConvertFrom-Json } else { [PSCustomObject]@{} }
        if (-not (Resolve-NDTMachineOS -Machine $entry -SectionCatalog $sectionCatalog)) {
            throw 'No OS specified: pass -OS, or reference a section (-Sections) that defines OS.'
        }

        if ($PSCmdlet.ShouldProcess($normalMAC, 'Add computer entry')) {
            $targetDir = Split-Path -Parent $targetPath
            if (-not (Test-Path -LiteralPath $targetDir)) { $null = New-Item -ItemType Directory -Path $targetDir -Force }
            $settings | Add-Member -MemberType NoteProperty -Name $normalMAC -Value ([PSCustomObject]$entry)
            $settings | ConvertTo-NDTJson -Depth 10 | Set-Content -LiteralPath $targetPath -Encoding UTF8
            Write-Verbose "Added computer '$normalMAC' ($($entry.Computername))."
            if ($entry.Computername) { Remove-NDTProgress -Computername $entry.Computername -LocalPath $LocalPath }
            Get-NDTComputer -LocalPath $LocalPath -MAC $normalMAC
        }
    }
}

function Set-NDTComputer {
    <#
    .SYNOPSIS
        Updates an existing computer entry in whichever file holds it (CustomSettings.json or
        Control\Projects\**\*.json). Refuses if the MAC is defined more than once.
        Only parameters that are explicitly supplied are changed.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER MAC
        MAC address of the computer entry to update.
    .PARAMETER IPAddress
        Static IP in CIDR notation (e.g. 10.0.3.22/24), or 'DHCP'.
    .PARAMETER DefaultGateway
        Default gateway IP. Overrides any value from the NetworkSettings section.
    .PARAMETER DNSServers
        DNS server IP(s), comma- or semicolon-separated. Overrides the NetworkSettings section.
    .PARAMETER Install
        Deployment safeguard: 'no' disables imaging for this machine (WinPE reboots without
        touching the disk); 'yes' deploys normally. Valid values: yes, no.
    .PARAMETER FinishAction
        What happens when deployment ends: DESKTOP (default), PROMPT, REBOOT (alias RESTART), SHUTDOWN, LOGOFF.
        Overrides FinishAction in the deploy section of Sections.json.
    .PARAMETER Properties
        Hashtable of arbitrary extra key-value pairs to set or add.
    .EXAMPLE
        Set-NDTComputer -MAC '00:15:5D:02:56:01' -DeploymentGroups 'General Settings','SMC','SQL2025'
    .EXAMPLE
        Set-NDTComputer -MAC '00:15:5D:02:56:01' -Install no
    .EXAMPLE
        Set-NDTComputer -MAC '00:15:5D:02:56:01' -FinishAction PROMPT
    .EXAMPLE
        Set-NDTComputer -MAC '00:15:5D:02:56:01' -Properties @{ SQLServer = 'SQL2026' }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$MAC,
        [Parameter()]
        [string]$Computername,
        [Parameter()]
        [string]$OS,
        [Parameter()]
        [string]$IPAddress,
        [Parameter()]
        [string]$DefaultGateway,
        [Parameter()]
        [string]$DNSServers,
        [Parameter()]
        [string]$LocalAdmin,
        [Parameter()]
        [ValidateSet('yes', 'no')]
        [string]$Install,
        [Parameter()]
        [hashtable]$Sections,
        [Parameter()]
        [string[]]$DeploymentGroups,
        [Parameter()]
        [ValidateSet('DESKTOP', 'PROMPT', 'REBOOT', 'RESTART', 'SHUTDOWN', 'LOGOFF')]
        [string]$FinishAction,
        [Parameter()]
        [hashtable]$Properties
    )

    $found    = Resolve-NDTMachineEntry -LocalPath $LocalPath -MAC $MAC
    $path     = $found.Path
    $normalMAC = $found.MAC
    $settings = $found.Root
    $entry    = $settings.PSObject.Properties[$found.Key]

    if ($PSCmdlet.ShouldProcess($normalMAC, 'Update computer entry')) {
        # Sets a property, adding it when the entry does not have it yet.
        $setValue = {
            param([string]$Name, $Value)
            if ($entry.Value.PSObject.Properties[$Name]) { $entry.Value.PSObject.Properties[$Name].Value = $Value }
            else { $entry.Value | Add-Member -MemberType NoteProperty -Name $Name -Value $Value }
        }
        if ($PSBoundParameters.ContainsKey('Computername'))   { & $setValue 'Computername'   $Computername }
        if ($PSBoundParameters.ContainsKey('OS'))             { & $setValue 'OS'             $OS }
        if ($PSBoundParameters.ContainsKey('IPAddress'))      { & $setValue 'IPAddress'      $IPAddress }
        if ($PSBoundParameters.ContainsKey('LocalAdmin'))     { & $setValue 'AdminPassword'  $LocalAdmin }
        if ($PSBoundParameters.ContainsKey('Install')) {
            if ($entry.Value.PSObject.Properties['Install']) { $entry.Value.Install = $Install }
            else { $entry.Value | Add-Member -MemberType NoteProperty -Name 'Install' -Value $Install }
        }
        if ($PSBoundParameters.ContainsKey('Sections'))       { & $setValue 'Sections'       $Sections }
        if ($PSBoundParameters.ContainsKey('DeploymentGroups')){ & $setValue 'DeploymentGroups' $DeploymentGroups }
        if ($PSBoundParameters.ContainsKey('FinishAction')) {
            if ($entry.Value.PSObject.Properties['FinishAction']) { $entry.Value.FinishAction = $FinishAction.ToUpper() }
            else { $entry.Value | Add-Member -MemberType NoteProperty -Name 'FinishAction' -Value $FinishAction.ToUpper() }
        }
        if ($PSBoundParameters.ContainsKey('DefaultGateway')) {
            if ($entry.Value.PSObject.Properties['DefaultGateway']) { $entry.Value.DefaultGateway = $DefaultGateway }
            else { $entry.Value | Add-Member -MemberType NoteProperty -Name 'DefaultGateway' -Value $DefaultGateway }
        }
        if ($PSBoundParameters.ContainsKey('DNSServers')) {
            if ($entry.Value.PSObject.Properties['DNSServers']) { $entry.Value.DNSServers = $DNSServers }
            else { $entry.Value | Add-Member -MemberType NoteProperty -Name 'DNSServers' -Value $DNSServers }
        }
        if ($PSBoundParameters.ContainsKey('Properties')) {
            foreach ($kv in $Properties.GetEnumerator()) {
                if ($entry.Value.PSObject.Properties[$kv.Key]) {
                    $entry.Value.PSObject.Properties[$kv.Key].Value = $kv.Value
                } else {
                    $entry.Value | Add-Member -MemberType NoteProperty -Name $kv.Key -Value $kv.Value
                }
            }
        }
        $settings | ConvertTo-NDTJson -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
        Write-Verbose "Updated computer '$normalMAC'."
        Get-NDTComputer -LocalPath $LocalPath -MAC $normalMAC
    }
}

function Remove-NDTComputer {
    <#
    .SYNOPSIS
        Removes a computer entry from whichever file holds it (CustomSettings.json or
        Control\Projects\**\*.json). Refuses if the MAC is defined more than once. A Projects
        file is never deleted - removing its last MAC leaves it as {}.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER MAC
        MAC address of the computer entry to remove.
    .EXAMPLE
        Remove-NDTComputer -MAC '00:15:5D:02:56:01'
    .EXAMPLE
        Get-NDTComputer -Computername srv02 | Remove-NDTComputer
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$MAC
    )

    $found     = Resolve-NDTMachineEntry -LocalPath $LocalPath -MAC $MAC
    $path      = $found.Path
    $normalMAC = $found.MAC
    $settings  = $found.Root

    $computername = $found.Value.Computername

    if ($PSCmdlet.ShouldProcess($normalMAC, 'Remove computer entry')) {
        $settings.PSObject.Properties.Remove($found.Key)
        # The file is left in place (as {} when this was its last MAC), never deleted.
        $settings | ConvertTo-NDTJson -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
        Write-Verbose "Removed computer '$normalMAC'."

        if ($computername) { Remove-NDTProgress -Computername $computername -LocalPath $LocalPath }
    }
}

function Remove-NDTProgress {
    <#
    .SYNOPSIS
        Removes a computer's NDT Monitor progress file (Logs\progress\<COMPUTERNAME>.json).
    .DESCRIPTION
        Prevents a redeploy from showing the previous run's 100% state. The audit logs
        (audit-<date>.jsonl) are left untouched. Does nothing if no progress file exists.
    .PARAMETER Computername
        Name of the computer whose progress file should be removed.
    .PARAMETER LocalPath
        Root of the NDT deployment share.
    .EXAMPLE
        Remove-NDTProgress -Computername srv02 -LocalPath C:\Deploy2026
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$Computername,
        [Parameter(Mandatory)]
        [string]$LocalPath
    )

    # Mirrors ProgressHandler.SafeName: ':' -> '-', upper-case, invalid filename chars stripped.
    $safeName = $Computername.Replace(':', '-').ToUpperInvariant()
    foreach ($c in [System.IO.Path]::GetInvalidFileNameChars()) { $safeName = $safeName.Replace([string]$c, '') }
    if (-not $safeName) { return }

    $progressFile = Join-Path $LocalPath "Logs\progress\$safeName.json"
    if ((Test-Path -LiteralPath $progressFile) -and $PSCmdlet.ShouldProcess($progressFile, 'Remove progress file')) {
        Remove-Item -LiteralPath $progressFile -Force
        Write-Verbose "Removed progress file '$progressFile'."
    }
}

#endregion

#region -- OS management (OS.json) -------------------------------------------

function Get-NDTOs {
    <#
    .SYNOPSIS
        Retrieves OS entries from OS.json.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER Key
        Return only the entry with this key.
    .EXAMPLE
        Get-NDTOs
    .EXAMPLE
        Get-NDTOs -Key WIN2025DCG
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$Key
    )

    $path = Join-Path $LocalPath 'Control\OS.json'
    if (-not (Test-Path $path)) { throw "OS.json not found at: $path" }

    $catalog = Get-Content $path -Raw | ConvertFrom-Json

    $entries = $catalog.PSObject.Properties | ForEach-Object {
        [PSCustomObject]@{
            Key      = $_.Name
            Path     = $_.Value.Path
            Index    = $_.Value.Index
            Unattend = $_.Value.Unattend
        }
    }

    if ($Key) { $entries = $entries | Where-Object { $_.Key -eq $Key } }

    $entries
}

function Add-NDTOs {
    <#
    .SYNOPSIS
        Adds a new OS entry to OS.json.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER Key
        Unique key for this OS entry (e.g. WIN2025DCG).
    .PARAMETER Path
        Share-relative path to the WIM file (backslash-rooted).
    .PARAMETER Index
        WIM image index to apply.
    .PARAMETER Unattend
        Optional share-relative, backslash-rooted path to an OS-specific unattend.xml
        template (e.g. \Scripts\unattend2026\unattend-win11.xml). When omitted, every
        machine using this OS gets the default Scripts\unattend2026\unattend.xml.
    .EXAMPLE
        Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\ref-w2025dcg\w2025dcg.wim' -Index 1
    .EXAMPLE
        Add-NDTOs -Key WIN11ENT -Path 'Operating Systems\win11\install.wim' -Index 1 `
            -Unattend '\Scripts\unattend2026\unattend-win11.xml'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(Mandatory)]
        [string]$Key,
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [int]$Index,
        [Parameter()]
        [string]$Unattend
    )

    $osPath = Join-Path $LocalPath 'Control\OS.json'
    if (-not (Test-Path $osPath)) { throw "OS.json not found at: $osPath" }

    $catalog = Get-Content $osPath -Raw | ConvertFrom-Json

    if ($catalog.PSObject.Properties[$Key]) {
        throw "OS key '$Key' already exists. Use Set-NDTOs to update it."
    }

    if ($PSCmdlet.ShouldProcess($Key, 'Add OS entry')) {
        $value = [ordered]@{ Path = $Path; Index = $Index }
        if ($PSBoundParameters.ContainsKey('Unattend')) { $value.Unattend = $Unattend }
        $catalog | Add-Member -MemberType NoteProperty -Name $Key -Value ([PSCustomObject]$value)
        $catalog | ConvertTo-NDTJson -Depth 10 | Set-Content -Path $osPath -Encoding UTF8
        Write-Verbose "Added OS '$Key'."
        Get-NDTOs -LocalPath $LocalPath -Key $Key
    }
}

function Set-NDTOs {
    <#
    .SYNOPSIS
        Updates the Path and/or Index of an existing OS entry in OS.json.
        Only parameters that are explicitly supplied are changed.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER Key
        Key of the OS entry to update.
    .PARAMETER Path
        New share-relative WIM path.
    .PARAMETER Index
        New WIM image index.
    .PARAMETER Unattend
        Share-relative, backslash-rooted path to an OS-specific unattend.xml template.
        Pass an empty string to clear it and revert this OS to the default template.
    .EXAMPLE
        Set-NDTOs -Key WIN2025DCG -Index 2
    .EXAMPLE
        Get-NDTOs -Key WIN2025DCG | Set-NDTOs -Path 'Operating Systems\new\install.wim' -Index 1
    .EXAMPLE
        Set-NDTOs -Key WIN11ENT -Unattend '\Scripts\unattend2026\unattend-win11.xml'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$Key,
        [Parameter()]
        [string]$Path,
        [Parameter()]
        [int]$Index,
        [Parameter()]
        [string]$Unattend
    )

    $osPath = Join-Path $LocalPath 'Control\OS.json'
    if (-not (Test-Path $osPath)) { throw "OS.json not found at: $osPath" }

    $catalog = Get-Content $osPath -Raw | ConvertFrom-Json
    $entry   = $catalog.PSObject.Properties[$Key]

    if (-not $entry) { throw "OS key '$Key' not found in OS.json." }

    if ($PSCmdlet.ShouldProcess($Key, 'Update OS entry')) {
        if ($PSBoundParameters.ContainsKey('Path'))  { $entry.Value.Path  = $Path }
        if ($PSBoundParameters.ContainsKey('Index')) { $entry.Value.Index = $Index }
        if ($PSBoundParameters.ContainsKey('Unattend')) {
            if ([string]::IsNullOrEmpty($Unattend)) {
                if ($entry.Value.PSObject.Properties['Unattend']) { $entry.Value.PSObject.Properties.Remove('Unattend') }
            } elseif ($entry.Value.PSObject.Properties['Unattend']) {
                $entry.Value.Unattend = $Unattend
            } else {
                $entry.Value | Add-Member -MemberType NoteProperty -Name 'Unattend' -Value $Unattend
            }
        }
        $catalog | ConvertTo-NDTJson -Depth 10 | Set-Content -Path $osPath -Encoding UTF8
        Write-Verbose "Updated OS '$Key'."
        Get-NDTOs -LocalPath $LocalPath -Key $Key
    }
}

function Remove-NDTOs {
    <#
    .SYNOPSIS
        Removes an OS entry from OS.json.
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .PARAMETER Key
        Key of the OS entry to remove.
    .EXAMPLE
        Remove-NDTOs -Key WIN2025DCG
    .EXAMPLE
        Get-NDTOs | Where-Object Index -eq 3 | Remove-NDTOs
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string]$Key
    )

    $osPath = Join-Path $LocalPath 'Control\OS.json'
    if (-not (Test-Path $osPath)) { throw "OS.json not found at: $osPath" }

    $catalog = Get-Content $osPath -Raw | ConvertFrom-Json

    if (-not $catalog.PSObject.Properties[$Key]) {
        throw "OS key '$Key' not found in OS.json."
    }

    if ($PSCmdlet.ShouldProcess($Key, 'Remove OS entry')) {
        $catalog.PSObject.Properties.Remove($Key)
        $catalog | ConvertTo-NDTJson -Depth 10 | Set-Content -Path $osPath -Encoding UTF8
        Write-Verbose "Removed OS '$Key'."
    }
}

#endregion

#region -- Deployment validation ---------------------------------------------

function Get-NDTCatalog {
    <#
    .SYNOPSIS
        Returns the choices a front end (TUI/GUI) needs to build a computer entry.
    .DESCRIPTION
        Read-only. Returns OS keys, sections (with key preview and System flag) and
        deployment groups from the Control files. No UI, no writes.
    .PARAMETER LocalPath
        Root of the NDT deployment share (local path or UNC). Default: C:\Deploy2026
    .EXAMPLE
        (Get-NDTCatalog -LocalPath \\ndt01.corp.dev\Deploy2026).Sections
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026'
    )

    $ctl = Join-Path $LocalPath 'Control'
    foreach ($f in 'OS.json', 'Sections.json', 'DeploymentGroups.json') {
        if (-not (Test-Path (Join-Path $ctl $f))) { throw "$f not found at: $(Join-Path $ctl $f)" }
    }
    $osJson  = Get-Content (Join-Path $ctl 'OS.json') -Raw | ConvertFrom-Json
    $snJson  = Get-Content (Join-Path $ctl 'Sections.json') -Raw | ConvertFrom-Json
    $dgJson  = Get-Content (Join-Path $ctl 'DeploymentGroups.json') -Raw | ConvertFrom-Json

    $os = @(foreach ($p in $osJson.PSObject.Properties) {
        [PSCustomObject]@{ Name = $p.Name; Path = $p.Value.Path; Index = $p.Value.Index }
    })

    $sections = @(foreach ($p in $snJson.PSObject.Properties) {
        $isSystem = [bool]($p.Value.PSObject.Properties['System'] -and $p.Value.System -eq $true)
        $keys     = @($p.Value.PSObject.Properties | Where-Object { $_.Name -ne 'System' } | ForEach-Object { $_.Name })
        [PSCustomObject]@{
            Name    = $p.Name
            System  = $isSystem
            Keys    = $keys
            Preview = ($keys -join ', ')
        }
    })

    $groups = @(foreach ($p in $dgJson.PSObject.Properties) {
        [PSCustomObject]@{ Name = $p.Name; Steps = @($p.Value.PSObject.Properties).Count }
    })

    [PSCustomObject]@{
        OS            = $os
        Sections      = $sections
        Groups        = $groups
        FinishActions = @($script:NDTFinishActions | Where-Object { $_ -ne 'RESTART' })
    }
}

function Get-NDTSectionOverlap {
    # Keys supplied by more than one source. Machine-level keys always win; between sections the first listed wins.
    # SectionKeys maps section name -> its key names (System sections must be left out by the caller).
    param (
        [Parameter(Mandatory)][System.Collections.IDictionary]$Entry,
        [Parameter(Mandatory)][hashtable]$SectionKeys
    )
    $owners = [ordered]@{}
    foreach ($k in $Entry.Keys) {
        if ($k -in 'Sections', 'DeploymentGroups') { continue }
        $owners[$k] = [System.Collections.Generic.List[string]]::new()
        $owners[$k].Add('(machine)')
    }
    if ($Entry['Sections']) {
        foreach ($label in $Entry['Sections'].Keys) {
            $secName = [string]$Entry['Sections'][$label]
            if (-not $SectionKeys.ContainsKey($secName)) { continue }
            foreach ($k in $SectionKeys[$secName]) {
                if (-not $owners.Contains($k)) { $owners[$k] = [System.Collections.Generic.List[string]]::new() }
                $owners[$k].Add($secName)
            }
        }
    }
    foreach ($k in $owners.Keys) {
        if ($owners[$k].Count -gt 1) {
            [PSCustomObject]@{ Key = $k; Winner = $owners[$k][0]; Losers = @($owners[$k] | Select-Object -Skip 1) }
        }
    }
}

function Test-NDTComputerEntry {
    <#
    .SYNOPSIS
        Validates a proposed computer entry before it is written to CustomSettings.json.
    .DESCRIPTION
        Read-only, no UI. Checks the same references as Test-NDTDeployment (OS key, WIM,
        sections, groups, actions, scripts) plus field formats, and reports key overlaps
        between machine-level fields and the entry's sections (machine wins; between
        sections the first listed wins).
    .PARAMETER Entry
        The entry as it would be written: OS, Computername, IPAddress, AdminPassword,
        Sections (ordered label -> section name), DeploymentGroups, FinishAction, Install.
    .PARAMETER MAC
        Optional. When supplied it is validated and checked for duplicates.
    .PARAMETER LocalPath
        Root of the NDT deployment share (local path or UNC). Default: C:\Deploy2026
    .OUTPUTS
        PSCustomObject with Valid, Errors, Warnings and Overlaps (Key, Winner, Losers).
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Entry,
        [Parameter()]
        [string]$MAC,
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026'
    )

    $errors   = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $overlaps = [System.Collections.Generic.List[object]]::new()

    $ctl = Join-Path $LocalPath 'Control'
    foreach ($f in 'CustomSettings.json', 'OS.json', 'Sections.json', 'DeploymentGroups.json', 'DeploymentActions.json') {
        if (-not (Test-Path (Join-Path $ctl $f))) { throw "$f not found at: $(Join-Path $ctl $f)" }
    }
    $osJson   = Get-Content (Join-Path $ctl 'OS.json') -Raw | ConvertFrom-Json
    $snJson   = Get-Content (Join-Path $ctl 'Sections.json') -Raw | ConvertFrom-Json
    $dgJson   = Get-Content (Join-Path $ctl 'DeploymentGroups.json') -Raw | ConvertFrom-Json
    $daJson   = Get-Content (Join-Path $ctl 'DeploymentActions.json') -Raw | ConvertFrom-Json

    # -- MAC
    if ($PSBoundParameters.ContainsKey('MAC')) {
        try {
            $normalMAC = ConvertTo-NDTMac $MAC
            $existing  = @(Get-NDTMachineEntry -LocalPath $LocalPath | Where-Object { $_.MAC -eq $normalMAC })
            if ($existing.Count -gt 0) { $errors.Add("MAC $normalMAC already exists in Control\$($existing[0].SourceFile).") }
        } catch { $errors.Add($_.Exception.Message) }
    }

    # -- Scalar fields
    $name = [string]$Entry['Computername']
    if (-not $name) { $errors.Add('Computername is required.') }
    elseif ($name -notmatch '^(?!\d+$)[A-Za-z0-9]([A-Za-z0-9-]{0,13}[A-Za-z0-9])?$') {
        $errors.Add("Computername '$name' is not a valid NetBIOS name (1-15 letters/digits/hyphens, not all digits).")
    }

    $ip = [string]$Entry['IPAddress']
    if ($ip -and $ip -ne 'DHCP') {
        $ipOk = $false
        if ($ip -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$') {
            $ipOk = (@($Matches[1], $Matches[2], $Matches[3], $Matches[4]) | Where-Object { [int]$_ -gt 255 }).Count -eq 0 -and
                    [int]$Matches[5] -ge 1 -and [int]$Matches[5] -le 32
        }
        if (-not $ipOk) { $errors.Add("IPAddress '$ip' must be DHCP or a.b.c.d/nn.") }
    }

    if (-not $Entry['AdminPassword']) { $errors.Add('AdminPassword is required.') }

    $fin = Resolve-NDTFinishAction -Machine $Entry
    if ($fin.Raw -and -not $fin.Valid) {
        $errors.Add("FinishAction '$($fin.Raw)' is not valid.")
    }
    $inst = [string]$Entry['Install']
    if ($inst -and $inst.ToUpper() -notin 'YES', 'NO') { $errors.Add("Install '$inst' must be YES or NO.") }

    # -- OS and WIM (OS may come from a referenced section, as in deployment)
    $osImage = Resolve-NDTOsImage -Machine $Entry -SectionCatalog $snJson -OsCatalog $osJson -LocalPath $LocalPath
    if (-not $osImage) { $errors.Add('OS is required (in the entry or in one of its sections).') }
    elseif ($osImage.Error) { $errors.Add($osImage.Error) }
    elseif (-not (Test-Path $osImage.WimPath)) { $errors.Add("WIM for OS '$($osImage.OsKey)' not found: $($osImage.WimRelPath)") }

    # -- Sections (order = precedence) and overlaps
    $sectionKeys = @{}
    if ($Entry['Sections']) {
        foreach ($label in $Entry['Sections'].Keys) {
            $secName = [string]$Entry['Sections'][$label]
            if (([string]$label).StartsWith('_') -or $secName.StartsWith('_')) { continue }
            $sec     = $snJson.PSObject.Properties[$secName]
            if (-not $sec) { $errors.Add("Section '$secName' not found in Sections.json."); continue }
            $isSystem = [bool]($sec.Value.PSObject.Properties['System'] -and $sec.Value.System -eq $true)
            if ($isSystem) { $warnings.Add("Section '$secName' is a System section and should not be listed in Sections."); continue }
            $sectionKeys[$secName] = @($sec.Value.PSObject.Properties | ForEach-Object { $_.Name })
        }
    }
    foreach ($o in (Get-NDTSectionOverlap -Entry $Entry -SectionKeys $sectionKeys)) { $overlaps.Add($o) }

    # -- Groups, actions, scripts
    $refs = [System.Collections.Generic.List[string]]::new()
    foreach ($g in @($Entry['DeploymentGroups'])) {
        if (-not $g -or ([string]$g).StartsWith('_')) { continue }
        $grp = $dgJson.PSObject.Properties[[string]$g]
        if (-not $grp) { $errors.Add("DeploymentGroup '$g' not found in DeploymentGroups.json."); continue }
        foreach ($step in $grp.Value.PSObject.Properties) {
            if ($step.Name.StartsWith('_')) { continue }
            $ref = [string]$step.Value.Reference
            if ($ref -and -not $refs.Contains($ref)) { $refs.Add($ref) }
        }
    }
    foreach ($ref in $refs) {
        $act = $daJson.PSObject.Properties[$ref]
        if (-not $act) { $errors.Add("Action '$ref' not found in DeploymentActions.json."); continue }
        $scriptRel = [string]$act.Value.Script
        $scriptAbs = Resolve-NDTSharePath $scriptRel -LocalPath $LocalPath
        if ($scriptAbs -and -not (Test-Path $scriptAbs)) {
            $errors.Add("Script for action '$ref' not found: $scriptRel")
        }
    }

    [PSCustomObject]@{
        Valid    = ($errors.Count -eq 0)
        Errors   = $errors.ToArray()
        Warnings = $warnings.ToArray()
        Overlaps = $overlaps.ToArray()
    }
}

function Test-NDTDeployment {
    <#
    .SYNOPSIS
        Validates the entire deployment configuration for a given MAC address.
    .DESCRIPTION
        Performs a dry-run check of all configuration references for a specific machine:
          - MAC entry exists in CustomSettings.json
          - Required fields are present (Computername, OS, DeploymentGroups)
          - Each referenced section exists as a top-level key in CustomSettings.json
          - OS key exists in OS.json
          - WIM file exists on disk
          - Each DeploymentGroups group exists in DeploymentGroups.json
          - Each step's Reference key exists in DeploymentActions.json
          - Each script file referenced in DeploymentActions.json exists on disk
        Entries starting with _ (machine Sections names/values, DeploymentGroups
        entries, group step keys) are treated as comments: printed in gray as
        [IGNORED] and never counted as a failure or warning.
        are made  -  this is a read-only validation. are made  -  this is a read-only validation.
        Returns \$true if all checks passed, \$false if any check failed.
    .PARAMETER MAC
        MAC address of the machine to validate (colon-separated, any case).
    .PARAMETER LocalPath
        Root of the NDT deployment share. Default: C:\Deploy2026
    .EXAMPLE
        Test-NDTDeployment -MAC '00:15:5D:03:9C:11'
    .EXAMPLE
        Test-NDTDeployment -MAC '00:15:5D:03:9C:11' -LocalPath D:\Deploy2026
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$MAC,
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026'
    )

    $script:checkErrors   = 0
    $script:checkWarnings = 0

    function Write-Check {
        param(
            [string]$Label,
            [bool]$Pass,
            [string]$Detail = '',
            [switch]$IsWarning
        )
        if ($Pass) {
            Write-Host "  [PASS] $Label" -ForegroundColor Green
            if ($Detail) { Write-Host "         $Detail" -ForegroundColor DarkGreen }
        } elseif ($IsWarning) {
            Write-Host "  [WARN] $Label" -ForegroundColor Yellow
            if ($Detail) { Write-Host "         $Detail" -ForegroundColor Yellow }
            $script:checkWarnings++
        } else {
            Write-Host "  [FAIL] $Label" -ForegroundColor Red
            if ($Detail) { Write-Host "         $Detail" -ForegroundColor Red }
            $script:checkErrors++
        }
    }

    # Entries whose name or value starts with '_' are comments: shown, never counted.
    function Write-Ignored {
        param([string]$Label, [string]$Detail = '')
        Write-Host "  [IGNORED] $Label" -ForegroundColor DarkGray
        if ($Detail) { Write-Host "            $Detail" -ForegroundColor DarkGray }
    }

    $normalMAC = $MAC.ToUpper()
    Write-Host "`nNDT Deployment Validation: $normalMAC" -ForegroundColor Cyan
    Write-Host ('-' * 60) -ForegroundColor DarkGray

    # -- Control file paths ------------------------------------------------------
    $csPath = Join-Path $LocalPath 'Control\CustomSettings.json'
    $snPath = Join-Path $LocalPath 'Control\Sections.json'
    $djPath = Join-Path $LocalPath 'Control\DeploymentActions.json'
    $dgPath = Join-Path $LocalPath 'Control\DeploymentGroups.json'
    $osPath = Join-Path $LocalPath 'Control\OS.json'

    # -- [1] Control files -------------------------------------------------------
    Write-Host "`n[1] Control files" -ForegroundColor White
    $csOk = Test-Path $csPath; Write-Check 'CustomSettings.json'   $csOk $csPath
    $snOk = Test-Path $snPath; Write-Check 'Sections.json'         $snOk $snPath
    $djOk = Test-Path $djPath; Write-Check 'DeploymentActions.json'  $djOk $djPath
    $dgOk = Test-Path $dgPath; Write-Check 'DeploymentGroups.json'   $dgOk $dgPath
    $osOk = Test-Path $osPath; Write-Check 'OS.json'               $osOk $osPath

    if (-not ($csOk -and $snOk -and $djOk -and $dgOk -and $osOk)) {
        Write-Host "`n  One or more control files missing  -  cannot continue." -ForegroundColor Red
        Write-Host "`nResult: $($script:checkErrors) error(s), $($script:checkWarnings) warning(s)`n" -ForegroundColor Red
        return $false
    }

    $sectionsCatalog = Get-Content $snPath -Raw | ConvertFrom-Json
    $deployment      = Get-Content $djPath -Raw | ConvertFrom-Json
    $groups          = Get-Content $dgPath -Raw | ConvertFrom-Json
    $osCatalog       = Get-Content $osPath -Raw | ConvertFrom-Json

    # -- [2] MAC entry (CustomSettings.json + Control\Projects) ------------------
    Write-Host "`n[2] Machine entry" -ForegroundColor White
    $allEntries = $null
    try {
        $allEntries = @(Get-NDTMachineEntry -LocalPath $LocalPath)
        Write-Check 'Machine files readable (CustomSettings.json + Projects)' $true
    } catch {
        Write-Check 'Machine files readable (CustomSettings.json + Projects)' $false $_.Exception.Message
        Write-Host "`n  Cannot read machine configuration  -  cannot continue." -ForegroundColor Red
        Write-Host "`nResult: $($script:checkErrors) error(s), $($script:checkWarnings) warning(s)`n" -ForegroundColor Red
        return $false
    }

    $macHits = @($allEntries | Where-Object { $_.MAC -eq $normalMAC })
    Write-Check "MAC $normalMAC found" ($macHits.Count -gt 0) $(if ($macHits.Count -gt 0) { "Control\$($macHits[0].SourceFile)" })
    if ($macHits.Count -gt 1) {
        Write-Check "MAC $normalMAC unique" $false "Defined in: $(($macHits | ForEach-Object { "Control\$($_.SourceFile)" }) -join ', ')"
    }

    # Any duplicate blocks every deployment on the share, not just this MAC.
    $otherDupes = @($allEntries | Group-Object MAC | Where-Object { $_.Count -gt 1 -and $_.Name -ne $normalMAC })
    foreach ($d in $otherDupes) {
        Write-Check "Duplicate MAC $($d.Name) elsewhere (blocks all deployments)" $false "Defined in: $(($d.Group | ForEach-Object { "Control\$($_.SourceFile)" }) -join ', ')"
    }

    if ($macHits.Count -eq 0) {
        Write-Host "`n  MAC not found  -  cannot continue." -ForegroundColor Red
        Write-Host "`nResult: $($script:checkErrors) error(s), $($script:checkWarnings) warning(s)`n" -ForegroundColor Red
        return $false
    }

    $machine = $macHits[0].Value

    # -- [3] Required fields -----------------------------------------------------
    Write-Host "`n[3] Required fields" -ForegroundColor White
    $osRes = Resolve-NDTMachineOS -Machine $machine -SectionCatalog $sectionsCatalog
    Write-Check 'Computername'    ([bool]$machine.Computername)    $machine.Computername
    Write-Check 'OS'              ([bool]$osRes)                    $(if ($osRes) { "$($osRes.OsKey) ($($osRes.Source))" } else { 'Not set in the machine block or in any referenced section.' })
    Write-Check 'AdminPassword'   ([bool]$machine.AdminPassword)   '(set)'
    Write-Check 'DeploymentGroups' ([bool]$machine.DeploymentGroups) ($machine.DeploymentGroups -join ', ')

    # Deploy section (share + credentials): the machine's own 'Deploy' override, else 'Deploy'.
    $deployRes = Resolve-NDTDeploySection -Machine $machine -SectionCatalog $sectionsCatalog
    Write-Check "Deploy section '$($deployRes.Name)'" ([bool]$deployRes.Settings)

    # FinishAction: MAC block overrides the deploy section; absent = DESKTOP.
    $deploySectionName = $deployRes.Name
    $deploySection     = $deployRes.Settings
    $finish = Resolve-NDTFinishAction -Machine $machine -DeploySection $deploySection
    $finishSource = if ($finish.Source -eq 'deploy section') { "section '$deploySectionName'" } else { $finish.Source }
    Write-Check 'FinishAction' $finish.Valid "$(if ($finish.Raw) { $finish.Raw } else { $finish.Action }) ($finishSource)"

    # Drive letter of the share: NDTDeployDrive in the default 'Deploy' section (site-wide), default Z:.
    $deployDriveRes = Resolve-NDTDeployDrive -Section $(if ($sectionsCatalog.PSObject.Properties['Deploy']) { $sectionsCatalog.PSObject.Properties['Deploy'].Value })
    Write-Check 'NDTDeployDrive' $deployDriveRes.Valid $(if ($deployDriveRes.Valid) { "$($deployDriveRes.Drive)$(if (-not $deployDriveRes.Raw) { ' (default)' })" } else { $deployDriveRes.Error })
    $otherDrive = if ($deployRes.Name -ne 'Deploy') { Get-NDTMemberValue $deploySection 'NDTDeployDrive' }
    if ($otherDrive) {
        Write-Check "NDTDeployDrive in section '$($deployRes.Name)'" $false 'Ignored: the drive letter is read from the default Deploy section only.' -IsWarning
    }

    # -- [4] Sections ------------------------------------------------------------
    if ($machine.Sections) {
        Write-Host "`n[4] Sections" -ForegroundColor White
        foreach ($sectionProp in $machine.Sections.PSObject.Properties) {
            $sectionName = $sectionProp.Value
            if ($sectionProp.Name.StartsWith('_') -or ([string]$sectionName).StartsWith('_')) {
                Write-Ignored "[$($sectionProp.Name)] '$sectionName'"
                continue
            }
            $exists = [bool]$sectionsCatalog.PSObject.Properties[$sectionName]
            Write-Check "[$($sectionProp.Name)] '$sectionName'" $exists
            if ($exists) {
                $secVal = $sectionsCatalog.PSObject.Properties[$sectionName].Value
                if ($secVal.PSObject.Properties['System'] -and $secVal.System -eq $true) {
                    Write-Check "'$sectionName' is a System section" $false 'System sections (deploy share) are not meant to be listed in Sections.' -IsWarning
                }
            }
        }
    }

    # -- [5] Operating system ----------------------------------------------------
    Write-Host "`n[5] Operating system" -ForegroundColor White
    $osImage = Resolve-NDTOsImage -Machine $machine -SectionCatalog $sectionsCatalog -OsCatalog $osCatalog -LocalPath $LocalPath
    if ($osImage) {
        Write-Check "Key '$($osImage.OsKey)' in OS.json" $osImage.Found
        if ($osImage.Found) {
            if ($osImage.Error) {
                Write-Check 'WIM file' $false $osImage.Error
            } else {
                $wimFound = Test-Path $osImage.WimPath
                Write-Check 'WIM file' $wimFound $(if ($wimFound) { "$($osImage.WimRelPath)  (index $($osImage.Index))" } else { "NOT FOUND: $($osImage.WimPath)  (index $($osImage.Index))" })
            }

            # OS-specific unattend template (optional; absent = default template).
            if ($osImage.Unattend) {
                $unattendFound = Test-Path $osImage.UnattendPath
                Write-Check 'Unattend template' $unattendFound $(if ($unattendFound) { $osImage.Unattend } else { "NOT FOUND: $($osImage.UnattendPath)" })
            }
        }
    }

    # PostPEScript (optional): script paths (\ or <deploy drive>\ prefix) and/or DeploymentGroups names run in WinPE.
    $postDrivePattern = '^(' + [regex]::Escape($deployDriveRes.Drive) + ')?\\'
    $postPEEntries = @($machine.PostPEScript | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($postPEEntries.Count -gt 0) {
        Write-Host "`n[5b] PostPEScript" -ForegroundColor White
        foreach ($postEntry in $postPEEntries) {
            $postEntry = ([string]$postEntry).Trim()
            if ($postEntry.StartsWith('_')) { Write-Ignored "PostPEScript '$postEntry'"; continue }
            if ($postEntry -match $postDrivePattern) {
                $postAbs = Resolve-NDTSharePath $postEntry -LocalPath $LocalPath
                Write-Check "Script '$postEntry'" (Test-Path $postAbs) $(if (Test-Path $postAbs) { '' } else { "NOT FOUND: $postAbs" })
                continue
            }
            $postGroup = $groups.PSObject.Properties[$postEntry]
            Write-Check "Group '$postEntry'" ([bool]$postGroup) $(if (-not $postGroup) { "Not a script path (\ or $($deployDriveRes.Drive)\) and not in DeploymentGroups.json." } else { '' })
            if (-not $postGroup) { continue }
            foreach ($stepProp in $postGroup.Value.PSObject.Properties) {
                if ($stepProp.Name.StartsWith('_')) { continue }
                $postAction = $deployment.PSObject.Properties[[string]$stepProp.Value.Reference]
                if (-not $postAction) { Write-Check "Step '$($stepProp.Name)' in '$postEntry'" $false "Reference '$($stepProp.Value.Reference)' not found in DeploymentActions.json."; continue }
                if ($postAction.Value.Type -in 'Reboot', 'AutoLogon', 'WindowsUpdate', 'Pause') {
                    Write-Check "Step '$($stepProp.Name)' in '$postEntry'" $false "'$($postAction.Value.Type)' is not supported in WinPE and is skipped." -IsWarning
                } elseif ($postAction.Value.Script) {
                    $postAbs = Resolve-NDTSharePath ([string]$postAction.Value.Script) -LocalPath $LocalPath
                    Write-Check "Step '$($stepProp.Name)' in '$postEntry'" (Test-Path $postAbs) $(if (Test-Path $postAbs) { $postAction.Value.Script } else { "NOT FOUND: $postAbs" })
                }
            }
        }
    }

    # -- [6] Deployment groups ---------------------------------------------------
    if ($machine.DeploymentGroups) {
        Write-Host "`n[6] Deployment groups" -ForegroundColor White
        $resolvedRefs = [System.Collections.Generic.List[string]]::new()

        foreach ($groupName in $machine.DeploymentGroups) {
            if (([string]$groupName).StartsWith('_')) {
                Write-Ignored "Group '$groupName'"
                continue
            }
            $groupEntry = $groups.PSObject.Properties[$groupName]
            Write-Check "Group '$groupName'" ([bool]$groupEntry)

            if ($groupEntry) {
                foreach ($stepProp in $groupEntry.Value.PSObject.Properties) {
                    if ($stepProp.Name.StartsWith('_')) {
                        Write-Ignored "Step '$($stepProp.Name)' in '$groupName'"
                        continue
                    }
                    $ref = $stepProp.Value.Reference
                    if ($ref -and -not $resolvedRefs.Contains($ref)) {
                        $resolvedRefs.Add($ref)
                    }
                }
            }
        }

        # -- [7] Action references -----------------------------------------------
        Write-Host "`n[7] Deployment action references" -ForegroundColor White
        foreach ($ref in $resolvedRefs) {
            $actionEntry = $deployment.PSObject.Properties[$ref]
            Write-Check "'$ref'" ([bool]$actionEntry)
        }

        # -- [8] Script files ----------------------------------------------------
        Write-Host "`n[8] Script files" -ForegroundColor White
        $anyScripts = $false
        foreach ($ref in $resolvedRefs) {
            $action = $deployment.PSObject.Properties[$ref]
            if (-not $action) { continue }
            $scriptRel = $action.Value.Script
            if (-not $scriptRel) { continue }
            $anyScripts = $true
            $scriptAbs  = Resolve-NDTSharePath $scriptRel -LocalPath $LocalPath
            Write-Check "'$ref'" (Test-Path $scriptAbs) $scriptRel
        }
        if (-not $anyScripts) {
            Write-Host '  (no Script actions in this machine-s steps)' -ForegroundColor DarkGray
        }
    }

    # -- Summary -----------------------------------------------------------------
    Write-Host "`n$('-' * 60)" -ForegroundColor DarkGray
    if ($script:checkErrors -eq 0 -and $script:checkWarnings -eq 0) {
        Write-Host 'Result: ALL CHECKS PASSED' -ForegroundColor Green
    } elseif ($script:checkErrors -eq 0) {
        Write-Host "Result: PASSED with $($script:checkWarnings) warning(s)" -ForegroundColor Yellow
    } else {
        Write-Host "Result: $($script:checkErrors) error(s), $($script:checkWarnings) warning(s)" -ForegroundColor Red
    }
    Write-Host ''

    return ($script:checkErrors -eq 0)
}

#endregion

#region -- Deployment monitoring ---------------------------------------------

function Watch-NDTDeployment {
    <#
    .SYNOPSIS
        Watches a machine's deployment progress via the NDT Monitor and waits
        until it reports 100% / Done.
    .DESCRIPTION
        Polls the NDT Monitor HTTP service (GET /progress?name=..) for a single
        machine and renders a live progress bar plus a status line each time the
        state changes. Blocks until the machine reports Status 'Done' (or 100%),
        the optional timeout elapses, or you press Ctrl+C.

        The same progress data is written by install.ps1 (Phase 'WinPE') and
        Install-NDT.ps1 (Phase 'Windows') during deployment.

        Returns \$true when the deployment completes, \$false on timeout.
    .PARAMETER Computername
        Name of the machine to watch. The NDT Monitor keys progress by computer
        name (a VM's MAC can change across reboots in a Hyper-V farm).
    .PARAMETER MAC
        MAC address of the machine to watch (colon- or dash-separated, any case).
        Resolved to its Computername via CustomSettings.json / Control\Projects before querying.
    .PARAMETER MonitorUrl
        Base URL of the NDT Monitor (e.g. https://ndt01:443). If omitted, it is
        resolved from the Deploy section (MonitorUrl) of Control\Sections.json.
    .PARAMETER LocalPath
        Root of the NDT deployment share, used to locate Sections.json when
        MonitorUrl is not supplied. Default: C:\Deploy2026
    .PARAMETER PollSeconds
        Seconds between polls. Default: 5
    .PARAMETER TimeoutMinutes
        Give up after this many minutes. 0 (default) waits indefinitely.
    .PARAMETER SkipCertificateCheck
        Ignore TLS certificate validation (internal CA / self-signed monitor).
        Works on both Windows PowerShell 5.1 and PowerShell 7.
    .EXAMPLE
        Watch-NDTDeployment -Computername srv02
    .EXAMPLE
        Watch-NDTDeployment -MAC '00:15:5D:02:56:01'
    .EXAMPLE
        Watch-NDTDeployment -MAC '00:15:5D:02:56:01' -TimeoutMinutes 90 -SkipCertificateCheck
    .EXAMPLE
        Get-NDTComputer -Computername srv02 | Watch-NDTDeployment
    #>
    [CmdletBinding()]
    param (
        [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('Name', 'MachineName')]
        [string]$Computername,
        [Parameter(ValueFromPipelineByPropertyName)]
        [string]$MAC,
        [Parameter()]
        [string]$MonitorUrl,
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026',
        [Parameter()]
        [int]$PollSeconds = 5,
        [Parameter()]
        [int]$TimeoutMinutes = 0,
        [Parameter()]
        [switch]$SkipCertificateCheck
    )

    process {
        # Determine the machine name to query. The monitor keys state by computer
        # name; if only a MAC was supplied, resolve it via the merged machine set
        # (CustomSettings.json + Control\Projects).
        $targetName = $Computername
        $hit = $null
        if (-not $targetName -and $MAC) {
            $normalMAC = $MAC.ToUpper().Replace('-', ':')
            try {
                $hit = @(Get-NDTMachineEntry -LocalPath $LocalPath | Where-Object { $_.MAC -eq $normalMAC }) | Select-Object -First 1
                if ($hit -and $hit.Value.Computername) { $targetName = $hit.Value.Computername }
            } catch {
                # Fall through to the throw below.
            }
            if (-not $targetName) {
                throw "Could not resolve a Computername for MAC '$normalMAC' from CustomSettings.json or Control\Projects. Supply -Computername instead."
            }
        }
        if (-not $targetName) {
            throw "Specify -Computername (or -MAC) of the machine to watch."
        }

        # Resolve MonitorUrl from the Deploy section of Sections.json if not supplied.
        if (-not $MonitorUrl) {
            $sectionsPath = Join-Path $LocalPath 'Control\Sections.json'
            if (Test-Path $sectionsPath) {
                try {
                    $sections = Get-Content $sectionsPath -Raw | ConvertFrom-Json
                    $deploySection = if ($hit) { (Resolve-NDTDeploySection -Machine $hit.Value -SectionCatalog $sections).Settings } else { $sections.Deploy }
                    if ($deploySection -and $deploySection.MonitorUrl) {
                        $MonitorUrl = $deploySection.MonitorUrl
                    }
                } catch {
                    # Fall through to the throw below.
                }
            }
        }
        if (-not $MonitorUrl) {
            throw "MonitorUrl not supplied and could not be resolved from Sections.json (Deploy.MonitorUrl)."
        }
        $MonitorUrl = $MonitorUrl.TrimEnd('/')

        # Windows PowerShell 5.1 Invoke-RestMethod has no -SkipCertificateCheck;
        # fall back to a per-process certificate validation callback there.
        $irmArgs      = @{}
        $prevCallback = $null
        $usedCallback = $false
        if ($SkipCertificateCheck) {
            if ($PSVersionTable.PSEdition -eq 'Core') {
                $irmArgs['SkipCertificateCheck'] = $true
            } else {
                $prevCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
                $usedCallback = $true
            }
        }

        $uri      = "$MonitorUrl/progress?name=$targetName"
        $activity = "NDT deployment $targetName"
        Write-Host "Watching deployment: $targetName" -ForegroundColor Cyan
        Write-Host "Monitor: $uri" -ForegroundColor DarkGray

        $deadline = if ($TimeoutMinutes -gt 0) { (Get-Date).AddMinutes($TimeoutMinutes) } else { $null }
        $lastKey  = ''
        $final    = $null

        try {
            while ($true) {
                if ($deadline -and (Get-Date) -gt $deadline) {
                    Write-Progress -Activity $activity -Completed
                    Write-Warning "Timed out after $TimeoutMinutes minute(s) waiting for deployment to finish."
                    return $false
                }

                try {
                    $state = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 10 -ErrorAction Stop @irmArgs
                } catch {
                    # 404 (no report yet) or transient network error - keep waiting.
                    $state = $null
                }

                if (-not $state -or -not $state.Status) {
                    Write-Progress -Activity $activity -Status 'Waiting for first progress report...' -PercentComplete 0
                } else {
                    $pct    = [int]$state.Percent
                    $status = [string]$state.Status
                    $phase  = [string]$state.Phase
                    $desc   = [string]$state.Description
                    $group  = [string]$state.Group

                    $line = "[$phase/$status] $pct%"
                    if ($group) { $line += "  $group" }
                    if ($desc)  { $line += " - $desc" }

                    $name = if ($state.Computername) { " ($($state.Computername))" } else { '' }
                    Write-Progress -Activity "$activity$name" -Status $line `
                        -PercentComplete ([Math]::Min(100, [Math]::Max(0, $pct)))

                    # Log to the console only when the state changes.
                    $key = "$status|$pct|$group|$desc"
                    if ($key -ne $lastKey) {
                        $color = switch ($status) {
                            'Done'      { 'Green' }
                            'Completed' { 'Green' }
                            'Failed'    { 'Red' }
                            'Paused'    { 'Yellow' }
                            'Rebooting' { 'Yellow' }
                            default     { 'Gray' }
                        }
                        Write-Host "  $(Get-Date -Format 'HH:mm:ss')  $line" -ForegroundColor $color
                        $lastKey = $key
                    }

                    if ($status -eq 'Done' -or $pct -ge 100) {
                        $final = $state
                        break
                    }
                }

                Start-Sleep -Seconds $PollSeconds
            }
        } finally {
            Write-Progress -Activity $activity -Completed
            if ($usedCallback) {
                [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $prevCallback
            }
        }

        $doneName = if ($final.Computername) { " ($($final.Computername))" } else { '' }
        Write-Host "`nDeployment complete: $targetName$doneName - 100%" -ForegroundColor Green
        return $true
    }
}

#endregion

#region -- Terminal UI --------------------------------------------------------

# The TUI file needs PS7 (Terminal.Gui); on 5.1 it is skipped and the command throws.
if ($PSVersionTable.PSVersion.Major -ge 7) { . (Join-Path $PSScriptRoot 'Private\NDT.Tui.ps1') }

function New-NDTComputerTui {
    <#
    .SYNOPSIS
        Terminal form for adding a computer to CustomSettings.json. Requires PowerShell 7.
    .DESCRIPTION
        Single-screen Terminal.Gui form (needs the Microsoft.PowerShell.ConsoleGuiTools module).
        Add only; use Set-NDTComputer / Remove-NDTComputer to change or delete entries.
        Validation is done by Test-NDTComputerEntry and the write by Add-NDTComputer.
        Deployment action parameters (DeploymentActions.json "Parameters") are not prompted;
        add those keys by hand afterwards.
    .PARAMETER LocalPath
        Root of the NDT deployment share (local path or UNC). Default: C:\Deploy2026
    .OUTPUTS
        The created entry (as Get-NDTComputer returns it), or nothing if cancelled.
    .EXAMPLE
        New-NDTComputerTui -LocalPath \\ndt01.corp.dev\Deploy2026
    #>
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$LocalPath = 'C:\Deploy2026'
    )
    if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'New-NDTComputerTui requires PowerShell 7 (pwsh).' }
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { throw 'New-NDTComputerTui needs an interactive terminal.' }
    Show-NDTComputerForm -LocalPath $LocalPath
}

#endregion

# Backward-compatible alias for the former command name (Build- is not an
# approved verb under Windows PowerShell 5.1). Exported via ndt.psd1.
New-Alias -Name Build-NDTPEImage -Value New-NDTPEImage -Force -ErrorAction SilentlyContinue
