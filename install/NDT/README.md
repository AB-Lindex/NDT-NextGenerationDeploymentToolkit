# NDT - Next Deployment Toolkit

A lightweight PowerShell replacement for MDT. No GUI and no XML wizards - a new
Windows deployment share is provisioned, upgraded, and driven entirely from
PowerShell 5.1/7 and a small set of JSON control files. WDS/PXE handles network
boot; the deploy share is a standard Windows SMB share.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+ (PowerShell 7 recommended for importing; commands that need IIS or WDS relaunch under `powershell.exe` automatically)
- Administrator rights (share creation, IIS, WDS, and WinPE build all require it)
- Windows Server with Desktop Experience if you use WDS on the NDT server (Server Core has no WDS image store). `-IncludeWDS` on `Install-NDT` or `New-NDTPEImage` installs and initialises WDS from the share's `Applications\WDS\install.ps1` (skipped when already initialised; it answers all clients with **no** "Press F12" PXE prompt, so a registered machine that PXE boots is re-imaged without confirmation - keep the disk before the network in the BIOS boot order). Without a ready WDS, `New-NDTPEImage` stops before building unless `-SkipWDS` is given; use `-SkipWDS` for ISO-only, or when WDS runs on another server (register `Boot\boot2026.wim` there yourself)
- Windows ADK + WinPE Add-on, stable `10.1.26100.x` (only for `New-NDTPEImage`; the `10.1.28000.x` preview kit does not work for x64). `-IncludeADK` on `Install-NDT` or `New-NDTPEImage` installs both from the share's `Applications\ADK\install.ps1` (skipped when already installed)
- Internet access to GitHub for `Install-NDT` and `Update-NDT`
- `Microsoft.PowerShell.ConsoleGuiTools` (only for `New-NDTComputerTui`)

## Installation

```powershell
Install-Module NDT -Scope AllUsers
```

To update an AllUsers install, run `Install-Module NDT -Force -Scope AllUsers`. Do not use
`Update-Module` on PowerShellGet 2.x: it installs to CurrentUser and that newer copy then
shadows the AllUsers one.

From a clone of the repository:

```powershell
Import-Module .\install\NDT\ndt.psd1
```

## Quick start

```powershell
# 1. Provision a new NDT deployment share (prompts for the deploy password)
Install-NDT

# 2. Build the WinPE boot image and register it in WDS
New-NDTPEImage

# 3. Import an operating system image
Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\ref-w2025dcg\w2025dcg.wim' -Index 1

# 4. Register a machine to deploy (keyed by MAC address)
Add-NDTComputer -MAC '00:15:5D:02:56:05' -Computername srv05 -OS WIN2025DCG `
    -IPAddress '10.0.3.25/24' -DeploymentGroups 'General Settings','SMC'

# 5. Validate the configuration before booting
Test-NDTDeployment -MAC '00:15:5D:02:56:05'

# 6. Boot the machine (PXE or boot ISO) and follow it live
Watch-NDTDeployment -Computername srv05
```

`Install-NDT` parameters: `-LocalPath` (default `C:\Deploy2026`), `-ShareName`, `-ShareUNC`,
`-DeployUsername` (default `Corp\Deploy2026`), `-DeployPassword` (mandatory, prompted),
`-RepoZipUrl`, `-MonitorPort` (default `9999`), the monitor certificate (`-CertificatePath`,
`-Thumbprint`, `-CertificatePassword`, or `-SelfSigned` to create a self-signed one when none is
found), `-IncludeADK` (also install the Windows ADK + WinPE Add-on for `New-NDTPEImage`; a failure
is only a warning), `-IncludeWDS` (also install and initialise WDS; a failure is only a warning)
and `-SkipMonitor`.

## Commands

| Command | Purpose |
|---|---|
| `Install-NDT` | Bootstrap a new deployment share (download code, stamp credentials, create SMB share, give the deploy account NTFS Read on the share and Modify on `Operating Systems`, `Reference` and `Logs\progress`, install the monitor). |
| `Update-NDT` | In-place upgrade that refreshes code while preserving Control config, credentials, WIMs, certificates, and logs. |
| `Install-NDTMonitor` | Install the NDT Monitor IIS progress web service (idempotent, HTTPS only). Certificate by `-CertificatePath`, `-Thumbprint`, or the server's FQDN (PFX in `install\NDTMonitor`, else `LocalMachine\My`); `-SelfSigned` creates a self-signed one (FQDN + short name, 5 years) when none is found. Deploying machines skip the certificate check (and, in Windows, any certificate downloads), so self-signed works for progress reporting. |
| `New-NDTPEImage` | Build the WinPE boot WIM, two bootable ISOs (Gen 1 hybrid + Gen 2 UEFI no-prompt), inject drivers and the F8 command prompt, and update the WDS boot image (also set as the WDS default for x64 and x64uefi clients). Switches: `-IncludeADK`, `-IncludeWDS`, `-SkipISO`, `-SkipWDS`, `-RegisterOnly`, `-DriverPath`, `-DeploySection`, `-RootCACertName`, `-PS7` (experimental). |
| `Get-NDTComputer` / `Add-NDTComputer` / `Set-NDTComputer` / `Remove-NDTComputer` | Manage per-machine entries in `CustomSettings.json` and in `Control\Projects\**\*.json` (see below). |
| `Remove-NDTProgress` | Delete a computer's NDT Monitor progress file (called by `Add-`/`Remove-NDTComputer`). |
| `Get-NDTOs` / `Add-NDTOs` / `Set-NDTOs` / `Remove-NDTOs` | Manage the OS catalog in `OS.json`. |
| `Test-NDTDeployment` | Read-only dry-run validation of a machine's full deployment configuration (machine block and its source file, duplicate or unreadable machine files, sections, OS key, WIM, PostPEScript scripts and groups, groups, actions, script paths, finish action). Entries starting with `_` (machine `Sections`, `DeploymentGroups`, group step keys) are comments, also skipped at deploy time: shown as `[IGNORED]`, never counted. Returns `$true`/`$false`. |
| `Watch-NDTDeployment` | Live progress bar for a machine (by `-Computername` or `-MAC`) until the NDT Monitor reports Done. `-TimeoutMinutes`, `-PollSeconds`, `-MonitorUrl`, `-SkipCertificateCheck`. |
| `New-NDTComputerTui` | PowerShell 7 terminal form for adding a computer (needs `Microsoft.PowerShell.ConsoleGuiTools`). Add only. |
| `Get-NDTCatalog` / `Test-NDTComputerEntry` | Read-only helpers for front ends: available OS/sections/groups, and validation + key-overlap check of a proposed entry. |
| `Get-NDTMachine` / `Get-NDTEffectiveSetting` / `Resolve-NDTMachineOS` / `Resolve-NDTOsImage` / `Resolve-NDTSharePath` / `Resolve-NDTDeployDrive` / `Resolve-NDTDeploySection` / `Resolve-NDTFinishAction` / `Format-NDTSecret` / `Send-NDTMonitorProgress` / `Test-NDTInstallDisabled` | Lookups the deploy scripts use at run time: merged machine set, effective settings, OS (machine block, else first referenced section), the OS image (WIM path, index - default 1 - and optional unattend template from `OS.json`), share-relative control-file paths to full paths, the share drive letter (`NDTDeployDrive` in the `Deploy` section of `Sections.json`, default `Z:`; A, B, C, S and X refused; changing it needs a rebuilt boot image), deploy-section resolution, the FinishAction that applies (machine block, else deploy section, else `DESKTOP`; `RESTART` = `REBOOT`), masking of secrets in output, one best-effort progress post to the NDT Monitor for WinPE and Windows (retry, TLS check skipped for https), and the `Install:NO` guard. |
| `Invoke-NDTPEGroup` / `Invoke-NDTPEScript` | WinPE runner used by `install.ps1`: runs a deployment group's `Script` steps (or one share script) under PowerShell 5 - for `PostPEScript` entries and for the steps with `"Phase": "WinPE"` that continue a reference-image session (capture, move, wipe) after sysprep. |

## Per-project machine files

Besides `Control\CustomSettings.json`, machine blocks (same format, keyed by MAC address) can
live in any `*.json` file under `Control\Projects\`, at any depth - for example
`Projects\ProjectA\web-tier.json` (many machines) or `Projects\ProjectA\sql01.json` (one).
The effective machine set is the union of all files.

```powershell
Add-NDTComputer -File 'ProjectA\sql01' -MAC '00:15:5D:02:56:06' -Computername sql01 -OS WIN2025DCG
Get-NDTComputer | Select-Object MAC, Computername, SourceFile
```

- `Add-NDTComputer -File` is relative to `Control\Projects` (`.json` is appended if missing; folders
  and file are created; rooted paths and `..` escapes are rejected). Without `-File` the entry goes
  to `CustomSettings.json`.
- `Get-NDTComputer` adds a `SourceFile` property (relative to `Control`). `Set-`/`Remove-NDTComputer`
  write back to whichever file holds the MAC; removing the last MAC leaves the file as `{}`.
- A MAC defined more than once, or an invalid JSON file, aborts deployment (reported in WinPE before
  the disk is touched) and fails `Test-NDTDeployment`. `Set-`/`Remove-NDTComputer` refuse a duplicated
  MAC and `Get-NDTComputer` warns about it.
- Only MAC-shaped keys count; other keys are ignored. `Update-NDT` never removes or overwrites
  anything in `Control\Projects`. `Sections.json`, `DeploymentGroups.json` and
  `DeploymentActions.json` remain single files. `New-NDTComputerTui` still writes to `CustomSettings.json`.

## Spreading load across shares

A MAC block's `Deploy` key names a deploy section in `Sections.json`. When that section's `Share`
is another NDT server, WinPE remaps `Z:` to it right after the MAC lookup (before the disk is
touched). The WIM, drivers, unattend, first-boot files and applications then come from that share,
and its own copy of the configuration is validated again. The boot image itself is still loaded
from the original server. Keep the `Control` files of all servers in sync; only the `Deploy`
section differs per server. An unreachable share, or a MAC missing there, stops with a retry
prompt. See the repository README.

## Boot media

`New-NDTPEImage` writes two ISOs to `Boot\` (skip both with `-SkipISO`):

| ISO | Firmware | Use |
|---|---|---|
| `boot2026.iso` | Hybrid BIOS/EFI (`MakeWinPEMedia`) | Gen 1 VMs. Keeps the "Press any key to boot from CD" prompt. Reference-image prep on a BIOS VM stages its `boot.wim` locally. |
| `boot2026-uefi.iso` | UEFI-only, no-prompt (`oscdimg` + `efisys_noprompt.bin`) | Gen 2 VMs. Boots straight into WinPE with no keypress, so unattended deployment is not blocked. Reference-image prep on a UEFI VM stages its `boot.wim` locally. |

Both ISOs are built from the same staging tree, so the WinPE contents are identical - only the El Torito boot sector differs.

```powershell
# Gen 1 VM
Set-VMDvdDrive -VMName '<vmname>' -Path 'C:\Deploy2026\Boot\boot2026.iso'

# Gen 2 VM (Secure Boot can stay enabled - the ISO boots fine with it on)
Set-VMDvdDrive -VMName '<vmname>' -Path 'C:\Deploy2026\Boot\boot2026-uefi.iso'
```

On Gen 2, WDS/UEFI moves the DVD ahead of the disk for the first boot and the
firmware boot order reverts to the disk automatically after the WinPE phase, so
the DVD does not need to be ejected between phases.

Other `New-NDTPEImage` inputs:

- **Drivers**: everything under `Drivers\PE` (or `-DriverPath`) is injected with `DISM /Add-Driver /Recurse /ForceUnsigned`, so WinPE can see NICs and storage it lacks (e.g. VMware `vmxnet3`/`pvscsi`). Drivers for the deployed OS live in `Drivers\OS\<Platform>` and are injected by `install.ps1`, not by this command.
- **Internal HTTPS**: `-RootCACertName <subject>` exports that root certificate from this host and imports it into WinPE at boot, for scripts that validate TLS themselves (e.g. `Invoke-NDTSql` with `Encrypt`). The NDT Monitor does not need it: progress posts skip the certificate check.
- **`-PS7`**: experimental image with PowerShell 7 inside WinPE, written to separate `boot2026-ps7.*` files so the production image is never overwritten. Unsupported by Microsoft. It needs more memory: WinPE has no page file, and with Hyper-V Dynamic Memory the RAM taken back from an idle WinPE is not returned fast enough for a sudden spike. With a Minimum RAM of about 1.4 GB, a second `pwsh` started from F8 during the image apply ran WinPE out of memory (DISM error 1450). Set the VM's Minimum RAM to at least 2048 MB for the PS7 image (about 2560 MB if you start `pwsh` from F8 during the apply), or use `cmd` in F8 then.

### F8 command prompt

Every image built by `New-NDTPEImage` has the MDT / ConfigMgr F8 behaviour: press F8
in WinPE (also while it waits for the network) to open a command prompt; each press
opens another one. WinPE does not restart or shut down (end of the WinPE phase,
`Install:NO`, reference-session disk wipe) until every F8 prompt is closed, and the
NDT Monitor shows that it is waiting. The deployment runs in the main window; if it
ends without restarting, that window becomes a debug shell and `EXIT` there restarts
WinPE. The listener (`X:\Deploy\NDTF8.exe`) is compiled during the build from
`Scripts\unattend2026\WindowsPE\NDTF8.cs` with the .NET Framework 4 `csc.exe` that
ships with Windows. Rebuild older boot images to get it.

## NDT Monitor

`Install-NDT` installs the NDT Monitor (IIS, default port `9999`) unless `-SkipMonitor` is given; `Install-NDTMonitor` installs it on its own and is idempotent. Deploying machines report progress to it from WinPE and from Windows. Data is stored per computer name in `Logs\progress`, with a daily audit log. Use `Watch-NDTDeployment` to follow a machine and `Remove-NDTProgress` to clear its entry.

## Updating a share

`Update-NDT` refreshes the code of an existing share and preserves `Control\*.json`, credentials, WIMs, certificates, `Applications2026\`, `Reference\` and `Logs\`. If the share is already on the latest repo commit it does nothing; use `-Force` to re-apply anyway. A timestamped backup of `Control\` and `install\` is taken first (`-NoBackup` skips it). Rebuild the boot image with `New-NDTPEImage` afterwards if `install.ps1`, drivers or the WinPE launcher changed.

The installers in `Applications\` are the repository's versions and are overwritten by `Update-NDT`, so do not edit them in place on a share. Put a useful improvement into the repo (pull request) so every share gets it. For a company-specific installer, copy it to a name that is not in the repo (for example `Applications\VS Code - Company\` or `Applications2026\VS Code\`) and point a new action in `DeploymentActions.json` at it; `Update-NDT` leaves those alone. `Update-NDT -Preserve 'Applications'` keeps all existing files in `Applications\` and only adds new ones. Files removed from the repo are never deleted from a share; remove retired installers by hand.

The module also stays on the share (`install\NDT`): the deploy scripts import it at run time for the machine, OS, deploy-section and settings lookups, and stop with an error if it is missing. Before copying anything, `Install-NDT` and `Update-NDT` import-test the new module under Windows PowerShell 5.1 and PowerShell 7 and abort if that fails; `Update-NDT` then replaces `install\NDT` through a temporary folder. Update the installed module first (`Install-Module NDT -Force -Scope AllUsers`), because an older module's `Update-NDT` still removes `install\NDT` from the share.

## SQL access

The share contains `Scripts\unattend2026\Invoke-NDTSql.ps1`, a parameterised T-SQL helper that
connects over TCP (default 1433) with a SQL login using `System.Data.SqlClient`. It works in the
production WinPE (PowerShell 5.1), the experimental PowerShell 7 WinPE and a normal OS. Settings
come from an `NDTSql` section in `Control\Sections.json` (`Server`, `Database`, `Username`,
`Password`, optional `Port`, `Encrypt`, `TrustServerCertificate`); add it by hand, since
`Update-NDT` does not change an existing `Sections.json`. Use a read-only login. NDT does not use
it for its own lookups yet. See the repository README.

## Starting a deployment from inside Windows

Not a module command: run `Scripts\unattend2026\Start-Refresh.ps1` elevated from the share. It validates the machine, stages the boot ISO's WinPE locally, adds a one-shot ramdisk boot entry and reboots into the normal WinPE deployment. See the repository README.

## Links

- Project: https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit
