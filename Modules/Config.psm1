# File: Config.psm1
<#
.SYNOPSIS
    Loads and validates the JSON configuration that defines OS targets.
.DESCRIPTION
    Reads config.json, validates required fields, resolves relative paths to absolute,
    and returns a strongly-shaped config object. Add new OS families by appending objects
    to "osFamilies" in config.json (no code change required).
#>

function Import-ServicingConfig {
    <#
    .SYNOPSIS
        Reads and validates the pipeline configuration file.
    .PARAMETER Path
        Path to config.json.
    .PARAMETER BaseDir
        Base directory used to resolve relative artifact/log paths. Defaults to config dir.
    .OUTPUTS
        PSCustomObject with .settings and .osFamilies (only enabled families returned).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$BaseDir
    )

    if (-not (Test-Path $Path)) {
        throw "Config file not found: $Path"
    }
    if (-not $BaseDir) { $BaseDir = Split-Path -Parent (Resolve-Path $Path) }

    try {
        $cfg = Get-Content -Path $Path -Raw | ConvertFrom-Json
    } catch {
        throw "Config is not valid JSON ($Path): $($_.Exception.Message)"
    }

    if (-not $cfg.osFamilies) { throw "Config missing 'osFamilies' array." }
    if (-not $cfg.settings)   { throw "Config missing 'settings' object." }

    # Resolve relative roots to absolute paths against BaseDir.
    foreach ($p in 'artifactsRoot', 'logsRoot', 'mountRoot') {
        if ($cfg.settings.$p) {
            $cfg.settings.$p = [System.IO.Path]::GetFullPath((Join-Path $BaseDir $cfg.settings.$p))
        }
    }

    $enabled = @($cfg.osFamilies | Where-Object { $_.enabled })
    foreach ($f in $enabled) {
        foreach ($req in 'name', 'displayName', 'architecture', 'lcuSearch', 'isoNamePrefix') {
            if (-not $f.$req) { throw "OS family '$($f.name)' missing required field '$req'." }
        }
    }
    $cfg.osFamilies = $enabled
    return $cfg
}

Export-ModuleMember -Function Import-ServicingConfig
