# NDT - Quick install guide

A short guide for a single Windows Server 2025 (Desktop Experience) with PowerShell 7.
In a hurry? Jump to the [TL;DR](#tldr---the-bare-minimum). Otherwise, it covers three things:

1. [Install NDT](#2-install-ndt) - the share, the NDT Monitor and, optionally, the ADK and WDS in one command
2. [Install the NDT Monitor separately](#3-install-the-ndt-monitor-separately-optional) - optional, only if you skipped it or need to repair it
3. [Build the WinPE boot image](#4-build-the-winpe-boot-image) with WDS on this server (WIM registered), with WDS on another server, or without WDS (ISO only)

All commands run in an **elevated** PowerShell 7 prompt (Run as administrator).
For the full command reference see [install/NDT/README.md](install/NDT/README.md).

## TL;DR - the bare minimum

If the instructions below look complicated: keep calm. This is all you need to set up a working
NDT server - the share, the monitor (self-signed certificate), the Windows ADK, WDS for PXE boot
and the boot image. Run the steps in order.

You need:

- a Windows Server (Desktop Experience) with PowerShell 7 and internet access
- an existing account for the deploy share, local on this server or in the domain (here `CORP\DeployNDT02`)

**1. Install the NDT module:**

```powershell
Install-Module -Name NDT -Scope AllUsers
Import-Module NDT
```

**2. Install everything in one go** (replace the account and password):

```powershell
Install-NDT -DeployUsername 'CORP\DeployNDT02' -SelfSigned `
            -DeployPassword (ConvertTo-SecureString -AsPlainText -Force -String 'SecretPWD') `
            -IncludeADK -IncludeWDS
```

**3. Build the boot image** (replace `RootCA01` with the name of your internal root CA, or leave
`-RootCACertName` out if you have none - see [4.5](#45-trust-your-internal-root-ca-in-winpe--rootcacertname)):

```powershell
New-NDTPEImage -RootCACertName 'RootCA01'
```

That's it. Machines can now boot from PXE or from the ISOs in `C:\Deploy2026\Boot\`. Continue with
[Next steps](#5-next-steps) to add an OS image and your first machine. The sections below explain
every option, and what to do when you need something different (your own certificate, no WDS,
WDS on another server, ...).

## 1. Prerequisites

| Needed for | What |
|---|---|
| Everything | Local administrator, internet access to GitHub and PSGallery |
| `Install-NDT` | A deploy account that clients use to map the share (e.g. `CORP\Deploy2026`) |
| NDT Monitor (optional; `Install-NDT` or `Install-NDTMonitor`) | A **certificate** for this server's FQDN: a PFX, or one already in `LocalMachine\My` (internal CA is fine). Or let NDT create a **self-signed** one with `-SelfSigned` |
| `New-NDTPEImage` | Windows ADK + WinPE Add-on, stable `10.1.26100.x` (the `10.1.28000.x` preview kit does not work for x64). `-IncludeADK` on `Install-NDT` or `New-NDTPEImage` installs both for you |
| WDS boot image only | The WDS role on this server, installed and initialised (`-IncludeWDS` does it for you). Not needed for ISO-only, or when WDS runs on another server ([4.4](#44-wds-on-another-server)) |

Install the NDT module from PSGallery:

```powershell
Install-Module NDT -Scope AllUsers
Import-Module NDT
```

The module is imported under PowerShell 7 here. Installing the monitor (by `Install-NDT` or
`Install-NDTMonitor`) needs Windows PowerShell 5.1 for IIS; that part relaunches itself under
`powershell.exe` automatically - you do not need to switch shells.

## 2. Install NDT

One command sets up the server: the deployment share, the NDT Monitor and, if you want, the
WinPE build prerequisites (Windows ADK and WDS).

> [!WARNING]
> `Install-NDT` is for a **new** share only. Running it again on an existing share overwrites
> `Control\*.json` (`CustomSettings.json`, `Sections.json`, `DeploymentGroups.json`, ...) with the
> repository's sample files and stamps the `Deploy` section again - your machines and settings are
> lost. On an existing share use:
>
> - `Update-NDT` to refresh the code (never overwrites existing `Control` files)
> - `Install-NDTMonitor` to add or repair the monitor ([section 3](#3-install-the-ndt-monitor-separately-optional))
> - `New-NDTPEImage -IncludeADK` / `-IncludeWDS` to add the ADK or WDS ([section 4](#4-build-the-winpe-boot-image))

Everything in one step, with a self-signed certificate for the monitor:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -SelfSigned -IncludeADK -IncludeWDS
```

You are prompted for the deploy password (`-DeployPassword` is a SecureString and mandatory); for a
scripted install without prompts, see the unattended example below.

What it does, in this order:

- downloads the repository ZIP and extracts it into `LocalPath`
- stamps the `Deploy` section of `Control\Sections.json` (share, deploy user, password, `MonitorUrl`)
- creates the SMB share, gives the deploy account Full access and removes Everyone, and grants the
  deploy account NTFS Read on the share and Modify on `Operating Systems`, `Reference` and `Logs\progress`
- installs the NDT Monitor (IIS, HTTPS) - what it does and the certificate options are described in
  [section 3](#3-install-the-ndt-monitor-separately-optional)
- with `-IncludeADK`: installs the Windows ADK + WinPE Add-on ([4.1](#41-prerequisites))
- with `-IncludeWDS`: installs and initialises WDS on this server ([4.1](#41-prerequisites))

The monitor, ADK and WDS parts never stop the share install: if one fails you get a warning, the
share is still usable, and you finish that part later with [section 3](#3-install-the-ndt-monitor-separately-optional)
or `New-NDTPEImage -IncludeADK -IncludeWDS`.

Pick the switches you need:

| Switch | Effect |
|---|---|
| `-SelfSigned` | Monitor certificate: create a self-signed one when no certificate for this server is found. Leave it out when you have your own certificate (see below) |
| `-IncludeADK` | Also install the Windows ADK + WinPE Add-on, needed to build the boot image |
| `-IncludeWDS` | Also install and initialise WDS on this server, for PXE boot. Leave it out for ISO-only, or when WDS runs on another server ([4.4](#44-wds-on-another-server)) |
| `-SkipMonitor` | No IIS and no monitor. You can add it later with [section 3](#3-install-the-ndt-monitor-separately-optional) |

Other optional parameters: `-LocalPath` (default `C:\Deploy2026`), `-ShareName` (default
`Deploy2026`), `-ShareUNC` (default `\\<this host FQDN>\Deploy2026`), `-MonitorPort` (default 443),
and the certificate parameters `-CertificatePath`, `-Thumbprint` and `-CertificatePassword`
([Certificate handling](#certificate-handling)).

With your own certificate (a PFX file) instead of a self-signed one:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -IncludeADK -IncludeWDS `
            -CertificatePath 'D:\certs\ndt01.corp.dev.pfx' `
            -CertificatePassword (Read-Host 'PFX password' -AsSecureString)
```

Without the monitor:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -SkipMonitor -IncludeADK -IncludeWDS
```

Scripted, unattended install (no prompts) - pass the deploy password on the command line:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' `
            -DeployPassword (ConvertTo-SecureString -AsPlainText -Force -String 'SecretPWD') `
            -SelfSigned -IncludeADK -IncludeWDS
```

With your own PFX, pass its password the same way:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' `
            -DeployPassword (ConvertTo-SecureString -AsPlainText -Force -String 'SecretPWD') `
            -CertificatePath 'D:\certs\ndt01.corp.dev.pfx' `
            -CertificatePassword (ConvertTo-SecureString -AsPlainText -Force -String 'PfxPWD') `
            -IncludeADK -IncludeWDS
```

Replace the example passwords. A plaintext password in a script file is readable by anyone who can
read the file, so delete the script (and clear the PowerShell history) afterwards. The deploy
password ends up in `Control\Sections.json` on the share in any case.

Note: the `Deploy` section still gets a `MonitorUrl` (derived from the share host and `-MonitorPort`)
even with `-SkipMonitor`. Reporting is best-effort and silently ignored when nothing answers, so
deployments are not affected. Clear `MonitorUrl` in `Control\Sections.json` if you want to remove it.

Check the share:

```powershell
Get-SmbShare Deploy2026
Get-Content C:\Deploy2026\version.json
```

To check the monitor, see **Verify** at the end of [section 3](#3-install-the-ndt-monitor-separately-optional).
Then continue with [section 4](#4-build-the-winpe-boot-image).

## 3. Install the NDT Monitor separately (optional)

Skip this section if `Install-NDT` already installed the monitor without a warning. Use it to:

- add the monitor to a share installed with `-SkipMonitor`
- retry after the monitor part of `Install-NDT` warned (for example: no certificate found and no `-SelfSigned`)
- repair or refresh the monitor, or switch its certificate, on an existing share (never re-run `Install-NDT` for this)

The monitor itself is optional: deployments run without it, it only shows live progress.

The monitor is an IIS web service. It is **HTTPS only** (no HTTP fallback), so it needs a
certificate for this server. Any of these works:

- a certificate from your internal CA (PFX file, or already in `LocalMachine\My`)
- a **self-signed** certificate - add `-SelfSigned` and NDT creates one for you

Deploying machines report progress with either kind (they do not validate the certificate); a
self-signed certificate only makes browsers warn. Without a certificate and without `-SelfSigned`,
the command stops with an error. Details in [Certificate handling](#certificate-handling).

With a certificate it can find for this server:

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

`Install-NDT` accepts the same certificate parameters (`-CertificatePath`, `-Thumbprint`,
`-CertificatePassword`, `-SelfSigned`) and passes them on.

Other options: `-Port` (default 443), `-SitePath`, `-SiteName`, `-AppPoolName`, `-LogRoot`.

Verify (add `-SkipCertificateCheck` if this client does not trust the certificate):

```powershell
Invoke-RestMethod https://ndt01.corp.dev/progress   # returns [] until a machine reports
```

Dashboard: `https://<server-fqdn>:<port>/`. Deploying machines do not validate the certificate, so
neither the name in `MonitorUrl` nor the issuer matters for progress reporting; for a warning-free
browser, open the dashboard by a name on the certificate from a client that trusts it.

## 4. Build the WinPE boot image

`New-NDTPEImage` always builds a fresh `Boot\boot2026.wim` and two boot ISOs from the Windows ADK,
and reads the deploy credentials from the `Deploy` section stamped by `Install-NDT`. The boot
image contains the deploy share path and credentials, so keep `Boot\` protected.

First decide how machines will boot:

| You want | WDS needed on this server | Build command |
|---|---|---|
| PXE (network boot through WDS on this server) **and** the ISOs | yes | `New-NDTPEImage` |
| PXE through a WDS server you **already have on another machine** | no | `New-NDTPEImage -SkipWDS`, then [register the WIM there](#44-wds-on-another-server) |
| Only the ISOs (VMs, USB) | no | `New-NDTPEImage -SkipWDS` |

### 4.1 Prerequisites

There are two prerequisites. Each has its own switch, and the two switches are independent:
use either one, both, or none. A switch does nothing when its prerequisite is already installed,
so it is harmless to keep it on later builds.

| Prerequisite | Needed for | Let NDT install it |
|---|---|---|
| Windows ADK + WinPE Add-on (stable `10.1.26100.x`) | every build | `-IncludeADK` |
| WDS, installed and initialised **on this server** | PXE through this server only (not with `-SkipWDS`) | `-IncludeWDS` |

A missing WDS on this server is not a problem if you use WDS on another machine, or no PXE at all:
build with `-SkipWDS` and this server never needs WDS.

First build with PXE, installing both prerequisites:

```powershell
New-NDTPEImage -IncludeADK -IncludeWDS
```

First build with ISOs only, installing just the ADK:

```powershell
New-NDTPEImage -IncludeADK -SkipWDS
```

On a **new** share you can install them together with the share instead (new share only, see the
warning in [section 2](#2-install-ndt)); the build then needs no switch:

```powershell
Install-NDT -DeployUsername 'CORP\Deploy2026' -IncludeADK -IncludeWDS
```

**What `-IncludeADK` does:** runs `Applications\ADK\install.ps1` from the share. It downloads the
current Microsoft installers (internet access needed), checks their Microsoft signature and the
`10.1.26100.*` version, installs Deployment Tools + WinPE, applies an ADK servicing patch staged in
that folder as `Windows_ADK_*Update*.zip`, and verifies `copype.cmd`. Installer logs go to
`C:\temp\ADK-logs`.

**What `-IncludeWDS` does:** runs `Applications\WDS\install.ps1` from the share. It installs the
WDS role, initialises it standalone with `C:\RemoteInstall`, answers all clients without a PXE
prompt, sets the DHCP coexistence options when the DHCP Server role runs on the same server
(`UseDHCPPorts:No`, `DHCPOption60:Yes`), and uses a 1024-byte TFTP block size without the variable
window (reliable on Hyper-V). If DHCP runs on another server, point PXE clients at WDS there (DHCP
options or an IP helper). If WDS is already initialised the script is not run at all, so a WDS you
set up yourself keeps its own settings.

> [!IMPORTANT]
> **No "Press F12" / "Press Enter for network boot" prompt.** The script sets
> `wdsutil /Set-Server /AnswerClients:All` and `/PxePromptPolicy /Known:NoPrompt /New:NoPrompt`, so
> **every** machine that PXE boots against this WDS loads WinPE straight away, without a keypress.
> This is what makes unattended deployment possible, but it also means:
>
> - A machine whose MAC is registered in NDT (and not `"Install": "NO"`) is **wiped and re-imaged**
>   (disk 0) as soon as it PXE boots - nobody has to confirm.
> - A machine whose MAC is not registered stops in WinPE with an error and a retry prompt; its disk is
>   not touched.
> - **Boot order matters.** On UEFI, `bcdboot` puts Windows Boot Manager first in the firmware boot
>   order after the WinPE phase, so the machine normally continues from disk. On **BIOS** the boot
>   order is fixed: if the network comes before the disk, the machine PXE boots again after the WinPE
>   phase and is re-imaged in a loop. Put the disk before the network, or use F12 network boot from
>   the boot menu.
> - After a deployment, set `"Install": "NO"` in the machine's block (or remove the block) if the
>   machine might PXE boot again.
>
> To get the key prompt back (the client must press F12, otherwise it boots from the next device),
> run on the WDS server:
>
> ```powershell
> wdsutil /Set-Server /PxePromptPolicy /Known:OptIn /New:OptIn
> ```
>
> This only applies when `-IncludeWDS` set up WDS; a WDS you set up yourself keeps its own prompt
> policy.

**If a prerequisite is missing,** `New-NDTPEImage` stops **before building anything** and tells you
which switch to add:

| Situation | Result |
|---|---|
| ADK missing, no `-IncludeADK` | Stops: `copype.cmd not found`. Add `-IncludeADK` |
| `-IncludeADK` fails | Warning, then stops as above |
| WDS missing or not initialised, neither `-IncludeWDS` nor `-SkipWDS` | Stops: add `-IncludeWDS` (PXE from this server) or `-SkipWDS` (ISO only, or WDS on another server) |
| `-IncludeWDS` fails | Warning, then stops as above |
| `-SkipWDS` | WDS is not checked, installed or touched |

In `Install-NDT` a failed `-IncludeADK` or `-IncludeWDS` is only a warning (the share is still
usable); the next `New-NDTPEImage` stops as described above until the prerequisite is in place.

To install them yourself instead: ADK and WinPE Add-on from
<https://learn.microsoft.com/windows-hardware/get-started/adk-install>, and WDS with:

```powershell
Install-WindowsFeature WDS -IncludeManagementTools
wdsutil /Initialize-Server /RemInst:"C:\RemoteInstall"
```

### 4.2 Build with WDS (PXE plus ISOs)

Once the prerequisites are in place, this is the command for every build and rebuild:

```powershell
New-NDTPEImage
```

Result in `C:\Deploy2026\Boot\`:

- `boot2026.wim` - also registered as the WDS boot image "NDT PE Boot 2026" and set as the WDS
  default boot image for x64 (BIOS) and x64uefi (UEFI) clients
- `boot2026.iso` - hybrid BIOS/UEFI (Gen 1 VMs, reference-image capture, "press any key" prompt)
- `boot2026-uefi.iso` - UEFI only, boots unattended (Gen 2 VMs)

To refresh only the WDS registration of an existing WIM (no rebuild, no ISOs, no ADK needed):

```powershell
New-NDTPEImage -RegisterOnly
```

### 4.3 Build without WDS (ISO only)

```powershell
New-NDTPEImage -SkipWDS
```

The same WIM and both ISOs are built, but WDS is neither checked nor touched. `boot2026.wim` stays in
`Boot\` because the ISOs are made from it; it is just not registered anywhere. Boot machines from
the ISO (attach it to the VM or write it to USB).

### 4.4 WDS on another server

If you already run WDS on another machine, this server does not need WDS. Build with `-SkipWDS`
(as in 4.3) and register `Boot\boot2026.wim` on that WDS server yourself. `New-NDTPEImage` only
registers images in a WDS on the server it runs on.

On the WDS server, in an elevated prompt, copy the WIM from the share to a local folder first
(replace `<ndt-server>` with this server's name):

```powershell
New-Item -ItemType Directory C:\Temp -Force | Out-Null
Copy-Item '\\<ndt-server>\Deploy2026\Boot\boot2026.wim' C:\Temp\
```

Then register it and make it the default boot image for BIOS and UEFI clients:

```powershell
wdsutil /Add-Image /ImageFile:"C:\Temp\boot2026.wim" /ImageType:Boot /Name:"NDT PE Boot 2026"
wdsutil /Set-Server /BootImage:Boot\x64\Images\boot2026.wim /Architecture:x64
wdsutil /Set-Server /BootImage:Boot\x64\Images\boot2026.wim /Architecture:x64uefi
```

WDS keeps its own copy of the image, and the WIM contains the deploy credentials, so delete the
local copy afterwards:

```powershell
Remove-Item C:\Temp\boot2026.wim
```

After every rebuild, remove the old image first, then repeat the copy, register and delete steps:

```powershell
wdsutil /Remove-Image /Image:"NDT PE Boot 2026" /ImageType:Boot /Architecture:x64
```

Without the x64uefi default, UEFI clients fail with `0xc0000001`. PXE clients must reach that WDS
server (DHCP options or an IP helper), and WinPE must reach the deploy share on this server.

### 4.5 Trust your internal root CA in WinPE (`-RootCACertName`)

> [!IMPORTANT]
> WinPE trusts only the public root CAs it ships with. If anything **in WinPE** connects over TLS to
> a server whose certificate comes from your **internal CA**, build the image with
> `-RootCACertName`, or that connection fails with a certificate error.

When you need it:

- scripts that validate TLS themselves, for example `Invoke-NDTSql` with `Encrypt` on, or your own
  `PostPEScript` / WinPE steps that call internal HTTPS endpoints
- **not** for the NDT Monitor: progress reporting skips the certificate check, so the monitor works
  with an internal-CA or a self-signed certificate without it

How it works: the root CA certificate(s) whose subject contains the name you pass are exported from
this server's `LocalMachine\Root` store into the image, and imported into the WinPE root store at
every boot. If no certificate matches, the build stops before anything is built.

Find the exact subject name of your root CA on this server:

```powershell
Get-ChildItem Cert:\LocalMachine\Root | Select-Object Subject, Thumbprint
```

Then build with it (replace the example name):

```powershell
New-NDTPEImage -RootCACertName 'Corp Root CA'
```

It combines with every other option, for example ISO only with extra drivers:

```powershell
New-NDTPEImage -SkipWDS -RootCACertName 'Corp Root CA' -DriverPath 'C:\Deploy2026\Drivers\PE'
```

Pass `-RootCACertName` on **every** rebuild: each build starts from a fresh ADK image, so a
rebuild without it drops the root CA again. Rebuild when the root CA certificate is renewed.

### 4.6 Experimental: PowerShell 7 in WinPE (`-PS7`)

`-PS7` builds an extra image with PowerShell 7 inside WinPE, and the WinPE deployment script then
runs under `pwsh.exe` instead of Windows PowerShell 5.1. It is a proof of concept and **not
supported by Microsoft**; the normal image (without `-PS7`) is the one to use in production.

The PS7 image never replaces the production image:

- it is written to separate files: `Boot\boot2026-ps7.wim`, `boot2026-ps7.iso` and `boot2026-ps7-uefi.iso`
- with WDS it is registered as "NDT PE Boot 2026 (PS7 POC)" and is **never** made the default boot image
- inside WinPE, `pwsh.exe` is at `X:\PowerShell7\pwsh.exe` and on `PATH` (also in F8 prompts)

Give VMs that boot it at least **2048 MB** minimum RAM (WinPE has no page file; with Hyper-V
Dynamic Memory a lower minimum can run WinPE out of memory during the image apply).

Build it ISO only, downloading the latest PowerShell 7 release from GitHub:

```powershell
New-NDTPEImage -PS7 -SkipWDS
```

Or with a PowerShell 7 zip you already have (`PowerShell-7.x.x-win-x64.zip`, replace the path):

```powershell
New-NDTPEImage -PS7 -SkipWDS -PS7ZipPath 'C:\Temp\PowerShell-7.6.1-win-x64.zip'
```

`-PS7ZipUrl <url>` downloads a specific zip instead of the latest release. `-PS7` combines with the
other options, including `-RootCACertName`.

### Useful options

| Parameter | Purpose |
|---|---|
| `-IncludeADK` | Install the Windows ADK + WinPE Add-on first when they are missing (can be combined with `-IncludeWDS`) |
| `-IncludeWDS` | Install and initialise WDS on this server first when it is not initialised (ignored with `-SkipWDS`) |
| `-SkipWDS` | Do not check or use WDS on this server (ISO only, or WDS on another server) |
| `-DriverPath <folder[]>` | Inject extra NIC / storage drivers into the image (default `Drivers\PE`) |
| `-RootCACertName <subject>` | **Trust your internal root CA inside WinPE** - needed when WinPE scripts validate TLS against internal-CA certificates. See [4.5](#45-trust-your-internal-root-ca-in-winpe--rootcacertname) |
| `-PS7` | Experimental: extra image with PowerShell 7 in WinPE (separate `boot2026-ps7.*` files). See [4.6](#46-experimental-powershell-7-in-winpe--ps7) |
| `-DeploySection <name>` | Read share credentials from another section of `Sections.json` (default `Deploy`) |
| `-SkipISO` | Build the WIM (and WDS registration) only |
| `-WhatIf` / `-Verbose` | Preview or see detail |

Rebuild the image whenever the WinPE scripts, the deploy credentials or the trusted root CA change.

## 5. Next steps

```powershell
# Import an OS image (put the WIM under C:\Deploy2026\Operating Systems\ first)
Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\<folder>\install.wim' -Index 1
```

Then register machines by MAC address (`Add-NDTComputer`), check them with
`Test-NDTDeployment -MAC <MAC>`, boot from the ISO or PXE and follow progress on the monitor.
