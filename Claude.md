You are an expert Windows deployment engineer and PowerShell developer.

GOAL: Pre-inject the latest cumulative update (LCU) into install.wim/boot.wim so that
HashiCorp Packer no longer spends a long time installing Windows Updates before sysprep.
The pipeline must be locally testable before deployment to an ephemeral build server or a
scheduled task on a long-running server.

KEY DECISIONS (clarified):
- Update source: Microsoft Update Catalog download for real .msu/.cab URLs (RSS used only as a
  discovery aid where easier); goal is simply the most recent cumulative update package.
- Config format: JSON (people-friendly), data-driven OS targets.
- Prerequisites: fast-fail with clear remediation steps (ADK/oscdimg, admin, disk space).
- Provide a -DryRun mode so it can be tested locally without ISOs/ADK.

I want you to write a COMPLETE, MODULAR PowerShell pipeline that:

1. Queries the Microsoft Update Catalog for:
   - The latest cumulative update (LCU) for:
     - Windows Server 2022 (all x64 editions)
     - Windows Server 2025 (all x64 editions)
   - The latest cumulative update / servicing update for:
     - Windows PE / WinPE used by current Windows Server media     - Note: modern Server 2022/2025 LCUs bundle the SSU; separate SSU applied only if present.   - The design must be FUTURE-PROOF:
     - It must be easy to add new OS families (e.g. future Windows Server releases, Windows client SKUs).
     - OS “targets” should be data-driven (e.g. a config has product names, architectures, and filters).

2. Downloads the required updates:
   - From the Microsoft Update Catalog (using its JSON API endpoint).
   - Saves them into a structured folder layout, e.g.:
     - .\Artifacts\Updates\<OSFamily>\<YYYY-MM>\LCU-<KB>.msu
     - .\Artifacts\Updates\<OSFamily>\<YYYY-MM>\SSU-<KB>.cab (if applicable)
   - Supports:
     - Retry logic
     - Basic validation (file size > 0, hash check if available)
   - Logs:
     - Exact URLs used
     - KB numbers
     - Publish dates

3. Services install.wim:
   - Input:
     - Path to a source ISO (e.g. official Microsoft ISO).
     - A working directory where the ISO is extracted.
   - Steps:
     - Extract ISO to a working folder.
     - Locate sources\install.wim.
     - Enumerate all indexes in install.wim and identify:
       - Windows Server 2022 Standard (Desktop Experience)
       - Windows Server 2022 Standard Core
       - Windows Server 2022 Datacenter (Desktop Experience)
       - Windows Server 2022 Datacenter Core
       - Windows Server 2025 equivalents (Standard / Datacenter, Core / Desktop).
     - For each matching index:
       - Mount the WIM to a mount directory.
       - Apply the latest LCU (and SSU if separate) using DISM:
         - dism /Image:<MountDir> /Add-Package /PackagePath:<UpdatePath>
       - Optionally support injecting additional packages or drivers via a config (future-proofing).
       - Commit and unmount.
     - Ensure:
       - Proper cleanup on error (unmount without commit if something fails).
       - Logging of which indexes were serviced and which packages were applied.

4. Services boot.wim (WinPE):
   - Locate sources\boot.wim in the extracted ISO.
   - Enumerate indexes:
     - Index 1: WinPE
     - Index 2: Windows Setup
   - Mount each index.
   - Apply the appropriate WinPE update(s) using DISM:
     - dism /Image:<MountDir> /Add-Package /PackagePath:<WinPEUpdatePath>
   - Commit and unmount.
   - Log:
     - Which updates were applied
     - Any errors or skipped packages.

5. Rebuilds the ISO:
   - Uses oscdimg.exe from Windows ADK.
   - Input:
     - The modified working folder (with serviced install.wim and boot.wim).
   - Output:
     - A new ISO file, e.g.:
       - .\Artifacts\ISO\WS2022-Updated-<YYYYMMDD>.iso
       - .\Artifacts\ISO\WS2025-Updated-<YYYYMMDD>.iso
   - Uses appropriate boot parameters for BIOS + UEFI:
     - Example:
       - oscdimg -m -o -u2 -udfver102 -bootdata:2#p0,e,b<path>\boot\etfsboot.com#pEF,e,b<path>\efi\microsoft\boot\efisys.bin <SourceFolder> <OutputIso>
   - Logs:
     - Command line used
     - Output path
     - Size of ISO.

6. Outputs a ready-to-use Packer artifact:
   - After ISO creation:
     - Compute SHA256 hash of the ISO:
       - Use PowerShell’s Get-FileHash -Algorithm SHA256.
     - Emit a small JSON or HCL-friendly output file, e.g.:
       - .\Artifacts\Packer\WS2022-Updated.json containing:
         - iso_url (local file path or network path)
         - iso_checksum (sha256:<hash>)
         - build_date
         - os_family (e.g. "Windows Server 2022")
       - Same for Windows Server 2025.
   - This output should be directly consumable by Packer templates.

7. Architecture and modularity requirements:
   - Use a modular structure:
     - One main script, e.g.:
       - Invoke-WindowsImageServicing.ps1
     - One or more modules / function files, e.g.:
       - UpdateCatalog.psm1 (query + download logic)
       - WimServicing.psm1 (mount/apply/unmount logic)
       - IsoTools.psm1 (oscdimg wrapper + hash generation)
       - Config.psm1 (data-driven OS targets and product filters)
   - Each module should:
     - Export clearly named functions.
     - Have comment-based help.
   - The main script should:
     - Support a -DryRun switch for local testing (no mounts/downloads required).
     - Parse a JSON configuration file that defines:
       - OS families (Server 2022, Server 2025, etc.)
       - Product search strings for the Update Catalog.
       - Whether to service install.wim, boot.wim, or both.
       - Output naming conventions.
     - Or accept parameters to override defaults.

8. Error handling and logging:
   - Implement robust error handling:
     - Try/catch around DISM operations.
     - Try/catch around web requests.
   - Logging:
     - Write to a log file per run, e.g.:
       - .\Logs\Servicing-<YYYYMMDD-HHMMSS>.log
     - Include:
       - Start/end timestamps.
       - OS families processed.
       - KBs applied.
       - Any failures with stack traces or DISM logs references.
   - Optionally:
     - Write a summary to the console at the end:
       - Which ISOs were produced.
       - Their hashes.
       - Any warnings.

9. Documentation requirements:
   - At the top of the main script, include a clear “Prerequisites” section in comments that explains:
     - How to install Windows ADK and WinPE Add-on:
       - Download Windows ADK from Microsoft.
       - Install “Deployment Tools”.
       - Install “Windows PE Add-on”.
       - Ensure oscdimg.exe is in PATH or document its default location.
     - How to run the script:
       - Example commands:
         - .\Invoke-WindowsImageServicing.ps1 -SourceIso "C:\ISOs\WS2022.iso" -WorkingDirectory "C:\Work\WS2022" -OutputDirectory "C:\Artifacts"
     - Any required PowerShell modules:
       - If you use built-in Invoke-WebRequest and ConvertFrom-Json, no external modules are strictly required.
       - If you choose to use PSWindowsUpdate or other modules, document:
         - Install-Module PSWindowsUpdate -Scope CurrentUser
         - Any additional configuration.
     - Required privileges:
       - Must be run as Administrator.
       - Must have sufficient disk space for ISO extraction and WIM mounts.
   - Include inline comments explaining:
     - Why certain DISM flags are used.
     - How to extend the config to support new OS versions.

10. Implementation details:
    - Use only built-in PowerShell and DISM where possible.
    - For Update Catalog querying:
      - There is NO public JSON API; query the public site and parse the response:
        - https://www.catalog.update.microsoft.com/Search.aspx?q=<searchString>
        - Resolve the real .msu/.cab download URL via the catalog DownloadDialog POST.
        - RSS feeds may be used as a discovery aid where easier.
      - Parse results to find:
        - Latest cumulative update by PublishDate.
        - Correct architecture (x64).
        - Correct product name (Windows Server 2022, Windows Server 2025, WinPE).
    - For WIM servicing:
      - Use DISM commands via Start-Process or direct invocation.
      - Ensure mount directories are unique per index.
    - For ISO rebuilding:
      - Wrap oscdimg.exe in a function that:
        - Validates paths.
        - Builds the correct command line.
        - Captures output.

11. Deliverables:
    - Provide:
      - All PowerShell scripts/modules in one response, clearly separated by file name using comments, e.g.:
        - # File: UpdateCatalog.psm1
        - # File: WimServicing.psm1
        - # File: IsoTools.psm1
        - # File: Config.psm1
        - # File: Invoke-WindowsImageServicing.ps1
        - # File: README.md (usage instructions + prerequisites + examples)
      - Each file should be fully implementable without needing to “fill in” missing pieces.
    - At the end of your response, include:
      - A short “How to use” section:
        - Step-by-step:
          1. Install ADK + WinPE.
          2. Place scripts in a folder.
          3. Adjust config for OS families.
          4. Run the main script with example parameters.
          5. Use the generated ISO + checksum in Packer.

Write the code now.
