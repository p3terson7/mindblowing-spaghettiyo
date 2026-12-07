$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$repoRoot = (Resolve-Path (Join-Path -Path $PSScriptRoot -ChildPath "../..")).Path
$publisherPath = Join-Path -Path $repoRoot -ChildPath "scripts/package-app.ps1"
$publisherSource = [System.IO.File]::ReadAllText($publisherPath)

function Assert-True {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param(
        $Expected,
        $Actual,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if ([string]$Expected -ne [string]$Actual) {
        throw "Assertion failed: $Message. Expected '$Expected', got '$Actual'."
    }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [Parameter(Mandatory = $true)][string]$MessagePattern,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $caughtMessage = ""
    try {
        & $Action
    }
    catch {
        $caughtMessage = [string]$_.Exception.Message
    }

    if ([string]::IsNullOrWhiteSpace($caughtMessage) -or $caughtMessage -notmatch $MessagePattern) {
        throw "Assertion failed: $Message. Actual error: '$caughtMessage'."
    }
}

function Assert-Utf8Bom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    Assert-True -Condition ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) -Message $Message
}

function Get-TestDataFingerprint {
    param([Parameter(Mandatory = $true)][string]$Path)

    return (@(Get-ChildItem -LiteralPath $Path -Recurse -File | Sort-Object FullName | ForEach-Object {
        "{0}={1}" -f $_.FullName.Substring($Path.Length), (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }) -join "|")
}

$testRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("saphir-package-{0}" -f [Guid]::NewGuid().ToString("N"))
$dataFolder = Join-Path -Path $testRoot -ChildPath "shared data"
$outputRoot = Join-Path -Path $testRoot -ChildPath "output"
$expandedRelease = Join-Path -Path $testRoot -ChildPath "expanded"
$distributionRoot = Join-Path -Path $outputRoot -ChildPath "SAPHIR-Distribution"
$retiredFiles = @('Benchmark SAPHIR.bat', 'tools/Benchmark SAPHIR.bat', 'scripts/start-performance-capture.ps1',
    'scripts/analyze-performance-trace.ps1', 'scripts/benchmark-live-app.ps1',
    'deployment/legacy-bootstrap/test-archive/Benchmark SAPHIR.bat')

function Add-RetiredBenchmarkFixture {
    foreach ($relativePath in $retiredFiles) {
        $fixturePath = Join-Path $distributionRoot $relativePath
        New-Item -ItemType Directory -Path (Split-Path -Parent $fixturePath) -Force | Out-Null
        [IO.File]::WriteAllText($fixturePath, "previously deployed: $relativePath")
    }
}

try {
    Assert-True -Condition ($publisherSource.IndexOf('[string]$drive.DisplayRoot', [System.StringComparison]::Ordinal) -ge 0) -Message "publisher must inspect the UNC DisplayRoot of mapped PowerShell drives"
    Assert-True -Condition ($publisherSource.IndexOf('Win32_LogicalDisk', [System.StringComparison]::Ordinal) -ge 0) -Message "publisher must fall back to the Windows mapped-drive provider"
    Assert-True -Condition ($publisherSource.IndexOf('[System.IO.DriveType]::Network', [System.StringComparison]::Ordinal) -ge 0) -Message "publisher must accept a drive letter that Windows confirms is a network drive"

    New-Item -ItemType Directory -Path $dataFolder -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $dataFolder "users.json"), '[{"hrmis":"000123456","gc179Profile":{"group":"AS","subGroup":"03","level":"1"}}]')
    [System.IO.File]::WriteAllText((Join-Path $dataFolder "000123456_data.json"), '[{"entryId":"preserve-existing-entry","status":"approved"}]')
    $dataFingerprintBefore = Get-TestDataFingerprint -Path $dataFolder
    Add-RetiredBenchmarkFixture
    $result = & $publisherPath -OutputRoot $outputRoot -DataFolderPath $dataFolder -ReleaseId "package-test-a" -AllowLocalDataPath
    $manifestPath = Join-Path -Path $distributionRoot -ChildPath "deployment/current.json"
    $outerArchive = [IO.Compression.ZipFile]::OpenRead((Join-Path $outputRoot 'SAPHIR-Distribution-package-test-a.zip'))
    try {
        $outerNames = @($outerArchive.Entries | ForEach-Object { $_.FullName })
        foreach ($required in @('Install SAPHIR Shortcut.vbs', 'launcher-version.txt', 'scripts/backfill-compensation.ps1', 'scripts/import-saphir-employees.ps1', 'tools/IMPORT-EMPLOYES.md', 'deployment/launcher/Install SAPHIR Shortcut.vbs')) {
            Assert-True -Condition ($outerNames -contains $required) -Message "outer ZIP must include $required, even when hidden on Windows"
        }
        foreach ($obsolete in $retiredFiles) {
            Assert-True -Condition ($outerNames -notcontains $obsolete) -Message "outer ZIP still includes retired tool $obsolete"
        }
        Assert-True -Condition (-not ($outerNames -contains 'Launch SAPHIR.vbs')) -Message 'outer ZIP must omit duplicate root launcher'
    } finally { $outerArchive.Dispose() }

    Assert-Equal -Expected $distributionRoot -Actual $result.DistributionFolder -Message "publisher must return the stable distribution folder"
    foreach ($adminFile in @("scripts/import-saphir-employees.ps1", "tools/IMPORT-EMPLOYES.md", "scripts/backfill-compensation.ps1")) {
        Assert-True -Condition (Test-Path -LiteralPath (Join-Path $distributionRoot $adminFile) -PathType Leaf) -Message "deployment must expose $adminFile"
    }
    $retiredRoot = @(Get-ChildItem -LiteralPath (Join-Path $outputRoot 'SAPHIR-Retired-Tools') -Directory)
    Assert-Equal 1 $retiredRoot.Count "previously published benchmark tools must be archived together outside the distribution"
    foreach ($obsolete in $retiredFiles) {
        Assert-True -Condition (-not [IO.File]::Exists((Join-Path $distributionRoot $obsolete))) -Message "redeployment still exposes $obsolete"
        Assert-Equal "previously deployed: $obsolete" ([IO.File]::ReadAllText((Join-Path $retiredRoot[0].FullName $obsolete))) "retired tool must be recoverable"
    }
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path $distributionRoot "Launch SAPHIR.vbs"))) -Message "duplicate launcher must not appear at the distribution root"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $distributionRoot "deployment/launcher/SAPHIR Launcher.vbs") -PathType Leaf) -Message "distribution must contain the internal graphical launcher"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $distributionRoot "deployment/launcher/SAPHIR Launcher Host.vbs") -PathType Leaf) -Message "distribution must contain the internal self-updating host"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "launcher-version.txt") -PathType Leaf) -Message "distribution must contain the launcher version marker"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "Install SAPHIR Shortcut.vbs") -PathType Leaf) -Message "distribution must contain the desktop-shortcut installer"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "Installer SAPHIR sur le Bureau.vbs") -PathType Leaf) -Message "distribution must expose a clearly named French desktop installer"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $distributionRoot "deployment/launcher/SAPHIR.ico") -PathType Leaf) -Message "distribution must contain the internal Windows icon"
    $packagedLogoPath = Join-Path $distributionRoot 'deployment/launcher/saphir-logo.png'
    Assert-True -Condition ([IO.File]::Exists($packagedLogoPath)) -Message 'distribution must publish the canonical launcher logo'
    Assert-Equal -Expected (Get-FileHash -LiteralPath (Join-Path $repoRoot 'app/frontend/assets/saphir-logo.png')).Hash -Actual (Get-FileHash -LiteralPath $packagedLogoPath).Hash -Message 'launcher must use the exact application logo'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "scripts/saphir-launcher.ps1") -PathType Leaf) -Message "distribution must contain the graphical launcher interface"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "scripts/lib/LauncherControl.ps1") -PathType Leaf) -Message "distribution must contain the launcher controller"
    $packagedBatchLauncher = [System.IO.File]::ReadAllText((Join-Path $repoRoot "deploy/bootstrap/Launch SAPHIR.bat"))
    $packagedSilentLauncher = [System.IO.File]::ReadAllText((Join-Path $repoRoot "deploy/bootstrap/Launch SAPHIR.vbs"))
    $packagedGraphicalLauncher = [System.IO.File]::ReadAllText((Join-Path $distributionRoot "deployment/launcher/SAPHIR Launcher.vbs"))
    $packagedLauncherHost = [System.IO.File]::ReadAllText((Join-Path $distributionRoot "deployment/launcher/SAPHIR Launcher Host.vbs"))
    $packagedLauncherInterface = [System.IO.File]::ReadAllText((Join-Path -Path $distributionRoot -ChildPath "scripts/saphir-launcher.ps1"))
    $packagedShortcutInstaller = [System.IO.File]::ReadAllText((Join-Path $distributionRoot "deployment/launcher/Install SAPHIR Shortcut.vbs"))
    $packagedFriendlyInstaller = [System.IO.File]::ReadAllText((Join-Path -Path $distributionRoot -ChildPath "Installer SAPHIR sur le Bureau.vbs"))
    $packagedLauncherVersion = (Get-Content -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "launcher-version.txt") -Raw).Trim()
    Assert-True -Condition ($packagedLauncherVersion -match '^[a-f0-9]{64}$') -Message "launcher version must be a deterministic SHA-256 fingerprint"
    Assert-True -Condition ($packagedBatchLauncher.IndexOf('launch-cached-app.ps1"', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged batch launcher must call the cached application bootstrap"
    Assert-True -Condition ($packagedBatchLauncher.IndexOf('launch-cached-app.ps1" -Force', [System.StringComparison]::Ordinal) -lt 0) -Message "packaged batch launcher must allow a healthy current version to remain warm"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('& scriptPath, 0, True', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged silent launcher must call the cached application bootstrap"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('scriptPath & " -Force"', [System.StringComparison]::Ordinal) -lt 0) -Message "packaged silent launcher must allow a healthy current version to remain warm"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('GetResponseHeader("X-SAPHIR-App")', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged silent launcher must verify and reopen a warm SAPHIR instance before starting PowerShell"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('GetResponseHeader("X-SAPHIR-Instance")', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged silent launcher must match the running instance token before reopening SAPHIR"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('StrComp(expectedCanonicalServerPath, metadataServerPath, vbTextCompare) = 0 Or StrComp(expectedLegacyServerPath, metadataServerPath, vbTextCompare) = 0', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged silent launcher must bind the warm process to either the canonical release or an explicitly supported legacy cached release"
    Assert-True -Condition ($packagedSilentLauncher.IndexOf('%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe', [System.StringComparison]::Ordinal) -ge 0) -Message "packaged launcher must avoid a PATH search on restricted workstations"
    Assert-True -Condition ($packagedGraphicalLauncher.IndexOf('distribution-root.txt', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "local graphical launcher must remember how to reach the current shared distribution"
    Assert-True -Condition ($packagedGraphicalLauncher.IndexOf('fso.FileExists(sharedLauncherPath)', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) -Message "local graphical launcher must not synchronously probe the network share before opening its window"
    Assert-True -Condition ($packagedGraphicalLauncher.IndexOf('-STA', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "graphical launcher must start Windows PowerShell in STA mode for WPF"
    Assert-True -Condition ($packagedGraphicalLauncher.IndexOf('-DistributionRoot', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "graphical launcher must pass the persisted distribution location to its interface"
    Assert-True -Condition ($packagedLauncherHost.IndexOf('launcher-version.txt', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "stable launcher host must compare local and shared launcher versions"
    Assert-True -Condition ($packagedLauncherHost.IndexOf('Install SAPHIR Shortcut.vbs', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "stable launcher host must install a newer shared launcher bundle automatically"
    Assert-True -Condition ($packagedLauncherHost.IndexOf('/silent', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "automatic launcher upgrades must not show the normal installer confirmation"
    Assert-True -Condition ($packagedLauncherHost.IndexOf('current.txt', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "stable launcher host must resolve the currently activated immutable bundle"
    Assert-True -Condition ($packagedLauncherHost.IndexOf('IsSafeBundleId', [System.StringComparison]::Ordinal) -ge 0) -Message "stable launcher host must validate the local bundle pointer"
    Assert-True -Condition ($packagedLauncherInterface.IndexOf('LauncherControl.ps1', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "graphical launcher interface must use the testable launcher controller"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('SAPHIR.lnk', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must create the stable SAPHIR desktop link"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('shell.Run Chr(34) & windowsScriptHost', [System.StringComparison]::Ordinal) -ge 0) -Message "manual installation must open the launcher automatically"
    Assert-True -Condition ($packagedFriendlyInstaller.IndexOf('Install SAPHIR Shortcut.vbs', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "friendly installer must delegate to the compatibility installer"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('fso.BuildPath(localRoot, "launcher")', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must keep its launcher bundle in local AppData"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('localLauncherVersionsRoot', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must stage immutable versioned launcher bundles"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('fso.MoveFolder stagingRoot, bundleRoot', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must activate a validated bundle with one same-volume rename"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('distribution-root.txt', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -Message "shortcut installer must persist the shared distribution location"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('CreateTextFile(distributionRootFilePath, True, True)', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must preserve accented distribution paths in a Unicode file"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('shortcut.Arguments = Chr(34) & localLauncherHostPath & Chr(34)', [System.StringComparison]::Ordinal) -ge 0) -Message "desktop shortcut must target the stable self-updating launcher host"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('localLauncherPointerPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must activate a launcher bundle through a stable local pointer"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceLauncherVersionPath, localLauncherVersionPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must save the installed launcher fingerprint"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceLauncherScriptPath, localLauncherScriptPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy the launcher interface locally"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceLauncherControlPath, localLauncherControlPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy the launcher controller locally"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceApplicationLayoutPath, localApplicationLayoutPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy the canonical/legacy application-layout resolver locally"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceCachedLaunchPath, localCachedLaunchPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy the cached application starter for network-outage fallback"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceLocalCachePath, localLocalCachePath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy local-cache support for network-outage fallback"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('sourceServerControlPath, localServerControlPath', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must copy service-control support locally"
    $shortcutSavePosition = $packagedShortcutInstaller.IndexOf('shortcut.Save', [System.StringComparison]::Ordinal)
    $failedReleaseResetPosition = $packagedShortcutInstaller.IndexOf('failedReleasePath = fso.BuildPath(localRoot, "failed.json")', [System.StringComparison]::Ordinal)
    Assert-True -Condition ($failedReleaseResetPosition -gt $shortcutSavePosition) -Message "shortcut installer must only unlock a failed release after the new local bundle and shortcut are active"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('If Not automaticInstall And fso.FileExists(localApplicationLayoutPath) And fso.FileExists(failedReleasePath) Then', [System.StringComparison]::Ordinal) -ge 0) -Message "manual recovery may unlock a failed release; automatic launcher updates must not reset it"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('fso.DeleteFile markerPath, True', [System.StringComparison]::Ordinal) -ge 0) -Message "reinstalling the compatible launcher must allow the current manifest release to be retried"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('"Version du lanceur : " & bundleId', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer confirmation must identify the installed launcher bundle"
    Assert-True -Condition ($packagedShortcutInstaller.IndexOf('localIconPath & ",0"', [System.StringComparison]::Ordinal) -ge 0) -Message "shortcut installer must use the locally cached icon"
    Assert-True -Condition ([regex]::IsMatch($publisherSource, '"SAPHIR Launcher\.vbs",\s*"SAPHIR Launcher Host\.vbs"')) -Message "publisher must expose the graphical entry point and stable host together"
    Assert-True -Condition ($publisherSource.IndexOf('$bootstrapRelativePaths = @($launcherFingerprintPaths) + @("deployment/launcher/launcher-version.txt", "launcher-version.txt")', [System.StringComparison]::Ordinal) -ge 0) -Message "publisher must expose both launcher fingerprints only after all payload files"
    $employeeGuidePath = Join-Path -Path $distributionRoot -ChildPath "GUIDE-DEMARRAGE-SAPHIR.txt"
    Assert-True -Condition (Test-Path -LiteralPath $employeeGuidePath -PathType Leaf) -Message "distribution must contain a guide that opens in Notepad"
    $employeeGuideText = Get-Content -LiteralPath $employeeGuidePath -Raw -Encoding UTF8
    Assert-True -Condition ($employeeGuideText -notmatch '(?m)^#|\*\*|`') -Message "packaged employee guide must be plain text rather than raw Markdown"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "apps"))) -Message "application source must not be expanded on the share"

    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    Assert-Equal -Expected "package-test-a" -Actual $manifest.releaseId -Message "manifest must point to the published release"
    Assert-Equal -Expected "deployment/releases/SAPHIR-package-test-a.zip" -Actual ([string]$manifest.packagePath) -Message "manifest must target the exact immutable release ZIP rather than relying on releases-folder discovery"
    Assert-Equal -Expected $dataFolder -Actual $manifest.dataFolderPath -Message "manifest must preserve the explicit data path"
    $releasePath = Join-Path -Path $distributionRoot -ChildPath ([string]$manifest.packagePath)
    Assert-Equal -Expected $releasePath -Actual ([string]$result.ReleasePackage) -Message "publisher result and current.json must identify the same release ZIP"
    $actualHash = (Get-FileHash -LiteralPath $releasePath -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Equal -Expected ([string]$manifest.sha256) -Actual $actualHash -Message "manifest checksum must match the release ZIP"
    foreach ($bootstrapScript in @("launch-cached-app.ps1", "saphir-launcher.ps1", "stop-all.ps1")) {
        Assert-Utf8Bom -Path (Join-Path -Path $distributionRoot -ChildPath ("scripts/{0}" -f $bootstrapScript)) -Message ("shared PowerShell bootstrap script must include a UTF-8 BOM for Windows PowerShell 5.1: {0}" -f $bootstrapScript)
    }
    foreach ($bootstrapLibrary in @("ApplicationLayout.ps1", "LauncherControl.ps1", "LocalAppCache.ps1", "RuntimeLayout.ps1", "ServerControl.ps1")) {
        Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath ("scripts/lib/{0}" -f $bootstrapLibrary)) -PathType Leaf) -Message ("distribution must contain bootstrap library {0}" -f $bootstrapLibrary)
        Assert-Utf8Bom -Path (Join-Path -Path $distributionRoot -ChildPath ("scripts/lib/{0}" -f $bootstrapLibrary)) -Message ("shared PowerShell bootstrap library must include a UTF-8 BOM for Windows PowerShell 5.1: {0}" -f $bootstrapLibrary)
    }

    Expand-Archive -LiteralPath $releasePath -DestinationPath $expandedRelease -Force
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/lib/ControlService.ps1") -PathType Leaf) -Message "runtime must include guarded backend service control"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/services/CompensationGridService.ps1") -PathType Leaf) -Message "runtime must include the compensation-grid storage service"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/services/BudgetPeriodService.ps1") -PathType Leaf) -Message "runtime must include the budget-period storage service"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/services/BugReportService.ps1") -PathType Leaf) -Message "runtime must include the bug-report storage service"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/services/RouteDispatchService.ps1") -PathType Leaf) -Message "runtime must include required untracked application files"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.Routing.psd1") -PathType Leaf) -Message "runtime must include the routing module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.Routing.psm1") -PathType Leaf) -Message "runtime must include the pure routing module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryIdentity.psd1") -PathType Leaf) -Message "runtime must include the entry identity module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryIdentity.psm1") -PathType Leaf) -Message "runtime must include the pure entry identity module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryState.psd1") -PathType Leaf) -Message "runtime must include the entry state module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryState.psm1") -PathType Leaf) -Message "runtime must include the pure entry state module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryDuration.psd1") -PathType Leaf) -Message "runtime must include the entry duration module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.EntryDuration.psm1") -PathType Leaf) -Message "runtime must include the pure entry duration module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BusinessRules.psd1") -PathType Leaf) -Message "runtime must include the business-rule contract manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BusinessRules.psm1") -PathType Leaf) -Message "runtime must include the pure business-rule contract module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.OvertimeCompensation.psd1") -PathType Leaf) -Message "runtime must include the overtime compensation module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.OvertimeCompensation.psm1") -PathType Leaf) -Message "runtime must include the pure overtime compensation module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.Gc179Profile.psd1") -PathType Leaf) -Message "runtime must include the GC179 profile module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.Gc179Profile.psm1") -PathType Leaf) -Message "runtime must include the pure GC179 profile module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.CompensationGrid.psd1") -PathType Leaf) -Message "runtime must include the compensation-grid module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.CompensationGrid.psm1") -PathType Leaf) -Message "runtime must include the pure compensation-grid module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/defaults/compensation-grid.v1.json") -PathType Leaf) -Message "runtime must include the compensation-grid seed template"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BudgetPeriods.psd1") -PathType Leaf) -Message "runtime must include the budget-period module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BudgetPeriods.psm1") -PathType Leaf) -Message "runtime must include the pure budget-period module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/defaults/budget-periods.v2.json") -PathType Leaf) -Message "runtime must include the budget-period seed template"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BugReports.psd1") -PathType Leaf) -Message "runtime must include the bug-report module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.BugReports.psm1") -PathType Leaf) -Message "runtime must include the pure bug-report module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/routes/bug-reports.routes.ps1") -PathType Leaf) -Message "runtime must include the bug-report HTTP route"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/frontend/scripts/Views/BugReportsView.js") -PathType Leaf) -Message "runtime must include the bug-report workspace"
    foreach ($betaAsset in @("scripts/Views/ProjectBudgetBeta.js", "assets/vendor/echarts/echarts.min.js", "assets/vendor/echarts/LICENSE", "assets/vendor/echarts/NOTICE")) {
        Assert-True -Condition (Test-Path -LiteralPath (Join-Path $expandedRelease "app/frontend/$betaAsset") -PathType Leaf) -Message "runtime must include the offline budget beta asset $betaAsset"
    }
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.ProjectCatalog.psd1") -PathType Leaf) -Message "runtime must include the project catalog module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.ProjectCatalog.psm1") -PathType Leaf) -Message "runtime must include the pure project catalog module"
    $packagedProjectCatalogManifest = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.ProjectCatalog.psd1")
    foreach ($identityFunction in @("Get-ProjectMarkerKeys", "Get-DefaultProjectMarkerKey", "Test-ProjectMarkerKey", "Resolve-ProjectMarkerKey")) {
        Assert-True -Condition (@($packagedProjectCatalogManifest.FunctionsToExport) -contains $identityFunction) -Message ("runtime project catalog must export {0}" -f $identityFunction)
    }
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.UserAccessProfile.psd1") -PathType Leaf) -Message "runtime must include the user access profile module manifest"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/modules/Saphir.UserAccessProfile.psm1") -PathType Leaf) -Message "runtime must include the pure user access profile module"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/services/DataSchemaService.ps1") -PathType Leaf) -Message "runtime must include the data schema guard"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/frontend/assets/saphir-logo.png") -PathType Leaf) -Message "runtime UI must include the optimized SAPHIR logo"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "docs/GC179.pdf") -PathType Leaf) -Message "runtime must include the GC179 template"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $expandedRelease "scripts/backfill-compensation.ps1") -PathType Leaf) -Message "runtime must include the manual compensation backfill script"
    Assert-Utf8Bom -Path (Join-Path $expandedRelease "scripts/import-saphir-employees.ps1") -Message "runtime must include the employee importer with Windows-readable encoding"
    Assert-Equal (Get-FileHash -LiteralPath (Join-Path $distributionRoot "scripts/import-saphir-employees.ps1")).Hash (Get-FileHash -LiteralPath (Join-Path $expandedRelease "scripts/import-saphir-employees.ps1")).Hash "shared and installed importers must match"
    Assert-True -Condition ([IO.File]::Exists((Join-Path $expandedRelease "docs/IMPORT-EMPLOYES.md"))) -Message "runtime must include the employee import guide"
    foreach ($obsolete in $retiredFiles + @("app/backend/lib/PerformanceTrace.ps1", "app/backend/lib/PerformanceTraceWriter.cs")) {
        Assert-True -Condition (-not [IO.File]::Exists((Join-Path $expandedRelease $obsolete))) -Message "runtime still contains retired code: $obsolete"
    }
    foreach ($updateFile in @('scripts/update-launcher.ps1', 'scripts/lib/LauncherUpdate.ps1', 'scripts/launcher-origin.json', 'app/backend/services/ReviewService.ps1')) {
        Assert-True -Condition ([IO.File]::Exists((Join-Path $expandedRelease $updateFile))) -Message "published runtime is missing $updateFile"
    }
    $launcherOrigin = [IO.File]::ReadAllText((Join-Path $expandedRelease 'scripts/launcher-origin.json')) | ConvertFrom-Json
    Assert-Equal -Expected $distributionRoot -Actual $launcherOrigin.distributionRoot -Message 'even old launchers must find the current installer from publisher-owned release metadata'
    Assert-Equal -Expected $packagedLauncherVersion -Actual $launcherOrigin.launcherFingerprint -Message 'an up-to-date local launcher must not need an extra worker/network check on every app start'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $expandedRelease "docs/COMPENSATION-BACKFILL.md") -PathType Leaf) -Message "runtime must include backfill safety instructions"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "data"))) -Message "runtime ZIP must exclude data"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "apps"))) -Message "new runtime ZIPs must contain only the canonical app tree"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "apps/employee"))) -Message "runtime ZIP must exclude the legacy employee application"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "scripts/saphir-launcher.ps1"))) -Message "runtime ZIP must keep the graphical launcher in the stable bootstrap rather than each app release"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "scripts/lib/LauncherControl.ps1"))) -Message "runtime ZIP must keep launcher control code in the stable bootstrap"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "tests"))) -Message "runtime ZIP must exclude the complete test suite"
    foreach ($powerShellFile in @(Get-ChildItem -LiteralPath $expandedRelease -Recurse -File | Where-Object { $_.Extension -in @(".ps1", ".psd1", ".psm1") })) {
        Assert-Utf8Bom -Path $powerShellFile.FullName -Message ("runtime PowerShell file must include a UTF-8 BOM: {0}" -f $powerShellFile.FullName)
    }

    $runtimeConfig = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $expandedRelease -ChildPath "app/backend/saphir-config.psd1")
    Assert-Equal -Expected $dataFolder -Actual $runtimeConfig.DataFolderPath -Message "cached runtime must use the shared data folder rather than local data"
    Assert-True -Condition (-not [bool]$runtimeConfig.EnableDemoSeed) -Message "employee releases must disable demo-data generation"
    Assert-True -Condition ([bool]$runtimeConfig.EnableGc179Import) -Message "employee releases must expose the GC179 import UI"

    . (Join-Path -Path $expandedRelease -ChildPath "scripts/lib/ApplicationLayout.ps1")
    $expandedApplicationLayout = Resolve-SaphirApplicationLayout -ApplicationRoot $expandedRelease
    Assert-True -Condition ($null -ne $expandedApplicationLayout) -Message "the packaged canonical runtime must be discoverable by the transition-capable application-layout resolver"
    Assert-Equal -Expected "Canonical" -Actual ([string]$expandedApplicationLayout.Kind) -Message "the packaged runtime must resolve to the canonical app layout"

    # Model the real one-time transition: the share can still expose an old
    # installer/bootstrap while current.json continues to identify the working
    # pre-transition release. BootstrapOnly must replace those launcher files
    # without altering either the release pointer or any immutable ZIP.
    $distributionInstallerPath = Join-Path -Path $distributionRoot -ChildPath "Install SAPHIR Shortcut.vbs"
    $distributionLayoutResolverPath = Join-Path -Path $distributionRoot -ChildPath "scripts/lib/ApplicationLayout.ps1"
    Set-Content -LiteralPath $distributionInstallerPath -Value "' legacy transition fixture" -Encoding ASCII -Force
    [IO.File]::WriteAllText((Join-Path $distributionRoot "Launch SAPHIR.bat"), '@echo old-launcher')
    Remove-Item -LiteralPath $distributionLayoutResolverPath -Force
    Add-RetiredBenchmarkFixture

    $manifestBeforeBootstrapOnly = [System.IO.File]::ReadAllBytes($manifestPath)
    $releaseNamesBeforeBootstrapOnly = @(
        Get-ChildItem -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "deployment/releases") -File |
            Sort-Object Name |
            ForEach-Object { $_.Name }
    )
    $releaseHashesBeforeBootstrapOnly = @(
        Get-ChildItem -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "deployment/releases") -File |
            Sort-Object Name |
            ForEach-Object { "{0}={1}" -f $_.Name, ((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()) }
    )
    $bootstrapOnlyResult = & $publisherPath -OutputRoot $outputRoot -BootstrapOnly -NoZip
    foreach ($obsolete in $retiredFiles) {
        Assert-True -Condition (-not [IO.File]::Exists((Join-Path $distributionRoot $obsolete))) -Message "bootstrap-only publication still exposes $obsolete"
    }
    Assert-True -Condition ([bool]$bootstrapOnlyResult.BootstrapOnly) -Message "bootstrap-only publication must identify its non-release result"
    Assert-True -Condition ([string]::IsNullOrWhiteSpace([string]$bootstrapOnlyResult.ReleasePackage)) -Message "bootstrap-only publication must not create an application release"
    Assert-True `
        -Condition ([Convert]::ToBase64String($manifestBeforeBootstrapOnly) -eq [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($manifestPath))) `
        -Message "bootstrap-only publication must not rewrite current.json"
    $releaseNamesAfterBootstrapOnly = @(
        Get-ChildItem -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "deployment/releases") -File |
            Sort-Object Name |
            ForEach-Object { $_.Name }
    )
    Assert-Equal `
        -Expected ($releaseNamesBeforeBootstrapOnly -join "|") `
        -Actual ($releaseNamesAfterBootstrapOnly -join "|") `
        -Message "bootstrap-only publication must not add, remove, or replace release ZIPs"
    $releaseHashesAfterBootstrapOnly = @(
        Get-ChildItem -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "deployment/releases") -File |
            Sort-Object Name |
            ForEach-Object { "{0}={1}" -f $_.Name, ((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()) }
    )
    Assert-Equal `
        -Expected ($releaseHashesBeforeBootstrapOnly -join "|") `
        -Actual ($releaseHashesAfterBootstrapOnly -join "|") `
        -Message "bootstrap-only publication must leave every existing release ZIP byte-for-byte unchanged"
    Assert-True -Condition (Test-Path -LiteralPath $distributionLayoutResolverPath -PathType Leaf) -Message "bootstrap-only publication must publish the topology compatibility resolver"
    $bootstrapOnlyInstaller = [System.IO.File]::ReadAllText((Join-Path $distributionRoot 'deployment/launcher/Install SAPHIR Shortcut.vbs'))
    Assert-True -Condition ($bootstrapOnlyInstaller.IndexOf('sourceApplicationLayoutPath', [System.StringComparison]::Ordinal) -ge 0) -Message "bootstrap-only publication must replace the historical installer with the canonical/legacy transition installer"
    Assert-True -Condition ($bootstrapOnlyInstaller.IndexOf('fso.DeleteFile markerPath, True', [System.StringComparison]::Ordinal) -ge 0) -Message "bootstrap-only publication must expose the installer retry contract that clears a stale failed-release marker"
    Assert-True -Condition (-not [IO.File]::Exists((Join-Path $distributionRoot 'Launch SAPHIR.bat'))) -Message "old duplicate launcher must be removed from the visible root"
    $archivedLaunchers = @(Get-ChildItem -LiteralPath (Join-Path $distributionRoot 'deployment/legacy-bootstrap') -Recurse -File | Where-Object Name -eq 'Launch SAPHIR.bat')
    Assert-True -Condition ($archivedLaunchers.Count -eq 1 -and [IO.File]::ReadAllText($archivedLaunchers[0].FullName) -eq '@echo old-launcher') -Message "obsolete launchers must be archived recoverably, not deleted"
    $bridgeText = [IO.File]::ReadAllText($distributionInstallerPath)
    Assert-True -Condition ($bridgeText.Contains('deployment\launcher\Install SAPHIR Shortcut.vbs')) -Message "legacy hidden installer must forward to the current internal installer"
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $visibleScripts = @(Get-ChildItem -LiteralPath $distributionRoot -File | Where-Object { $_.Extension -in @('.vbs', '.bat', '.ps1') })
        Assert-True -Condition ($visibleScripts.Count -eq 1 -and $visibleScripts[0].Name -eq 'Installer SAPHIR sur le Bureau.vbs') -Message "Windows users must see only the single installer"
    }

    & $publisherPath -OutputRoot $outputRoot -DataFolderPath $dataFolder -ReleaseId "package-test-b" -NoZip -AllowLocalDataPath | Out-Null
    $updatedManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    Assert-Equal -Expected "package-test-b" -Actual $updatedManifest.releaseId -Message "a later publish must update current.json last"
    Assert-Equal -Expected "deployment/releases/SAPHIR-package-test-b.zip" -Actual ([string]$updatedManifest.packagePath) -Message "the updated manifest must target the newly published canonical ZIP"
    $updatedReleasePath = Join-Path -Path $distributionRoot -ChildPath ([string]$updatedManifest.packagePath)
    Assert-True -Condition (Test-Path -LiteralPath $updatedReleasePath -PathType Leaf) -Message "current.json must never point to a release ZIP that is absent from the distribution"
    Assert-Equal -Expected ([string]$updatedManifest.sha256) -Actual ((Get-FileHash -LiteralPath $updatedReleasePath -Algorithm SHA256).Hash.ToLowerInvariant()) -Message "the updated manifest checksum must match its targeted canonical ZIP"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path -Path $distributionRoot -ChildPath "deployment/releases/SAPHIR-package-test-a.zip") -PathType Leaf) -Message "the previous share release must remain available"

    # Reusing an immutable release ID with a different DATA target must fail
    # before touching the active pointer, archive or share-side launcher.
    $alternateDataFolder = Join-Path -Path $testRoot -ChildPath "other shared data"
    New-Item -ItemType Directory -Path $alternateDataFolder -Force | Out-Null
    $manifestHashBeforeConflict = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
    $releaseHashBeforeConflict = (Get-FileHash -LiteralPath $updatedReleasePath -Algorithm SHA256).Hash
    $launcherBeforeConflict = Join-Path -Path $distributionRoot -ChildPath "Installer SAPHIR sur le Bureau.vbs"
    [System.IO.File]::WriteAllText($launcherBeforeConflict, "' Existing launcher must survive a refused release publication.")
    $launcherHashBeforeConflict = (Get-FileHash -LiteralPath $launcherBeforeConflict -Algorithm SHA256).Hash
    Assert-Throws -Action {
        & $publisherPath -OutputRoot $outputRoot -DataFolderPath $alternateDataFolder -ReleaseId "package-test-b" -NoZip -AllowLocalDataPath | Out-Null
    } -MessagePattern "already exists with different contents" -Message "publisher must refuse replacing an existing release ID with a different DATA target"
    Assert-Equal -Expected $manifestHashBeforeConflict -Actual (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -Message "a refused release must preserve current.json byte-for-byte"
    Assert-Equal -Expected $releaseHashBeforeConflict -Actual (Get-FileHash -LiteralPath $updatedReleasePath -Algorithm SHA256).Hash -Message "a refused release must preserve the existing ZIP byte-for-byte"
    Assert-Equal -Expected $launcherHashBeforeConflict -Actual (Get-FileHash -LiteralPath $launcherBeforeConflict -Algorithm SHA256).Hash -Message "a refused release must not partially publish a new bootstrap"
    Assert-Equal -Expected $dataFingerprintBefore -Actual (Get-TestDataFingerprint -Path $dataFolder) -Message "normal, bootstrap-only and refused publications must leave existing DATA byte-for-byte unchanged without adding files"
    Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath $alternateDataFolder -Recurse -Force).Count -Message "a refused release must not initialize or modify its alternative DATA target"
    Assert-Equal -Expected 0 -Actual @(Get-ChildItem -LiteralPath $distributionRoot -Recurse -Force -File | Where-Object { $_.Name -like "*.publishing" }).Count -Message "publication must not leave partially copied distribution files"

    Assert-Throws -Action { & $publisherPath -OutputRoot $outputRoot -DataFolderPath $dataFolder -ReleaseId "CON" -NoZip -AllowLocalDataPath | Out-Null } -MessagePattern "Windows-safe" -Message "publisher must reject Windows reserved release IDs"
    Assert-Throws -Action { & $publisherPath -OutputRoot $dataFolder -DataFolderPath $dataFolder -ReleaseId "overlap-test" -NoZip -AllowLocalDataPath | Out-Null } -MessagePattern "must be separate" -Message "publisher must reject overlapping data and distribution paths"

    Write-Host "Release package tests passed."
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
