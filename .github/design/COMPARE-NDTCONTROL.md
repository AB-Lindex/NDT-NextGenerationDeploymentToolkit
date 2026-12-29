# NDT - Compare-NDTControl (design idea, not implemented)

Status: **idea only** (2026-12-29). Nothing is implemented; this file keeps the idea for later
development. Location rationale: `.github/` is versioned in git, never published to PSGallery and
is stripped from a live share by `Install-NDT` (same as `TUI-DESIGN.md`).

---

## 1. Problem

`Update-NDT` is add-only for `Control\`: it copies new control files to a share but never
overwrites or reads existing ones. That protects site configuration, but it also means:

- changes made directly on a live share (new or edited actions, groups, sections) never flow back
  to the master repo, and
- changes made in master to existing control files never reach the live share.

Both sides drift without anyone noticing. Example that triggered this note: the reference-image
scripts were refined to use a separate `PE steps` group (capture, move, wipe) on the live share,
but the matching `DeploymentGroups.json` change was never brought to master. Master and live then
described the same flow in two different ways, and copying master's `CreateReferenceImage` group to
live would have made WinPE capture twice.

## 2. Goal

A **read-only** drift report between a master working copy and a live share, so every difference
is a conscious decision (bring to master, push to live, or keep as site-specific).

```powershell
Compare-NDTControl -LivePath Z:\Deploy2026            # master = the module's repo root or -MasterPath
Compare-NDTControl -LivePath Z:\Deploy2026 -MasterPath C:\Deploy2026 -PassThru
```

It never changes either side.

## 3. Scope

| File | Compared by |
|---|---|
| `Control\DeploymentActions.json` | top-level key (action name) |
| `Control\DeploymentGroups.json` | top-level key (group name), then steps |
| `Control\Sections.json` | top-level key (section name) |
| `Control\OS.json` | top-level key (OS key) |
| `Control\CustomSettings.json` + `Control\Projects\**\*.json` | MAC (merged set, as `Get-NDTMachine`) plus source file |

Out of scope for the first version: scripts under `Applications\` and `Scripts\` (decided
2026-12-29). A later option could compare them ignoring line endings, because files that
went through git and the GitHub ZIP differ by line endings only.

## 4. Output

One object per difference:

| Property | Values |
|---|---|
| `File` | e.g. `DeploymentGroups.json` |
| `Key` | action / group / section / OS key / MAC |
| `State` | `OnlyLive`, `OnlyMaster`, `Different`; for machines also `SameSteps` (same resolved steps, different group layout) |
| `Detail` | for `Different`: the changed members (e.g. `Step50 missing on live`) |

Default view: grouped by file, then state. `-PassThru` returns the objects for scripting.

Comparison rules:

- Parse JSON and compare semantically (key order and whitespace ignored), never byte-by-byte.
- Mask secrets in `Detail` (`Password`, `*Pwd`, `ApiKey`, ...) with `Format-NDTSecret`; report
  "value differs" without printing either value.
- Keys starting with `_` (comments, parked entries) are reported but marked as comments.
- Invalid JSON on either side is reported as an error for that file; the other files are still
  compared.

## 5. Useful extra checks (same run)

- **Effective step sequence per machine, not only group definitions.** Comparing group definitions
  alone gives a misleading result. On 2026-12-29 a manual comparison reported "live
  `CreateReferenceImage` stops at Step40, master also has Step50-70 (capture, move, wipe)" and
  warned that WinPE would find no capture steps. It had not looked at the live `reference.json`,
  where every reference machine also listed `PE steps`, which holds exactly those three steps. The
  result was identical, only the grouping differed. So for every MAC present on both sides, expand
  its `DeploymentGroups` in order (skipping `_` entries) into the resolved list of actions (and
  `PostPEScript` groups), and compare those lists. Report a machine as `SameSteps` when the lists
  match even if the group layout differs, and show the group-level differences only as
  information.
- Group steps whose `Reference` has no action, AutoLogon actions without a `Sections.json`
  entry (as found for `ADLogon-AD28`), machine `DeploymentGroups` that name a missing group
  (as found for `MS SQL 2025 Developer Edition` in `reference.json`).
- The same `"Phase": "WinPE"` action listed in two groups of one machine (would run twice).

## 6. Open questions

- Should `Update-NDT` print the drift summary at the end (opt-out switch), or stay silent?
- An allow-list of known site-specific entries (e.g. a `_SiteOnly` marker or a file) so they stop
  showing up as drift?
- A guided merge (`-Apply` per entry with confirmation), or keep the command strictly read-only?
