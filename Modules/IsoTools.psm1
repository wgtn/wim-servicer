# File: IsoTools.psm1
<#
.SYNOPSIS
    ISO extraction, oscdimg rebuild, hashing, and Packer artifact emission.
.DESCRIPTION
    Wraps the Windows ADK oscdimg.exe to rebuild a bootable BIOS+UEFI ISO, computes a
    SHA256 checksum, and writes a Packer-friendly JSON artifact.
#>

function Find-Oscdimg {
    <#
    .SYNOPSIS
        Locates oscdimg.exe (PATH or default ADK locations). Returns $null if missing.
    #>
    [CmdletBinding()] param()
    $cmd = Get-Command oscdimg.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe",
        "${env:ProgramFiles}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe"
    )
    $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}

function Test-WinPeAddonInstalled {
    <#
    .SYNOPSIS
        Checks whether the WinPE add-on appears to be installed.
    #>
    [CmdletBinding()] param()
    $candidates = @(
        "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment",
        "${env:ProgramFiles}\Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment"
    )
    foreach ($path in $candidates) {
        if (Test-Path $path) { return $true }
    }
    return $false
}

function Install-AdkPrerequisites {
    <#
    .SYNOPSIS
        Installs Windows ADK Deployment Tools and WinPE add-on silently.
    .DESCRIPTION
        Downloads setup binaries from Microsoft fwlinks, installs required features,
        and appends Oscdimg to machine/process PATH if missing.
    .PARAMETER AdkUrl
        Download URL for ADK setup.
    .PARAMETER WinPeUrl
        Download URL for WinPE add-on setup.
    .PARAMETER Force
        Re-runs installers even if prerequisites seem present.
    .PARAMETER LogCallback
        Optional scriptblock (message, level) for logging.
    #>
    [CmdletBinding()]
    param(
        [string]$AdkUrl = 'https://go.microsoft.com/fwlink/?linkid=2289980',
        [string]$WinPeUrl = 'https://go.microsoft.com/fwlink/?linkid=2289981',
        [switch]$Force,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m }
    )

    $oscdimg = Find-Oscdimg
    $winpeInstalled = Test-WinPeAddonInstalled
    if (-not $Force -and $oscdimg -and $winpeInstalled) {
        & $LogCallback 'ADK Deployment Tools and WinPE add-on already present.' 'INFO'
        return
    }

    $adkExe = Join-Path $env:TEMP 'adksetup.exe'
    $winpeExe = Join-Path $env:TEMP 'winpesetup.exe'

    & $LogCallback "Downloading Windows ADK from $AdkUrl" 'INFO'
    Invoke-WebRequest -Uri $AdkUrl -OutFile $adkExe -UseBasicParsing -TimeoutSec 600

    & $LogCallback "Downloading WinPE Add-on from $WinPeUrl" 'INFO'
    Invoke-WebRequest -Uri $WinPeUrl -OutFile $winpeExe -UseBasicParsing -TimeoutSec 600

    & $LogCallback 'Installing ADK Deployment Tools (quiet)...' 'INFO'
    $adkProc = Start-Process -FilePath $adkExe -ArgumentList '/quiet /norestart /features OptionId.DeploymentTools' -Wait -PassThru
    if ($adkProc.ExitCode -ne 0) {
        throw "ADK installation failed with exit code $($adkProc.ExitCode)."
    }

    & $LogCallback 'Installing WinPE Add-on (quiet)...' 'INFO'
    $winpeProc = Start-Process -FilePath $winpeExe -ArgumentList '/quiet /norestart /features OptionId.WindowsPreinstallationEnvironment' -Wait -PassThru
    if ($winpeProc.ExitCode -ne 0) {
        throw "WinPE add-on installation failed with exit code $($winpeProc.ExitCode)."
    }

    $oscdimgDir = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg"
    if (-not (Test-Path $oscdimgDir)) {
        $oscdimgDir = "${env:ProgramFiles}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg"
    }
    if (-not (Test-Path $oscdimgDir)) {
        throw 'ADK installed but Oscdimg directory was not found. Check ADK installation state.'
    }

    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($machinePath -notlike "*$oscdimgDir*") {
        & $LogCallback "Adding Oscdimg to machine PATH: $oscdimgDir" 'INFO'
        [Environment]::SetEnvironmentVariable('Path', "$machinePath;$oscdimgDir", 'Machine')
    }

    if ($env:Path -notlike "*$oscdimgDir*") {
        $env:Path = "$env:Path;$oscdimgDir"
    }

    & $LogCallback 'Windows ADK + WinPE installation completed.' 'SUCCESS'
}

function Expand-SourceIso {
    <#
    .SYNOPSIS
        Mounts an ISO and copies its contents to a writable working folder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$IsoPath,
        [Parameter(Mandatory)][string]$WorkingDir,
        [switch]$ClearWorkingDir,
        [switch]$DryRun
    )
    if ($DryRun) { return $WorkingDir }
    if (-not (Test-Path $WorkingDir)) {
        New-Item -ItemType Directory -Path $WorkingDir -Force | Out-Null
    } elseif ($ClearWorkingDir) {
        Get-ChildItem -Path $WorkingDir -Force | Remove-Item -Recurse -Force
    }
    $mount = Mount-DiskImage -ImagePath $IsoPath -PassThru
    try {
        $drive = ($mount | Get-Volume).DriveLetter
        Copy-Item -Path "$($drive):\*" -Destination $WorkingDir -Recurse -Force
        # Files copied from ISO frequently carry ReadOnly; clear it so DISM can commit.
        Get-ChildItem -Path $WorkingDir -Recurse -Force | ForEach-Object {
            if ($_.Attributes -band [System.IO.FileAttributes]::ReadOnly) {
                $_.Attributes = ($_.Attributes -bxor [System.IO.FileAttributes]::ReadOnly)
            }
        }
    } finally {
        Dismount-DiskImage -ImagePath $IsoPath | Out-Null
    }
    return $WorkingDir
}

function New-BootableIso {
    <#
    .SYNOPSIS
        Rebuilds a bootable ISO from a source folder using oscdimg (BIOS + UEFI).
    .NOTES
        -m no size limit; -o dedup; -u2 UDF; -bootdata sets BIOS+UEFI boot images.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceFolder, [Parameter(Mandatory)][string]$OutputIso, [switch]$DryRun)
    $etfs = Join-Path $SourceFolder 'boot\etfsboot.com'
    $efi  = Join-Path $SourceFolder 'efi\microsoft\boot\efisys.bin'
    $oscArguments = "-m -o -u2 -udfver102 -bootdata:2#p0,e,b$etfs#pEF,e,b$efi `"$SourceFolder`" `"$OutputIso`""
    if ($DryRun) { return [pscustomobject]@{ Command = "oscdimg $oscArguments"; Output = $OutputIso } }

    $oscdimg = Find-Oscdimg
    if (-not $oscdimg) { throw "oscdimg.exe not found. Install Windows ADK Deployment Tools." }
    $dir = Split-Path -Parent $OutputIso
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $p = Start-Process -FilePath $oscdimg -ArgumentList $oscArguments -Wait -NoNewWindow -PassThru
    if ($p.ExitCode -ne 0) { throw "oscdimg failed with exit code $($p.ExitCode)" }
    [pscustomobject]@{ Command = "$oscdimg $oscArguments"; Output = $OutputIso; SizeBytes = (Get-Item $OutputIso).Length }
}

function Write-PackerArtifact {
    <#
    .SYNOPSIS
        Emits a Packer-consumable JSON with iso_url and sha256 checksum.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$IsoPath,
        [Parameter(Mandatory)][string]$OsFamily,
        [Parameter(Mandatory)][string]$OutputJson,
        [switch]$DryRun
    )
    $hash = if ($DryRun -or -not (Test-Path $IsoPath)) { '0' * 64 } else { (Get-FileHash $IsoPath -Algorithm SHA256).Hash }
    $obj = [ordered]@{
        os_family    = $OsFamily
        iso_url      = $IsoPath
        iso_checksum = "sha256:$hash"
        build_date   = (Get-Date -Format 'yyyy-MM-dd')
    }
    $dir = Split-Path -Parent $OutputJson
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $obj | ConvertTo-Json | Set-Content -Path $OutputJson
    return $OutputJson
}

Export-ModuleMember -Function Find-Oscdimg, Test-WinPeAddonInstalled, Install-AdkPrerequisites, Expand-SourceIso, New-BootableIso, Write-PackerArtifact
