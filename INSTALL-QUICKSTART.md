# NDT - Quick install guide

A short guide for a single Windows Server 2025 (Desktop Experience) with PowerShell 7.
It covers three things:

1. [Install the NDT share](#2-install-ndt-without-the-monitor-and-iis) without the monitor and IIS
2. [Install the NDT Monitor](#3-install-the-ndt-monitor) (IIS, HTTPS certificate)
3. [Build the WinPE boot image](#4-build-the-winpe-boot-image) with WDS (WIM registered) or without WDS (ISO only)

All commands run in an **elevated** PowerShell 7 prompt (Run as administrator).
For the full command reference see [install/NDT/README.md](install/NDT/README.md).

## 1. Prerequisites

| Needed for | What |
|---|---|
| Everything | Local administrator, internet access to GitHub and PSGallery |
| `Install-NDT` | A deploy account that clients use to map the share (e.g. `CORP\Deploy2026`) |
| `Install-NDTMonitor` | A **certificate** for this server's FQDN: a PFX, or one already in `LocalMachine\My` (internal CA is fine). Or let NDT create a **self-signed** one with `-SelfSigned` |
| `New-NDTPEImage` | Windows ADK + WinPE Add-on, stable `10.1.26100.x` (the `10.1.28000.x` preview kit does not work for x64). `-IncludeADK` on `Install-NDT` or `New-NDTPEImage` installs both for you |
| WDS boot image only | The WDS role, installed and initialised. `-IncludeWDS` on `Install-NDT` or `New-NDTPEImage` does it for you |

Install the NDT module from PSGallery:

```powershell
Install-Module NDT -Scope AllUsers
Import-Module NDT
```

The module is imported under PowerShell 7 here. `Install-NDTMonitor` needs Windows PowerShell 5.1
for IIS and relaunches itself under `powershell.exe` automatically - you do not need to switch shells.

## 2. Install NDT without the monitor and IIS

`-SkipMonitor` skips IIS and the NDT Monitor completely.

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -SkipMonitor
```

You are prompted for the deploy password (`-DeployPassword` is a SecureString and mandatory).
Optional parameters: `-LocalPath` (default `C:\Deploy2026`), `-ShareName` (default `Deploy2026`),
`-ShareUNC` (default `\\<this host FQDN>\Deploy2026`), `-IncludeADK` and `-IncludeWDS` (also install
the WinPE build prerequisites and WDS, see [section 4](#4-build-the-winpe-boot-image)).

What it does:

- downloads the repository ZIP and extracts it into `LocalPath`
- stamps the `Deploy` section of `Control\Sections.json` (share, deploy user, password)
- creates the SMB share, gives the deploy account Full access and removes Everyone

Note: the `Deploy` section still gets a `MonitorUrl` (derived from the share host and `-MonitorPort`,
default 443) even with `-SkipMonitor`. Reporting is best-effort and silently ignored when nothing
answers, so deployments are not affected. Clear `MonitorUrl` in `Control\Sections.json` if you
want to remove it.

Check the result:

```powershell
Get-SmbShare Deploy2026
Get-Content C:\Deploy2026\version.json
```

## 3. Install the NDT Monitor

The monitor is an IIS web service that shows live deployment progress. It is **HTTPS only** (no
HTTP fallback), so it needs a certificate for this server. Any of these works:

- a certificate from your internal CA (PFX file, or already in `LocalMachine\My`)
- a **self-signed** certificate - add `-SelfSigned` and NDT creates one for you

Deploying machines report progress with either kind (they do not validate the certificate); a
self-signed certificate only makes browsers warn. Without a certificate and without `-SelfSigned`,
the command stops with an error. Details in [Certificate handling](#certificate-handling).

Run it after `Install-NDT` (or later, on a share installed with `-SkipMonitor`).

With a certificate it can find for this server (see [Certificate handling](#certificate-handling)):

```powershell
Install-NDTMonitor
```

Or create a self-signed certificate when none is found:

```powershell
Install-NDTMonitor -SelfSigned
```

It installs the IIS roles and ASP.NET 4.x, creates the application pool and the `NDTMonitor`
site (default port 443, default site removed), binds the certificate, grants the app pool write
access to `Logs\progress` and opens the firewall port. It is safe to re-run.

Alternatively, install it together with the share in one step. `Install-NDT` accepts the same
`-CertificatePath`, `-Thumbprint`, `-CertificatePassword`, `-SelfSigned` and `-MonitorPort` parameters.

With a PFX file:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -CertificatePath 'D:\certs\ndt01.corp.dev.pfx'
```

Or with a self-signed certificate:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -SelfSigned
```

### Certificate handling

The certificate is resolved in this order:

1. **`-CertificatePath`** - an explicit PFX file.
2. **`-Thumbprint`** - a certificate already in `LocalMachine\My` (no PFX needed), otherwise a PFX
   in `C:\Deploy2026\install\NDTMonitor` with that thumbprint.
3. **FQDN match (default)** - `<fqdn>.pfx` in `C:\Deploy2026\install\NDTMonitor`, otherwise any
   `*.pfx` there whose subject CN or SAN contains this server's FQDN, otherwise a valid server
   certificate with a private key in `LocalMachine\My` whose CN or SAN contains the FQDN.
4. **`-SelfSigned`** - only when nothing above is found: a self-signed certificate is created in
   `LocalMachine\My` (DNS names: FQDN and short host name, RSA 2048, valid 5 years). Re-runs and
   `Update-NDT -UpdateMonitor` find it again through step 3, so the switch is needed only once.

**Self-signed is fine for deployments.** Deploying machines (WinPE and the first-boot step engine)
skip the certificate check when they post progress, so they report with a self-signed or an
internal-CA certificate alike, and WinPE does not need to trust it. Only browsers (and admin tools
such as `Invoke-RestMethod`) warn about it; trust the certificate on those clients, or use
`-SkipCertificateCheck` (`Watch-NDTDeployment` has it too).

PFX files are imported into `LocalMachine\My` (idempotent by thumbprint). The PFX password is
`-CertificatePassword` (SecureString); if you omit it, the NDT default PFX password is tried, so
pass your own password for your own PFX.

Examples for the four scenarios - pick the one that matches yours.

**A) PFX named `<fqdn>.pfx` placed in the monitor folder** (nothing else to specify):

```powershell
Copy-Item .\ndt01.corp.dev.pfx C:\Deploy2026\install\NDTMonitor\
Install-NDTMonitor -CertificatePassword (Read-Host 'PFX password' -AsSecureString)
```

**B) Certificate already installed in the computer store** (e.g. enrolled from the internal CA).
Find its thumbprint first:

```powershell
Get-ChildItem Cert:\LocalMachine\My | Select-Object Subject, Thumbprint, NotAfter
```

Then pass it (replace the example value):

```powershell
Install-NDTMonitor -Thumbprint 'AB12...'
```

**C) PFX anywhere on disk:**

```powershell
Install-NDTMonitor -CertificatePath 'D:\certs\ndt01.corp.dev.pfx' `
                   -CertificatePassword (Read-Host 'PFX password' -AsSecureString)
```

**D) No certificate at hand** - create a self-signed one:

```powershell
Install-NDTMonitor -SelfSigned
```

`Install-NDT` accepts `-SelfSigned` as well and passes it on.

Other options: `-Port` (default 443), `-SitePath`, `-SiteName`, `-AppPoolName`, `-LogRoot`.

Verify (add `-SkipCertificateCheck` if this client does not trust the certificate):

```powershell
Invoke-RestMethod https://ndt01.corp.dev/progress   # returns [] until a machine reports
```

Dashboard: `https://<server-fqdn>:<port>/`. Deploying machines do not validate the certificate, so
neither the name in `MonitorUrl` nor the issuer matters for progress reporting; for a warning-free
browser, open the dashboard by a name on the certificate from a client that trusts it.

## 4. Build the WinPE boot image

`New-NDTPEImage` needs the Windows ADK and the WinPE Add-on (both, stable `10.1.26100.x`).
Let NDT install them with `-IncludeADK`, either during `Install-NDT` or on the first build.

Together with the share:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -IncludeADK
```

Or right before the build:

```powershell
New-NDTPEImage -IncludeADK
```

`-IncludeADK` runs `Applications\ADK\install.ps1` from the share: it downloads the current
Microsoft installers (internet access needed), checks their Microsoft signature and the
`10.1.26100.*` version, installs Deployment Tools + WinPE, applies an ADK servicing patch staged in
that folder as `Windows_ADK_*Update*.zip`, and verifies `copype.cmd`. It is skipped when the ADK
and WinPE are already installed. Installer logs go to `C:\temp\ADK-logs`. A failure is a warning
in `Install-NDT` (the share is still usable); `New-NDTPEImage` then stops because the ADK is missing.

To install it yourself instead:
<https://learn.microsoft.com/windows-hardware/get-started/adk-install>

`New-NDTPEImage` always builds a fresh `Boot\boot2026.wim` from the ADK and reads the deploy
credentials from the `Deploy` section stamped by `Install-NDT`. The boot image contains the
deploy share path and credentials, so keep `Boot\` protected.

### With WDS (WIM registered in WDS, plus ISOs)

WDS must be installed and initialised once. Let NDT do it with `-IncludeWDS`, either during
`Install-NDT` or on the first build.

Together with the share:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -IncludeWDS
```

Or on the first build (this also builds and registers the image):

```powershell
New-NDTPEImage -IncludeWDS
```

`-IncludeWDS` runs `Applications\WDS\install.ps1` from the share and is skipped when WDS is already
initialised. The script installs the WDS role, initialises it standalone with `C:\RemoteInstall`,
answers all clients without a PXE prompt, sets the DHCP coexistence options when the DHCP Server
role runs on the same server (`UseDHCPPorts:No`, `DHCPOption60:Yes`), and uses a 1024-byte TFTP
block size without the variable window (reliable on Hyper-V). A failure is a warning: the build
continues, and only the WDS registration fails. If DHCP runs on another server, point PXE clients
at WDS there (DHCP options or an IP helper).

To set it up by hand instead:

```powershell
Install-WindowsFeature WDS -IncludeManagementTools
wdsutil /Initialize-Server /RemInst:"C:\RemoteInstall"
```

Then build. This is also the command for every later rebuild; no switch is needed once WDS is set up:

```powershell
New-NDTPEImage
```

Result in `C:\Deploy2026\Boot\`:

- `boot2026.wim` - also registered as the WDS boot image "NDT PE Boot 2026" and set as the WDS
  default boot image for x64 (BIOS) and x64uefi (UEFI) clients
- `boot2026.iso` - hybrid BIOS/UEFI (Gen 1 VMs, reference-image capture, "press any key" prompt)
- `boot2026-uefi.iso` - UEFI only, boots unattended (Gen 2 VMs)

To refresh only the WDS registration of an existing WIM (no rebuild, no ISOs):

```powershell
New-NDTPEImage -RegisterOnly
```

### Without WDS (ISO only)

```powershell
New-NDTPEImage -SkipWDS
```

The same WIM and both ISOs are built, but WDS is neither checked nor touched. `boot2026.wim` stays in
`Boot\` because the ISOs are made from it; it is just not registered anywhere. Boot machines from
the ISO (attach it to the VM or write it to USB).

### Useful options

| Parameter | Purpose |
|---|---|
| `-IncludeADK` | Install the Windows ADK + WinPE Add-on first when they are missing |
| `-IncludeWDS` | Install and initialise WDS first when it is not initialised (ignored with `-SkipWDS`) |
| `-DriverPath <folder[]>` | Inject extra NIC / storage drivers into the image (default `Drivers\PE`) |
| `-RootCACertName <subject>` | Export that root CA from this server and trust it inside WinPE, for scripts that validate TLS themselves (e.g. `Invoke-NDTSql` with `Encrypt`). Not needed for monitor progress reporting |
| `-DeploySection <name>` | Read share credentials from another section of `Sections.json` (default `Deploy`) |
| `-SkipISO` | Build the WIM (and WDS registration) only |
| `-WhatIf` / `-Verbose` | Preview or see detail |

Example with an internal CA and drivers, ISO only:

```powershell
New-NDTPEImage -SkipWDS -RootCACertName 'Corp Root CA' -DriverPath 'C:\Deploy2026\Drivers\PE'
```

Find the exact subject name with
`Get-ChildItem Cert:\LocalMachine\Root | Select-Object Subject, Thumbprint`.

Rebuild the image whenever the WinPE scripts, the deploy credentials or the trusted root CA change.

## 5. Next steps

```powershell
# Import an OS image (put the WIM under C:\Deploy2026\Operating Systems\ first)
Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\<folder>\install.wim' -Index 1
```

Then register machines by MAC address (`Add-NDTComputer`), check them with
`Test-NDTDeployment -MAC <MAC>`, boot from the ISO or PXE and follow progress on the monitor.
