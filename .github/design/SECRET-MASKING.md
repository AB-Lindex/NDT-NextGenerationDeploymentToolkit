# NDT - mask secrets in logs (TODO)

Status: **TODO, not implemented** (2026-12-30). Not needed for the lab (sample passwords); worth
doing before NDT is used with real credentials. Location rationale: `.github/` is versioned in git,
never published to PSGallery and is stripped from a live share by `Install-NDT` (same as
`TUI-DESIGN.md`).

---

## 1. Problem

Parameters and settings named `...Pwd`, `...Password` and similar end up in plain text in the logs
of the deployment folder (`C:\Windows\Temp\DeploymentLogs`). `install2026.ps1` blanks
`AutoLogon.Password` and `Deploy.Password` in `settings.json` at the end, but the logs keep the
values. The folder is limited to SYSTEM and Administrators.

Known places (checked 2026-12-30):

| Where | What happens |
|---|---|
| `Scripts\unattend2026\Install-NDT.ps1`, step parameter logging (`Write-Log "  $paramName = $paramValue"`) | Every parameter is written to `install-NDT.log`, e.g. `SafeModeAdminPwd`, `DCAdminPwd`, `RootCAAdminPwd`, `SAPWD`, `PFXPwd`, `ApiKey` |
| `Scripts\unattend2026\Get-Settings.ps1`, machine and section dumps | Only names matching `Password` are masked, so `...Pwd` values are shown on the WinPE screen (console only, not written to a log file) |
| Same file, "Loaded sections" JSON dump | Only the `Password` property of a section is masked (screen) |
| `Applications\PHPIpam\Install-PHPIpam.ps1`, closing summary | Prints admin and SSH passwords on purpose |

Already masked: `Copy-Install.ps1` (deploy password) and `Install SQL 2025\install.ps1`.

## 2. Proposal

- One rule in the NDT module, so every script uses the same one, e.g. `Test-NDTSecretName`:
  `-match '(?i)(pwd|password|passwd|secret|apikey|token)'`.
- Mask with the existing `Format-NDTSecret`. Consider hiding the whole value instead: it shows the
  first 3 characters.
- Apply it wherever a name/value pair is logged (table above). Only the log text changes; the values
  passed to scripts stay as they are.
- The WinPE launcher and `install.ps1` import the module from the share, so no boot image rebuild is
  needed for this.
- Also check application scripts that echo their own parameters, and any new step script.
- `Compare-NDTControl` (see `COMPARE-NDTCONTROL.md`) should use the same rule.

## 3. Test ideas

- A step with `SafeModeAdminPwd`, `ApiKey` and a normal parameter: the first two are masked in
  `install-NDT.log`, the script still receives the real values.
- A section holding `SAPWD`: masked on the WinPE screen.
- Empty value and a value shorter than 3 characters: no error.
