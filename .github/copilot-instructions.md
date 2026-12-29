# NDT — Copilot Context

NDT (Next Deployment Tool) is a lightweight PowerShell-based replacement for MDT (EOL).
No GUI. No XML wizards. Everything is driven by PowerShell 5/7 and four JSON files.
WDS/PXE handles network boot. The deploy share is a standard Windows SMB share.

---

## Environment / infrastructure (corp.dev)

| Host | IP | Role |
|---|---|---|
| `dc01.corp.dev`    | `10.0.3.11` | DNS, DHCP, ADDS; also hosts VS Code + the repos |
| `ndt01.corp.dev`   | `10.0.3.16` | `Deploy2026` share for the NDT solution |
| `ipxe01.corp.dev`  | `10.0.3.38` | iPXE server (WDS chainload + IIS boot files); ADK installed |
| `eca01.corp.dev`   | `10.0.3.14` | Enterprise/intermediate CA (ADCS) |
| `rootca01`         | *(offline)* | Standalone offline Root CA |

The `corp.dev` Active Directory runs its own two-tier PKI: an offline standalone
Root CA (`rootca01`) and an online enterprise/intermediate CA (`eca01`). Certificates
for internal HTTPS chain to this internal CA — not a public CA — which is why stock
iPXE binaries (public CA bundle only) cannot do HTTPS to internal endpoints without
being rebuilt with the internal CA embedded (`TRUST=`).

---

## Workspace layout

```
Deploy2026/                        ← root of the SMB share (\\dc01.corp.dev\Deploy2026)
├── Boot/boot2026.wim              ← WinPE image served by WDS
├── Control/
│   ├── CustomSettings.json        ← per-machine config keyed by MAC address only
│   ├── Projects/                  ← optional extra MAC files (Projects\**\*.json), merged with CustomSettings.json; the public repo ships `sql.json`, `pki.json` and `pki2028.json` as examples of splitting machines across several files (other `*.json` stay git-ignored)
│   ├── Sections.json              ← shared named sections (locale, network, AD, deploy credentials)
│   ├── DeploymentGroups.json      ← named groups: ordered steps referencing DeploymentActions.json keys
│   ├── DeploymentActions.json     ← action definitions: scripts, Reboot, AutoLogon
│   └── OS.json                    ← OS catalog: key → WIM path + index
├── Operating Systems/             ← WIM files
├── Applications/                  ← generic app installers (PS scripts)
├── Applications2026/              ← site-specific installers (not in git)
├── Scripts/unattend2026/
│   ├── install.ps1                ← WinPE phase script
│   ├── install2026.ps1            ← first-boot orchestrator (PS 5)
│   ├── Install-NDT.ps1            ← post-deploy step engine (PS 7)
│   ├── unattend.xml               ← unattend template with !PLACEHOLDER! tokens
│   ├── Get-MACAddress.ps1
│   ├── Get-IPAddress.ps1          ← first usable IPv4 address (skips down/loopback/tunnel/APIPA; WinPE + PS 5.1 + PS 7); install2026.ps1 keeps its own copy (runs before Z: is mapped)
│   ├── Get-OS.ps1
│   ├── Gather2026.ps1             ← full OS only: writes the `OS` section of settings.json (ProductName, EditionID, InstallationType, DisplayVersion, Build, Version, Architecture, ProductType); `-PassThru` returns it without writing│   ├── Invoke-NDTSql.ps1         ← parameterised SQL query over TCP/SQL auth (System.Data.SqlClient; works in PE PS5 + PS7 and OS); settings from the `NDTSql` section of Sections.json (not used by deployment lookups yet)
│   ├── Get-Settings.ps1           ← fills unattend.xml from the machine's block (template chosen per OS via OS.json)
│   ├── Import-NDTModule.ps1       ← dot-sourced by the deploy scripts: imports the NDT module from the share (`install\NDT`), throws if missing (run Update-NDT)
│   ├── Copy-Install.ps1           ← drops install2026.ps1 + settings.json into the deployment folder (-DeployDir)
│   ├── Start-Refresh.ps1          ← in-OS launcher: validates MAC/OS/WIM, stages boot2026.iso PE to C:\NDT-PE, one-shot ramdisk BCD entry, reboots into the normal WinPE install.ps1 flow (re-image in place)
│   ├── Wait-F8Shell.ps1           ← WinPE only: waits until every F8 prompt (cmd.exe child of NDTF8.exe) is closed; called by install.ps1 before `wpeutil Reboot` and by Wipe-Disk.ps1 before `wpeutil shutdown`
│   └── WindowsPE/
│       ├── Unattend.xml           ← WinPE auto-run unattend (wpeinit → install.ps1)
│       ├── NDTF8.cs               ← F8 listener source (RegisterHotKey F8 → new cmd.exe); compiled by New-NDTPEImage with the in-box .NET Framework 4 csc.exe (C# 5, plain ASCII) into X:\Deploy\NDTF8.exe, started first by the generated StartDeploy.cmd. The deployment runs in the StartDeploy.cmd window (no permanent second shell); if install.ps1 ends without rebooting it drops to `cmd /k` (EXIT ends winpeshl = WinPE restart)
│       └── Deploy/
│           └── install.ps1        ← WinPE launcher: connects to the share by UNC, reads NDTDeployDrive from the `Deploy` section of Sections.json (default Z:), maps that drive from X:\Deploy\settings.json credentials, calls install.ps1 (a change here needs a PE boot image rebuild)
├── Logs/progress/                 ← NDT Monitor data: <MAC>.json (latest state) + audit-<date>.jsonl (history)
├── MDT-Scripts/                   ← legacy MDT helper scripts (reference only)
└── install/                       ← PowerShell module to bootstrap a new NDT server
    ├── NDT/
    │   ├── ndt.psm1               ← module script (exports all NDT-* commands; also imported by the deploy scripts from the share)
    │   └── ndt.psd1               ← module manifest (requires PS 5.1)
    ├── NDTMonitor/                ← IIS progress web service (deployed by Install-NDTMonitor)
    │   ├── web.config             ← maps /progress to the handler; LogRoot appSetting
    │   ├── App_Code/ProgressHandler.cs ← ASP.NET handler (auto-compiled by IIS)
    │   └── Default.htm            ← live dashboard (MDT-style monitoring view)
    └── Publish-NDT.ps1            ← publishes the module to PSGallery (developer only; removed from live shares)
```

---

## Two-phase deployment flow

### Phase 1 — WinPE (`install.ps1`)

1. Check capture flag (`DeployCapture.flag` on any drive, written by `CreateReference\Install.ps1` right before it reboots into WinPE) → if set, remember the reference drive and continue after step 3 (config validated, `Install:NO`, share switch): walk the machine's `DeploymentGroups` and run, via `Invoke-NDTPEGroup -WinPEOnly -StopOnFailure`, the steps whose action has `"Phase": "WinPE"` (Capture, Move WIM, Wipe disk), tracked in the reference disk's `install-steps.json`; the disk is never partitioned. A failed step stops the walk (only `"ContinueOnError": true` continues) so the wipe never follows a failed capture; no WinPE step found = error, disk untouched. `$env:NDT_TARGETDRIVE` and `$env:NDT_COMPUTERNAME` are set for the scripts. `Capture-ReferenceImage.ps1` excludes `\Windows\Temp\DeploymentLogs` and `\DeployCapture.flag` from the WIM; the folder and its logs stay on the reference drive. The flag is not deleted (a failed capture is retried on the next WinPE boot).
2. Detect BIOS/UEFI firmware type — recorded early but **disk is not touched** until all validations pass.
3. Validate MAC address against the merged machine set (`Control/CustomSettings.json` + `Control/Projects/**/*.json`, via `Get-NDTMachine` from the module); abort with error if not found, if the MAC is duplicated, or if any file is invalid JSON (reported in the same "press Enter to retry" loop, before the disk is touched).
   - **`Install:NO` guard** — if the MAC block has `"Install": "NO"` (case-insensitive), skip deployment entirely: reboot without touching the disk. Prevents accidental re-imaging. Any other value (or absent) deploys normally.
   - **Deploy share switch (poor man's load balancing)** — resolve the machine's deploy section (`Resolve-NDTDeploySection`; must exist and have a `Share`, else retry loop). If its `Share` differs (case-insensitive) from the share `Z:` is mapped to (`Win32_LogicalDisk.ProviderName`, fallback `X:\Deploy\settings.json`), remap `Z:` to it: the new share is proven reachable first with a deviceless `net use` (failure leaves `Z:` on the boot share and shows a retry prompt), then the module is re-imported from the new share and the MAC lookup / `Install:NO` / deploy section run again there. One hop only: if the new share's block points to yet another share, log a WARN (first boot will map that one). Everything after this (OS.json, WIM, drivers, PostPEScript, Copy-Install, Get-Settings) comes from the deploy share; only the PE boot image load stays on the boot server. `MonitorUrl` comes from the final deploy section.
4. Resolve and validate WIM path + index from `Control/OS.json`; abort if WIM file not found.
5. All pre-flight checks passed → partition disk 0 with diskpart (GPT/EFI for UEFI; MBR/active for BIOS).
6. Apply OS image to `C:\` with DISM. The WinPE log stays on `X:\install.log` until now (DISM would overwrite anything written earlier).
6b. Create the **deployment folder** `C:\Windows\Temp\DeploymentLogs` (deleting a stale one from a captured image first; `icacls`: SYSTEM + Administrators only) and copy `X:\install.log` into it. This path is defined **once**, as `$deployDir` in `install.ps1`, and passed on: `Copy-Install.ps1 -DeployDir`, `Get-Settings.ps1 -DeployDir` (fills the `!DEPLOYDIR!` token in `unattend.xml`), `install2026.ps1` uses its own folder, `Install-NDT.ps1 -DeployDir`, steps read `$env:NDT_DEPLOYDIR`. Nothing NDT writes goes to `C:\temp`.
7. Run `Copy-Install.ps1` → copies `install2026.ps1` and writes `settings.json` (share credentials + admin password + optional `MonitorUrl` + optional `FinishAction` + `DeployStart` wall-clock timestamp captured at the start of `install.ps1`) into the deployment folder. `install.ps1` hands `Copy-Install.ps1`, `Get-OS.ps1` and `Get-Settings.ps1` what it already holds (`-MACAddress`, `-Machine`, `-SectionCatalog`, `-DeploySection`, `-Hardware`) so the MAC, the machine set, `Sections.json` and the hardware are looked up once; each script still works standalone (omitted values are looked up).
8. Run `Get-Settings.ps1` → generates `unattend.xml` from template (replaces `!PLACEHOLDER!` tokens) into the WinPE temp folder (`-OutputPath`), then `install.ps1` applies it to the offline image with DISM and deletes it.
9. Run BCDBoot (UEFI: `/f UEFI /s S:` ; BIOS: `/f BIOS /s C:`), set BCD timeout 0, then `wpeutil Reboot`.

Throughout Phase 1, `install.ps1` reports progress to the NDT Monitor (best-effort) — `Phase: WinPE` updates at config-validated, partitioning, applying image, image applied, and rebooting. `MonitorUrl` is resolved from the machine's deploy section in `Sections.json`; if absent, reporting is silently disabled and never blocks deployment.

**F8 command prompt (MDT/ConfigMgr parity):** F8 opens a cmd.exe at any time in WinPE; every WinPE restart/shutdown NDT triggers (`install.ps1` end + `Install:NO`, `Wipe-Disk.ps1`) first runs `Wait-F8Shell.ps1`, which blocks until all F8 prompts are closed (posts a monitor update while waiting). Any new script that calls `wpeutil Reboot|Shutdown` must call it too.

### Phase 2 — First boot (`install2026.ps1`, PS 5)

Accepts an optional `-Resume` switch (used by the "Continue Deployment" desktop shortcut after a Pause step) and optional `-AdminPwd` / `-DeployPwd` (rerun of a finished deployment, see step 1).

1. Skip if `deploy-complete.flag` exists in the script's own folder (prevents double-run) - unless `-AdminPwd` and/or `-DeployPwd` is passed: that is a **rerun** (needs `-DeployPwd` to map the share; no `-AdminPwd` = warning, a Reboot step then cannot auto-logon). A rerun deletes the flag and continues as a normal run, so only steps not yet in `install-steps.json` run and logs append. On any run the parameters override the passwords stored in `settings.json`; `-AdminPwd` also resets AutoLogon to `.\Administrator` (an AutoLogon step may have switched it). `install2026.ps1` runs from the deployment folder (`$PSScriptRoot`); RunOnce and the unattend `FirstLogonCommands` point at it there.
2. Check `pause.flag` (in the deployment folder) — if present and `-Resume` not passed, exit immediately (deployment is paused); if `-Resume`, delete the flag and continue.
3. Handle `reboot.flag` — compare flag timestamp to last-boot time to distinguish re-logon from completed reboot. If flag is newer than boot time, exit (reboot still pending); otherwise delete flag and continue.
4. Re-register `RunOnce\Deploy2026` to survive intermediate reboots.
5. Remove "Continue Deployment" desktop shortcut from `C:\Users\Public\Desktop` if present.
6. Map the deploy share using credentials from `settings.json` (deployment folder), on the drive in `Deploy.Drive` (written by `Copy-Install.ps1` from the drive WinPE mapped; absent = `Z:`). **Waits for the network first**: polls for a usable IPv4 address (skips loopback/tunnel/APIPA `169.254.*`), then retries `net use <drive>` on a loop, confirming success via `Test-Path <drive>\Control\CustomSettings.json` (not `net use`'s exit code) rather than assuming the first attempt worked. This handles slow physical NICs (DHCP/PHY negotiation) that a VM never hits; without it a slow NIC left the drive unmapped and `pwsh -File '<drive>\...\Install-NDT.ps1'` aborted with **exit code 64** (missing `-File` target) before the engine could run. Timeout = `Deploy.MapTimeoutSec` from `settings.json` (**default 120 s**, forwarded by `Copy-Install.ps1` only when set; absent = 120); on timeout it logs an explicit error and exits 1. Mirrors MDT's `ZTIConnect.wsf` → `ValidateNetworkConnectivity` (`ipconfig /renew` if no lease) + `ValidateConnectionEx` (5-try backoff map loop).
7. Install PS 7 if absent (probes `%ProgramFiles%\PowerShell\7\pwsh.exe` directly — not `Get-Command`, since PS 5 `$PATH` is frozen at launch).
7b. Run `Gather2026.ps1 -DeployDir <folder>` under PS 5.1 to add the `OS` section to `settings.json`; skipped when the section already exists (so once per deployment - a re-image writes a fresh `settings.json`). A non-zero exit is a WARN, never fatal.
8. Launch `Install-NDT.ps1 -DeployDir <folder>` via `pwsh.exe` (PS 7) as a **child process**; inspect `$LASTEXITCODE`:
   - `0` → all steps done; unmap share, remove RunOnce + AutoLogon, write `deploy-complete.flag` and **blank `AutoLogon.Password` and `Deploy.Password` in `settings.json` in place** (logs, `install-steps.json`, `settings.json` and `install2026.ps1` stay in the deployment folder), then run the **FinishAction** (see Key conventions). On failure the passwords stay (RunOnce resumes).
   - `3010` → reboot step; write `reboot.flag`, unmap share, exit 0 (RunOnce remains, resumes after reboot).
   - `3011` → pause step; write `pause.flag`, **remove** RunOnce (so reboot while paused does NOT auto-resume), unmap share.
   - any other code (and early failures after `settings.json` is read: share map timeout, PS 7 install failure) → FinishAction runs with failure status; RunOnce/AutoLogon stay in place.

### Phase 2 continued — Step engine (`Install-NDT.ps1`, PS 7)

1. Read machine's `DeploymentGroups` from its MAC block (merged `CustomSettings.json` + `Control\Projects`, matched by MAC).
   - Resolves `MonitorUrl` early from `settings.json` (deployment folder); if the machine has **no** `DeploymentGroups`, posts a `Done` (100%) to the monitor and exits 0 (OS-only deploy).
2. Load ordered steps from `DeploymentGroups.json` for each group; resolve each step's action from `DeploymentActions.json`.
3. Track progress in `install-steps.json` (deployment folder) — resumes after reboot at the next pending step. The engine exports `$env:NDT_DEPLOYDIR` so every step (PS 5/7, cmd) can find the folder, e.g. to read `settings.json`.
4. Execute steps by type:
   - **Script** — run `.ps1` (default: pwsh/PS 7), `.ps1` with `"PowerShell": "powershell5"` (PS 5.1), or `.cmd`/`.bat` (cmd.exe). Optional `Parameters` array names keys to pull from `CustomSettings.json`. An action with `"Phase": "WinPE"` is not run here: the engine stops at it with exit `3010` if `%SystemDrive%\DeployCapture.flag` exists (the sysprep step already started the reboot into WinPE, which continues the group), or fails the deployment if the flag is missing.
   - **Reboot** — mark step complete, write AutoLogon to registry, `shutdown /r /t 10`, exit 3010.
   - **AutoLogon** — switch the AutoAdminLogon account mid-deployment (used for AD/SQL operations); also updates `settings.json` so subsequent Reboot steps use the new credentials. Credentials are resolved by looking up the step's `Reference` name as a key in `Sections.json` (`Username` + `Password`). Multiple named entries (e.g. `ADLogon-AD01`, `ADLogon-AD02`) allow logging on to different Active Directories from the same step engine.
   - **WindowsUpdate** — runs the WU script; if it exits 3010 the step is **not** marked complete and the engine exits 3010 (iterates until no reboot is needed); if it exits 0 the step is marked complete.
   - **Pause** — creates a "Continue Deployment" shortcut on `C:\Users\Public\Desktop`, marks step complete, exits 3011.
5. On completion: engine exits 0. `install2026.ps1` then unmaps share, removes RunOnce + AutoLogon, writes `deploy-complete.flag` and archives the deployment files to `C:\Windows\Temp\DeploymentLogs`.

Throughout Phase 2, `Install-NDT.ps1` reports `Phase: Windows` progress to the NDT Monitor via `Send-NDTProgress` (best-effort): `Starting`, `Running`/`Completed` per step, `Rebooting`, `Paused`, `Failed`, and `Done`. Percent is step-based (completed / total). Requires `MonitorUrl` in `settings.json` (carried from the deploy section by `Copy-Install.ps1`); absent = silently disabled.

---

## Control file schemas

### CustomSettings.json

MAC address blocks only — one per machine:
```jsonc
"00:15:5D:02:56:01": {
  "OS": "WIN2025DCG",          // key into OS.json
  "Computername": "srv02",
  "IPAddress": "10.0.3.22/24", // omit or "DHCP" for DHCP
  "AdminPassword": "...",
  "SQLServer": "SQL2025",       // arbitrary extra keys passed as script parameters
  "AlwaysOn": "AO2025",
  "Sections": {
    "Locale": "Sweden",         // reference keys into Sections.json
    "NetworkSettings": "NicAuto",
    "ADSettings": "ADJoinCorp"
  },
  "DeploymentGroups": ["General Settings", "SMC"],
  "FinishAction": "PROMPT"     // optional: DESKTOP (default) | PROMPT | REBOOT | SHUTDOWN | LOGOFF; overrides the deploy section
}
```

#### Control\Projects (per-project MAC files)

`Control\Projects\**\*.json` (recursive, `*.json` only) holds extra MAC blocks in exactly the same format; one file may hold one or many MACs, folder/file names are free. Effective machine set = `CustomSettings.json` + every Projects file, resolved by `Get-NDTMachine` (the NDT module on the share, `install\NDT`; drop-in for `Get-Content CustomSettings.json | ConvertFrom-Json`, optional `-SourceMap`). The admin commands (`Get-/Add-/Set-/Remove-NDTComputer`, `Test-NDTDeployment`) use the same module code, so there is one implementation.

- Only MAC-shaped keys count (case-insensitive, normalised to upper case); other keys (e.g. `_Project`) are ignored. Empty files are skipped; a missing `Projects` folder adds nothing.
- **Duplicate MAC = hard error** (same or different files) and **invalid JSON in any file = hard error**: deployment aborts in WinPE before the disk is touched; `Test-NDTDeployment` flags both. No precedence rules, no `_` parking prefix - park a machine with `Install:NO`.
- Public repo: `Control\Projects` tracks `.gitkeep` plus the example files `sql.json`, `pki.json` and `pki2028.json` (`.gitignore`: `Control/Projects/*` + `!Control/Projects/.gitkeep` + `!Control/Projects/*.json`). Their MACs are live like any other Projects file, so a duplicate with your own entry is a hard error. `Update-NDT` never removes or overwrites anything in it (Control is preserved, add-only).
- Scope is MAC blocks only (not Sections / DeploymentGroups / DeploymentActions). The TUI still writes to `CustomSettings.json`.
- Module: `Get-NDTComputer` adds `SourceFile` (relative to `Control`; skipped when cloning via pipeline); `Add-NDTComputer -File` (relative to `Projects`, `.json` appended, folders created, rooted/`..` rejected; default `CustomSettings.json`); `Set-`/`Remove-NDTComputer` write back to the owning file and refuse a duplicated MAC; `Remove-` leaves `{}` rather than deleting the file.
- Gotcha: `[bool][pscustomobject]@{}` can be `$false` - use `$null -eq` when testing an empty file.

### Sections.json

Shared named sections, referenced by name from MAC blocks. Merged into effective settings at deploy time:
```jsonc
"Sweden":      { "InputLocale": "sv-SE", "SystemLocale": "sv-SE", "UILanguage": "sv-SE", "UserLocale": "sv-SE", "TimeZone": "W. Europe Standard Time" },
"NicAuto":     { "DefaultGateway": "10.0.3.1", "DNSServers": "10.0.3.11" },
"ADJoinCorp":  { "JoinDomain": "corp.dev", "Domain": "corp", "OU": "ou=Servers,dc=corp,dc=dev", "User": "ADJoin2026", "Password": "..." },
"RefSettings": { "Sysprep": "Generalize", "Shutdown": "Shutdown", "IPAddress": "DHCP", "JoinDomain": "WORKGROUP", ... },
"Deploy":       { "Share": "\\\\dc01.corp.dev\\Deploy2026", "Username": "Corp\\Deploy2026", "Password": "...", "MonitorUrl": "http://ndt01.corp.dev:9999", "MapTimeoutSec": 120, "FinishAction": "DESKTOP" },
"ADLogon-AD01": { "Username": "Corp\\ADLogon",   "Password": "..." },
"ADLogon-AD02": { "Username": "Dev\\ADLogon",    "Password": "..." }
// The key name must match the "Reference" value used in DeploymentGroups.json.
// MonitorUrl (on the deploy section) is optional — enables NDT Monitor progress reporting; stamped by Install-NDT.
// MapTimeoutSec (on the deploy section) is optional — max seconds install2026.ps1 waits for network + share map; default 120 when absent.
// NDTDeployDrive (on the default "Deploy" section only) is optional — drive letter the share is mapped to (Z, Z: or Z:\; default Z:; A, B, C, S, X refused). Read by the WinPE launcher in the boot image, so changing it needs a PE boot image rebuild. Scripts on the share derive the share root from their own location; steps get $env:NDT_SHAREROOT.
// FinishAction (on the deploy section) is optional — site default end-of-deployment action; a MAC block's FinishAction overrides it.
```

### DeploymentGroups.json

Named groups of ordered steps. Each step has a `Reference` key into `DeploymentActions.json`:
```jsonc
"General Settings": {
  "Step1": { "Description": "Admin password never expires", "Reference": "Admin password never expires" },
  "Step2": { "Description": "Disable WAC popup",           "Reference": "DisableWACPopup" }
}
```

### DeploymentActions.json

Action definitions only — what to run (three forms):
```jsonc
"Install App2026": { "Script": "\\Applications\\App2026\\install01.ps1", "Parameters": ["SQLServer", "AlwaysOn"] },
"Install App PS5":  { "Script": "\\Applications\\App2026\\install01.ps1", "PowerShell": "powershell5" },
"Reboot":           { "Type": "Reboot",         "Description": "Restart the computer" },
"ADLogon-AD01":     { "Type": "AutoLogon",       "Description": "Log on as Corp AD account" },
"ADLogon-AD02":     { "Type": "AutoLogon",       "Description": "Log on as Dev AD account" },
// Reference name must match a key in Sections.json — that entry supplies Username + Password.
"WindowsUpdate":    { "Type": "WindowsUpdate",   "Script": "\\Applications\\WindowsUpdate\\install.ps1" },
"Pause":            { "Type": "Pause",           "Description": "Pause deployment for manual intervention" }
```

### OS.json

```jsonc
"WIN2025DC":  { "Path": "Operating Systems\\VL Server 2025 2509\\sources\\install.wim", "Index": 3 },
"WIN2025DCG": { "Path": "Operating systems\\ref-w2025dcg\\w2025dcg.wim",               "Index": 1 },
"WIN11ENT":   { "Path": "Operating Systems\\win11\\install.wim", "Index": 1, "Unattend": "\\Scripts\\unattend2026\\unattend-win11.xml" }
// Unattend (optional) — share-relative, backslash-rooted path to an OS-specific unattend template;
// absent or missing file falls back to the default Scripts\unattend2026\unattend.xml.
```

---

## install/ module (`Install-NDT`)

Used **once** to provision a new NDT server. Import with:

```powershell
Import-Module C:\Deploy2026\install\NDT\ndt.psd1
Install-NDT   # DeployPassword is mandatory — you will be prompted
```

Parameters:

| Parameter | Required | Default |
|---|---|---|
| `LocalPath` | optional | `C:\Deploy2026` |
| `ShareName` | optional | `Deploy2026` |
| `ShareUNC` | optional | `\\<hostname>\Deploy2026` |
| `DeployUsername` | optional | `Corp\Deploy2026` |
| `DeployPassword` | **mandatory** | *(SecureString — prompted if omitted)* |
| `RepoZipUrl` | optional | GitHub main-branch ZIP of this repo |
| `MonitorPort` | optional | `9999` (NDT Monitor site port) |
| `SkipMonitor` | optional | *(switch — skip NDT Monitor install)* |

Downloads the repository ZIP from GitHub → extracts into `LocalPath` → removes repo-only artefacts (`.github`, `.vscode`, `.gitignore`, `README.md`) that must not exist on a live deployment share → stamps the `Deploy` section of `Control\Sections.json` with the supplied parameters (including `MonitorUrl`, derived from the share host + `-MonitorPort`) → creates SMB share → grants deploy account Full Access → revokes Everyone access → grants the deploy account NTFS Read on the share root and NTFS Modify on `Operating Systems`, `Reference` and `Logs\progress` (all inherited, incl. existing subfolders; `Logs\progress` is created if missing) → installs the NDT Monitor via `Install-NDTMonitor` (unless `-SkipMonitor`).

Also exported by the module (see `ndt.psd1`):
- `Install-NDTMonitor` — installs the NDT Monitor IIS progress web service (idempotent). Installs IIS roles/features (ASP.NET 4.x), deploys `install/NDTMonitor` content, creates the app pool + site on the port (default 9999), grants the app-pool identity write access to `Logs\progress`, and opens the firewall. **Must run under Windows PowerShell 5.1** — it self-relaunches under `powershell.exe` if called from PS 7 (the IIS: provider is unreliable in PS 7). Called automatically by `Install-NDT` (skip with `-SkipMonitor`, port via `-MonitorPort`).
- `New-NDTPEImage` (alias `Build-NDTPEImage`) — builds the WinPE WIM, two bootable ISOs, and updates the WDS boot image. Emits **two** ISOs into `Boot\` (skip both with `-SkipISO`): `boot2026.iso` = hybrid BIOS/EFI via `MakeWinPEMedia` (Gen 1 VMs + reference-image capture; keeps the "Press any key to boot from CD" prompt) and `boot2026-uefi.iso` = UEFI-only no-prompt via `oscdimg` + `efisys_noprompt.bin` (Gen 2 VMs; boots straight into WinPE so automation is not blocked by a keypress). Both are built from the same staging tree — only the El Torito boot sector differs. Gen 2 boots the no-prompt ISO fine **with Secure Boot enabled** (no need to disable it), and the firmware boot order reverts to disk automatically after the WinPE phase.
- `Get-NDTComputer` / `Add-NDTComputer` / `Set-NDTComputer` / `Remove-NDTComputer`
- `Get-NDTOs` / `Add-NDTOs` / `Set-NDTOs` / `Remove-NDTOs`
- `Test-NDTDeployment` — dry-run validation for a given MAC address: checks the MAC entry (merged CustomSettings.json + Control\Projects, shows the source file, fails on duplicate MACs / unreadable files), referenced sections in Sections.json, OS.json key, WIM file existence, DeploymentGroups.json groups, DeploymentActions.json references, and script file paths. Returns `$true` / `$false`.

---

## Key conventions

- **Keep the READMEs current.** When a change affects behaviour, parameters, commands, control-file keys, folder layout, or the deployment flow, update both `README.md` (repo root) and `install/NDT/README.md` (module page, published to PSGallery) in the same change. The module README is plain ASCII. Do not put internal hostnames or IPs in either README (public repo).

- **Always use standard ASCII characters in `.ps1`/`.psm1` files** — never em dashes (—), en dashes (–), curly quotes, arrows, or any codepoint > 0x7F, even in comments or string literals. Windows PowerShell 5.1 reads no-BOM files as Windows-1252 and mangles multibyte UTF-8 into parser errors. Use plain substitutes: em/en dash → `-` or ` - `, arrows → `->`.
- **Red console output is reserved for errors.** Use `Write-Log ... -Level ERROR` (which prints red) only for real errors; reboots, pauses and other notable-but-normal events use Yellow, success uses Green. Never pass `-ForegroundColor Red` for non-error text.
- All paths inside JSON files use **backslash**, rooted at the deploy share root (e.g. `\Applications\App2026\install01.ps1`).
- MAC addresses in `CustomSettings.json` and `Control\Projects` files are **colon-separated, uppercase** (lookup is case-insensitive).
- Named sections (locale, network, AD join, deploy credentials) live in `Sections.json`. `CustomSettings.json` and `Control\Projects\*.json` contain MAC address blocks only.
- `install2026.ps1` runs as **PS 5** (RunOnce/FirstLogonCommands constraint); anything needing PS 7 runs inside `Install-NDT.ps1`.
- Step progress is persisted to `install-steps.json` in the deployment folder (`C:\Windows\Temp\DeploymentLogs`) — never delete this during a deployment (a rerun relies on it).
- `settings.json` (same folder) contains plaintext credentials during deployment; at the end `AutoLogon.Password` and `Deploy.Password` are blanked in place. The folder is limited to SYSTEM + Administrators, so an AutoLogon step account must be a local administrator.
- Do not hardcode `C:\temp` for anything NDT keeps on the target: use the deployment folder (`$deployDir` in `install.ps1`, `$PSScriptRoot` in `install2026.ps1`, `-DeployDir`, `$env:NDT_DEPLOYDIR`). Application scripts may still use `C:\temp` for their own work.
- Do not hardcode `Z:\` in scripts that live on the share: derive the share root from the script's own location (`[System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))` for `Scripts\unattend2026`), and use `$env:NDT_SHAREROOT` (set by `install.ps1` and `Install-NDT.ps1`) in application scripts, with `Z:\` only as the fallback. Only the places that map the drive (WinPE launcher, `install2026.ps1`, `Switch-PEShare` in `install.ps1`) deal with the letter itself. Likewise use `[Environment]::GetFolderPath('CommonDesktopDirectory')` instead of `C:\Users\Public\Desktop`.
- `DeploymentLogs` is the single log/deployment folder (also for the reference-image prep scripts: `CreateReference\Install.ps1`, `Install - Gen1.ps1`, `CleanupBeforeSysprep.ps1` - no separate `C:\NDT-ReferenceLogs`). It must never be baked into a captured image: its `deploy-complete.flag` would make first boot skip the deployment. `Capture-ReferenceImage.ps1` excludes `\Windows\Temp\DeploymentLogs` via the DISM config file, and the temp cleanup in `CreateReference\Install*.ps1` keeps it. `install.ps1` still deletes a stale copy from the freshly applied image.
- Exit code `3010` from `Install-NDT.ps1` means "reboot pending" — `install2026.ps1` writes `reboot.flag` and exits cleanly (RunOnce remains).
- Exit code `3011` from `Install-NDT.ps1` means "deployment paused" — `install2026.ps1` writes `pause.flag` and **removes** RunOnce so a reboot while paused does not auto-resume.
- **NDT Monitor** — IIS web service (`install/NDTMonitor`) providing centralized deployment progress (MDT-monitoring replacement). Endpoints: `POST /progress` (receive update), `GET /progress` (all machines as JSON array), `GET /progress?mac=..` (single machine), `GET /` (dashboard). Data lives in `Logs\progress\`: `<MAC>.json` (latest state) and `audit-<date>.jsonl` (daily-rolling append-only history, retry-on-lock, retained indefinitely). Reporting is best-effort and never blocks deployment; no credentials are stored in progress data. Uses JSON only (`JavaScriptSerializer`) — **not** XML — so it is not exposed to the MDT-monitor XXE vulnerability.
- **`PostPEScript`** (optional MAC-block key) is an entry or an **array** of entries, run in order by `install.ps1` (PS 5, in WinPE, right after the image is applied). An entry starting with `\` or `Z:\` is a share script; any other entry is a `DeploymentGroups.json` group name whose `Script` steps run in WinPE (`Parameters` resolved via `Get-NDTEffectiveSetting`; `Reboot`/`AutoLogon`/`WindowsUpdate`/`Pause` steps skipped with a WARN; `PowerShell`/`ContinueOnError` ignored). `_`-prefixed entries are comments. A missing script or non-zero exit code is logged and the next entry still runs. `Test-NDTDeployment` checks the scripts and groups. A plain string stays valid. The same group listed in `DeploymentGroups` would run again on first boot. The runner is `Invoke-NDTPEGroup` / `Invoke-NDTPEScript` in the module (also used for the reference-session WinPE steps, see Phase 1 step 1).
- **`Install:NO`** in a MAC block disables deployment for that machine (reboot, no disk wipe); `Test-NDTInstallDisabled` is the single check. This is distinct from `Deploy`, an optional MAC-block key naming a deploy section in `Sections.json` (default section `Deploy`); `Resolve-NDTDeploySection` resolves it.
- **The NDT module lives on the share too** (`install\NDT`, taken from the repo ZIP by `Install-NDT`/`Update-NDT`; only `install\Publish-NDT.ps1` is removed). WinPE (`install.ps1`, `Get-OS.ps1`, `Copy-Install.ps1`, `Get-Settings.ps1`), the step engine (`Install-NDT.ps1`) and `Start-Refresh.ps1` import it via `Import-NDTModule.ps1` and fail hard if it is missing. Shared rules live there as exported functions: `Get-NDTMachine`, `Get-NDTEffectiveSetting`, `Resolve-NDTMachineOS` (OS from the MAC block, else the first referenced section that sets one), `Resolve-NDTOsImage` (that OS looked up in `OS.json`: WIM path, index defaulting to 1, optional `Unattend` template; used by `Get-OS.ps1`, `Get-Settings.ps1`, `Test-NDTDeployment`), `Resolve-NDTSharePath` (share-relative control-file path, optional leading drive letter - Z: or the drive of the root passed in - to a full path; used instead of ad-hoc `"Z:$x"` / `Join-Path ... TrimStart('\')`), `Resolve-NDTDeployDrive` (the share drive letter from `NDTDeployDrive` in the default `Deploy` section, default `Z:`, A/B/C/S/X refused; used by `Test-NDTDeployment` and `install.ps1`'s mismatch warning - the WinPE launcher has its own copy because the module lives on the share), `Resolve-NDTDeploySection`, `Resolve-NDTFinishAction` (machine block, else deploy section, else `DESKTOP`; upper-cased, `RESTART` -> `REBOOT`, unknown -> invalid/`DESKTOP`; used by `Copy-Install.ps1`, `Test-NDTDeployment`, `Test-NDTComputerEntry`), `Format-NDTSecret` (first 3 characters + asterisks, for log output), `Send-NDTMonitorProgress` (one best-effort post to the NDT Monitor for Phase WinPE and Windows - body, retry, TLS check skipped for https on PS 5.1 and PS 7; used by `Send-PEProgress` in `install.ps1` and `Send-NDTProgress` in `Install-NDT.ps1`, which stay as thin wrappers), `Test-NDTInstallDisabled`. Keep logic changes in the module, not in the PE image. The module must import cleanly under Windows PowerShell 5.1 (WinPE, first boot) and PowerShell 7 (engine); `Install-NDT`/`Update-NDT` import-test the new copy in both before touching the share and `Update-NDT` swaps the folder through a temp name. Update the admin copy from PSGallery first, or the old `Update-NDT` will still delete `install\NDT` from the share. The PS 7 -> PS 5.1 relaunch in `Install-NDTMonitor` still imports from the module's own loaded location.
- **`FinishAction`** (MDT equivalent) - what `install2026.ps1` does when deployment ends: `DESKTOP` (default, leave the desktop as-is), `PROMPT` (system-modal `WScript.Shell` popup - works on Desktop Experience and Server Core - showing computer name, finished timestamp, duration since `DeployStart`, and on failure the reason), `REBOOT` / `SHUTDOWN` (`shutdown.exe /r|/s /t 10`; `RESTART` is accepted as an alias for `REBOOT`, as in MDT), `LOGOFF` (`shutdown.exe /l /f`). Resolved by `Copy-Install.ps1` via `Resolve-NDTFinishAction` (MAC block overrides the deploy section) into `settings.json`, already normalised (upper case, `RESTART` -> `REBOOT`, unknown -> `DESKTOP` with a warning). Runs on success **and** on failure (like MDT), but on failure `REBOOT`/`SHUTDOWN`/`LOGOFF` are downgraded to `PROMPT` because RunOnce/AutoLogon are still in place and would loop the failed deployment. Unknown values fall back to `DESKTOP`. CRUD via `-FinishAction` on `Add-NDTComputer`/`Set-NDTComputer`; validated by `Test-NDTDeployment`.
- **`Unattend` (optional, OS-level)** — an `OS.json` entry may point at an OS-specific unattend template via its `Unattend` key (share-relative, backslash-rooted, e.g. `\Scripts\unattend2026\unattend-win11.xml`). `Get-Settings.ps1` resolves it through `Resolve-NDTOsImage` (the machine's `OS` key, share path via `Resolve-NDTSharePath`); absent or missing file falls back to the default `Scripts\unattend2026\unattend.xml`. The override is OS-bound (every machine of that OS gets the same answer file) and is CRUD-managed via `-Unattend` on `Add-NDTOs`/`Set-NDTOs` (and validated by `Test-NDTDeployment`).
  - **DECISION (2026-10):** the unattend override lives at the **OS tier** (`OS.json`), not per-machine, since the differences are OS-bound. The single default `unattend.xml` remains the canonical source of truth; small deltas between Server 2022/2025/Win11 stay expressed through placeholders + conditional post-processing (DHCP/workgroup) rather than duplicated files, to avoid drift. A dedicated file is justified only when an OS needs a structurally different answer file (Win11 Home/Pro OOBE / Microsoft-account bypass / TPM+SecureBoot bypass — note Win11 **Enterprise** needs none of these and runs on the shared template). Originally built per-machine (2026-09); relocated to the OS tier (2026-10) once Win11 Enterprise confirmed no machine-specific delta was needed.
