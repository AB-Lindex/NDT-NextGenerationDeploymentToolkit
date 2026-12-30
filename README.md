# NDT — Next Deployment Tool

A lightweight PowerShell-based replacement for MDT (which is now EOL).  
The goal is to keep it simple: PowerShell 5 and 7, WDS/PXE for network boot, JSON files for all configuration, no GUI.

> **Status:** PGD — Pretty Good Deployment 🙂  
> No formal version numbers yet.
See my first video of a deployment here:
https://www.youtube.com/watch?v=8z-uKonbEoE

---

## Features

- **Unattended deployment** of Windows Server and Windows 11 Enterprise: WinPE applies a WIM with DISM, a per-machine `unattend.xml` is generated, and a step engine installs roles, applications and updates after first boot.
- **Configuration is JSON only** - five files in `Control\`, machines keyed by MAC address. No GUI, no database, no XML wizards.
- **Three ways to start**: PXE (WDS), a boot ISO (BIOS or UEFI VMs), or from inside a running Windows (`Start-Refresh.ps1`).
- **Resumable step engine**: reboots, pauses ("Continue Deployment" shortcut), AD/SQL logon switching and Windows Update loops survive restarts.
- **Reference images**: sysprep and capture from WinPE, then publish the WIM to the OS catalog.
- **Hardware detection** (physical/virtual, vendor, model) with automatic driver injection into both WinPE and the deployed OS.
- **NDT Monitor**: IIS dashboard with live progress per machine (the MDT monitoring replacement).
- **Safety guards**: `Install:NO` per machine, full pre-flight validation before the disk is touched, and a `Test-NDTDeployment` dry run.
- **Finish actions** (desktop, prompt, reboot, shutdown, logoff) just like MDT's `FinishAction`.
- **F8 command prompt in WinPE**, like MDT and ConfigMgr: press F8 for a troubleshooting prompt; WinPE does not restart until it is closed.
- **PowerShell module** (`NDT`, published to the PowerShell Gallery) to install, upgrade and administer the share.

---

## Requirements

| Where | Requirement |
|---|---|
| NDT server | Windows Server with Desktop Experience (WDS does not fully run on Server Core), SMB share, PowerShell 5.1 or 7, internet access to GitHub for `Install-NDT` / `Update-NDT`. IIS is installed automatically for the NDT Monitor. |
| Boot image build | Windows ADK **and** WinPE add-on, stable `10.1.26100.x` (the `10.1.28000.x` Arm64 preview kit does **not** work for x64 deployments). `Applications\ADK\install.ps1` installs a supported version; `Install-NDT -IncludeADK` or `New-NDTPEImage -IncludeADK` runs it from the share (skipped when already installed). |
| Network boot | WDS role on the NDT server, with DHCP pointing PXE clients at it (not needed when you only use boot ISOs or `Start-Refresh.ps1`). `Install-NDT -IncludeWDS` or `New-NDTPEImage -IncludeWDS` installs and initialises it with `Applications\WDS\install.ps1` (skipped when already initialised); `New-NDTPEImage` registers the boot image and makes it the default for x64 and x64uefi clients, and stops before building when WDS is not ready (add `-IncludeWDS`, or `-SkipWDS`). With WDS on another server, build with `-SkipWDS` and register `Boot\boot2026.wim` there with `wdsutil /Add-Image` (plus `/Set-Server /BootImage` for x64 and x64uefi). |
| Targets | BIOS (MBR) or UEFI (GPT); Hyper-V Gen 1/Gen 2 (Secure Boot may stay on), VMware, or physical hardware. PowerShell 5.1 is in-box; PowerShell 7 is installed by the deployment. |
| Accounts | A dedicated deploy account with access to the share (default `Corp\Deploy2026`), stamped into the `Deploy` section by `Install-NDT`. |

---

## Quick start

```powershell
Install-Module NDT -Scope AllUsers

# 1. Provision a new NDT deployment share (prompts for the deploy password)
Install-NDT

# 2. Build the WinPE boot image, boot ISOs and register it in WDS
New-NDTPEImage

# 3. Register an operating system image
Add-NDTOs -Key WIN2025DCG -Path 'Operating Systems\ref-w2025dcg\w2025dcg.wim' -Index 1

# 4. Register a machine to deploy (keyed by MAC address)
Add-NDTComputer -MAC '00:15:5D:02:56:05' -Computername srv05 -OS WIN2025DCG `
    -IPAddress '10.0.3.25/24' -DeploymentGroups 'General Settings','SMC'

# 5. Validate the configuration before booting
Test-NDTDeployment -MAC '00:15:5D:02:56:05'

# 6. Boot the machine (PXE or ISO) and follow it live
Watch-NDTDeployment -Computername srv05
```

Files that are not in the repository (WIM files, certificates, licensed installers, `Applications2026\`) must be added to the share manually.

### Ways to start a deployment

| Method | When to use |
|---|---|
| **PXE / WDS** | Physical machines and VMs on a network with DHCP pointing at WDS. `New-NDTPEImage` registers the boot image. |
| **Boot ISO** | `Boot\boot2026.iso` (hybrid BIOS/EFI, Gen 1) or `Boot\boot2026-uefi.iso` (UEFI only, no keypress, Gen 2). See [Boot media](#boot-media). |
| **From inside Windows** | `Start-Refresh.ps1` re-images the running machine in place. See [Phase 1](#starting-phase-1-from-inside-windows-re-image-in-place). |

---

## How it works

Deployment flows through two phases.

### Phase 1 — Windows PE

The machine boots WinPE (via PXE/WDS, a boot ISO, or `Start-Refresh.ps1`) and loads `Boot/boot2026.wim`.  
`Scripts/unattend2026/install.ps1` runs and performs:

1. Checks for the reference-session flag (`DeployCapture.flag` on any drive, written by the sysprep step) — if present, after the configuration is validated it continues the machine's `DeploymentGroups` in WinPE (steps with `"Phase": "WinPE"`: capture, move the WIM, wipe the disk) instead of a normal deployment. See [Reference images](#reference-images).
2. Detects firmware type (BIOS/Gen1 or UEFI/Gen2) and hardware (`Get-Hardware.ps1`: physical or virtual, hypervisor, vendor, model, serial) — disk is not touched until all validations pass.
3. Looks up the machine by MAC address in `Control/CustomSettings.json` and `Control/Projects/**/*.json` (merged, see [Projects](#projects-per-project-machine-files)); aborts (with a retry prompt, before the disk is touched) if not found, if the MAC is defined more than once, or if a JSON file is invalid. If the block has `"Install": "NO"` the machine reboots without touching the disk.
   - Resolves the machine's deploy section (its `Deploy` key, else `Deploy`). If that section's `Share` differs from the share WinPE booted from, `Z:` is remapped to it and the lookup above runs again on that share's own configuration. The WIM, drivers, `PostPEScript`, unattend template and first-boot files then all come from that share. See [Spreading load across shares](#spreading-load-across-shares). A share that can't be reached, a MAC missing there or a missing deploy section stops with a retry prompt before the disk is touched.
4. Resolves and validates the OS image path and index from `Control/OS.json`; an unresolvable OS shows a retry prompt (the MAC block is reloaded, before the disk is touched), aborts if the WIM file is not found.
5. All pre-flight checks passed — partitions disk 0 with diskpart (GPT/EFI for UEFI; MBR/active for BIOS).
6. Applies the OS image to `C:\` with DISM, then creates an empty `C:\temp` if the image has none (application scripts expect it; NDT itself writes nothing there).
7. Injects OS drivers from `Drivers\OS\<Platform>` whose folder name matches the detected hardware (best-effort, see [Drivers](#drivers)).
8. Runs the optional `PostPEScript` entries from the machine's block (one entry or an array, in order; each is a script path or a deployment group name; PowerShell 5, after the image is applied).
9. Creates the deployment folder `C:\Windows\Temp\DeploymentLogs` on the target (a stale one from a captured image is deleted first; only SYSTEM and Administrators get access) and copies `install2026.ps1` and a `settings.json` (deploy share credentials, local admin password, monitor URL, finish action, start time) into it. NDT writes nothing to `C:\temp`.
10. Generates `unattend.xml` from the template, replacing placeholders with values from the machine's block (`CustomSettings.json` or `Control/Projects`). An OS can point at its own template via `Unattend` in `OS.json`.
11. Applies `unattend.xml` to the offline image, runs BCDBoot and reboots.

Press **F8** at any time in WinPE (also while it waits for the network) to open a command prompt, as in MDT and ConfigMgr. Each press opens another prompt. Before WinPE restarts or shuts down (end of Phase 1, `Install:NO`, the disk wipe of a reference session) it waits until every F8 prompt is closed, and the NDT Monitor shows that it is waiting. The deployment itself runs in the main window; if it ends without restarting (an error, or `X` at the share-mapping retry prompt) that window becomes a debug shell, and typing `EXIT` there restarts WinPE.

Throughout Phase 1 progress is reported to the [NDT Monitor](#ndt-monitor) (best-effort, never blocks deployment). The log is written to `X:\install.log` and copied into the deployment folder as `install.log` once the image is applied (a failure before that leaves no log on the disk). The folder path is defined once, in `install.ps1`.

#### Starting Phase 1 from inside Windows (re-image in place)

An already-installed machine can enter Phase 1 without PXE. Run, elevated, from the deploy share:

```powershell
\\<server>\Deploy2026\Scripts\unattend2026\Start-Refresh.ps1
```

`Start-Refresh.ps1` checks the machine against the share (MAC block in `CustomSettings.json` or `Control/Projects`, `Install:NO` guard, OS key, WIM and `Boot/boot2026.iso` exist) and asks you to type the computer name (`-Force` skips this). It then stages `boot.wim` and `boot.sdi` from the ISO to `C:\NDT-PE`, adds a one-shot ramdisk BCD entry (`bcdedit /bootsequence`; `winload.efi` on UEFI, `winload.exe` on BIOS) and reboots. WinPE then runs the normal `install.ps1` flow above. The script wipes nothing itself; if WinPE aborts before partitioning, the next boot returns to the current Windows. There is no user-state backup/restore.

### Phase 2 — First boot and post-deployment steps

`unattend.xml` bootstraps the deployment automatically on first logon via two mechanisms (both are needed to cover sysprepped and clean images):

- **specialize pass** — writes `RunOnce\Deploy2026` and enables AutoAdminLogon so the script fires even if OOBE is skipped.
- **oobeSystem FirstLogonCommands** — directly launches `install2026.ps1` for sysprepped images that run OOBE.

`install2026.ps1` runs under PowerShell 5 (via RunOnce/FirstLogonCommands) and:

1. Exits immediately if `deploy-complete.flag` exists in its own folder (prevents double-run caused by both mechanisms firing on the same logon), unless it is started with `-AdminPwd`/`-DeployPwd` to rerun a finished deployment (see below). `install2026.ps1` runs from, and keeps everything in, the deployment folder `C:\Windows\Temp\DeploymentLogs`.
2. Handles the reboot-flag (`reboot.flag`) to distinguish a re-logon loop from a genuine completed reboot.
3. Re-registers `RunOnce\Deploy2026` so deployment survives any intermediate reboots.
4. Waits for a usable IPv4 address, then maps the deployment share (on the drive recorded in `settings.json`, `Z:` unless `NDTDeployDrive` says otherwise) from the credentials in `settings.json`, retrying until `<drive>\Control\CustomSettings.json` is reachable (timeout `MapTimeoutSec` in the deploy section, default 120 s). This matters on physical NICs that are slow to get a link.
5. Installs PowerShell 7 if not already present.
6. Runs `Gather2026.ps1` (PowerShell 5.1) to add an `OS` section to `settings.json`: product name, edition ID, installation type (`Server` / `Server Core` / `Client`), display version, build (`CurrentBuild.UBR`), version, architecture and product type (1 workstation, 2 domain controller, 3 server). Skipped when `settings.json` already has an `OS` section; a failure is logged as a warning and the deployment continues.
7. Launches `Install-NDT.ps1 -DeployDir <folder>` via `pwsh.exe` (PS7) as a child process.

`Install-NDT.ps1` runs under PowerShell 7 and drives all post-deployment work:

1. Reads the machine's deployment groups from its MAC block (`CustomSettings.json` or `Control/Projects`, matched by MAC address). A machine without `DeploymentGroups` is an OS-only deployment and is reported as done immediately.
2. Loads the ordered steps for each group from `DeploymentGroups.json`; resolves each step's action from `DeploymentActions.json`.
3. Tracks completed steps in `install-steps.json` (in the deployment folder) so deployment can resume after a reboot exactly where it left off.
4. Supports five step types:
   - **Script** — runs a `.ps1`, `.cmd`, or `.bat` file from the Applications folder, with optional parameters from `CustomSettings.json`. Can target PowerShell 5, PowerShell 7, or cmd.exe. All script output (stdout, errors, warnings) is written to `install-NDT.log` in the deployment folder. Every step can find that folder in `$env:NDT_DEPLOYDIR` (for example to read the `Hardware` block of `settings.json`, as `Applications\VMware Tools\install.ps1` does). A non-zero exit code (other than `3010`/`1641`) or a terminating error is logged as `ERROR` and reported to the monitor as `Failed`. By default the deployment continues with the next step (the failed step is flagged in `install-steps.json` and not re-run); set `"ContinueOnError": false` on the action to stop the deployment instead (the engine exits with the script's exit code, so `install2026.ps1` takes the failure path).
   - **Reboot** — saves progress, writes AutoLogon credentials to the registry, calls `shutdown /r /t 10`, and exits with code `3010` so the parent script knows to write `reboot.flag` and skip cleanup.
   - **AutoLogon** — switches the AutoAdminLogon account mid-deployment, useful for operations that must run as an AD user (gMSA creation, cluster setup, SQL Always On, etc.). Credentials are resolved by looking up the step's `Reference` name as a key in `Sections.json` (`Username` + `Password`). Multiple named entries (e.g. `ADLogon-AD01`, `ADLogon-AD02`) allow logging on to different Active Directories without any code changes.
   - **WindowsUpdate** — runs the Windows Update script; if it exits `3010` the step is not marked complete and the engine exits `3010` (iterates until no reboot is needed); if it exits `0` the step is marked complete.
   - **Pause** — creates a "Continue Deployment" shortcut on `C:\Users\Public\Desktop`, marks the step complete, and exits `3011` so the parent script removes RunOnce (a reboot while paused does not auto-resume).

When all steps are done with no pending reboot, `install2026.ps1`:
- Unmounts the deployment share.
- Removes `RunOnce\Deploy2026` and disables AutoAdminLogon.
- Writes `deploy-complete.flag` in the deployment folder and blanks the Administrator and Deploy passwords in its `settings.json`. Logs, `install-steps.json`, `settings.json` and `install2026.ps1` stay where they are, in `C:\Windows\Temp\DeploymentLogs` (the folder MDT uses for its logs); nothing was ever in `C:\temp`.
- Runs the **finish action**.

If `Install-NDT.ps1` exits with any other code, RunOnce and AutoLogon stay in place, the passwords stay in `settings.json`, and the finish action runs with a failure status.

**Rerunning a finished deployment.** To re-run steps or run steps added since, start the script from the deployment folder with the two passwords that were blanked:

```powershell
powershell.exe -ExecutionPolicy Bypass -File C:\Windows\Temp\DeploymentLogs\install2026.ps1 -AdminPwd '<local admin password>' -DeployPwd '<deploy account password>'
```

Supplying either parameter while `deploy-complete.flag` exists starts the rerun and removes the flag; `-DeployPwd` is required to map the share, and without `-AdminPwd` a Reboot step cannot sign in automatically. Only steps not yet in `install-steps.json` run and logs are appended. The parameters also override the stored passwords on a normal run. The copy of `install2026.ps1` is the one from deployment time; copy a newer one from `Scripts\unattend2026` on the share over it if needed.

### Finish action

`FinishAction` (set on a machine block, or site-wide on the deploy section; the machine wins) decides what happens when deployment ends, on success **and** on failure:

| Value | Behaviour |
|---|---|
| `DESKTOP` (default) | Leave the desktop as is. |
| `PROMPT` | System-modal popup with computer name, finish time, duration and, on failure, the reason. Works on Server Core too. |
| `REBOOT` / `SHUTDOWN` | `shutdown.exe /r` or `/s` after 10 s. `RESTART` is accepted as an alias for `REBOOT`. |
| `LOGOFF` | `shutdown.exe /l /f`. |

On failure `REBOOT`, `SHUTDOWN` and `LOGOFF` are downgraded to `PROMPT`, because RunOnce and AutoLogon are still in place and would otherwise loop the failed deployment. Unknown values fall back to `DESKTOP`.

---

## NDT Monitor

An IIS web service that gives centralised, live deployment progress (the MDT monitoring replacement). It is installed by `Install-NDT` (skip with `-SkipMonitor`, port with `-MonitorPort`, default `9999`) or on its own with `Install-NDTMonitor`, which is idempotent.

| Endpoint | Purpose |
|---|---|
| `GET /` | Live dashboard |
| `POST /progress` | Receive an update from a deploying machine |
| `GET /progress` | All machines as a JSON array |
| `GET /progress?name=<computername>` | One machine |

- Progress is reported from both phases: `Phase: WinPE` by `install.ps1` and `Phase: Windows` by `Install-NDT.ps1` (step-based percentage, plus `Rebooting`, `Paused`, `Failed`, `Done`). A reference-image session continues the same percentage through its WinPE steps (capture, move, wipe) and ends with `Done` (100%) from WinPE, posted before the wipe step because that step shuts WinPE down; a failing WinPE step posts `Failed`.
- Data lives in `Logs\progress\`: `<Computername>.json` (latest state) and `audit-<date>.jsonl` (append-only daily history). Machines are keyed by computer name because a VM's MAC can change.
- Reporting is **best-effort**: it retries a few times, never blocks a deployment, and is silently disabled when `MonitorUrl` is absent from the deploy section. No credentials are stored in progress data.
- JSON only (no XML), so the service is not exposed to the XXE problem of the MDT monitor.
- Follow a machine from a console with `Watch-NDTDeployment`; clean up with `Remove-NDTProgress`.
- The monitor is HTTPS only. `Install-NDTMonitor` (and `Install-NDT`) takes `-CertificatePath`, `-Thumbprint`, or finds a certificate for the server's FQDN (a PFX in `install\NDTMonitor`, else one in `LocalMachine\My`); with `-SelfSigned` it creates a self-signed certificate (FQDN + short name, 5 years) when none is found. Deploying machines skip the certificate check when they post progress, so a self-signed or internal-CA certificate works without `New-NDTPEImage -RootCACertName`; only browsers warn. In Windows (PowerShell 7) the posts also build the certificate chain from local stores only (no AIA, root auto-update or CRL downloads), so a machine whose DNS cannot resolve the certificate's AIA/CDP host does not stall on each new TLS connection.

---

## Reference images

A reference image is a Windows installation that NDT builds, generalises and captures, so it can be deployed later like any other OS.

1. Register a reference machine in `CustomSettings.json` (or a `Control\Projects` file) using the `RefSettings` section (DHCP, workgroup) and two deployment groups, in this order: `CreateReferenceImage` (install NuGet, Windows Update, `Cleanup Image`, `ReferenceImage`) and `PE steps` (the three WinPE steps below). Keeping the WinPE steps in their own group lets you put other groups between preparation and capture, e.g. `"DeploymentGroups": ["MS SQL 2025 Developer Edition", "CreateReferenceImage", "PE steps"]`.
2. The last step runs `Applications\CreateReference\Install.ps1`: it stages the boot ISO's WinPE on the local disk, generalises with `sysprep /generalize /quit`, adds a ramdisk BCD entry, writes `DeployCapture.flag` (last, so a failed run never leaves a stale flag) and reboots. It detects the firmware (BIOS/Gen 1 or UEFI/Gen 2, `PEFirmwareType`), takes `boot.wim` from `Boot\boot2026-uefi.iso` (UEFI) or `Boot\boot2026.iso` (BIOS) - the ISO the VM needs anyway for the unattended boot into WinPE after the capture - and points the BCD entry at `winload.efi` or `winload.exe`, so reference images can be built on Gen 2 VMs. The prep scripts log to the deployment folder `C:\Windows\Temp\DeploymentLogs` on the reference VM, together with the logs of the rest of the session (`CleanupBeforeSysprep.log`, `CreateReference-Install.log` transcript, `CreateReference-Steps.log` (console-independent), `bcdedit-enum-all.txt`, copies of sysprep's `setupact.log`/`setuperr.log`); the temp cleanup before sysprep keeps that folder and the capture excludes it from the WIM (so a `deploy-complete.flag` in it can never end up in an image). While sysprep runs its latest log line is echoed every 15 seconds. The first-boot step engine then reaches the next step, whose action has `"Phase": "WinPE"`; it stops there (exit 3010) and leaves the rest to WinPE. If `C:\DeployCapture.flag` is missing at that point (the sysprep step failed), the engine fails the deployment instead of waiting for a reboot that will never come.
3. WinPE finds `DeployCapture.flag` on the reference disk. After validating the machine's configuration (MAC, `Install:NO`, deploy share switch) - and **without** touching the disk - it walks the machine's `DeploymentGroups` again and runs only the steps whose action has `"Phase": "WinPE"`, in order, under PowerShell 5 (`Invoke-NDTPEGroup` in the NDT module, the same runner as for `PostPEScript` groups). Progress is read from and written to the reference disk's `Windows\Temp\DeploymentLogs\install-steps.json`, the file the first-boot engine used, so completed steps are never repeated. `Parameters` are resolved like on first boot; `$env:NDT_TARGETDRIVE` (the reference disk as seen from WinPE) and `$env:NDT_COMPUTERNAME` are set for the scripts. A step stops the walk when it fails unless its action has `"ContinueOnError": true`, so the wipe never follows a failed capture. If the flag is there but none of the machine's groups has a WinPE step (e.g. `PE steps` is missing from its list), WinPE stops with an error and leaves the disk alone. The three steps of `PE steps`:
   - **Capture reference image** (`Capture-ReferenceImage.ps1`, `Parameters` `ImageName` and `OutputPath`): writes the WIM, by default `Z:\Reference\<computername>.wim` with the image name `Windows Server 2025 Reference`; both can be set in the machine block or a referenced section. The capture excludes the WinPE staging and boot folders (`C:\Boot`, `C:\sources`, `C:\NDT-PE`, `C:\WinPE-BCD-GUID.txt`; `bcdboot` rebuilds boot files on every deployment), `\DeployCapture.flag` and `\Windows\Temp\DeploymentLogs` via a DISM `/ConfigFile`. The flag is excluded, not deleted, so a failed capture is retried on the next WinPE boot.
   - **Move Reference Image** (`Applications\Move Reference Image\install.ps1`, `ContinueOnError`): moves **only that WIM** to `Operating Systems\ref-<name>\<name>.wim` (the `ref-` prefix is stripped from the file name, an existing file is overwritten). Other WIMs in `Reference\` may still be capturing and are not touched. If the move fails, the WIM stays in `Reference\` and the walk goes on.
   - **Wipe Disk** (`Wipe-Disk.ps1`): `diskpart clean` on disk 0, then the VM shuts down. It refuses to run outside WinPE. Next boot from the ISO deploys a fresh OS.
4. Because these are ordinary group steps, extra WinPE steps can be added before or after them (a pre-capture check, a copy of the logs, a notification): give the action `"Phase": "WinPE"` and place the step in `PE steps` (or in a group listed before or after it) in the right order. The group names don't matter to the engine, only the order of the machine's `DeploymentGroups`. Don't list the same WinPE action in two groups of one machine: each group's step has its own id, so it would run twice.
5. Register it with `Add-NDTOs`, then reference the key from machine blocks.

Windows 11 reference images may need AppX clean-up before sysprep (a package installed for a user but not provisioned makes `/generalize` fail; check `C:\Windows\System32\Sysprep\Panther\setupact.log`).

---

## Drivers

| Folder | Injected into | When |
|---|---|---|
| `Drivers\PE\` | The WinPE boot image | `New-NDTPEImage` (`-DriverPath` overrides). Uses `DISM /Add-Driver /Recurse /ForceUnsigned`, which boot-critical storage drivers need. |
| `Drivers\OS\<Platform>\` | The deployed OS (offline image) | `install.ps1`, right after the image is applied. A subfolder is used when its name appears in the detected `Platform`/`Make`/`Model`/baseboard string, e.g. `VMware`, `Hyper-V`, `Dell`, `HP`, `Lenovo`. Several matches are all injected. |

A missing, empty or non-matching folder is skipped and never blocks deployment. Vendor driver binaries are proprietary and are **not** committed to the repository: see [Drivers/OS/README.md](Drivers/OS/README.md) and [Drivers/PE/VMware/README.md](Drivers/PE/VMware/README.md) (including `Get-VMwarePEDrivers.ps1`, which extracts the VMware NIC/storage drivers from your own VMware Tools installer).

VMware's NIC/storage INFs are gated by OS build, so the WinPE build must match the drivers you stage; on the supported `26100` ADK the Win11-flavour `vmxnet3` driver binds.

---

## Boot media

`New-NDTPEImage` writes two ISOs to `Boot\` (skip both with `-SkipISO`):

| ISO | Firmware | Use |
|---|---|---|
| `boot2026.iso` | Hybrid BIOS/EFI (`MakeWinPEMedia`) | Gen 1 VMs. Keeps the "Press any key to boot from CD" prompt. Reference-image prep on a BIOS VM stages its `boot.wim` locally. |
| `boot2026-uefi.iso` | UEFI-only, no prompt (`oscdimg` + `efisys_noprompt.bin`) | Gen 2 VMs. Boots straight into WinPE, so unattended deployment is not blocked. Secure Boot may stay enabled. Reference-image prep on a UEFI VM stages its `boot.wim` locally. |

Both are built from the same staging tree; only the El Torito boot sector differs. The firmware boot order reverts to the disk automatically after the WinPE phase, so the DVD does not need to be ejected between phases.

```powershell
Set-VMDvdDrive -VMName '<vmname>' -Path 'C:\Deploy2026\Boot\boot2026-uefi.iso'   # Gen 2
```

The F8 listener (`X:\Deploy\NDTF8.exe`) is compiled during the build from `Scripts\unattend2026\WindowsPE\NDTF8.cs` with the .NET Framework 4 `csc.exe` that ships with Windows, so no extra tools are needed. A boot image built before this feature has no F8 prompt; rebuild it with `New-NDTPEImage`.

`New-NDTPEImage -PS7` builds a separate, **experimental** image with PowerShell 7 inside WinPE (`boot2026-ps7.*`); it never overwrites the production image and is unsupported by Microsoft. The production image is PowerShell 5.1 only, so shared PE scripts must stay 5.1-compatible. The PS7 image needs more memory. WinPE has no page file, so a sudden memory spike fails at once; with Hyper-V Dynamic Memory, RAM that Hyper-V has taken back from an idle WinPE is not returned fast enough. With a Minimum RAM of about 1.4 GB, starting a second `pwsh` from an F8 prompt while DISM applies the image ran WinPE out of memory (pwsh `OutOfMemoryException`, DISM error 1450). Set the VM's Minimum RAM to at least 2048 MB for the PS7 image (about 2560 MB if you start `pwsh` from F8 during the apply), or use `cmd` in F8 during the apply.

---

## Folder structure

```
Deploy2026/
├── Boot/
│   ├── boot2026.wim              # WinPE boot image served by WDS
│   ├── boot2026.iso              # Hybrid BIOS/EFI boot ISO (Gen 1, capture)
│   └── boot2026-uefi.iso         # UEFI-only, no-prompt boot ISO (Gen 2)
├── Control/
│   ├── CustomSettings.json       # Per-machine config (keyed by MAC address only)
│   ├── Projects/                 # Optional extra MAC files, any depth (sql.json, pki.json and pki2028.json show that several files work; never overwritten by Update-NDT)
│   ├── Sections.json             # Shared named sections (locale, network, AD, deploy creds)
│   ├── DeploymentGroups.json     # Named groups of ordered steps referencing DeploymentActions.json keys
│   ├── DeploymentActions.json    # Action definitions: scripts, Reboot, AutoLogon, etc.
│   └── OS.json                   # OS image catalog (WIM path + index per OS key)
├── Operating Systems/            # WIM files for each OS (not in git)
├── Reference/                    # Freshly captured reference WIMs (not in git)
├── Drivers/
│   ├── PE/                       # Drivers injected into the WinPE image
│   └── OS/<Platform>/            # Drivers injected into the deployed OS (VMware, Hyper-V, Dell, HP, Lenovo)
├── Applications/                 # General application installers (PowerShell scripts)
├── Applications2026/             # Company-specific installers (not checked in at Github)
├── Logs/progress/                # NDT Monitor data: <Computername>.json + audit-<date>.jsonl
├── Scripts/
│   └── unattend2026/
│       ├── install.ps1           # WinPE phase: validate, partition, apply image, prepare first-boot
│       ├── install2026.ps1       # First-boot orchestrator (PS5)
│       ├── Install-NDT.ps1       # Post-deployment step engine (PS7)
│       ├── unattend.xml          # Default unattend template with !PLACEHOLDER! tokens
│       ├── Get-MACAddress.ps1    # Resolves the active NIC MAC address
│       ├── Get-IPAddress.ps1     # First usable IPv4 address (skips down/loopback/tunnel/APIPA; works in WinPE, PS 5.1 and PS 7)
│       ├── Get-OS.ps1            # Resolves WIM path/index from OS.json (-ShareRoot, default Z:\)
│       ├── Get-Hardware.ps1      # Physical/virtual, hypervisor, vendor, model, serial
│       ├── Gather2026.ps1        # Full OS only: writes the OS section (name, edition, build, ...) to settings.json; -PassThru returns it
│       ├── Invoke-NDTSql.ps1     # Parameterised SQL query over TCP with SQL authentication (WinPE PS5/PS7 and OS)
│       ├── Get-Settings.ps1      # Generates unattend.xml from template + the machine's block
│       ├── Import-NDTModule.ps1  # Dot-sourced by the deploy scripts: imports the NDT module from the share (install\NDT)
│       ├── Copy-Install.ps1      # Copies install2026.ps1 and creates settings.json in the deployment folder
│       ├── Start-Refresh.ps1     # Run from inside Windows: stages WinPE, one-shot BCD entry, reboots to re-image in place
│       ├── Wait-F8Shell.ps1      # Holds a WinPE restart/shutdown until every F8 command prompt is closed
│       └── WindowsPE/            # Files baked into the boot image (Unattend.xml, Deploy\install.ps1 launcher, NDTF8.cs F8 listener source)
├── Scripts/MDT Scripts/          # Legacy MDT scripts, kept for reference only
└── install/
    ├── NDT/                      # The PowerShell module (published to the PowerShell Gallery; also imported by the deploy scripts from the share)
    ├── NDTMonitor/               # IIS progress web service content
    └── Publish-NDT.ps1           # Publishes the module (developer only, not kept on live shares)
```

---

## Configuration

### CustomSettings.json

The central configuration file. Contains one entry per machine, keyed by MAC address:
```json
"00:15:5D:02:56:01": {
  "OS": "WIN2025DCG",
  "Computername": "srv02",
  "IPAddress": "10.0.3.22/24",
  "AdminPassword": "...",
  "Sections": {
    "Locale": "Sweden",
    "NetworkSettings": "NicAuto",
    "ADSettings": "ADJoinCorp"
  },
  "DeploymentGroups": ["General Settings", "SMC"]
}
```

| Key | Meaning |
|---|---|
| `OS` | Key into `OS.json`. May instead come from a referenced section. |
| `Computername`, `IPAddress` | `IPAddress` is `a.b.c.d/nn`; omit or `DHCP` for DHCP. |
| `AdminPassword` | Local administrator password (also used for AutoLogon). |
| `Sections` | Label to section-name map into `Sections.json`. Only the value is used; the label is cosmetic. |
| `DeploymentGroups` | Ordered list of groups from `DeploymentGroups.json`. Omit for an OS-only deployment. |
| `Install` | `"NO"` disables deployment for this machine (reboot, no disk wipe). Any other value deploys. |
| `Deploy` | Name of the deploy section to use (default `Deploy`). If its `Share` is another server, the whole deployment after the MAC lookup runs from that share (see [Spreading load across shares](#spreading-load-across-shares)). |
| `FinishAction` | `DESKTOP` (default), `PROMPT`, `REBOOT`, `SHUTDOWN`, `LOGOFF`; overrides the deploy section. |
| `PostPEScript` | Entry or array of entries run in order in WinPE right after the image is applied (PowerShell 5). An entry starting with `\` or `Z:\` is a share-relative script; any other entry is a `DeploymentGroups.json` group name whose `Script` steps run in WinPE (their `Parameters` are resolved like on first boot; `Reboot`, `AutoLogon`, `WindowsUpdate` and `Pause` steps are skipped with a warning). Entries starting with `_` are comments. A missing script or non-zero exit code is logged and the next one still runs. |
| any other key | Passed as a script parameter when a `DeploymentActions.json` entry lists it under `Parameters`. |

Merge rule: machine keys always win; sections only fill keys the machine does not set, and between sections the first one in order wins.

#### Projects (per-project machine files)

To keep groups of servers apart (per project, per customer, one file per server), put JSON files with MAC blocks under `Control/Projects/`. The format is identical to `CustomSettings.json`; one file may hold one or many MAC blocks, and folder and file names are free (any depth, `*.json` only).

```
Control/
├── CustomSettings.json          # still read, merged with Projects
└── Projects/
    ├── ProjectA/
    │   ├── web-tier.json        # many MAC blocks
    │   └── sql01.json           # one server
    └── Customer-X.json
```

- The effective machine set is `CustomSettings.json` plus every `Projects/**/*.json`. Only MAC-shaped keys count (case-insensitive, normalised to upper case); other keys (e.g. `"_Project": "..."`) are ignored. Empty files are skipped; a missing `Projects` folder adds nothing.
- **A MAC defined more than once (in the same or different files) aborts deployment**, as does an invalid JSON file. Both are reported in WinPE before the disk is touched, and `Test-NDTDeployment` flags them. Because uniqueness is checked across the whole set, one bad file blocks every deployment on the share until fixed.
- To park a machine, set `"Install": "NO"` in its block.
- `Control/Projects` ships example files, `sql.json`, `pki.json` and `pki2028.json`, to show that machines can be split across several JSON files (the `.gitignore` tracks `Projects/*.json`). They are merged like any other project file, so a MAC duplicated in your own entries is a hard error; delete or replace them for your site. `Update-NDT` never removes or overwrites anything in the folder.
- `Get-NDTComputer` returns a `SourceFile` property (relative to `Control`); `Add-NDTComputer -File <name>` writes to `Control\Projects\<name>.json`; `Set-`/`Remove-NDTComputer` write back to whichever file holds the MAC (removing the last MAC leaves `{}`, the file is never deleted).
- `AdminPassword` lives in each MAC block, so it ends up in every project file - same share ACL, but more places to clean up.
- Only MAC blocks are split this way; `Sections.json`, `DeploymentGroups.json` and `DeploymentActions.json` stay single files.

### Sections.json

Shared named sections referenced from MAC blocks. Merged into a machine's effective settings at deploy time:
```json
"Sweden": { "InputLocale": "sv-SE", "UILanguage": "sv-SE", ... },
"ADJoinCorp": { "JoinDomain": "corp.dev", "Domain": "corp", ... },
"Deploy": { "Share": "\\\\server\\Deploy2026", "Username": "...", "Password": "..." }
```

The `Deploy` section (stamped by `Install-NDT`) holds the share, the deploy credentials and the optional `MonitorUrl`, `MapTimeoutSec`, `FinishAction` and `NDTDeployDrive`. Deploy sections are selected by the machine-level `Deploy` key, not through `Sections`. `NDTDeployDrive` is the drive letter the share is mapped to during deployment (`Z`, `Z:` or `Z:\`; default `Z:`). It is site-wide: it is only read from the default `Deploy` section, by the WinPE launcher in the boot image, so after changing it rebuild the boot image (`New-NDTPEImage`) - an image built before this setting existed keeps using `Z:`. `A`, `B`, `C`, `S` and `X` are refused (WinPE, Windows partition, EFI partition). Scripts on the share find the share through their own location, and steps through `$env:NDT_SHAREROOT`. AutoLogon credential sections (e.g. `ADLogon-AD01`, with `Username` + `Password`) are reached by name from a step's `Reference` in `DeploymentGroups.json`, which points at a `DeploymentActions.json` entry of `"Type": "AutoLogon"`; the key names must match.

#### Spreading load across shares

Several NDT servers can share the deployment load. Add a deploy section per server to `Sections.json` and point machines at one with the `Deploy` key in their MAC block:

```json
"Deploy Server2": { "Share": "\\\\server2\\Deploy2026", "Username": "...", "Password": "...", "MonitorUrl": "https://server2:443" }
```

WinPE still boots from the share in its boot image (PXE/ISO load is not balanced). Right after the MAC lookup, before the disk is touched, `install.ps1` remaps `Z:` to the machine's deploy share when it differs from the boot share. From then on everything comes from that share: WIM, OS drivers, `PostPEScript`, unattend template, first-boot files, applications and progress reporting.

- **The other share must hold a complete copy of the configuration.** After the switch, that share's own `CustomSettings.json`/`Projects`, `Sections.json`, `OS.json`, WIM, groups, actions and applications are used, so the machine's block there decides the rest of the deployment. Keep the `Control` files of all servers in sync. Only the `Deploy` section differs per server.
- On the other share, the machine's block normally has no `Deploy` key (its own `Deploy` section points at itself). If it points to a third share, WinPE does not switch again and logs a warning; first boot then maps that third share.
- The switch is checked before `Z:` is given up. A share that can't be reached leaves `Z:` on the boot share and shows a retry prompt. A MAC missing on the new share, `Install:NO` there, or a missing deploy section are handled as on the boot share.

### DeploymentGroups.json

Named groups of ordered steps. Each step has a `Reference` key into `DeploymentActions.json`:
```json
"General Settings": {
  "Step1": { "Description": "Admin password never expires", "Reference": "Admin password never expires" },
  "Step2": { "Description": "Disable WAC popup",           "Reference": "DisableWACPopup" }
}
```

**Parking entries with `_`:** in a machine block, a `Sections` entry (label or section name) or a `DeploymentGroups` name that starts with `_` is a comment: deployment skips it (its settings are not loaded, the group does not run) and logs `Ignored (comment)`. The same applies to a step key starting with `_` inside a group. `Test-NDTDeployment` shows these as `[IGNORED]`.

### DeploymentActions.json

Action definitions — what to run:
```json
"Install App2026": {
  "Script": "\\Applications\\App2026\\install01.ps1",
  "Parameters": ["SQLServer", "AlwaysOn"]
},
"Install Critical App": {
  "Script": "\\Applications\\Critical\\install.ps1",
  "ContinueOnError": false   // optional; false = stop deployment if the script fails (default: continue)
},
"Capture Reference Image": {
  "Script": "\\Applications\\CreateReference\\Capture-ReferenceImage.ps1",
  "Phase": "WinPE",          // optional; run by WinPE after the reboot of the previous step, not on first boot
  "ContinueOnError": false   // in WinPE steps only an explicit true lets the walk continue after a failure
},
"Reboot":           { "Type": "Reboot" },
"ADLogon-AD01":     { "Type": "AutoLogon" },  // Reference name must match a key in Sections.json
"ADLogon-AD02":     { "Type": "AutoLogon" },
"WindowsUpdate": { "Type": "WindowsUpdate", "Script": "\\Applications\\WindowsUpdate\\install.ps1" },
"Pause":   { "Type": "Pause", "Description": "Pause deployment for manual intervention" }
```

### OS.json

Maps OS keys to WIM file paths and image indexes. An optional `Unattend` key (share-relative, e.g. `\Scripts\unattend2026\unattend-win11.xml`) selects an OS-specific answer file; absent or missing falls back to the default `unattend.xml`. Keep one default template and use a dedicated file only when an OS needs a structurally different answer file.
```json
"WIN2025DCG": { "Path": "Operating systems\\ref-w2025dcg\\w2025dcg.wim", "Index": 1 }
```

---

## SQL access

`Scripts\unattend2026\Invoke-NDTSql.ps1` runs a parameterised T-SQL statement against SQL Server over TCP (default port 1433) with a SQL login. It uses `System.Data.SqlClient`, so the same script works in the production WinPE (PowerShell 5.1 with `WinPE-NetFx`), in the experimental PowerShell 7 WinPE and in a normal OS. NDT does not use SQL for its own lookups yet; this is groundwork for broader lookups. There is no named-pipe, IPC$ or SQLShare mode.

Connection settings live in a section of `Sections.json` (default name `NDTSql`; mark it `"System": true` so it is not offered as a machine section). `Update-NDT` never changes an existing `Sections.json`, so add the section by hand:

```json
"NDTSql": {
  "System": true,
  "Server": "sql01.example.com",
  "Port": 1433,
  "Database": "NDT",
  "Username": "ndt_reader",
  "Password": "...",
  "Encrypt": true,
  "TrustServerCertificate": false
}
```

```powershell
& Z:\Scripts\unattend2026\Invoke-NDTSql.ps1 -Query 'SELECT * FROM Machines WHERE Mac = @mac' -Parameter @{ mac = $macAddress }
```

`-Mode Rows` (default) returns one object per row, `Scalar` the first value, `NonQuery` the affected-row count. Use a read-only login: the credentials are plaintext on the share, like the deploy credentials, and are read after the share is mapped (never baked into the WIM). With `Encrypt` on, WinPE must trust the server certificate; build the boot image with `New-NDTPEImage -RootCACertName <subject>` for an internal CA. Use the server FQDN and a fixed port (a named instance needs the SQL Browser service). The framework's `System.Data.SqlClient` does not support TDS 8.0 strict encryption.

---

## Applications

`Applications\` holds generic installers (PowerShell scripts) that deployment groups reference through `DeploymentActions.json`, for example ADK, PowerShell 7, PSGallery/NuGet, VMware Tools, WDS, IIS, Windows Update, SQL Server 2025 (including Always On), PKI (root CA, enterprise CA, PSPKI), a post-quantum PKI and AD DS lab (PKI2028), ADDS, iPXE and the `Pause` step. Site-specific installers go in `Applications2026\`, which is not checked in.

A `Script` action runs `.ps1` with PowerShell 7 by default, `"PowerShell": "powershell5"` for PowerShell 5.1, or `.cmd`/`.bat` with cmd.exe. `"PowerShell": "powershell5-conhost"` (or `"pwsh-conhost"` for PowerShell 7) starts the host in its own `conhost.exe` console window instead of the shared Windows Terminal console, for steps that run sysprep (generalize removes the Windows Terminal package, which kills the processes attached to its console); output is still logged to `install-NDT.ps1`'s log and the exit code is passed back, but `Parameters` values must be simple values or arrays. `Parameters` names keys to pull from the machine's effective settings.

**PowerShell 7 remoting and WinRM HTTPS** (`Applications\WinRMPS7\install.ps1`, action `Enable WinRM PS7`): enables PS remoting for Windows PowerShell 5.1 and PowerShell 7 and registers the `PowerShell.7` endpoint plus a short alias endpoint `PS7`, keeps HTTP (TCP/5985) and adds an HTTPS listener on TCP/5986 with a self-signed certificate (CN = FQDN) and a firewall rule. The default endpoint stays PowerShell 5.1; reach PS7 explicitly with `-ConfigurationName PS7` (or `PowerShell.7`), add `-UseSSL` for 5986:

```powershell
# Plain HTTP (5985)
Enter-PSSession -ComputerName srv02.corp.dev -ConfigurationName PS7

# HTTPS (5986): the certificate is self-signed, so the client must skip the CA/CN check.
# New-PSSessionOption only creates the options object; it must be passed with -SessionOption.
$so = New-PSSessionOption -SkipCACheck -SkipCNCheck
Enter-PSSession -ComputerName srv02.corp.dev -ConfigurationName PS7 -UseSSL -SessionOption $so
Invoke-Command  -ComputerName srv02.corp.dev -ConfigurationName PS7 -UseSSL -SessionOption $so -ScriptBlock { $PSVersionTable.PSVersion }
```

Run it after the PowerShell 7 install step and after the domain join/rename so the certificate carries the final FQDN. By default the certificate is self-signed (valid 5 years), so clients must skip the CA/CN check as shown (or trust the certificate). The script is idempotent. Optional parameters (MAC block or section keys):

- `SkipHttps` - switch, JSON boolean: `"SkipHttps": true` = no 5986 listener (PS7 endpoint and 5985 only). A string value such as `"NO"` is rejected. Mutually exclusive with `CertTemplate` (setting both fails the step before anything is changed).
- `CertTemplate` - name of an enterprise CA template, e.g. `"CertTemplate": "WinRM"`. The server then requests its own certificate from the CA for the listener, so clients that trust the CA connect with plain `-UseSSL` (still by FQDN, no session option needed). Needs a domain-joined server, a domain logon (put an AutoLogon step such as `ADLogon-AD01` and a `Reboot` step before it in the group) and enroll rights on the template, plus a reachable CA. If the server is not domain joined or the script runs as a local account such as the local Administrator, a warning is logged and a self-signed certificate is used so the machine stays reachable (the step still completes; re-run the script with a domain logon to switch). If the enrollment itself fails (CA unreachable, no permission) the step fails.

In `DeploymentActions.json` the working key is `Parameters` (both names; only keys present in the machine's settings are passed). The keys `Parameters1`..`Parameters3` are ignored by the engine and only document the valid combinations: 1 = none (self-signed, 5985 + 5986), 2 = `CertTemplate` (CA certificate), 3 = `SkipHttps` (HTTP 5985 only).

`Applications\PKI\Enterprise CA\Create-WinRMTemplate.ps1` (action `Create WinRM Template`) creates and publishes that template. Run it on the enterprise CA as an Enterprise Admin. The template builds subject and DNS name from Active Directory (never supplied in the request, so a server can only get a certificate for its own name), allows Server Authentication only, uses a non-exportable RSA 2048 key and 2-year validity (`-ValidityYears`, 1-5), and grants Read + Enroll only to `Domain Computers` (`-EnrollGroup`). It is idempotent: an existing template is left unchanged.

**Post-quantum PKI and AD DS lab** (`Applications\PKI2028`, example machines in `Control\Projects\pki2028.json`, actions and groups ending in `2028`): a standalone root CA and an enterprise issuing CA that both sign with ML-DSA-87 (`ML-DSA:87#Microsoft Software Key Storage Provider`, hash `NoHash`), plus the domain controller of a new forest. An existing CA cannot be moved to ML-DSA and Microsoft recommends a parallel hierarchy; `Applications\PKI` stays the classical (RSA) one.

- **Requirements:** Windows Server 2025 with KB5087539 (build 26100.32860) or later for ML-DSA CAs and KB5099536 (26100.33158) for hybrid ML-KEM TLS, or Windows Server 2028 (preview). Each script that needs one of them checks the build first and stops without changing anything.
- **What is post-quantum where:**

  | Area | Setting |
  |---|---|
  | CA certificates, CRLs, issued certificates | ML-DSA signatures; `MLDSAParameterSet` (CAs) and `TemplateMLDSAParameterSet` (templates): 44, 65 or 87, default 87 |
  | TLS key exchange (LDAPS, RDP, WinRM HTTPS, IIS) | Hybrid ML-KEM first: `x25519_mlkem768`, `secp384r1_mlkem1024`, then `curve25519`, `NistP384`, `NistP256` (`TlsGroups`); TLS 1.3 AEAD suites; TLS 1.0/1.1 refused inbound |
  | Kerberos | AES-256 only (`KerberosEncTypes`, GPO `PKI2028 Domain Security`) |
  | LDAP | Signing required, channel binding always (`LdapChannelBinding`, GPO `PKI2028 Domain Controller Security`) |
  | SMB | Signing required; server encryption required with AES-256 only |
  | TLS authentication with ML-DSA certificates | Only Windows Server 2028 with TLS 1.3 at both ends |

- **ML-DSA certificates and TLS:** on Server 2025, Schannel refuses an ML-DSA server certificate, and as a client it rejects any server certificate signed by an ML-DSA CA (TLS 1.2 and 1.3). Server 2028 accepts both over TLS 1.3. Browsers and non-Windows clients cannot validate an ML-DSA chain at all. So the TLS templates exist but nothing enrolls them automatically, and the classical lab remains the source of TLS certificates for mixed clients.
- **Machines** (deploy all three at the same time; every reboot happens before a hand-off point):
  - Root CA (workgroup): `General Settings`, `PQC Hardening 2028`, `RootCA 2028`. Installs the root (no CDP/AIA in its own certificate, HTTP CDP/AIA via `CdpHost` in what it issues, yearly CRL, no delta CRL, full CA auditing) and copies the root certificate and CRL to the DC's `CertEnroll$` share (waits for the DC). Keep it running until the issuing CA has its certificate: the issuing CA submits its request over WinRM (TCP/5985, firewall limited to `IssuingCAIP`, the root's local Administrator) and it is issued there through the CA's own COM interfaces (`ICertRequest`/`ICertAdmin`), so the root needs neither PSPKI nor internet access.
  - Domain controller: `ADDS 2028`, `ADDSFinished`, `DNS 2028` (forwarders, conditional forwarders, A record for `CdpHost`), `DHCPServer 2028` (authorizes DHCP in AD, the `DHCPScopes0*` scope and the PXE options 60/66/67 for `BootServerIp`; safe to re-run), `AD Hardening 2028`, `PQC Hardening 2028`, `Root Cert 2028` (Administrators-only `CertEnroll$` share; trusts the root and publishes it to AD), `ADCS Management Tools 2028`. Only one DHCP server may answer on a subnet, so don't run it next to another lab's DHCP server on the same subnet (AD authorization doesn't stop a DHCP server of another forest).
  - Issuing CA: `PQC Hardening 2028`, `ECA Roles 2028`, `AD Join 2028` (waits for the DC and the root certificate, then AutoLogon `ADLogon-AD28` from `Sections.json`), `ECA Setup 2028` (`/CertEnroll` over plain HTTP in IIS, the ML-DSA issuing CA without the default RSA templates, the ML-DSA templates).
  - All three use the `PKI2028 Hosts` PostPEScript group, which writes `HostsEntries` (`name=ip`, comma-separated) into the hosts file of the applied image, because the lab DNS cannot resolve corp names before its conditional forwarder exists. The sample lists the deploy server (`ndt01.corp.dev`) and the AIA/CDP host of the NDT Monitor certificate (`crl.pkilab.corp`).
- **Templates** (`Create-PQCTemplates.ps1`; Key Storage Provider, purpose Signature, key usage Digital Signature only, private key not exportable): `PQC-Computer` (client authentication, autoenrolled by domain computers through the `AEPolicy` value of the domain GPO), `PQC-WinRM`, `PQC-WebServer`, `PQC-CodeSigning` and `PQC-DomainController`. Microsoft documents the console settings for ML-DSA templates but not the raw AD attributes; the script stores the algorithm as `ML-DSA:<set>`, the name `certreq` and the console use. After the first run, open one template in `certtmpl.msc` and check the Cryptography tab (Key Storage Provider, ML-DSA, request hash NoHash).
- **Opt-in ML-DSA LDAPS:** remove the underscore from `_PQC LDAPS 2028` in the domain controller's block. The step first runs a loopback TLS 1.3 handshake with a throwaway ML-DSA certificate; only if Schannel passes (Server 2028) does it enroll `PQC-DomainController`, reload the LDAPS certificate and check port 636. Elsewhere it stops without enrolling, and LDAP on port 389 is unaffected.
- **Server 2028 Server Core** sets the TLS group order by policy (secure by default). `Set-SchannelPQC.ps1` then only reports the policy value and warns when it offers no ML-KEM group; it does not fight the policy.
- The example MACs are placeholders. On an existing share, copy the `2028` entries of `DeploymentActions.json` and `DeploymentGroups.json`, and the `ADLogon-AD28` section of `Sections.json`, by hand: `Update-NDT` adds new files such as `pki2028.json` but never changes existing control files.

**IIS remote management** (`Applications\IIS 2025\IIS - Remote Management.ps1`, action `IIS Remote Management`, runs under PowerShell 5.1): installs `Web-Server` and `Web-Mgmt-Service` if missing, enables the Web Management Service (WMSvc) for remote connections with Windows credentials only on TCP/8172, binds a certificate with CN = FQDN (reuses a valid one, e.g. from the WinRM step, otherwise creates a self-signed one valid 5 years), sets WMSvc to Automatic and adds the firewall rule `NDT IIS Remote Management (TCP-In)`. Idempotent: WMSvc is only restarted when its configuration changed. Run it after the domain join/rename so the certificate carries the final FQDN. Connect from IIS Manager (on a client: *IIS Manager for Remote Administration*) with *Connect to a Server* -> `<fqdn>:8172` and accept the self-signed certificate on first use.

### Repo installers and your own installers

The installers in `Applications\` are the repository's preferred versions. `Update-NDT` overwrites them with the repo version, so a change made directly to a repo installer on a share (for example `Applications\VS Code\install.ps1`) is lost at the next update.

- **Improvement useful to everyone**: make it in the repo (pull request, merge). Every share then receives it through `Update-NDT`.
- **Company-specific installer**: do not edit the repo file. Copy it to a name that is not in the repo, for example `Applications\VS Code - Company\install.ps1` or `Applications2026\VS Code\install.ps1`, add an action for it in `DeploymentActions.json` and reference that action from your group. `Update-NDT` never touches `Applications2026\`, files that are not in the repo, or `Control\`. The copy no longer receives repo fixes, so merge upstream changes into it yourself.
- **Keep every existing file in `Applications\` as it is**: run `Update-NDT -Preserve 'Applications'`. Only new files are added; repo fixes to existing installers are no longer applied.
- **Retired installers**: `Update-NDT` copies files over the share but never deletes files that were removed from the repo. Delete those folders (and their entries in `DeploymentActions.json` / `DeploymentGroups.json`) by hand.

---

## PowerShell module

The `NDT` module (`install\NDT`, published to the PowerShell Gallery) is used to provision, upgrade and administer the share. Use PowerShell 7 to import it; commands that need Windows PowerShell 5.1 (IIS, WDS) relaunch themselves under `powershell.exe`.

The module also lives on the share (`install\NDT`) and is imported by WinPE, the first-boot step engine and `Start-Refresh.ps1`, so the rules that decide which machine block, OS, deploy section and effective settings apply exist once and `Test-NDTDeployment` checks what deployment really does. The deploy scripts stop with an error if `install\NDT` is missing; run `Update-NDT` to restore it. The module is not part of the boot image.

| Command | Purpose |
|---|---|
| `Install-NDT` | Bootstrap a new share: download code, stamp the `Deploy` section, create the SMB share (deploy account Full, Everyone revoked, deploy account NTFS Read on the share and Modify on `Operating Systems`, `Reference` and `Logs\progress`), install the monitor, and with `-IncludeADK` / `-IncludeWDS` the Windows ADK + WinPE add-on and WDS. |
| `Update-NDT` | In-place upgrade of code; see [Updating NDT](#updating-ndt). |
| `Install-NDTMonitor` | Install the NDT Monitor IIS service (idempotent). |
| `New-NDTPEImage` | Build the WinPE WIM and both ISOs, inject drivers, update the WDS boot image and make it the WDS default for x64 and x64uefi (`-IncludeADK`, `-IncludeWDS`, `-SkipISO`, `-SkipWDS`, `-RegisterOnly`, `-DriverPath`, `-RootCACertName`, `-PS7`). |
| `Get-/Add-/Set-/Remove-NDTComputer` | Manage machine blocks in `CustomSettings.json` and `Control\Projects\**\*.json` (`Add-NDTComputer -File` picks the Projects file; `SourceFile` on `Get-NDTComputer` output). |
| `Get-/Add-/Set-/Remove-NDTOs` | Manage the OS catalog in `OS.json` (`-Unattend` sets the per-OS template). |
| `Test-NDTDeployment` | Read-only dry run for a MAC: machine block and its source file, duplicate/unreadable machine files, sections, OS key, WIM, groups, actions, script paths, finish action. Entries starting with `_` (machine `Sections`, `DeploymentGroups`, group step keys) are comments, also skipped at deploy time: shown as `[IGNORED]`, never counted. Returns `$true`/`$false`. |
| `Watch-NDTDeployment` | Live progress bar for a machine until it reports Done. |
| `Remove-NDTProgress` | Delete a machine's monitor progress file. |
| `New-NDTComputerTui` | PowerShell 7 terminal form for adding a computer (needs `Microsoft.PowerShell.ConsoleGuiTools`). |
| `Get-NDTCatalog`, `Test-NDTComputerEntry` | Read-only helpers for front ends. |
| `Get-NDTMachine`, `Get-NDTEffectiveSetting`, `Resolve-NDTMachineOS`, `Resolve-NDTOsImage`, `Resolve-NDTSharePath`, `Resolve-NDTDeployDrive`, `Resolve-NDTDeploySection`, `Resolve-NDTFinishAction`, `Format-NDTSecret`, `Send-NDTMonitorProgress`, `Test-NDTInstallDisabled` | Lookups the deploy scripts use at run time (merged machine set, effective settings, OS and OS image - WIM path, index, unattend template - resolution, share-relative path to full path, the share drive letter from `NDTDeployDrive`, deploy-section resolution, the FinishAction that applies, masking of secrets in output, the progress post to the NDT Monitor, the `Install:NO` guard). |

See [install/NDT/README.md](install/NDT/README.md) for the module's own page.

---

## Updating NDT

- **Share content**: `Update-NDT` downloads the repository and copies the code over the share. It **preserves** `Control\*.json` and `Control\Projects\` (new control files are added, existing ones untouched), the stamped credentials, WIMs, certificates, `Applications2026\`, `Reference\` and `Logs\`. Other folders, including `Applications\`, are overwritten with the repo version (see [Repo installers and your own installers](#repo-installers-and-your-own-installers)); files removed from the repo are not deleted from the share. It does not re-create the SMB share or change permissions. If the share is already on the latest repo commit (recorded in `version.json`), it does nothing; use `-Force` to re-apply anyway. A timestamped backup of `Control\` and `install\` is taken first (`-NoBackup` skips it). Before anything is copied, the new module is import-tested under Windows PowerShell 5.1 and PowerShell 7; if it fails, nothing on the share is changed. `install\NDT` is replaced through a temporary folder. After `Install-NDT`/`Update-NDT` the repo-only files (`.github`, `.vscode`, `.gitignore`, `README.md`) and `install\Publish-NDT.ps1` are removed from the live share; `install\NDT` stays because the deploy scripts import it.
- **The module itself**: update an AllUsers install with `Install-Module NDT -Force -Scope AllUsers`, and do this **before** running `Update-NDT` (an older module's `Update-NDT` still removes `install\NDT` from the share, which stops the deploy scripts). Do **not** use `Update-Module` on PowerShellGet 2.x; it installs to CurrentUser and the newer copy then shadows the AllUsers one.
- **Boot image**: rebuild with `New-NDTPEImage` after changing `install.ps1`, drivers, the WinPE launcher or the F8 listener (`WindowsPE\NDTF8.cs`), since those are baked into the WIM.

---

## Notes and limitations

- **WDS needs Desktop Experience.** Server Core only offers the Transport Server role service, which has no image store. Boot ISOs and `Start-Refresh.ps1` work without WDS.
- **Secure Boot.** Hyper-V Gen 2 VMs boot the Microsoft-signed WDS/WinPE chain with Secure Boot on. The iPXE option in `Applications\iPXE` is unsigned and therefore only for lab, physical or Secure-Boot-off use.
- **WDS on Hyper-V.** If PXE transfers are flaky, disable the TFTP variable window (`wdsutil /Set-Server /Transport /EnableTFTPVariableWindowExtension:No`); `Applications\WDS\install.ps1` does this.
- **No PXE prompt.** `Applications\WDS\install.ps1` (also run by `-IncludeWDS`) answers all clients with `/PxePromptPolicy /Known:NoPrompt /New:NoPrompt`: there is no "Press F12" prompt, so a PXE-booting machine with a registered MAC (not `Install:NO`) is re-imaged without confirmation. On BIOS, keep the disk before the network in the boot order, or the machine PXE boots again after the WinPE phase and loops; on UEFI, `bcdboot` puts Windows Boot Manager first. `wdsutil /Set-Server /PxePromptPolicy /Known:OptIn /New:OptIn` restores the F12 prompt.
- **Start-Refresh.ps1** wipes disk 0 and has no user-state backup/restore (not an MDT Refresh with USMT).
- **Credentials.** `Control\*.json` and `settings.json` in `C:\Windows\Temp\DeploymentLogs` contain plaintext credentials. Restrict the share to the deploy account; the deployment folder is limited to SYSTEM and Administrators (so an AutoLogon step account must be a local administrator), and when deployment completes the Administrator and Deploy passwords in `settings.json` are blanked.
- **PE build.** DISM unmount error `0xc1420117` means something (usually Defender) holds a handle in the mount folder; `New-NDTPEImage` adds Defender exclusions and retries the unmount.
- **Windows 11.** The shared `unattend.xml` skips machine/user OOBE and pins AutoLogon to the local account; without that, Win11 clears AutoLogon on domain-joined machines.

### Conventions for contributors

- `.ps1`/`.psm1` files must be **plain ASCII** (no em/en dashes, curly quotes or arrows, even in comments): Windows PowerShell 5.1 reads BOM-less files as Windows-1252 and fails to parse them.
- Scripts that run in WinPE, `install2026.ps1` or both must stay **PowerShell 5.1-compatible**.
- **Red console output is only for errors** (`Write-Log -Level ERROR`). Reboots, pauses and other normal-but-notable events are Yellow; success is Green.
- Paths inside the JSON files use backslashes rooted at the share root; MAC addresses are colon-separated and uppercase.
- `install-steps.json` in the deployment folder tracks step progress; never delete it during a deployment (a rerun relies on it).

---

## Links

- Project: https://github.com/AB-Lindex/NDT-NextGenerationDeploymentToolkit

---

## In progress / planned / done

- Reference image creation - Done for server 2022 and 2025, and done for at least Win 11 Enterprise
- Build script to set up the NDT server - Done
- Create Pause step, just like MDT - Done
- Create an F8 solution in PE - Done and no more just similar but actual F8 experience
- Core, gui and also Windows 11 - Done
- Simple update of NDT deployment share - Done
- inject drivers into PE and OS - Done
- PE with PS7 support - Done
- Install OS from within OS - Done (Start-Refresh.ps1)
- Deployment monitoring (NDT Monitor, Watch-NDTDeployment) - Done
- Hardware detection - Done
- Terminal form for adding computers (New-NDTComputerTui) - Done
- Reference creation for Windows 11 - In progress
- multiple .json files for machine entries - Done
- Task Sequence similar steps in PE after wim apply - Done
- Task Sequence similar steps in PE in capture environment - Done

