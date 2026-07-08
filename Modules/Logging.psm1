# File: Logging.psm1
<#
.SYNOPSIS
    Centralized logging for the Windows image servicing pipeline.
.DESCRIPTION
    Provides a per-run log file and consistent console output. Call Start-ServicingLog
    once at the top of a run, then Write-ServicingLog throughout. Use Get-ServicingSummary
    to collect items for the end-of-run console summary.
#>

$script:LogFile = $null
$script:Summary = [System.Collections.Generic.List[string]]::new()
$script:Warnings = [System.Collections.Generic.List[string]]::new()

function Start-ServicingLog {
    <#
    .SYNOPSIS
        Initializes a timestamped log file under the given logs directory.
    .PARAMETER LogsRoot
        Directory where the log file is created. Created if missing.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$LogsRoot)

    if (-not (Test-Path $LogsRoot)) {
        New-Item -ItemType Directory -Path $LogsRoot -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:LogFile = Join-Path $LogsRoot "Servicing-$stamp.log"
    $script:Summary.Clear()
    $script:Warnings.Clear()
    Write-ServicingLog -Level INFO -Message "Log started: $script:LogFile"
    return $script:LogFile
}

function Write-ServicingLog {
    <#
    .SYNOPSIS
        Writes a timestamped, leveled message to the log file and console.
    .PARAMETER Message
        Text to record.
    .PARAMETER Level
        INFO, WARN, ERROR, or SUCCESS.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts][$Level] $Message"
    if ($script:LogFile) { Add-Content -Path $script:LogFile -Value $line }
    switch ($Level) {
        'ERROR'   { Write-Host $line -ForegroundColor Red }
        'WARN'    { Write-Host $line -ForegroundColor Yellow; $script:Warnings.Add($Message) }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        default   { Write-Host $line }
    }
}

function Add-ServicingSummary {
    <#
    .SYNOPSIS
        Records a line to print in the final summary block.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)
    $script:Summary.Add($Text)
}

function Write-ServicingSummary {
    <#
    .SYNOPSIS
        Prints the collected summary and warnings to console and log.
    #>
    [CmdletBinding()] param()
    Write-Host "`n==================== RUN SUMMARY ====================" -ForegroundColor Cyan
    foreach ($s in $script:Summary) { Write-ServicingLog -Level SUCCESS -Message $s }
    if ($script:Warnings.Count -gt 0) {
        Write-Host "---- Warnings ----" -ForegroundColor Yellow
        foreach ($w in $script:Warnings) { Write-Host " - $w" -ForegroundColor Yellow }
    }
    Write-Host "=====================================================" -ForegroundColor Cyan
}

Export-ModuleMember -Function Start-ServicingLog, Write-ServicingLog, Add-ServicingSummary, Write-ServicingSummary
