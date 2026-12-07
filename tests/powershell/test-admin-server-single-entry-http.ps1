$ErrorActionPreference = "Stop"

function Assert-True {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        [AllowNull()]$Expected,
        [AllowNull()]$Actual,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if ([string]$Expected -ne [string]$Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

function New-TestPasswordCredential {
    param([Parameter(Mandatory = $true)][string]$Password)

    $salt = New-Object byte[] 16
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $random.GetBytes($salt)
    }
    finally {
        $random.Dispose()
    }

    $iterations = 120000
    $deriveBytes = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, $iterations)
    try {
        $hash = $deriveBytes.GetBytes(32)
    }
    finally {
        $deriveBytes.Dispose()
    }

    return [PSCustomObject]@{
        passwordSalt       = [Convert]::ToBase64String($salt)
        passwordHash       = [Convert]::ToBase64String($hash)
        passwordIterations = $iterations
        passwordAlgorithm  = "PBKDF2-HMACSHA1"
    }
}

function Write-TestJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value,
        [int]$Depth = 10
    )

    $json = ConvertTo-Json -InputObject $Value -Depth $Depth
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function New-TestEmployeeWorkbook {
    param([string]$Path, [object[]]$Rows, [string]$ScheduleHeader = "TEMPS COMPRIMÉ")
    # Minimal OOXML fixture: workbook relationships, inline and shared text,
    # and numeric cells whose display padding is not stored in the ZIP.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $headers = @("NOM DE FAMILLE  prénom", "SIGRH", "CIDP", "GROUPE", "SOUS GROUPE", "ÉCHELON", $ScheduleHeader)
        $rowsXml = '<row r="1"><c r="A1" t="inlineStr"><is><t>Staff import fixture</t></is></c></row>'
        $line = 1
        foreach ($row in @((,$headers) + $Rows)) {
            $line++
            $rowsXml += '<row r="' + $line + '">'
            for ($column = 0; $column -lt $row.Count; $column++) {
                $address = [string][char](65 + $column) + $line
                $value = $row[$column]
                if ($null -eq $value) { continue }
                if ($value -is [int]) {
                    $rowsXml += '<c r="' + $address + '"><v>' + $value + '</v></c>'
                }
                elseif ($value -eq "#shared") {
                    $rowsXml += '<c r="' + $address + '" t="s"><v>0</v></c>'
                }
                else {
                    $safe = [Security.SecurityElement]::Escape([string]$value)
                    $rowsXml += '<c r="' + $address + '" t="inlineStr"><is><t>' + $safe + '</t></is></c>'
                }
            }
            $rowsXml += '</row>'
        }
        $parts = @{
            "xl/workbook.xml" = '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Personnel" sheetId="1" r:id="rId1"/></sheets></workbook>'
            "xl/_rels/workbook.xml.rels" = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/></Relationships>'
            "xl/worksheets/sheet1.xml" = '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>' + $rowsXml + '</sheetData></worksheet>'
            "xl/sharedStrings.xml" = '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><si><r><t xml:space="preserve">DE LA RIVE </t></r><r><t>Anne-Marie</t></r></si></sst>'
        }
        foreach ($part in $parts.GetEnumerator()) {
            $writer = [IO.StreamWriter]::new($archive.CreateEntry($part.Key).Open(), [Text.UTF8Encoding]::new($false))
            try { $writer.Write($part.Value) }
            finally { $writer.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Invoke-TestHttpRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$Token = "",
        $Body = $null,
        [hashtable]$Headers = @{},
        [int]$TimeoutMs = 5000
    )

    $webRequest = [System.Net.HttpWebRequest]::Create($Uri)
    $webRequest.Method = $Method
    $webRequest.Proxy = $null
    $webRequest.Timeout = $TimeoutMs
    $webRequest.ReadWriteTimeout = $TimeoutMs
    $webRequest.Accept = "application/json"
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $webRequest.Headers["Authorization"] = "Bearer $Token"
    }
    foreach ($headerName in $Headers.Keys) {
        $webRequest.Headers[[string]$headerName] = [string]$Headers[$headerName]
    }

    if ($null -ne $Body) {
        $bodyJson = ConvertTo-Json -InputObject $Body -Depth 10 -Compress
        $bodyBytes = [Text.Encoding]::UTF8.GetBytes($bodyJson)
        $webRequest.ContentType = "application/json; charset=utf-8"
        $webRequest.ContentLength = $bodyBytes.Length
        $requestStream = $webRequest.GetRequestStream()
        try {
            $requestStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $requestStream.Dispose()
        }
    }

    $webResponse = $null
    try {
        $webResponse = [System.Net.HttpWebResponse]$webRequest.GetResponse()
    }
    catch [System.Net.WebException] {
        if ($null -eq $_.Exception.Response) {
            throw
        }
        $webResponse = [System.Net.HttpWebResponse]$_.Exception.Response
    }

    try {
        $reader = New-Object System.IO.StreamReader($webResponse.GetResponseStream())
        try {
            $responseBody = $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }

        $parsedBody = $null
        if (-not [string]::IsNullOrWhiteSpace($responseBody)) {
            try {
                $parsedBody = $responseBody | ConvertFrom-Json -ErrorAction Stop
            }
            catch {
                # Some frontend readiness responses are not JSON.
            }
        }

        return [PSCustomObject]@{
            StatusCode = [int]$webResponse.StatusCode
            Body       = $responseBody
            Json       = $parsedBody
            Headers    = $webResponse.Headers
        }
    }
    finally {
        $webResponse.Dispose()
    }
}

$scriptRoot = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$repoRoot = (Resolve-Path (Join-Path -Path $PSScriptRoot -ChildPath "../..")).Path
. (Join-Path -Path $scriptRoot -ChildPath "../lib/TestPowerShellRuntime.ps1")
$tempRoot = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ("saphir-http-integration-{0}" -f ([Guid]::NewGuid().ToString("N")))
$runtimeRoot = Join-Path -Path $tempRoot -ChildPath "runtime"
$dataRoot = Join-Path -Path $tempRoot -ChildPath "data"
$serverProcess = $null
$previousInstanceToken = [string]$env:SAPHIR_INSTANCE_TOKEN
$previousTraceFlag = $env:SAPHIR_PERFORMANCE_TRACE
$instanceToken = [Guid]::NewGuid().ToString("N")

try {
    New-Item -ItemType Directory -Path $runtimeRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $dataRoot -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path -Path $repoRoot -ChildPath "app") -Destination $runtimeRoot -Recurse -Force
    $repositoryDataFixture = Join-Path -Path $repoRoot -ChildPath "tests/fixtures/data-contract/reference-v1"
    Assert-True -Condition (Test-Path -LiteralPath $repositoryDataFixture -PathType Container) -Message "The tracked DATA contract fixture is missing."
    Copy-Item -Path (Join-Path -Path $repositoryDataFixture -ChildPath "*") -Destination $dataRoot -Recurse -Force

    $portListener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $portListener.Start()
    $port = ([Net.IPEndPoint]$portListener.LocalEndpoint).Port
    $portListener.Stop()
    $baseUri = "http://localhost:$port"

    $safeDataRoot = $dataRoot.Replace("'", "''")
    $configText = @"
@{
    ListenerPrefix = "http://localhost:$port/"
    DataFolderPath = '$safeDataRoot'
    EnableDemoSeed = `$false
    EnableGc179Import = `$false
}
"@
    $configPath = Join-Path -Path $runtimeRoot -ChildPath "app/backend/saphir-config.psd1"
    [System.IO.File]::WriteAllText($configPath, $configText, (New-Object System.Text.UTF8Encoding($false)))

    $adminPassword = "Integration-Test-Password-123!"
    $adminCredential = New-TestPasswordCredential -Password $adminPassword
    $employeeCode = "000321928"
    $diverseEmployeeCode = "000999998"
    $employeeCredential = New-TestPasswordCredential -Password "Fixture-Employee-Password-123!"
    $dataFile = Join-Path -Path $dataRoot -ChildPath ("{0}_data.json" -f $employeeCode)
    $legacyEntryText = [IO.File]::ReadAllText($dataFile)
    Assert-True -Condition $legacyEntryText.TrimStart().StartsWith("{") -Message "The DATA contract fixture no longer reproduces singleton-object storage."
    $legacyEntry = $legacyEntryText | ConvertFrom-Json -ErrorAction Stop
    $entryId = [string]$legacyEntry.entryId
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($entryId)) -Message "The fixture singleton entry does not have a stable ID."
    $legacyEntry | Add-Member -NotePropertyName "futureField" -NotePropertyValue "must-survive" -Force
    Write-TestJson -Path $dataFile -Value $legacyEntry

    $usersPath = Join-Path -Path $dataRoot -ChildPath "users.json"
    $users = @([IO.File]::ReadAllText($usersPath) | ConvertFrom-Json)
    $users += @(
        [PSCustomObject]@{
            username           = "integration-admin"
            displayName        = "Integration Admin"
            role               = "superAdmin"
            employeeCode       = $null
            disabled           = $false
            mustChangePassword = $false
            createdAtUtc       = (Get-Date).ToUniversalTime().ToString("o")
            passwordSalt       = $adminCredential.passwordSalt
            passwordHash       = $adminCredential.passwordHash
            passwordIterations = $adminCredential.passwordIterations
            passwordAlgorithm  = $adminCredential.passwordAlgorithm
        },
        [PSCustomObject]@{
            username           = $employeeCode
            displayName        = "Legacy Fixture Employee"
            role               = "employee"
            employeeCode       = $employeeCode
            timeEntryTypes     = @("overtime")
            disabled           = $false
            mustChangePassword = $true
            createdAtUtc       = (Get-Date).ToUniversalTime().ToString("o")
            passwordSalt       = $employeeCredential.passwordSalt
            passwordHash       = $employeeCredential.passwordHash
            passwordIterations = $employeeCredential.passwordIterations
            passwordAlgorithm  = $employeeCredential.passwordAlgorithm
        },
        [PSCustomObject]@{
            username           = $diverseEmployeeCode
            displayName        = "Diverse Fixture Employee"
            role               = "employee"
            employeeCode       = $diverseEmployeeCode
            timeEntryTypes     = @("overtime", "diverse")
            gc179Profile       = [PSCustomObject]@{ compressedWorkWeek = $true }
            disabled           = $false
            mustChangePassword = $true
            createdAtUtc       = (Get-Date).ToUniversalTime().ToString("o")
            passwordSalt       = $employeeCredential.passwordSalt
            passwordHash       = $employeeCredential.passwordHash
            passwordIterations = $employeeCredential.passwordIterations
            passwordAlgorithm  = $employeeCredential.passwordAlgorithm
        }
    )
    Write-TestJson -Path $usersPath -Value $users
    Write-TestJson -Path (Join-Path -Path $dataRoot -ChildPath ("{0}_data.json" -f $diverseEmployeeCode)) -Value ([object[]]@())
    Write-TestJson -Path (Join-Path -Path $dataRoot -ChildPath "sessions.json") -Value ([object[]]@())

    $serverPath = Join-Path -Path $runtimeRoot -ChildPath "app/backend/saphir-server.ps1"
    $stdoutPath = Join-Path -Path $tempRoot -ChildPath "server.stdout.log"
    $stderrPath = Join-Path -Path $tempRoot -ChildPath "server.stderr.log"
    $env:SAPHIR_INSTANCE_TOKEN = $instanceToken
    $env:SAPHIR_PERFORMANCE_TRACE = "1"
    $powerShellPath = Get-TestPowerShellExecutable
    Assert-TestPowerShellExecutableMatchesCurrentEdition -Path $powerShellPath -Description "Admin integration server"
    $serverProcess = Start-Process -FilePath $powerShellPath `
        -ArgumentList @("-NoProfile", "-File", $serverPath) `
        -RedirectStandardOutput $stdoutPath `
        -RedirectStandardError $stderrPath `
        -PassThru

    $ready = $false
    $lastStartupError = ""
    $startupDeadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $startupDeadline) {
        if ($serverProcess.HasExited) {
            $lastStartupError = "Server exited with code $($serverProcess.ExitCode)."
            break
        }
        try {
            $readyResponse = Invoke-TestHttpRequest -Method "GET" -Uri "$baseUri/"
            if ($readyResponse.StatusCode -eq 200 -and
                [string]$readyResponse.Headers["X-SAPHIR-Instance"] -eq $instanceToken) {
                $ready = $true
                break
            }
        }
        catch {
            $lastStartupError = $_.Exception.Message
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not $ready) {
        $stderrText = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath) } else { "" }
        throw "Integration server did not become ready. $lastStartupError $stderrText"
    }

    $login = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/auth/login" -Body @{
        username = "integration-admin"
        password = $adminPassword
    }
    Assert-Equal -Expected 200 -Actual $login.StatusCode -Message "Login failed."
    Assert-True (-not $login.Headers["X-SAPHIR-Trace"]) "A stale environment flag must not re-enable performance traces."
    $token = [string]$login.Json.token
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace($token)) -Message "Login did not return a bearer token."

    # Warm the history cache, then exercise the actual project write, history
    # persistence and paged API with the same authenticated server process.
    Invoke-TestHttpRequest -Method "GET" -Uri "$baseUri/history?page=1" -Token $token | Out-Null
    $initialProjectName = "Legacy audit project"
    $updatedProjectName = "New <audit> & project"
    $createProject = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/projects" -Token $token -Body @{
        projectCode = "AUDIT-P1"; projectName = $initialProjectName; sector = "Audit sector"
    }
    Assert-Equal 200 $createProject.StatusCode "Project creation failed."
    Assert-Equal 0 @($createProject.Json.warnings).Count "Project creation emitted post-commit warnings."
    $updateProject = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/projects/AUDIT-P1" -Token $token -Body @{
        projectCode = "AUDIT-P2"; projectName = $updatedProjectName
    }
    Assert-Equal 200 $updateProject.StatusCode "The super admin could not change the project name and number."
    Assert-Equal 0 @($updateProject.Json.warnings).Count "Project update emitted post-commit warnings."
    $savedProject = @([IO.File]::ReadAllText((Join-Path $dataRoot "projects.json")) | ConvertFrom-Json | Where-Object projectCode -eq "AUDIT-P2")[0]
    Assert-Equal $updatedProjectName $savedProject.projectName "The new project name was not saved."
    Assert-Equal "Audit sector" $savedProject.sector "A partial project update reset the sector."
    $unchangedProject = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/projects/AUDIT-P2" -Token $token -Body @{ projectName = $updatedProjectName }
    Assert-Equal 200 $unchangedProject.StatusCode "A no-op project update should succeed."

    foreach ($step in @(
        @{ method = "DELETE"; path = "AUDIT-P2" },
        @{ method = "DELETE"; path = "AUDIT-P2" }, # retry must not double-log archive
        @{ method = "POST"; path = "AUDIT-P2/restore" },
        @{ method = "DELETE"; path = "AUDIT-P2?permanent=true" }
    )) {
        $result = Invoke-TestHttpRequest -Method $step.method -Uri "$baseUri/projects/$($step.path)" -Token $token
        Assert-Equal 200 $result.StatusCode "Project lifecycle request failed: $($step.method) $($step.path)."
        Assert-Equal 0 @($result.Json.warnings).Count "Project lifecycle emitted post-commit warnings."
    }
    $referencedCode = [uri]::EscapeDataString([string]$legacyEntry.projectCode)
    $referencedRename = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/projects/$referencedCode" -Token $token -Body @{ projectCode = "AUDIT-FORBIDDEN" }
    Assert-Equal 409 $referencedRename.StatusCode "Changing a referenced project number must not break existing entries."
    Assert-Equal $entryId (([IO.File]::ReadAllText($dataFile) | ConvertFrom-Json).entryId) "Project changes altered the linked entry."

    $projectHistory = Invoke-TestHttpRequest -Method "GET" -Uri "$baseUri/history?page=1&search=AUDIT-P" -Token $token
    Assert-Equal 200 $projectHistory.StatusCode "Paginated project history failed."
    Assert-Equal 5 $projectHistory.Json.total "Expected one event for each successful project change."
    foreach ($action in @("Add", "Update", "Archive", "Restore", "Delete")) {
        $events = @($projectHistory.Json.items | Where-Object action -eq $action)
        Assert-Equal 1 $events.Count "Missing or duplicated project history action: $action."
        Assert-Equal "Integration Admin" $events[0].author "Project action lost the author name."
        Assert-Equal "integration-admin" $events[0].authorUsername "Project action lost the author identity."
        Assert-True -Condition (-not $events[0].targetEmployeeName) -Message "Project history must not be labeled as employee history."
    }
    Assert-Equal 2 $projectHistory.Json.counts.delete "Archive and deletion must both appear in the removal tab."
    Assert-Equal 2 $projectHistory.Json.counts.update "Update and restore must both appear in the update tab."
    $byOldName = Invoke-TestHttpRequest -Method "GET" -Uri "$baseUri/history?page=1&category=update&search=Legacy%20audit" -Token $token
    Assert-Equal 1 $byOldName.Json.total "Updating a project lost search by its former name."
    $changes = $byOldName.Json.items[0].projectChanges
    Assert-Equal "AUDIT-P1" ($changes | Where-Object field -eq "projectCode").before "History lost the original project number."
    Assert-Equal "AUDIT-P2" ($changes | Where-Object field -eq "projectCode").after "History lost the new project number."
    Assert-Equal $initialProjectName ($changes | Where-Object field -eq "projectName").before "History lost the original project name."
    Assert-Equal $updatedProjectName ($changes | Where-Object field -eq "projectName").after "History lost the new project name."

    $employeeResponse = Invoke-TestHttpRequest -Method "GET" -Uri "$baseUri/employee/$employeeCode" -Token $token
    Assert-Equal -Expected 200 -Actual $employeeResponse.StatusCode -Message "The one-entry employee endpoint failed."
    Assert-True -Condition $employeeResponse.Body.TrimStart().StartsWith("[") -Message "A one-entry API response must remain a JSON array."
    Assert-Equal -Expected $entryId -Actual (@($employeeResponse.Json)[0].entryId) -Message "The employee endpoint returned the wrong entry."

    $manualAdd = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/add/$employeeCode" -Token $token -Body @{
        date          = "2026-07-18"
        punchIn       = "16:00"
        punchOut      = "17:00"
        projectCode   = [string]$legacyEntry.projectCode
        overtimeCode  = "260"
        paymentOption = "leave"
        reasonCode    = "D"
    }
    Assert-Equal -Expected 200 -Actual $manualAdd.StatusCode -Message "Manually adding an entry beside a legacy singleton failed."
    $savedText = [IO.File]::ReadAllText($dataFile)
    Assert-True -Condition $savedText.TrimStart().StartsWith("[") -Message "Manual addition did not normalize singleton storage to an array."
    $savedEntries = @($savedText | ConvertFrom-Json)
    Assert-Equal -Expected 2 -Actual $savedEntries.Count -Message "Manual addition beside a singleton did not preserve both entries."
    Assert-Equal -Expected $entryId -Actual ([string]$savedEntries[0].entryId) -Message "Manual addition replaced the original singleton entry."
    Assert-Equal -Expected "must-survive" -Actual ([string]$savedEntries[0].futureField) -Message "Manual addition stripped an unknown field from the original entry."
    Assert-True -Condition (-not [string]::IsNullOrWhiteSpace([string]$savedEntries[1].entryId)) -Message "The manually added entry did not receive a stable ID."
    Assert-Equal -Expected "regular" -Actual ([string]$savedEntries[1].workSchedule) -Message "Manual creation did not snapshot the employee's regular schedule."
    Assert-Equal -Expected "employee-profile" -Actual ([string]$savedEntries[1].workScheduleSource) -Message "Manual creation lost schedule provenance."

    $legacyMonth = ([string]$legacyEntry.date).Substring(0, 7)
    $bulkScheduleUpdate = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/employee/$employeeCode/work-schedule/month" -Token $token -Body @{
        month        = $legacyMonth
        workSchedule = "regular"
    }
    Assert-Equal -Expected 200 -Actual $bulkScheduleUpdate.StatusCode -Message "The monthly schedule endpoint failed."
    Assert-Equal -Expected 1 -Actual ([int]$bulkScheduleUpdate.Json.updatedCount) -Message "The monthly schedule endpoint did not update exactly the unresolved legacy entry."
    $savedEntries = @([IO.File]::ReadAllText($dataFile) | ConvertFrom-Json)
    Assert-Equal -Expected "regular" -Actual ([string]$savedEntries[0].workSchedule) -Message "The monthly schedule was not persisted on the legacy entry."
    Assert-Equal -Expected "supervisor-month-bulk" -Actual ([string]$savedEntries[0].workScheduleSource) -Message "The monthly schedule update lost its bulk supervisor provenance."
    Assert-Equal -Expected "must-survive" -Actual ([string]$savedEntries[0].futureField) -Message "The monthly schedule update stripped an unknown entry field."

    $repeatBulkScheduleUpdate = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/employee/$employeeCode/work-schedule/month" -Token $token -Body @{
        month        = $legacyMonth
        workSchedule = "compressed"
    }
    Assert-Equal -Expected 200 -Actual $repeatBulkScheduleUpdate.StatusCode -Message "Repeating a monthly schedule update failed."
    Assert-Equal -Expected 0 -Actual ([int]$repeatBulkScheduleUpdate.Json.updatedCount) -Message "The monthly schedule endpoint overwrote an already confirmed entry."
    $savedEntries = @([IO.File]::ReadAllText($dataFile) | ConvertFrom-Json)
    Assert-Equal -Expected "regular" -Actual ([string]$savedEntries[0].workSchedule) -Message "A repeated bulk update overwrote the confirmed legacy schedule."

    $manualEntryId = [string]$savedEntries[1].entryId
    $beforeInvalidSchedule = [IO.File]::ReadAllText($dataFile)
    $invalidScheduleUpdate = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/employee/$employeeCode" -Token $token -Body @{
        entryId      = $manualEntryId
        date         = "2026-07-18"
        workSchedule = "hybrid"
        message      = "Invalid schedule must not be written."
    }
    Assert-Equal -Expected 400 -Actual $invalidScheduleUpdate.StatusCode -Message "The entry update endpoint accepted an ambiguous work schedule."
    Assert-Equal -Expected $beforeInvalidSchedule -Actual ([IO.File]::ReadAllText($dataFile)) -Message "A rejected work-schedule correction changed the employee file."

    $scheduleUpdate = Invoke-TestHttpRequest -Method "PUT" -Uri "$baseUri/employee/$employeeCode" -Token $token -Body @{
        entryId      = $manualEntryId
        date         = "2026-07-18"
        workSchedule = "compressed"
        message      = "Corrected schedule during phase 7 validation."
    }
    Assert-Equal -Expected 200 -Actual $scheduleUpdate.StatusCode -Message "A supervisor could not correct an entry's work schedule."
    $savedEntries = @([IO.File]::ReadAllText($dataFile) | ConvertFrom-Json)
    Assert-Equal -Expected "compressed" -Actual ([string]$savedEntries[1].workSchedule) -Message "The corrected schedule was not persisted."
    Assert-Equal -Expected "supervisor-edit" -Actual ([string]$savedEntries[1].workScheduleSource) -Message "The corrected schedule lost its supervisor provenance."

    $beforeDeniedDiverse = [IO.File]::ReadAllText($dataFile)
    $deniedDiverse = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/add/$employeeCode" -Token $token -Body @{
        entryType     = "diverse"
        date          = "2026-07-19"
        punchIn       = "16:00"
        punchOut      = "17:00"
        diverseReason = "Administrative support"
        diverseSummary = "Prepared the monthly records."
    }
    Assert-Equal -Expected 403 -Actual $deniedDiverse.StatusCode -Message "Diverse creation must reject an employee without the Diverse privilege."
    Assert-True -Condition ([string]$deniedDiverse.Json.error -like "*does not have the Diverse time privilege*") -Message "The denied Diverse response did not explain the missing employee privilege."
    Assert-Equal -Expected $beforeDeniedDiverse -Actual ([IO.File]::ReadAllText($dataFile)) -Message "A rejected Diverse creation changed the employee data file."

    $allowedDiverse = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/add/$diverseEmployeeCode" -Token $token -Body @{
        entryType      = "diverse"
        date           = "2026-07-19"
        punchIn        = "16:00"
        punchOut       = "17:00"
        diverseReason  = "Administrative support"
        diverseSummary = "Prepared the monthly records."
        message        = "Validated during creation."
    }
    Assert-Equal -Expected 200 -Actual $allowedDiverse.StatusCode -Message "A super admin could not create Diverse time for an entitled employee."
    Assert-Equal -Expected "diverse" -Actual ([string]$allowedDiverse.Json.entryType) -Message "The Diverse creation response lost the entry type."
    $savedDiverseEntries = @([IO.File]::ReadAllText((Join-Path -Path $dataRoot -ChildPath ("{0}_data.json" -f $diverseEmployeeCode))) | ConvertFrom-Json)
    Assert-Equal -Expected 1 -Actual $savedDiverseEntries.Count -Message "The Diverse entry was not stored exactly once."
    Assert-Equal -Expected "diverse" -Actual ([string]$savedDiverseEntries[0].entryType) -Message "The stored entry type is not Diverse."
    Assert-Equal -Expected "Administrative support" -Actual ([string]$savedDiverseEntries[0].diverseReason) -Message "The Diverse reason was not stored."
    Assert-Equal -Expected "Prepared the monthly records." -Actual ([string]$savedDiverseEntries[0].diverseSummary) -Message "The Diverse work summary was not stored."
    Assert-Equal -Expected "compressed" -Actual ([string]$savedDiverseEntries[0].workSchedule) -Message "Diverse creation did not snapshot the employee's compressed schedule."
    Assert-Equal -Expected "" -Actual ([string]$savedDiverseEntries[0].projectCode) -Message "A Diverse entry must not be attached to a project."
    Assert-Equal -Expected "Integration Admin" -Actual ([string]$savedDiverseEntries[0].messageAuthorName) -Message "The Diverse supervisor note lost its author attribution."

    $staleMutation = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/approval/$employeeCode" -Token $token -Body @{
        entryId = "missing-entry-id"
        date    = [string]$legacyEntry.date
        punchIn = [string]$legacyEntry.punchIn
        status  = "approved"
        message = ""
    }
    Assert-Equal -Expected 404 -Actual $staleMutation.StatusCode -Message "A missing stable ID must not fall back to another entry's date/time."

    $approval = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/approval/$employeeCode" -Token $token -Body @{
        entryId = $entryId
        status  = "approved"
        message = ""
    }
    Assert-Equal -Expected 200 -Actual $approval.StatusCode -Message "Approving the legacy singleton entry failed."

    $savedText = [IO.File]::ReadAllText($dataFile)
    Assert-True -Condition $savedText.TrimStart().StartsWith("[") -Message "The first successful write must normalize legacy singleton storage to an array."
    $savedEntries = @($savedText | ConvertFrom-Json)
    Assert-Equal -Expected 2 -Actual $savedEntries.Count -Message "The approval changed the entry count."
    Assert-Equal -Expected "approved" -Actual $savedEntries[0].status -Message "The approval was not persisted."
    Assert-Equal -Expected "must-survive" -Actual $savedEntries[0].futureField -Message "The approval stripped an unknown entry field."

    $rejection = Invoke-TestHttpRequest -Method "POST" -Uri "$baseUri/employee/approval/$employeeCode" -Token $token -Body @{
        entryId = $entryId
        status  = "rejected"
        message = "Integration rejection"
    }
    Assert-Equal -Expected 200 -Actual $rejection.StatusCode -Message "Rejecting the one-entry employee record failed."
    $savedEntries = @([IO.File]::ReadAllText($dataFile) | ConvertFrom-Json)
    Assert-Equal -Expected "rejected" -Actual $savedEntries[0].status -Message "The rejection was not persisted."
    Assert-Equal -Expected "Integration rejection" -Actual $savedEntries[0].message -Message "The rejection message was not persisted."

    $schemaPath = Join-Path -Path $dataRoot -ChildPath "data-schema.json"
    Assert-True -Condition (Test-Path -LiteralPath $schemaPath -PathType Leaf) -Message "The server lost the fixture's DATA schema contract."

    # Exercise the importer against this running, isolated SAPHIR server.
    $importScript = Join-Path $repoRoot "scripts/import-saphir-employees.ps1"
    $importOptions = @{
        BaseUrl = "$baseUri/"
        Credential = [PSCredential]::new("integration-admin", (ConvertTo-SecureString $adminPassword -AsPlainText -Force))
        SheetName = "Personnel"
        SessionOnly = $true
    }
    $archivedCode = "000765431"
    $account = Invoke-TestHttpRequest -Method POST -Uri "$baseUri/employees" -Token $token -Body @{
        code = $archivedCode; name = "Archived Fixture"; gc179Profile = @{ pri = "055210002" }
    }
    Assert-Equal 200 $account.StatusCode "Unable to seed an account for archiving."
    $archived = Invoke-TestHttpRequest -Method DELETE -Uri "$baseUri/employees/$archivedCode" -Token $token
    Assert-Equal 200 $archived.StatusCode "Unable to archive the fixture account."

    $beforeImport = [IO.File]::ReadAllText($usersPath)
    $strictCreate = Invoke-TestHttpRequest -Method POST -Uri "$baseUri/employees" -Token $token -Body @{
        code = $archivedCode; name = "Must not reactivate"; createOnly = $true
    }
    Assert-Equal 400 $strictCreate.StatusCode "Create-only POST reactivated an archived account."
    Assert-Equal $beforeImport ([IO.File]::ReadAllText($usersPath)) "Create-only POST changed an archived account."

    $excelRows = @(
        ,@("#shared", 765430, 55210001, "CR", 4, 2, "OUI")
        ,@("MARTIN Lucas", $archivedCode, "055210002", "CR", "04", "02", "NON")
        ,@("ACTIF Camille", $employeeCode, "055210003", "CR", "04", "01", "NON")
        ,@($null, $null, $null, $null, $null, $null, $null)
        ,@("ROY, Jean-Paul", "000765432", "055 210 004", "AS", "03", "1", "NON")
    )
    $invalidWorkbook = Join-Path $tempRoot "employees-invalid.xlsx"
    New-TestEmployeeWorkbook $invalidWorkbook ($excelRows + (,@("DUPLICATE Alex", "000765430", "055210006", "CR", "04", "02", "OUI")))
    $invalidFailed = $false
    try { & $importScript $invalidWorkbook @importOptions -Apply | Out-Null }
    catch {
        if ($_.Exception.Message -notlike "*Corrige les 1*") { throw }
        $invalidFailed = $true
    }
    Assert-True $invalidFailed "Duplicate SIGRH should prevent all writes."
    Assert-Equal $beforeImport ([IO.File]::ReadAllText($usersPath)) "A workbook with invalid rows changed the directory."

    $conflictWorkbook = Join-Path $tempRoot "employees-conflict.xlsx"
    New-TestEmployeeWorkbook $conflictWorkbook (,@("CONFLICT Alex", "000765440", "055210002", "CR", "04", "02", "OUI"))
    $conflictFailed = $false
    try { & $importScript $conflictWorkbook @importOptions -Apply | Out-Null }
    catch {
        if ($_.Exception.Message -notlike "*CIDP est d*associ*un autre SIGRH*") { throw }
        $conflictFailed = $true
    }
    Assert-True $conflictFailed "A new SIGRH with an existing CIDP should prevent all writes."
    Assert-Equal $beforeImport ([IO.File]::ReadAllText($usersPath)) "A conflicting CIDP changed the directory."

    $unknownHeaderWorkbook = Join-Path $tempRoot "employees-unknown-header.xlsx"
    New-TestEmployeeWorkbook $unknownHeaderWorkbook $excelRows -ScheduleHeader "Notes"
    $headerRejected = $false
    try { & $importScript $unknownHeaderWorkbook -SheetName "Personnel" | Out-Null }
    catch {
        if ($_.Exception.Message -ne "Rangée 2 : en-têtes manquants ou non reconnus : HORAIRE VARIABLE (ADT) ou TEMPS COMPRIMÉ.") { throw }
        $headerRejected = $true
    }
    Assert-True $headerRejected "A missing schedule header must be reported without listing the other six recognized fields."

    $workbook = Join-Path $tempRoot "employees.xlsx"
    New-TestEmployeeWorkbook $workbook $excelRows -ScheduleHeader "HORAIRE VARIABLE (ADT)"
    $preview = & $importScript $workbook -SheetName "Personnel"
    Assert-Equal 4 $preview.LignesValides "Header, data and blank row detection was incorrect."
    Assert-Equal $beforeImport ([IO.File]::ReadAllText($usersPath)) "Preview changed the directory."
    $checked = & $importScript $workbook @importOptions -CheckExisting
    Assert-Equal 2 $checked.ComptesExistants "The preview did not recognize both existing accounts."

    $result = & $importScript $workbook @importOptions -Apply
    Assert-Equal 2 $result.ComptesCréés "Import did not create both new users."
    Assert-True (-not $result.Interrompu) "The import unexpectedly stopped."
    Assert-Equal 2 $result.Credentials.Count "The import did not return the two temporary credentials."
    Assert-Equal 2 (@($result.Credentials | ForEach-Object { $_.GetNetworkCredential().Password } | Sort-Object -Unique).Count) "Employees must receive different temporary passwords."
    $directory = @([IO.File]::ReadAllText($usersPath) | ConvertFrom-Json)
    $user = $directory | Where-Object employeeCode -eq "000765430"
    Assert-Equal "Anne-Marie DE LA RIVE" $user.displayName "Compound surname was parsed incorrectly."
    Assert-Equal "DE LA RIVE" $user.gc179Profile.surname "GC179 surname was parsed incorrectly."
    Assert-Equal "055 210 001" $user.gc179Profile.pri "The numerically stored CIDP lost its leading zero."
    Assert-Equal "04" $user.gc179Profile.subGroup "The numeric subgroup lost its padding."
    Assert-Equal "02" $user.gc179Profile.level "The numeric step lost its padding."
    Assert-Equal $true $user.gc179Profile.compressedWorkWeek "OUI was not stored as a compressed schedule."
    Assert-Equal "employee" $user.role "The imported user received inappropriate permissions."
    Assert-Equal $true $user.mustChangePassword "The temporary password does not have to be changed."
    $regularUser = $directory | Where-Object employeeCode -eq "000765432"
    Assert-Equal $false $regularUser.gc179Profile.compressedWorkWeek "NON was not stored as a regular schedule."
    Assert-Equal $true ($directory | Where-Object employeeCode -eq $archivedCode).disabled "A rerunnable import must not reactivate archives."
    $afterImport = [IO.File]::ReadAllText($usersPath)
    $again = & $importScript $workbook @importOptions -Apply
    Assert-Equal 0 $again.ComptesCréés "Rerunning the importer should not recreate users."
    Assert-Equal $afterImport ([IO.File]::ReadAllText($usersPath)) "Rerunning the importer changed existing profiles."

    Write-Host "Admin server HTTP integration passed: entry mutations, Excel employee import, preview and existing account protection."
}
finally {
    $env:SAPHIR_INSTANCE_TOKEN = $previousInstanceToken
    $env:SAPHIR_PERFORMANCE_TRACE = $previousTraceFlag
    if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
        try {
            Invoke-TestHttpRequest `
                -Method "POST" `
                -Uri "$baseUri/__saphir/control/shutdown" `
                -Headers @{ "X-SAPHIR-Control-Token" = $instanceToken } `
                -TimeoutMs 3000 | Out-Null
            $serverProcess.WaitForExit(3000) | Out-Null
        }
        catch {
            # The process is still scoped to this temporary test runtime.
        }
    }
    if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
        Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
