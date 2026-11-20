# File: WimServicing.psm1
<#
.SYNOPSIS
    Mount, patch, and unmount install.wim and boot.wim using DISM.
.DESCRIPTION
    Wraps DISM operations with try/catch and guaranteed cleanup (discard mount on error).
    Each index mounts to a unique directory. Use -DryRun to log actions without touching DISM.
#>

$script:DismScratchDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scratch'

function Set-DismScratchDirectory {
    <#
    .SYNOPSIS
        Sets the scratch directory used by DISM executable calls and image cmdlets.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'DISM scratch directory must not be empty.'
    }
    $provider = $null
    $drive = $null
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') {
        throw "DISM scratch directory must be a filesystem path: '$Path'."
    }
    $script:DismScratchDir = $resolvedPath
    return $script:DismScratchDir
}

function Initialize-DismScratchDirectory {
    if (-not (Test-Path -LiteralPath $script:DismScratchDir -PathType Container)) {
        New-Item -ItemType Directory -Path $script:DismScratchDir -Force -ErrorAction Stop | Out-Null
    }
}

function Initialize-DismExe {
    param([scriptblock]$LogCallback)

    Initialize-DismScratchDirectory
    $script:DismExe = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\DISM\dism.exe"
    if (-not (Test-Path -LiteralPath $script:DismExe -PathType Leaf)) {
        $script:DismExe = "$env:windir\System32\dism.exe"
        & $LogCallback "  ADK DISM not found; falling back to '$script:DismExe'." 'WARN'
    }
    if (-not (Test-Path -LiteralPath $script:DismExe -PathType Leaf)) {
        throw "DISM executable not found: '$script:DismExe'."
    }
    & $LogCallback "  Using DISM: $script:DismExe (file version: $((Get-Item -LiteralPath $script:DismExe).VersionInfo.FileVersion))" 'INFO'
    & $LogCallback "  DISM scratch directory: $script:DismScratchDir" 'INFO'
}

function Get-WimIndexes {
    <#
    .SYNOPSIS
        Returns image index/name pairs for a WIM file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WimPath, [switch]$DryRun)
    if ($DryRun) {
        return @(
            [pscustomobject]@{ Index = 1; Name = 'Windows Server 2022 Standard' }
            [pscustomobject]@{ Index = 2; Name = 'Windows Server 2022 Standard (Desktop Experience)' }
        )
    }
    Initialize-DismScratchDirectory
    Get-WindowsImage -ImagePath $WimPath -ScratchDirectory $script:DismScratchDir | Select-Object @{n='Index';e={$_.ImageIndex}}, @{n='Name';e={$_.ImageName}}
}

function Invoke-DismAddPackage {
    <#
    .SYNOPSIS
        Applies one .msu/.cab package to a mounted image (DISM /Add-Package).
    .NOTES
        /Add-Package injects packages offline; SSU must precede LCU if applied separately.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [Parameter(Mandatory)][string]$PackagePath,
        [int]$TimeoutMinutes = 120,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )
    if ($DryRun) { return }
    Initialize-DismExe -LogCallback $LogCallback
    $argList = @(
        "/Image:$MountDir",
        '/Add-Package',
        "/PackagePath:$PackagePath",
        "/ScratchDir:`"$script:DismScratchDir`""
    )
    & $LogCallback "    DISM started for '$PackagePath' (timeout: ${TimeoutMinutes}m)" 'INFO'
    $p = Start-Process -FilePath $script:DismExe -ArgumentList $argList -NoNewWindow -PassThru
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextHeartbeatAtMinute = 5
    while (-not $p.HasExited) {
        Start-Sleep -Seconds 15
        if ($sw.Elapsed.TotalMinutes -ge $nextHeartbeatAtMinute) {
            & $LogCallback ("    DISM still running for '{0}' (elapsed: {1}m)" -f (Split-Path -Leaf $PackagePath), [math]::Floor($sw.Elapsed.TotalMinutes)) 'INFO'
            $nextHeartbeatAtMinute += 5
        }
        if ($sw.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            try { $p.Kill() } catch {}
            throw "dism.exe /Add-Package timed out after $TimeoutMinutes minutes for package '$PackagePath'."
        }
    }
    $null = $p.WaitForExit()
    $p.Refresh()
    $exitCode = $p.ExitCode
    if ($null -eq $exitCode) {
        & $LogCallback "    WARN: DISM returned a null exit code for '$PackagePath'; treating as success because the process exited and no timeout occurred." 'WARN'
        $exitCode = 0
    }
    if ($exitCode -ne 0) {
        throw "dism.exe /Add-Package failed with exit code $exitCode for package '$PackagePath'."
    }
    & $LogCallback ("    DISM completed for '{0}' in {1}m" -f (Split-Path -Leaf $PackagePath), [math]::Round($sw.Elapsed.TotalMinutes, 1)) 'INFO'
}

function Invoke-DismUnmountImage {
    <#
    .SYNOPSIS
        Commits or discards a mounted image using DISM /Unmount-Image with heartbeat logging.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [switch]$Discard,
        [int]$TimeoutMinutes = 180,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )

    $mode = if ($Discard) { 'Discard' } else { 'Commit' }
    if ($DryRun) {
        & $LogCallback "    [DryRun] would unmount '$MountDir' with mode: $mode" 'INFO'
        return
    }

    Initialize-DismExe -LogCallback $LogCallback
    $argList = @(
        '/Unmount-Image',
        "/MountDir:$MountDir",
        $(if ($Discard) { '/Discard' } else { '/Commit' }),
        "/ScratchDir:`"$script:DismScratchDir`""
    )

    & $LogCallback "    DISM unmount started for '$MountDir' (mode: $mode, timeout: ${TimeoutMinutes}m)" 'INFO'
    $p = Start-Process -FilePath $script:DismExe -ArgumentList $argList -NoNewWindow -PassThru
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextHeartbeatAtMinute = 5
    while (-not $p.HasExited) {
        Start-Sleep -Seconds 15
        if ($sw.Elapsed.TotalMinutes -ge $nextHeartbeatAtMinute) {
            & $LogCallback ("    DISM unmount still running for '{0}' (mode: {1}, elapsed: {2}m)" -f $MountDir, $mode, [math]::Floor($sw.Elapsed.TotalMinutes)) 'INFO'
            $nextHeartbeatAtMinute += 5
        }
        if ($sw.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            try { $p.Kill() } catch {}
            throw "dism.exe /Unmount-Image ($mode) timed out after $TimeoutMinutes minutes for mount '$MountDir'."
        }
    }

    $null = $p.WaitForExit()
    $p.Refresh()
    $exitCode = $p.ExitCode
    if ($null -eq $exitCode) {
        & $LogCallback "    WARN: DISM unmount returned a null exit code for '$MountDir' (mode: $mode); treating as success because the process exited and no timeout occurred." 'WARN'
        $exitCode = 0
    }
    if ($exitCode -ne 0) {
        throw "dism.exe /Unmount-Image ($mode) failed with exit code $exitCode for mount '$MountDir'."
    }
    & $LogCallback ("    DISM unmount completed for '{0}' (mode: {1}) in {2}m" -f $MountDir, $mode, [math]::Round($sw.Elapsed.TotalMinutes, 1)) 'INFO'
}

function Expand-UpdatePackage {
    <#
    .SYNOPSIS
        Expands an .msu into a staging folder and returns the inner .cab payload paths.
    .DESCRIPTION
        Some cumulative updates apply more reliably when DISM receives the extracted .cab
        payload instead of the .msu wrapper. If the input is already a .cab, it is returned as-is.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$StagingRoot,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )

    if ($PackagePath -notmatch '\.msu$') {
        return @($PackagePath)
    }

    $stageName = [System.IO.Path]::GetFileNameWithoutExtension($PackagePath)
    if ([string]::IsNullOrWhiteSpace($stageName)) {
        $stageName = Split-Path $PackagePath -Leaf
    }
    $stageDir = Join-Path $StagingRoot $stageName
    if ($DryRun) {
        & $LogCallback "  [DryRun] would expand MSU '$PackagePath' into '$stageDir'" 'INFO'
        return @((Join-Path $stageDir '*.cab'))
    }

    if (Test-Path $stageDir) {
        Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

    & $LogCallback "  Expanding MSU package '$PackagePath' to '$stageDir'" 'INFO'
    $expandProc = Start-Process -FilePath 'expand.exe' -ArgumentList @('-F:*', $PackagePath, $stageDir) -Wait -NoNewWindow -PassThru
    if ($expandProc.ExitCode -ne 0) {
        throw "Failed to expand MSU package '$PackagePath' (exit code $($expandProc.ExitCode))."
    }

    $cabs = @(Get-ChildItem -Path $stageDir -Filter '*.cab' -File -Recurse -ErrorAction Stop | Sort-Object FullName)
    if (-not $cabs -or $cabs.Count -eq 0) {
        & $LogCallback "  No CAB payloads were found after expanding '$PackagePath'. Falling back to MSU for DISM /Add-Package." 'WARN'
        return @($PackagePath)
    }

    $candidateCabs = @(
        $cabs |
            Where-Object { $_.Name -notmatch '^WSUSSCAN\.cab$' }
    )
    if (-not $candidateCabs -or $candidateCabs.Count -eq 0) {
        & $LogCallback "  Only non-installable CAB payloads were found after expanding '$PackagePath'. Falling back to MSU for DISM /Add-Package." 'WARN'
        return @($PackagePath)
    }

    $preferredPackageCabs = @(
        $candidateCabs |
            Where-Object {
                $_.Name -match '^SSU-.*\.cab$' -or
                $_.Name -match 'KB\d{6,7}.*\.cab$' -or
                $_.Name -match 'windows\d+\.\d+-kb\d{6,7}.*\.cab$'
            }
    )

    $selectedCabs = if ($preferredPackageCabs.Count -gt 0) { $preferredPackageCabs } else { $candidateCabs }
    if ($preferredPackageCabs.Count -eq 0) {
        & $LogCallback "  No strongly-identified SSU/KB CAB names were found. Using all non-WSUSSCAN CABs for package apply order." 'WARN'
    }

    $servicePackageCabs = @($selectedCabs | ForEach-Object { $_.FullName })

    $skippedCabs = @(
        $cabs |
            Where-Object { $_.FullName -notin $servicePackageCabs } |
            ForEach-Object { $_.Name }
    )
    if ($skippedCabs.Count -gt 0) {
        & $LogCallback "  Skipping non-package CAB payloads: $($skippedCabs -join ', ')" 'INFO'
    }

    return $servicePackageCabs
}

function Invoke-DismCleanupWim {
    <#
    .SYNOPSIS
        Runs DISM /Cleanup-Wim to recover abandoned mount metadata from prior interrupted runs.
    #>
    [CmdletBinding()]
    param([scriptblock]$LogCallback = { param($m,$l) Write-Host $m }, [switch]$DryRun)
    if ($DryRun) {
        & $LogCallback '  [DryRun] would run dism.exe /Cleanup-Wim' 'INFO'
        return
    }
    Initialize-DismExe -LogCallback $LogCallback
    $p = Start-Process -FilePath $script:DismExe -ArgumentList @('/Cleanup-Wim', "/ScratchDir:`"$script:DismScratchDir`"") -Wait -NoNewWindow -PassThru
    if ($p.ExitCode -ne 0) {
        & $LogCallback "  WARN: dism.exe /Cleanup-Wim returned exit code $($p.ExitCode). Continuing." 'WARN'
    }
}

function Reset-MountDirectory {
    <#
    .SYNOPSIS
        Ensures mount path is not mounted and is empty before Mount-WindowsImage.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountPath,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )
    if ($DryRun) { return }
    Initialize-DismScratchDirectory
    if (-not (Test-Path $MountPath)) {
        New-Item -ItemType Directory -Path $MountPath -Force | Out-Null
        return
    }

    $mountedAtPath = @()
    try {
        $mountedAtPath = @(Get-WindowsImage -Mounted -ScratchDirectory $script:DismScratchDir -ErrorAction Stop | Where-Object { $_.Path -ieq $MountPath })
    } catch {
        & $LogCallback "  WARN: Failed to query mounted images before reset of '$MountPath': $($_.Exception.Message)" 'WARN'
    }
    if ($mountedAtPath.Count -gt 0) {
        & $LogCallback "  WARN: Stale mounted image detected at '$MountPath'. Discarding previous mount." 'WARN'
        try {
            Dismount-WindowsImage -Path $MountPath -Discard -ScratchDirectory $script:DismScratchDir -ErrorAction Stop | Out-Null
        } catch {
            & $LogCallback "  WARN: Failed to dismount stale image at '$MountPath': $($_.Exception.Message)" 'WARN'
        }
    }

    try {
        Remove-Item -Path $MountPath -Recurse -Force -ErrorAction Stop
    } catch {
        & $LogCallback "  WARN: Failed to remove mount folder '$MountPath'. Trying to continue: $($_.Exception.Message)" 'WARN'
    }
    New-Item -ItemType Directory -Path $MountPath -Force | Out-Null
}

function New-SingleIndexWim {
    <#
    .SYNOPSIS
        Exports one source image index into a new single-index WIM.
    .DESCRIPTION
        Used to create per-edition install.wim files so each rebuilt ISO contains a
        single Windows edition and avoids multi-index servicing complexity.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceWimPath,
        [Parameter(Mandatory)][int]$SourceIndex,
        [Parameter(Mandatory)][string]$DestinationWimPath,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )

    & $LogCallback "Preparing single-index WIM from '$SourceWimPath' index $SourceIndex -> '$DestinationWimPath'" 'INFO'
    if ($DryRun) {
        return $DestinationWimPath
    }

    Initialize-DismScratchDirectory
    $destDir = Split-Path -Parent $DestinationWimPath
    if (-not (Test-Path $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    if (Test-Path $DestinationWimPath) {
        Remove-Item -Path $DestinationWimPath -Force
    }

    Export-WindowsImage `
        -SourceImagePath $SourceWimPath `
        -SourceIndex $SourceIndex `
        -DestinationImagePath $DestinationWimPath `
        -ScratchDirectory $script:DismScratchDir `
        -CheckIntegrity `
        -CompressionType Max `
        -ErrorAction Stop | Out-Null

    return $DestinationWimPath
}

function Update-WimImage {
    <#
    .SYNOPSIS
        Mounts each requested index, applies packages (SSU then LCU), commits and unmounts.
    .PARAMETER WimPath
        Path to install.wim or boot.wim.
    .PARAMETER Indexes
        Index numbers to service.
    .PARAMETER Packages
        Ordered list of package file paths to apply (SSU first, then LCU).
    .PARAMETER MountRoot
        Root for per-index mount dirs.
    .PARAMETER LogCallback
        Scriptblock taking (message, level) for logging.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WimPath,
        [Parameter(Mandatory)][int[]]$Indexes,
        [Parameter(Mandatory)][string[]]$Packages,
        [Parameter(Mandatory)][string]$MountRoot,
        [int]$PackageTimeoutMinutes = 120,
        [int]$UnmountTimeoutMinutes = 180,
        [scriptblock]$LogCallback = { param($m,$l) Write-Host $m },
        [switch]$DryRun
    )

    Invoke-DismCleanupWim -LogCallback $LogCallback -DryRun:$DryRun
    foreach ($idx in $Indexes) {
        $mount = Join-Path $MountRoot ("{0}_{1}" -f (Split-Path -Leaf $WimPath), $idx)
        & $LogCallback "Servicing $WimPath index $idx -> $mount" 'INFO'
        if ($DryRun) {
            foreach ($p in $Packages) { & $LogCallback "  [DryRun] would apply $p" 'INFO' }
            continue
        }
        Reset-MountDirectory -MountPath $mount -LogCallback $LogCallback
        try {
            Mount-WindowsImage -ImagePath $WimPath -Index $idx -Path $mount -ScratchDirectory $script:DismScratchDir -ErrorAction Stop | Out-Null
            foreach ($p in $Packages) {
                & $LogCallback "  Applying $p" 'INFO'
                Invoke-DismAddPackage -MountDir $mount -PackagePath $p -TimeoutMinutes $PackageTimeoutMinutes -LogCallback $LogCallback
            }
            Invoke-DismUnmountImage -MountDir $mount -TimeoutMinutes $UnmountTimeoutMinutes -LogCallback $LogCallback
            & $LogCallback "  Committed index $idx" 'SUCCESS'
        } catch {
            & $LogCallback "  ERROR servicing index ${idx} : $($_.Exception.Message). Discarding mount." 'ERROR'
            try { Invoke-DismUnmountImage -MountDir $mount -Discard -TimeoutMinutes $UnmountTimeoutMinutes -LogCallback $LogCallback } catch {}
            throw
        }
    }
}

Export-ModuleMember -Function Set-DismScratchDirectory, Get-WimIndexes, Invoke-DismAddPackage, Expand-UpdatePackage, Update-WimImage, New-SingleIndexWim
