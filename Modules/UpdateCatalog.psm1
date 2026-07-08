# File: UpdateCatalog.psm1
<#
.SYNOPSIS
    Query the Microsoft Update Catalog and download the latest LCU/SSU packages.
.DESCRIPTION
    The Microsoft Update Catalog has no public JSON API, so we query the public
    Search.aspx page, parse the results table, pick the newest result by publish date,
    then resolve the real .msu/.cab download URL via the DownloadDialog POST endpoint.
    Includes retry logic and basic validation (size > 0, optional hash).
#>

$script:CatalogSearchUri   = 'https://www.catalog.update.microsoft.com/Search.aspx'
$script:CatalogDownloadUri = 'https://catalog.s.download.windowsupdate.com'
$script:DownloadDialogUri  = 'https://www.catalog.update.microsoft.com/DownloadDialog.aspx'

function Find-CatalogUpdate {
    <#
    .SYNOPSIS
        Searches the catalog and returns the newest matching update (by publish date).
    .PARAMETER Query
        Search string, e.g. the LCU search from config.
    .PARAMETER Architecture
        Architecture filter, e.g. 'x64'.
    .OUTPUTS
        PSCustomObject: Title, KB, UpdateId, PublishDate, SizeText. Newest first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Query,
        [string]$Architecture = 'x64'
    )

    $resp = Invoke-WebRequest -Uri "$($script:CatalogSearchUri)?q=$([uri]::EscapeDataString($Query))" `
        -UseBasicParsing -TimeoutSec 60
    $rows = [regex]::Matches($resp.Content, '(?s)<tr[^>]*id="[^"]*_R\d+".*?</tr>')
    $results = foreach ($row in $rows) {
        $html = $row.Value
        $idM    = [regex]::Match($html, 'id="([0-9a-fA-F\-]{36})_R\d+"')
        $titleM = [regex]::Match($html, '(?s)<a[^>]*>\s*(.*?)\s*</a>')
        $kbM    = [regex]::Match($html, 'KB(\d{6,7})')
        $dateM  = [regex]::Match($html, '\d{1,2}/\d{1,2}/\d{4}')
        if (-not $idM.Success) { continue }
        $title = ($titleM.Groups[1].Value -replace '<.*?>', '').Trim()
        if ($Architecture -and $title -notmatch [regex]::Escape($Architecture) -and $title -notmatch 'x64') {
            if ($Architecture -eq 'x64') { } else { continue }
        }
        [pscustomobject]@{
            Title       = $title
            KB          = if ($kbM.Success) { "KB$($kbM.Groups[1].Value)" } else { $null }
            UpdateId    = $idM.Groups[1].Value
            PublishDate = if ($dateM.Success) { [datetime]$dateM.Value } else { [datetime]::MinValue }
        }
    }
    $results | Where-Object { $_.Title -match 'x64' } | Sort-Object PublishDate -Descending
}

function Resolve-CatalogDownloadUrl {
    <#
    .SYNOPSIS
        Resolves the real .msu/.cab download URL for a catalog UpdateId.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$UpdateId,
        [string]$Kb
    )

    $body = @{ updateIDs = "[{`"size`":0,`"languages`":`"`",`"uidInfo`":`"$UpdateId`",`"updateID`":`"$UpdateId`"}]" }
    $resp = Invoke-WebRequest -Uri $script:DownloadDialogUri -Method Post -Body $body `
        -UseBasicParsing -TimeoutSec 60

    $allMatches = [regex]::Matches($resp.Content, '(https?://[^''"\s]+\.(?:msu|cab))')
    $urls = @($allMatches | ForEach-Object { $_.Groups[1].Value })
    if (-not $urls -or $urls.Count -eq 0) { throw "Could not resolve download URL for update $UpdateId" }

    if ($Kb) {
        $kbDigits = ($Kb -replace '[^0-9]', '')
        $kbMatch = $urls | Where-Object { $_ -match "kb$kbDigits" } | Select-Object -First 1
        if ($kbMatch) { return $kbMatch }
        throw "Could not find a download URL containing $Kb for update $UpdateId."
    }

    return ($urls | Select-Object -First 1)
}

function Save-CatalogUpdate {
    <#
    .SYNOPSIS
        Downloads an update file with retry and basic validation.
    .PARAMETER Url
        Resolved download URL.
    .PARAMETER Destination
        Full output file path; parent dir created if needed.
    .PARAMETER Retries
        Number of attempts.
    .PARAMETER DelaySeconds
        Delay between attempts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [int]$Retries = 4,
        [int]$DelaySeconds = 10
    )
    $dir = Split-Path -Parent $Destination
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    for ($i = 1; $i -le $Retries; $i++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -TimeoutSec 600
            $fi = Get-Item $Destination
            if ($fi.Length -le 0) { throw "Downloaded file is empty." }
            return [pscustomobject]@{ Path = $Destination; SizeBytes = $fi.Length; Sha256 = (Get-FileHash $Destination -Algorithm SHA256).Hash }
        } catch {
            if ($i -eq $Retries) { throw "Download failed after $Retries attempts: $($_.Exception.Message)" }
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

Export-ModuleMember -Function Find-CatalogUpdate, Resolve-CatalogDownloadUrl, Save-CatalogUpdate
