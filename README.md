# wim-servicer

Pre-injects the latest Windows cumulative updates into `install.wim`, rebuilds bootable BIOS+UEFI ISOs, and writes Packer-friendly artifact JSON files with SHA256 checksums.

## What this solves

HashiCorp Packer builds are often slow because Windows Update runs before sysprep. This tool shifts most of that patching work offline by servicing WIM images before installation.

## Deliverables in this repo

- `Invoke-WindowsImageServicing.ps1` (main orchestrator)
- `config.json` (data-driven OS targets and settings)
- `Modules/Config.psm1`
- `Modules/Logging.psm1`
- `Modules/UpdateCatalog.psm1`
- `Modules/WimServicing.psm1`
- `Modules/IsoTools.psm1`

## Prerequisites

1. Run PowerShell as Administrator.
2. Install Windows ADK (Deployment Tools) so `oscdimg.exe` is available.
3. Install the Windows PE Add-on for ADK.
4. Ensure enough free disk space (recommend 30-50 GB for extraction, mounts, and rebuilt ISO).
5. Internet access to Microsoft Update Catalog.

Notes:
- The script fast-fails with clear remediation if key prerequisites are missing.
- You can auto-bootstrap ADK + WinPE by using `-AutoInstallAdk` on a real run.
- No external PowerShell modules are required.
- DISM executable calls prefer the AMD64 ADK DISM and fall back to `System32\dism.exe` if it is absent. The selected path and file version are logged; the Windows image PowerShell cmdlets use their own DISM module.
- DISM executable calls and Windows image cmdlets use the script's `Scratch` directory by default. Override it with `-ScratchDirectory`; relative paths resolve against the current PowerShell location. The directory is created when needed and inherits its parent permissions; restrict it to administrators and trusted build accounts before considering a security exclusion. The script does not configure permissions or antivirus exclusions.
- DISM package apply now logs heartbeat progress every 5 minutes and enforces a configurable timeout.

## Quick start

### 1. Review or edit config

Edit `config.json` to enable/disable families, change search strings, or update output naming.

You can also tune DISM package apply timeout in `settings.packageTimeoutMinutes` (default `120`).

### 2. Dry run (safe local validation)

```powershell
.\Invoke-WindowsImageServicing.ps1 -DryRun
```

Dry run validates orchestration and logs planned actions without downloading, mounting, or rebuilding ISOs.

### 3. Real run

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2022.iso" -WorkingDirectory "C:\Work\WS2022"
```

By default, when `-OsFamily` is not supplied, the script extracts the ISO and inspects `sources\install.wim` image names to auto-detect which configured family to process.

Alternatively, pass `-SourceIsoPath` with a directory containing `manifest.txt` and the ISO named in that manifest. Use either `-SourceIso` or `-SourceIsoPath`, not both. The manifest must include the ISO filename and its expected SHA256 hash; the hash is verified before the script installs prerequisites or processes the ISO.

```text
DownloadedAtUtc=<UTC timestamp>
FileName=WS2025.iso
SHA256=<expected 64-character hexadecimal SHA256>
```

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIsoPath "C:\ISOs\WS2025" -WorkingDirectory "C:\Work\WS2025"
```

Real run with automatic ADK/WinPE install if missing:

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2022.iso" -WorkingDirectory "C:\Work\WS2022" -AutoInstallAdk
```

Run only one configured OS family (recommended when your source ISO is a specific release):

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2025.iso" -WorkingDirectory "C:\Work" -OsFamily "WindowsServer2025"
```

Run a single edition so one run produces exactly one ISO:

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2022.iso" -WorkingDirectory "C:\Work\WS2022" -OsFamily "WindowsServer2022" -Edition "Datacenter Desktop"
```

Optional output override:

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2025.iso" -WorkingDirectory "C:\Work\WS2025" -OutputDirectory "C:\Artifacts"
```

Choose a fixed DISM scratch location:

```powershell
.\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2025.iso" -ScratchDirectory "D:\DismScratch"
```

## How it works

1. Loads `config.json` and enabled OS families.
2. Resolves the source ISO from `-SourceIso` or, for `-SourceIsoPath`, validates the ISO filename and SHA256 from `manifest.txt`.
3. Queries Microsoft Update Catalog search pages and resolves real `.msu`/`.cab` links.
4. Downloads the latest matching update package(s) with retry and basic validation.
5. Discovers target editions from `install.wim` and creates a dedicated build workspace per edition.
6. Exports a single-index `install.wim` for that edition and applies packages with DISM.
7. Optionally services `boot.wim` (disabled by default for setup stability).
8. Rebuilds one BIOS+UEFI bootable ISO per edition via `oscdimg`.
9. Computes SHA256 and emits one Packer artifact JSON per edition.

During servicing, the log prints each selected source WIM index and resulting edition-specific build so you can see exactly which Standard, Datacenter, or Desktop Experience ISO is being produced.

Working directory behavior:

- The script always extracts ISO contents into a family-specific subfolder, for example `C:\Work\Extracted-WindowsServer2025`.
- It then creates per-edition work folders, for example `C:\Work\Build-WindowsServer2025-windows-server-2025-datacenter-desktop`.
- This avoids trying to modify files directly in your source ISO location.
- Read-only file attributes from ISO extraction are cleared before servicing so DISM can commit changes.

When `-AutoInstallAdk` is used and prerequisites are missing, the script downloads and silently installs:

- ADK Deployment Tools (for `oscdimg.exe`)
- WinPE Add-on
- Adds the Oscdimg folder to machine PATH

## Output layout

Generated under `Artifacts` by default:

- `Artifacts/<OSFamily>/Updates/<YYYY-MM>/...`
- `Artifacts/<OSFamily>/ISO/<Prefix>-<edition>-<YYYYMMDD>.iso`
- `Artifacts/<OSFamily>/Packer/<Prefix>-<edition>.json`

Mount workspace is isolated by family and edition to avoid collisions when running multiple versions:

- `Mount/<OSFamily>/<edition>/install.wim_1`
- `Mount/<OSFamily>/<edition>/boot.wim_1`
- `Mount/<OSFamily>/<edition>/boot.wim_2`

Logs:

- `Logs/Servicing-<YYYYMMDD-HHMMSS>.log`

Are leftover files expected?

- Yes. `Artifacts` is intended to be kept as build output for reuse and traceability.
- `Mount` may contain folders after a run (especially if interrupted). The script now cleans mount state before servicing each index.
- If you want outputs elsewhere, set `-OutputDirectory` (for artifacts) and/or a separate `-WorkingDirectory`.

## Packer artifact format

Example generated JSON:

```json
{
  "os_family": "Windows Server 2022",
  "iso_url": "C:\\Artifacts\\WindowsServer2022\\ISO\\WS2022-Updated-windows-server-2022-datacenter-desktop-20260705.iso",
  "iso_checksum": "sha256:<hash>",
  "build_date": "2026-06-29"
}
```

Use `iso_url` and `iso_checksum` directly in your Packer source block.

## Extending to new OS families

Add a new object to `osFamilies` in `config.json`:

- `name`, `displayName`, `enabled`
- `architecture`
- `lcuSearch`, optional `ssuSearch`, optional `winPeSearch`
- `serviceInstallWim`, `serviceBootWim`
- `isoNamePrefix`
- `wimEditionMatch`

`serviceBootWim` defaults to `false` in this repository because servicing Setup/WinPE has been a common cause of media boot or installer-driver issues.

No module code change is required for basic additions.

## Operational cautions

- Catalog HTML can change over time; if Microsoft changes markup, update parsing logic in `Modules/UpdateCatalog.psm1`.
- Test each new monthly update cycle with `-DryRun` first, then run a real integration test.
- Keep source ISOs official and unchanged before servicing.
