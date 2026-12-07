$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "../../app/backend/lib/FileStore.ps1")

function Assert-Read([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

# Keep metadata reachable while opening the file fails. Materialize it only
# after the chosen retry, without sleeping or depending on OS lock behavior.
function Start-SharedDataRetryDelay {
    param($Attempt)
    $script:delays += $Attempt
    if ($script:delays.Count -eq $script:failures) { [IO.File]::WriteAllBytes($path, $sourceBytes) }
}
function Get-FileMetadataSnapshot {
    param($Path)
    $script:metadataProbes++
    return [PSCustomObject]@{ LastWriteTicks = 1; Length = $sourceBytes.Length }
}
function Reset-RetryTest {
    param([int]$Failures)
    [IO.File]::Delete($path)
    Clear-CachedFileContent -Path $path
    $script:failures = $Failures
    $script:metadataProbes = 0
    $script:delays = @()
}

$script:SharedDataReadRetryCount = 6
$path = [IO.Path]::GetTempFileName()
$sourceText = "SAPHIR read retry fixture"
$sourceBytes = [Text.Encoding]::UTF8.GetBytes($sourceText)

try {
    foreach ($reader in @("Read-TextFileCached", "Read-FileBytesCached")) {
        Reset-RetryTest -Failures 100
        $errorStatus = 0
        try { & $reader -Path $path | Out-Null }
        catch { $errorStatus = $_.Exception.Data["SaphirHttpStatusCode"] }
        Assert-Read ($errorStatus -eq 503) "$reader hid or changed the terminal I/O error."
        Assert-Read (($delays -join ",") -eq "1,2,3,4,5") "$reader exceeded one retry budget."
        Assert-Read ($metadataProbes -eq 6) "$reader failed to revalidate metadata between each attempt."
        Assert-Read (-not ($script:TextFileCache.ContainsKey($path) -or $script:BinaryFileCache.ContainsKey($path))) "$reader published data from a failed read."

        Reset-RetryTest -Failures 2
        $content = & $reader -Path $path
        Assert-Read ($metadataProbes -eq 3 -and ($delays -join ",") -eq "1,2") "$reader did not recover promptly from transient I/O errors."
        if ($reader -eq "Read-TextFileCached") {
            Assert-Read ($content -ceq $sourceText) "$reader did not return the source text."
        } else {
            Assert-Read (([Convert]::ToBase64String([byte[]]$content)) -ceq ([Convert]::ToBase64String($sourceBytes))) "$reader did not return the source bytes."
        }
        # With an unchanged metadata stamp, a warm read must still work even
        # if hitting the file system again would fail.
        [IO.File]::Delete($path)
        $warm = & $reader -Path $path
        Assert-Read (($delays -join ",") -eq "1,2") "$reader retried physical I/O after a successful cache fill."
        Assert-Read (($warm -join ",") -ceq ($content -join ",")) "$reader failed to return its cached value."
    }

    Reset-RetryTest -Failures 5
    Assert-Read ((Read-TextFileWithRetry -Path $path) -ceq $sourceText) "Direct text reads lost their independent retry budget."
    Assert-Read (($delays -join ",") -eq "1,2,3,4,5" -and $metadataProbes -eq 0) "Direct text reads no longer use the configured read budget."
}
finally {
    [IO.File]::Delete($path)
}
Write-Host "File read retry tests passed: bounded I/O, metadata revalidation, transient recovery, cache publication and direct reads."
