param([string]$Path, [string]$DataRoot, [string]$BackendRoot, $Metadata, [DateTime]$ValidatedAtUtc, [int]$RetryCount, [int]$RetryDelayMs, [bool]$ParseEntries = $false)
$ErrorActionPreference = "Stop"
if (-not (Test-Path Function:\Read-TextFileCached)) {
    . (Join-Path $BackendRoot "lib/FileStore.ps1")
}
# This runspace receives only path/scalar metadata, never users, permissions,
# normalized entries, parent hashtables, cache frames, or dependency registries.
$script:sharedFolder = $DataRoot
$script:SharedDataReadRetryCount = $RetryCount
$script:SharedDataRetryDelayMs = $RetryDelayMs
$script:TextFileCache = @{}; $script:BinaryFileCache = @{}; $script:FileMetadataCache = @{}
$script:HeldResourceLocks = @{}
if ($null -ne $Metadata) {
    $script:FileMetadataCache[$Path] = [PSCustomObject]@{ Metadata = $Metadata; ValidatedAtUtc = $ValidatedAtUtc }
}
$failure = $null; $content = $null; $entries = $null
try {
    $content = Read-TextFileCached -Path $Path
    if ($ParseEntries) { $entries = @(ConvertFrom-StoredJsonArray -Content $content -Path $Path) }
}
catch { $failure = $_.Exception }
# Read-TextFileCached returns null for confirmed absence, not for an empty
# file. Do not return an older metadata observation for a deleted file.
$entry = if ($null -ne $content) { $script:FileMetadataCache[$Path] } else { $null }
return [PSCustomObject]@{
    path = $Path; content = $content; entries = $entries; failure = $failure
    metadata = if ($entry) { $entry.Metadata } else { $null }
    validatedAtUtc = if ($entry) { $entry.ValidatedAtUtc } else { [DateTime]::MinValue }
}
