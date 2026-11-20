<#
.SYNOPSIS
    Pre-injects the latest cumulative update (LCU) into install.wim/boot.wim and rebuilds an
    updated, Packer-ready ISO so VM template builds skip the slow Windows Update + sysprep wait.

.DESCRIPTION
    Modular pipeline: query Microsoft Update Catalog for the latest LCU/SSU, download them,
    service install.wim and boot.wim with DISM, rebuild a bootable BIOS+UEFI ISO via oscdimg,
    and emit a Packer artifact (iso_url + sha256). OS targets are data-driven in config.json.

.PARAMETER SourceIso
    Path to the source Windows ISO. Use this or SourceIsoPath for a real run.

.PARAMETER SourceIsoPath
    Directory containing manifest.txt and the source ISO named in it. The manifest must
    include FileName and SHA256 entries; the ISO hash is verified before servicing, even
    in -DryRun mode when this option is supplied.

.PARAMETER WorkingDirectory
    Folder where the ISO is extracted and WIMs are serviced.

.PARAMETER ScratchDirectory
    DISM scratch directory. Defaults to Scratch next to this script. Relative paths
    are resolved against the current PowerShell location.

.PARAMETER OutputDirectory
    Override config artifactsRoot.

.PARAMETER ConfigPath
    Path to config.json. Defaults to .\config.json next to this script.

.PARAMETER DryRun
    Local test mode: no downloads, mounts, or ISO build; logs intended actions only.

.PARAMETER AutoInstallAdk
    If ADK/WinPE prerequisites are missing, automatically download and install them.

.PARAMETER OsFamily
    Optional OS family name from config (for example WindowsServer2025). If set, only
    that family is processed.

.PARAMETER Edition
    Optional install.wim edition selector (for example "Datacenter Desktop" or the full
    image name). When set, only one matching edition is serviced and one ISO is produced.

.NOTES
    PREREQUISITES (fast-fail with remediation):
      1. Run as Administrator (required for DISM mount).
      2. Windows ADK "Deployment Tools" for oscdimg.exe:
         https://learn.microsoft.com/windows-hardware/get-started/adk-install
      3. WinPE Add-on (for boot.wim servicing).
      4. Sufficient disk space (~30-50 GB free) for extract + mounts + new ISO.
    No external PS modules needed (uses Invoke-WebRequest, DISM cmdlets, oscdimg).

.EXAMPLE
    .\Invoke-WindowsImageServicing.ps1 -DryRun
    .\Invoke-WindowsImageServicing.ps1 -SourceIso C:\ISOs\WS2022.iso -WorkingDirectory C:\Work\WS2022
    .\Invoke-WindowsImageServicing.ps1 -SourceIsoPath C:\ISOs\WS2025 -WorkingDirectory C:\Work\WS2025
    .\Invoke-WindowsImageServicing.ps1 -SourceIso C:\ISOs\WS2025.iso -ScratchDirectory D:\DismScratch
#>
[CmdletBinding()]
param(
    [string]$SourceIso,
    [string]$SourceIsoPath,
    [string]$WorkingDirectory = ".\Work",
    [string]$OutputDirectory,
    [string]$ConfigPath = "$PSScriptRoot\config.json",
    [switch]$DryRun,
    [switch]$AutoInstallAdk,
    [string]$OsFamily,
    [string]$Edition,
    [ValidateNotNullOrEmpty()][string]$ScratchDirectory = (Join-Path $PSScriptRoot 'Scratch')
)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Modules\Logging.psm1"      -Force
Import-Module "$PSScriptRoot\Modules\Config.psm1"       -Force
Import-Module "$PSScriptRoot\Modules\UpdateCatalog.psm1" -Force
Import-Module "$PSScriptRoot\Modules\WimServicing.psm1" -Force
Import-Module "$PSScriptRoot\Modules\IsoTools.psm1"     -Force

$ScratchDirectory = Set-DismScratchDirectory -Path $ScratchDirectory

function Test-Prerequisite {
    param([scriptblock]$Test, [string]$Failure)
    if (-not (& $Test)) { throw $Failure }
}

function ConvertTo-WimEditionKey {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    $normalized = $Name.ToLowerInvariant()
    $normalized = $normalized -replace '\bevaluation\b', ''
    $normalized = $normalized -replace '\bpreview\b', ''
    $normalized = $normalized -replace '[^a-z0-9]+', ' '
    $normalized = $normalized -replace '\s+', ' '
    $normalized.Trim()
}

function ConvertTo-SlugText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return 'edition'
    }

    $slug = $Text.ToLowerInvariant()
    $slug = $slug -replace '\(desktop experience\)', 'desktop'
    $slug = $slug -replace '[^a-z0-9]+', '-'
    $slug = $slug.Trim('-')
    if ([string]::IsNullOrWhiteSpace($slug)) { $slug = 'edition' }
    $slug
}

function Copy-DirectoryTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath,
        [switch]$DryRun
    )

    if ($DryRun) { return }

    if (-not (Test-Path $SourcePath)) {
        throw "Source path not found: '$SourcePath'"
    }
    if (-not (Test-Path $DestinationPath)) {
        New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
    }

    $args = @(
        $SourcePath,
        $DestinationPath,
        '/MIR',
        '/R:2',
        '/W:2',
        '/NFL',
        '/NDL',
        '/NJH',
        '/NJS',
        '/NP'
    )
    $proc = Start-Process -FilePath 'robocopy.exe' -ArgumentList $args -Wait -NoNewWindow -PassThru
    if ($proc.ExitCode -ge 8) {
        throw "robocopy failed while preparing edition workspace '$DestinationPath' (exit code $($proc.ExitCode))."
    }
}

function Resolve-EditionTargets {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$InstallImages,
        [Parameter(Mandatory)]$Family,
        [string]$Edition
    )

    if ($Edition) {
        $editionKey = ConvertTo-WimEditionKey $Edition
        $editionMatch = $InstallImages | Where-Object {
            $_.Name -eq $Edition -or
            (ConvertTo-WimEditionKey $_.Name) -like "*$editionKey*"
        }
        if (-not $editionMatch -or $editionMatch.Count -eq 0) {
            $available = ($InstallImages | ForEach-Object { $_.Name }) -join '; '
            throw "Requested edition '$Edition' did not match any install.wim image. Available editions: $available"
        }
        if ($editionMatch.Count -gt 1) {
            $matchedNames = ($editionMatch | ForEach-Object { $_.Name }) -join '; '
            throw "Requested edition '$Edition' matched multiple install.wim images. Use a more specific value. Matches: $matchedNames"
        }
        return @($editionMatch)
    }

    if (-not $Family.wimEditionMatch -or $Family.wimEditionMatch.Count -eq 0) {
        return @($InstallImages)
    }

    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($editionPattern in $Family.wimEditionMatch) {
        $patternKey = ConvertTo-WimEditionKey $editionPattern
        $match = $InstallImages | Where-Object {
            $_.Name -eq $editionPattern -or (ConvertTo-WimEditionKey $_.Name) -like "*$patternKey*"
        } | Select-Object -First 1
        if ($match) {
            $null = $selected.Add($match)
        }
    }

    if ($selected.Count -eq 0) {
        return @($InstallImages)
    }

    @($selected.ToArray())
}

function Resolve-OsFamilyFromInstallWim {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallWimPath,
        [Parameter(Mandatory)]$Families
    )

    if (-not (Test-Path $InstallWimPath)) {
        throw "install.wim not found at '$InstallWimPath' for OS family detection."
    }

    $indexes = Get-WimIndexes -WimPath $InstallWimPath
    $imageNames = @($indexes | ForEach-Object { $_.Name })
    $normalizedImageNames = @($imageNames | ForEach-Object { ConvertTo-WimEditionKey $_ })
    foreach ($fam in $Families) {
        if (-not $fam.wimEditionMatch) { continue }
        $matchCount = 0
        foreach ($edition in $fam.wimEditionMatch) {
            $normalizedEdition = ConvertTo-WimEditionKey $edition
            if ($imageNames -contains $edition -or ($normalizedImageNames | Where-Object { $_ -like "*$normalizedEdition*" })) {
                $matchCount++
            }
        }
        if ($matchCount -gt 0) {
            return $fam
        }
    }

    throw "Could not map install.wim image names to any configured OS family. Detected names: $($imageNames -join '; '). Add/adjust wimEditionMatch in config.json."
}

$cfg = Import-ServicingConfig -Path $ConfigPath -BaseDir $PSScriptRoot
if ($OutputDirectory) { $cfg.settings.artifactsRoot = $OutputDirectory }
if (-not $cfg.settings.packageTimeoutMinutes) { $cfg.settings.packageTimeoutMinutes = 120 }

if ($OsFamily) {
    $cfg.osFamilies = @($cfg.osFamilies | Where-Object { $_.name -eq $OsFamily })
    if (-not $cfg.osFamilies -or $cfg.osFamilies.Count -eq 0) {
        throw "Requested OsFamily '$OsFamily' was not found among enabled config targets."
    }
}

Start-ServicingLog -LogsRoot $cfg.settings.logsRoot | Out-Null
$log = { param($m,$l) if (-not $l) { $l = 'INFO' }; Write-ServicingLog -Message $m -Level $l }
Write-ServicingLog -Level INFO -Message "DISM scratch directory: $ScratchDirectory"

if (-not [string]::IsNullOrWhiteSpace($SourceIso) -and -not [string]::IsNullOrWhiteSpace($SourceIsoPath)) {
    throw 'Specify either -SourceIso or -SourceIsoPath, not both.'
}

if (-not [string]::IsNullOrWhiteSpace($SourceIsoPath)) {
    if (-not (Test-Path -LiteralPath $SourceIsoPath -PathType Container)) {
        throw "SourceIsoPath directory not found: '$SourceIsoPath'."
    }

    $sourceDirectory = (Resolve-Path -LiteralPath $SourceIsoPath -ErrorAction Stop).Path
    $manifestPath = Join-Path $sourceDirectory 'manifest.txt'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "Source ISO manifest not found: '$manifestPath'."
    }

    $manifestValues = @{}
    foreach ($line in Get-Content -LiteralPath $manifestPath -ErrorAction Stop) {
        if ($line -match '^\s*([^=]+?)\s*=(.*)$') {
            $key = $matches[1].Trim()
            if ($manifestValues.ContainsKey($key)) {
                throw "Duplicate '$key' entry in source ISO manifest: '$manifestPath'."
            }
            $manifestValues[$key] = $matches[2].Trim()
        }
    }

    if (-not $manifestValues.ContainsKey('FileName') -or [string]::IsNullOrWhiteSpace($manifestValues.FileName)) {
        throw "Source ISO manifest is missing a non-empty FileName entry: '$manifestPath'."
    }
    if (-not $manifestValues.ContainsKey('SHA256') -or $manifestValues.SHA256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "Source ISO manifest must contain a SHA256 entry with exactly 64 hexadecimal characters: '$manifestPath'."
    }
    if ([IO.Path]::GetFileName($manifestValues.FileName) -ne $manifestValues.FileName -or $manifestValues.FileName -match '[/\\]') {
        throw "FileName in source ISO manifest must be a filename, not a path: '$($manifestValues.FileName)'."
    }

    $SourceIso = Join-Path $sourceDirectory $manifestValues.FileName
    if (-not (Test-Path -LiteralPath $SourceIso -PathType Leaf)) {
        throw "Source ISO listed in manifest was not found: '$SourceIso'."
    }

    $actualSourceHash = (Get-FileHash -LiteralPath $SourceIso -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($actualSourceHash -ne $manifestValues.SHA256) {
        throw "Source ISO SHA256 mismatch for '$SourceIso'. Expected $($manifestValues.SHA256); got $actualSourceHash."
    }
    Write-ServicingLog -Level SUCCESS -Message "Source ISO SHA256 verified from manifest: $SourceIso ($actualSourceHash)"
} elseif (-not [string]::IsNullOrWhiteSpace($SourceIso)) {
    if (-not (Test-Path -LiteralPath $SourceIso -PathType Leaf)) {
        throw "SourceIso not found: '$SourceIso'."
    }
    $SourceIso = (Resolve-Path -LiteralPath $SourceIso -ErrorAction Stop).Path
} elseif (-not $DryRun) {
    throw 'Specify either -SourceIso or -SourceIsoPath for a real run.'
}

# --- Fast-fail prerequisite checks (skipped in DryRun) ---
if (-not $DryRun) {
    Test-Prerequisite { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } "Must run as Administrator. Re-launch PowerShell elevated."
    if (-not (Find-Oscdimg) -or -not (Test-WinPeAddonInstalled)) {
        if ($AutoInstallAdk) {
            Write-ServicingLog -Level WARN -Message 'ADK/WinPE prerequisites missing. Auto-install requested; starting bootstrap.'
            Install-AdkPrerequisites -LogCallback $log
        }
    }
    Test-Prerequisite { Find-Oscdimg } "oscdimg.exe not found. Install Windows ADK Deployment Tools or run with -AutoInstallAdk."
    Test-Prerequisite { Test-WinPeAddonInstalled } "WinPE add-on not found. Install WinPE add-on or run with -AutoInstallAdk."
    $free = (Get-PSDrive (Split-Path $WorkingDirectory -Qualifier).TrimEnd(':')).Free
    Test-Prerequisite { $free -gt 30GB } "Need ~30 GB free; have $([math]::Round($free/1GB,1)) GB."
} else { Write-ServicingLog -Level WARN -Message "DRY RUN: no downloads, mounts, or ISO build." }

$preExtractedWork = $null
if (-not $DryRun -and -not $OsFamily) {
    # Auto-detect the target OS family by inspecting image names inside install.wim.
    $detectWork = Join-Path $WorkingDirectory 'Detected-Source'
    $preExtractedWork = Expand-SourceIso -IsoPath $SourceIso -WorkingDir $detectWork -ClearWorkingDir
    $detected = Resolve-OsFamilyFromInstallWim -InstallWimPath (Join-Path $preExtractedWork 'sources\install.wim') -Families $cfg.osFamilies
    $cfg.osFamilies = @($detected)
    Write-ServicingLog -Level INFO -Message "Auto-detected OS family from install.wim: $($detected.displayName)"
}

foreach ($fam in $cfg.osFamilies) {
    Write-ServicingLog -Level INFO -Message "=== $($fam.displayName) ==="
    try {
        $familyArtifactsRoot = Join-Path $cfg.settings.artifactsRoot $fam.name
        $familyMountRoot = Join-Path $cfg.settings.mountRoot $fam.name
        Write-ServicingLog -Level INFO -Message "Using family artifact root: $familyArtifactsRoot"
        Write-ServicingLog -Level INFO -Message "Using family mount root: $familyMountRoot"

        $month = Get-Date -Format 'yyyy-MM'
        $updateDir = Join-Path $familyArtifactsRoot "Updates\$month"
        $stagingRoot = Join-Path $updateDir 'Staging'
        $packages = @()

        # 1. Find + download SSU first (if catalog has a separate package), then LCU.
        #    Some images need a newer servicing stack before the cumulative update will apply.
        if ($DryRun) {
            $packages = @("$updateDir\SSU-KB000000.cab", "$updateDir\LCU-KB000000.cab")
            Write-ServicingLog -Message "[DryRun] would resolve+download and apply in order: $($packages -join ', ')"
        } else {
            $resolvedPackages = New-Object System.Collections.Generic.List[object]
            if ($fam.ssuSearch) {
                $ssu = Find-CatalogUpdate -Query $fam.ssuSearch -Architecture $fam.architecture |
                    Where-Object { $_.Title -match 'Servicing Stack Update|SSU' } |
                    Select-Object -First 1
                if ($ssu) {
                    Write-ServicingLog -Message "SSU: $($ssu.Title) $($ssu.KB) ($($ssu.PublishDate.ToString('yyyy-MM-dd')))"
                    $ssuUrl = Resolve-CatalogDownloadUrl -UpdateId $ssu.UpdateId -Kb $ssu.KB
                    Write-ServicingLog -Message "SSU URL: $ssuUrl"
                    $ssuFile = Save-CatalogUpdate -Url $ssuUrl -Destination "$updateDir\SSU-$($ssu.KB).cab" -Retries $cfg.settings.downloadRetries -DelaySeconds $cfg.settings.downloadRetryDelaySeconds
                    $resolvedPackages.Add($ssuFile)
                } else {
                    Write-ServicingLog -Level WARN -Message "No separate SSU package found for query: $($fam.ssuSearch). Continuing with LCU only."
                }
            }

            $lcu = Find-CatalogUpdate -Query $fam.lcuSearch -Architecture $fam.architecture |
                Where-Object { $_.Title -match 'Cumulative Update' -and $_.Title -notmatch 'Dynamic Update|Preview' } |
                Select-Object -First 1
            if (-not $lcu) { throw "No LCU found for query: $($fam.lcuSearch)" }
            Write-ServicingLog -Message "LCU: $($lcu.Title) $($lcu.KB) ($($lcu.PublishDate.ToString('yyyy-MM-dd')))"
            $lcuUrl = Resolve-CatalogDownloadUrl -UpdateId $lcu.UpdateId -Kb $lcu.KB
            $selectedKbDigits = ($lcu.KB -replace '[^0-9]', '')
            if ($lcuUrl -notmatch "kb$selectedKbDigits") {
                throw "Resolved URL '$lcuUrl' does not match selected KB $($lcu.KB)."
            }
            Write-ServicingLog -Message "LCU URL: $lcuUrl"
            $lcuFile = Save-CatalogUpdate -Url $lcuUrl -Destination "$updateDir\LCU-$($lcu.KB).msu" -Retries $cfg.settings.downloadRetries -DelaySeconds $cfg.settings.downloadRetryDelaySeconds
            $resolvedPackages.Add($lcuFile)
            $packages = @()
            foreach ($pkg in $resolvedPackages) {
                $packages += Expand-UpdatePackage -PackagePath $pkg.Path -StagingRoot $stagingRoot -LogCallback $log -DryRun:$DryRun
            }
            Write-ServicingLog -Message "Package apply order: $($packages -join ' -> ')"
        }

        # 2/3. Create one ISO per edition to reduce servicing complexity.
        $familyWork = if ($preExtractedWork) { $preExtractedWork } else { Join-Path $WorkingDirectory ("Extracted-{0}" -f $fam.name) }
        $sourceWork = if ($DryRun) {
            $familyWork
        } elseif ($preExtractedWork) {
            $familyWork
        } else {
            Expand-SourceIso -IsoPath $SourceIso -WorkingDir $familyWork -ClearWorkingDir
        }

        $sourceInstallWim = Join-Path $sourceWork 'sources\install.wim'
        $installImages = @(Get-WimIndexes -WimPath $sourceInstallWim -DryRun:$DryRun)
        $editionTargets = @(Resolve-EditionTargets -InstallImages $installImages -Family $fam -Edition $Edition)
        Write-ServicingLog -Message "install.wim editions selected for per-edition ISO output:" -Level INFO
        foreach ($image in $editionTargets) {
            Write-ServicingLog -Message ("  index {0}: {1}" -f $image.Index, $image.Name) -Level INFO
        }

        if ($Edition) {
            Write-ServicingLog -Message "Edition filter active: '$Edition'" -Level INFO
        }

        foreach ($editionImage in $editionTargets) {
            $editionSlug = ConvertTo-SlugText -Text $editionImage.Name
            $editionWork = Join-Path $WorkingDirectory ("Build-{0}-{1}" -f $fam.name, $editionSlug)
            $editionMountRoot = Join-Path $familyMountRoot $editionSlug
            $editionInstallWim = Join-Path $editionWork 'sources\install.wim'
            $editionBootWim = Join-Path $editionWork 'sources\boot.wim'

            if ($DryRun) {
                Write-ServicingLog -Message "[DryRun] would copy source tree to $editionWork" -Level INFO
                Write-ServicingLog -Message "[DryRun] would export install.wim index $($editionImage.Index) to single-index WIM" -Level INFO
            } else {
                Copy-DirectoryTree -SourcePath $sourceWork -DestinationPath $editionWork
                New-SingleIndexWim -SourceWimPath $sourceInstallWim -SourceIndex $editionImage.Index -DestinationWimPath $editionInstallWim -LogCallback $log | Out-Null
            }

            if ($fam.serviceInstallWim) {
                Update-WimImage -WimPath $editionInstallWim -Indexes @(1) -Packages $packages -MountRoot $editionMountRoot -PackageTimeoutMinutes $cfg.settings.packageTimeoutMinutes -LogCallback $log -DryRun:$DryRun
            }

            if ($fam.serviceBootWim) {
                $bootImages = @(Get-WimIndexes -WimPath $editionBootWim -DryRun:$DryRun)
                Write-ServicingLog -Message "boot.wim indexes selected for servicing ($($editionImage.Name)):" -Level INFO
                foreach ($image in $bootImages) {
                    Write-ServicingLog -Message ("  index {0}: {1}" -f $image.Index, $image.Name) -Level INFO
                }
                Update-WimImage -WimPath $editionBootWim -Indexes @($bootImages.Index) -Packages $packages -MountRoot $editionMountRoot -PackageTimeoutMinutes $cfg.settings.packageTimeoutMinutes -LogCallback $log -DryRun:$DryRun
            } else {
                Write-ServicingLog -Message "Skipping boot.wim servicing for $($editionImage.Name) (recommended for setup stability)." -Level INFO
            }

            # 4/5. Rebuild ISO + Packer artifact per edition.
            $iso = Join-Path $familyArtifactsRoot ("ISO\{0}-{1}-{2}.iso" -f $fam.isoNamePrefix, $editionSlug, (Get-Date -f yyyyMMdd))
            $isoRes = New-BootableIso -SourceFolder $editionWork -OutputIso $iso -DryRun:$DryRun
            Write-ServicingLog -Message "ISO cmd: $($isoRes.Command)"
            $packerPath = Join-Path $familyArtifactsRoot ("Packer\{0}-{1}.json" -f $fam.isoNamePrefix, $editionSlug)
            $pk = Write-PackerArtifact -IsoPath $iso -OsFamily ("{0} - {1}" -f $fam.displayName, $editionImage.Name) -OutputJson $packerPath -DryRun:$DryRun
            Add-ServicingSummary ("{0} [{1}]: ISO={2}, Packer={3}" -f $fam.displayName, $editionImage.Name, $iso, $pk)
        }
    } catch {
        Write-ServicingLog -Level ERROR -Message "$($fam.displayName) failed: $($_.Exception.Message)"
    }
}

Write-ServicingSummary
