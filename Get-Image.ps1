<#
.SYNOPSIS
Downloads a file from a URL and verifies its SHA256 hash.

.DESCRIPTION
Downloads the file identified by Uri into TargetDirectory. The filename is
derived from the final URL segment, excluding any query string. If a file with
that name already has the supplied SHA256 hash, the download is skipped.
Otherwise, the file is downloaded to a temporary path and replaces the target
only after its hash is verified. The computed hash is written to an adjacent
.sha256 file, and the latest download date, filename, and hash are recorded in
TargetDirectory\manifest.txt. Before that manifest is updated, its previous
contents are saved in a timestamped manifest-history file in the same directory.

.PARAMETER Uri
The URL of the file to download.

.PARAMETER TargetDirectory
The existing directory where the downloaded file, hash file, and manifest files
are saved.

.PARAMETER Sha256Hash
The expected SHA256 hash of the downloaded file.

.EXAMPLE
.\Get-Image.ps1 -Uri 'https://example.com/image.iso' `
    -TargetDirectory 'C:\Images' `
    -Sha256Hash '0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF'

Downloads image.iso to C:\Images, verifies its hash, and writes image.iso.sha256.
#>
param (
    [Parameter(Mandatory=$true)]
    [string]$Uri,
    [Parameter(Mandatory=$true)]
    [string]$TargetDirectory,
    [Parameter(Mandatory=$true)]
    [string]$Sha256Hash
)

# Extract the filename from the final URL segment, excluding any query string.
$FileName = ($Uri -split '/')[ -1] -split '\?' | Select-Object -First 1
$DownloadedFile = Join-Path -Path $TargetDirectory -ChildPath $FileName

if (-not (Test-Path -LiteralPath $TargetDirectory -PathType Container)) {
    throw "Target directory does not exist: $TargetDirectory"
}

if ($Sha256Hash -notmatch '^[A-Fa-f0-9]{64}$') {
    throw 'Sha256Hash must contain exactly 64 hexadecimal characters.'
}

$ManifestPath = Join-Path -Path $TargetDirectory -ChildPath 'manifest.txt'

if (Test-Path -LiteralPath $DownloadedFile -PathType Leaf) {
    $ExistingHash = (Get-FileHash -LiteralPath $DownloadedFile -Algorithm SHA256).Hash
    if ($ExistingHash -eq $Sha256Hash) {
        Write-Host "No download needed; '$FileName' already exists and its SHA256 hash matches." -ForegroundColor Green
        Write-Host "SHA256: $ExistingHash"
        return
    }
}

$TemporaryDownloadPath = Join-Path -Path $TargetDirectory -ChildPath "$FileName.$([Guid]::NewGuid().ToString('N')).download"
try {
    Invoke-WebRequest -Uri $Uri -OutFile $TemporaryDownloadPath -ErrorAction Stop
    $DownloadedAtUtc = [DateTime]::UtcNow.ToString('o')
    $ComputedHash = Get-FileHash -LiteralPath $TemporaryDownloadPath -Algorithm SHA256
    if ($ComputedHash.Hash -ne $Sha256Hash) {
        throw "SHA256 hash mismatch for downloaded file '$FileName'. The existing file was not replaced."
    }

    Move-Item -LiteralPath $TemporaryDownloadPath -Destination $DownloadedFile -Force -ErrorAction Stop

    $HashFile = Join-Path -Path $TargetDirectory -ChildPath "$FileName.sha256"
    $ComputedHash.Hash | Out-File -FilePath $HashFile -Encoding ASCII

    $ManifestContent = @(
        "DownloadedAtUtc=$DownloadedAtUtc"
        "FileName=$FileName"
        "SHA256=$($ComputedHash.Hash)"
    )

    if (Test-Path -LiteralPath $ManifestPath -PathType Leaf) {
        $HistoryName = "manifest-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmssfff')).txt"
        $HistoryPath = Join-Path -Path $TargetDirectory -ChildPath $HistoryName
        Copy-Item -LiteralPath $ManifestPath -Destination $HistoryPath -ErrorAction Stop
    }

    $TemporaryManifestPath = Join-Path -Path $TargetDirectory -ChildPath "manifest-$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $ManifestContent | Set-Content -LiteralPath $TemporaryManifestPath -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $TemporaryManifestPath -Destination $ManifestPath -Force -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $TemporaryManifestPath -PathType Leaf) {
            Remove-Item -LiteralPath $TemporaryManifestPath -Force -ErrorAction Stop
        }
    }
}
finally {
    if (Test-Path -LiteralPath $TemporaryDownloadPath -PathType Leaf) {
        Remove-Item -LiteralPath $TemporaryDownloadPath -Force -ErrorAction Stop
    }
}

Write-Host 'Download completed and SHA256 hash verified successfully.' -ForegroundColor Green
Write-Host "File: $DownloadedFile"
Write-Host "SHA256: $($ComputedHash.Hash)"

