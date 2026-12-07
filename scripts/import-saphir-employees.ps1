#requires -Version 5.1
<#
.SYNOPSIS
    Valide un classeur .xlsx et crée des comptes Employé dans SAPHIR avec -Apply.
.DESCRIPTION
    La rangée 1 est ignorée. Les en-têtes sont à la rangée 2. L'import
    commence à la rangée 3. Par défaut, aucune connexion ni modification.
    -CheckExisting consulte aussi les comptes actifs et archivés de SAPHIR.
    Avec -Apply, lancez d'abord SAPHIR et connectez-vous comme super admin
    lorsque le script le demande. Sur une ancienne version de SAPHIR,
    -AllowLegacyServer autorise l'import après vérification du répertoire.
    Dans ce cas, ne créez ni n'archivez ces mêmes comptes en parallèle.
.EXAMPLE
    .\scripts\import-saphir-employees.ps1 -WorkbookPath 'C:\Import\Employés.xlsx'
.EXAMPLE
    $resultat = .\scripts\import-saphir-employees.ps1 -WorkbookPath 'C:\Import\Employés.xlsx' -Apply
    $comptes = Import-Clixml -LiteralPath $resultat.CredentialPath
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$WorkbookPath,
    [string]$SheetName,
    [uri]$BaseUrl = "http://localhost:8081/",
    [PSCredential]$Credential,
    [switch]$CheckExisting,
    [switch]$Apply,
    [switch]$AllowLegacyServer,
    [switch]$SessionOnly
)

$ErrorActionPreference = "Stop"

function Read-EmployeeImportXml {
    param($Archive, [string]$Part)
    $entry = $Archive.GetEntry($Part)
    if ($null -eq $entry -or $entry.Length -gt 32MB) { throw "Partie Excel manquante ou trop volumineuse : $Part." }
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 32MB
    $stream = $entry.Open()
    try {
        $reader = [System.Xml.XmlReader]::Create($stream, $settings)
        try {
            $xml = [xml]::new()
            $xml.XmlResolver = $null
            $xml.Load($reader)
            return ,$xml
        }
        finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-EmployeeImportPart {
    param($Relationship)
    if ($null -eq $Relationship -or $Relationship.GetAttribute("TargetMode") -eq "External") {
        throw "Cette feuille ne pointe pas vers une partie interne du classeur."
    }
    $target = $Relationship.GetAttribute("Target")
    if (-not $target -or $target -match '[:\\?#%]') { throw "Chemin Excel non pris en charge." }
    $part = [uri]::new([uri]"https://workbook.invalid/xl/workbook.xml", $target)
    if ($part.Host -ne "workbook.invalid") { throw "Chemin Excel externe non pris en charge." }
    return $part.AbsolutePath.TrimStart("/")
}

function Get-EmployeeImportCell {
    param($Node, [string[]]$SharedStrings)
    $type = $Node.GetAttribute("t")
    $value = $Node.SelectSingleNode("./*[local-name()='v']")
    $valueText = if ($null -ne $value) { $value.InnerText } else { "" }
    if ($type -eq "s") {
        $index = 0
        if (-not [int]::TryParse($valueText, [ref]$index) -or $index -lt 0 -or $index -ge $SharedStrings.Count) {
            throw "Index de texte Excel invalide dans la cellule $($Node.GetAttribute('r'))."
        }
        $valueText = $SharedStrings[$index]
    }
    elseif ($type -eq "inlineStr") {
        $valueText = ($Node.SelectNodes("./*[local-name()='is']/*[local-name()='t'] | ./*[local-name()='is']/*[local-name()='r']/*[local-name()='t']") |
            ForEach-Object { $_.InnerText }) -join ""
    }
    return [PSCustomObject]@{
        Text = ([string]$valueText).Trim()
        Type = $type
        Formula = $null -ne $Node.SelectSingleNode("./*[local-name()='f']")
    }
}

function Get-EmployeeImportHeaderKey {
    param([string]$Text)
    $key = (($Text.Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', '').ToUpperInvariant() -replace '[^A-Z0-9]+', ' ').Trim()
    switch -Regex ($key) {
        '^NOM (DE FAMILLE (ET )?)?PRENOMS?$|^NOM COMPLET$|^NOM$' { 'Name'; break }
        '^SIGRH$' { 'Code'; break }
        '^(CIDP|PRI)$' { 'Pri'; break }
        '^GROUPE$' { 'Group'; break }
        '^SOUS ?GROUPE$' { 'SubGroup'; break }
        '^(ECHELON|NIVEAU)$' { 'Level'; break }
        '^(TEMPS|HORAIRE) COMPRIME$' { 'Compressed'; break }
        '^HORAIRE VARIABLE( ADT)?$' { 'Compressed'; break }
    }
}

function ConvertTo-EmployeeImportNumber {
    param($Cell, [int]$Width, [string]$Label)
    $value = [string]$Cell.Text
    if ($Cell.Type -in @("", "n")) {
        # Excel stores numbers without any display padding. Identifiers have
        # a fixed width, so padding is safe here after checking the raw value.
        $number = [decimal]0
        if (-not [decimal]::TryParse($value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or
            $number -lt 0 -or $number -ne [decimal]::Truncate($number) -or $number -ge [math]::Pow(10, $Width)) {
            throw "$Label doit être un entier de $Width chiffres au maximum."
        }
        $value = $number.ToString("0", [Globalization.CultureInfo]::InvariantCulture)
    }
    elseif ($Cell.Type -in @("s", "str", "inlineStr")) {
        if ($Width -eq 9) { $value = $value -replace '\s+', '' }
        $minLength = if ($Width -eq 9) { 9 } else { 1 }
        if ($value -notmatch '^[0-9]+$' -or $value.Length -lt $minLength -or $value.Length -gt $Width) {
            throw "$Label : utilise $Width chiffres. Garde les zéros initiaux dans les cellules texte."
        }
    }
    else { throw "$Label doit être un identifiant numérique ou du texte." }
    if ($Width -eq 9 -and $value -match '^0+$') { throw "$Label ne peut pas être composé uniquement de zéros." }
    return $value.PadLeft($Width, '0')
}

function Split-EmployeeImportName {
    param([string]$Text)
    $clean = ($Text.Normalize([Text.NormalizationForm]::FormC) -replace '\s+', ' ').Trim()
    $surname = ""; $givenName = ""
    if ($clean -match '^([^,]+),([^,]+)$') {
        $surname = $Matches[1].Trim(); $givenName = $Matches[2].Trim()
    }
    else {
        $tokens = @($clean -split ' ')
        $boundary = if ($tokens.Count -eq 2) { 1 } else { 0 }
        if ($tokens.Count -gt 2 -and $tokens[0] -cmatch '\p{Lu}' -and $tokens[0] -ceq $tokens[0].ToUpperInvariant()) {
            for ($i = 1; $i -lt $tokens.Count; $i++) {
                if ($tokens[$i] -cne $tokens[$i].ToUpperInvariant()) { $boundary = $i; break }
            }
        }
        if ($boundary -gt 0) {
            $surname = $tokens[0..($boundary - 1)] -join " "
            $givenName = $tokens[$boundary..($tokens.Count - 1)] -join " "
        }
    }
    $namePattern = '^[\p{L}][\p{L}\p{M} .\u0027\u2019\p{Pd}]*$'
    if ($surname -notmatch $namePattern -or $givenName -notmatch $namePattern) {
        throw "Nom ambigu ou invalide. Utilise « NOM DE FAMILLE, Prénom » pour séparer clairement les deux."
    }
    return @{ Surname = $surname; GivenName = $givenName }
}

function Read-EmployeeImportWorkbook {
    param([string]$Path, [string]$Tab)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $workbook = Read-EmployeeImportXml $archive "xl/workbook.xml"
        $relationsXml = Read-EmployeeImportXml $archive "xl/_rels/workbook.xml.rels"
        $relations = @{}
        $stringsRelationship = $null
        foreach ($relation in $relationsXml.DocumentElement.ChildNodes) {
            if ($relation.LocalName -ne "Relationship") { continue }
            $relations[$relation.GetAttribute("Id")] = $relation
            if ($relation.GetAttribute("Type").EndsWith("/sharedStrings")) { $stringsRelationship = $relation }
        }
        $tabs = @($workbook.SelectNodes("/*/*[local-name()='sheets']/*[local-name()='sheet']") | Where-Object {
            $id = $_.SelectSingleNode("@*[local-name()='id']").Value
            $relations.ContainsKey($id) -and $relations[$id].GetAttribute("Type").EndsWith("/worksheet")
        })
        $sheet = if ($Tab) { $tabs | Where-Object { $_.GetAttribute("name") -eq $Tab } | Select-Object -First 1 } else { $tabs | Select-Object -First 1 }
        if ($null -eq $sheet) { throw "Feuille Excel introuvable. Vérifie le nom indiqué avec -SheetName." }
        $sheetId = $sheet.SelectSingleNode("@*[local-name()='id']").Value
        $sheetXml = Read-EmployeeImportXml $archive (Get-EmployeeImportPart $relations[$sheetId])
        $sharedStrings = @()
        if ($null -ne $stringsRelationship) {
            $stringXml = Read-EmployeeImportXml $archive (Get-EmployeeImportPart $stringsRelationship)
            $sharedStrings = @(foreach ($item in $stringXml.SelectNodes("/*/*[local-name()='si']")) {
                ($item.SelectNodes("./*[local-name()='t'] | ./*[local-name()='r']/*[local-name()='t']") | ForEach-Object { $_.InnerText }) -join ""
            })
        }
        $sheetRows = $sheetXml.SelectNodes("/*/*[local-name()='sheetData']/*[local-name()='row']")
        $headers = @{}
        $headerRow = $sheetXml.SelectSingleNode("/*/*[local-name()='sheetData']/*[local-name()='row'][@r='2']")
        if ($null -eq $headerRow) { throw "La rangée 2 doit contenir les en-têtes." }
        foreach ($node in $headerRow.SelectNodes("./*[local-name()='c']")) {
            $cell = Get-EmployeeImportCell $node $sharedStrings
            $key = Get-EmployeeImportHeaderKey $cell.Text
            if (-not $key) { continue }
            if ($cell.Formula -or $headers.ContainsValue($key)) { throw "En-tête ambigu dans la cellule $($node.GetAttribute('r'))." }
            $headers[($node.GetAttribute("r") -replace '[0-9]+$', '')] = $key
        }
        $requiredHeaders = [ordered]@{
            Name = "NOM DE FAMILLE prénom"
            Code = "SIGRH"
            Pri = "CIDP"
            Group = "GROUPE"
            SubGroup = "SOUS GROUPE"
            Level = "ÉCHELON"
            Compressed = "HORAIRE VARIABLE (ADT) ou TEMPS COMPRIMÉ"
        }
        $missingHeaders = @($requiredHeaders.Keys | Where-Object { -not $headers.ContainsValue($_) } |
            ForEach-Object { $requiredHeaders[$_] })
        if ($missingHeaders.Count -gt 0) {
            throw "Rangée 2 : en-têtes manquants ou non reconnus : $($missingHeaders -join ', ')."
        }
        $rows = [System.Collections.Generic.List[object]]::new()
        $issues = [System.Collections.Generic.List[object]]::new()
        $seenCodes = @{}
        $seenPri = @{}
        foreach ($row in $sheetRows) {
            $rowNumber = [int]$row.GetAttribute("r")
            if ($rowNumber -lt 3) { continue }
            $fields = @{}
            try {
                foreach ($node in $row.SelectNodes("./*[local-name()='c']")) {
                    $column = $node.GetAttribute("r") -replace '[0-9]+$', ''
                    if ($headers.ContainsKey($column)) { $fields[$headers[$column]] = Get-EmployeeImportCell $node $sharedStrings }
                }
                if (-not ($fields.Values | Where-Object { $_.Text -or $_.Formula -or $_.Type -eq "e" })) { continue }
                foreach ($key in $headers.Values) {
                    $cell = $fields[$key]
                    if ($null -eq $cell -or -not $cell.Text -or $cell.Type -eq "e" -or $cell.Formula) {
                        $column = ($headers.GetEnumerator() | Where-Object Value -eq $key).Key
                        throw "Cellule ${column}${rowNumber} : valeur manquante, erreur Excel ou formule. Inscris une valeur fixe."
                    }
                }
                $code = ConvertTo-EmployeeImportNumber $fields.Code 9 "SIGRH"
                $pri = ConvertTo-EmployeeImportNumber $fields.Pri 9 "CIDP"
                $name = Split-EmployeeImportName $fields.Name.Text
                $group = $fields.Group.Text.ToUpperInvariant()
                if ($group -notmatch '^[A-Z]{1,6}$') { throw "Groupe : de 1 à 6 lettres, sans chiffre." }
                $subGroup = ConvertTo-EmployeeImportNumber $fields.SubGroup 2 "Sous-groupe"
                $level = ConvertTo-EmployeeImportNumber $fields.Level 2 "Échelon"
                switch ($fields.Compressed.Text.ToUpperInvariant()) {
                    { $_ -in @("OUI", "YES", "VRAI", "TRUE", "1") } { $compressed = $true }
                    { $_ -in @("NON", "NO", "FAUX", "FALSE", "0") } { $compressed = $false }
                    default { throw "Horaire variable (ADT) / temps comprimé : indique OUI ou NON." }
                }
                if ($seenCodes.ContainsKey($code)) { throw "SIGRH en double (déjà à la rangée $($seenCodes[$code]))." }
                if ($seenPri.ContainsKey($pri)) { throw "CIDP en double (déjà à la rangée $($seenPri[$pri]))." }
                $seenCodes[$code] = $rowNumber
                $seenPri[$pri] = $rowNumber
                $rows.Add([PSCustomObject]@{
                    Row = $rowNumber
                    Account = @{
                        code = $code
                        name = "$($name.GivenName) $($name.Surname)"
                        role = "employee"
                        timeEntryTypes = @("overtime")
                        mustChangePassword = $true
                        createOnly = $true
                        gc179Profile = @{
                            surname = $name.Surname; givenName = $name.GivenName; pri = $pri
                            initials = "$($name.GivenName.Substring(0, 1)).$($name.Surname.Substring(0, 1))".ToUpperInvariant()
                            group = $group; subGroup = $subGroup; level = $level; compressedWorkWeek = $compressed
                        }
                    }
                })
            }
            catch { $issues.Add([PSCustomObject]@{ Rangée = $rowNumber; Problème = $_.Exception.Message }) }
        }
        return [PSCustomObject]@{ Sheet = $sheet.GetAttribute("name"); Rows = $rows.ToArray(); Issues = $issues.ToArray() }
    }
    finally { $archive.Dispose() }
}

function Invoke-EmployeeImportRequest {
    param($Client, [string]$Method, [string]$Path, $Body, [string]$Token)
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $Path)
    try {
        if ($Token) { $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new("Bearer", $Token) }
        if ($null -ne $Body -or $Method -eq "POST") {
            $json = if ($null -ne $Body) { ConvertTo-Json -InputObject $Body -Depth 8 -Compress } else { "{}" }
            $request.Content = [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, "application/json")
        }
        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
        try {
            if (-not $response.IsSuccessStatusCode) {
                throw "HTTP $([int]$response.StatusCode)"
            }
            $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult().Trim()
            if (-not $json -or $json[0] -notin @('{', '[')) { throw "Réponse SAPHIR inattendue." }
            $supportsCreateOnly = $response.Headers.Contains("X-SAPHIR-Employee-Create-Only") -and
                $response.Headers.GetValues("X-SAPHIR-Employee-Create-Only") -contains "1"
            return [PSCustomObject]@{
                Data = ($json | ConvertFrom-Json)
                IsArray = $json[0] -eq '['
                SupportsCreateOnly = $supportsCreateOnly
            }
        }
        finally { $response.Dispose() }
    }
    finally { $request.Dispose() }
}

$file = Get-Item -LiteralPath $WorkbookPath
if ($file.PSIsContainer -or $file.Extension -ne ".xlsx") { throw "Enregistre ton classeur au format .xlsx avant l'import." }
$book = Read-EmployeeImportWorkbook $file.FullName $SheetName
if ($book.Issues.Count -gt 0) {
    $book.Issues | Format-Table -AutoSize -Wrap | Out-Host
    throw "Corrige les $($book.Issues.Count) rangée(s) signalée(s). Aucun compte n'a été créé."
}
if ($book.Rows.Count -eq 0) { throw "Aucune entrée trouvée à partir de la rangée 3." }
Write-Host "Feuille : $($book.Sheet). Lignes valides : $($book.Rows.Count)."

$existing = @{}
$existingPri = @{}
$created = [System.Collections.Generic.List[PSCredential]]::new()
$failures = [System.Collections.Generic.List[object]]::new()
$passwordPath = $null
$client = $null
$token = ""
try {
    if ($Apply -or $CheckExisting) {
        if (-not $BaseUrl.IsAbsoluteUri -or $BaseUrl.Scheme -ne "http" -or -not $BaseUrl.IsLoopback -or
            $BaseUrl.AbsolutePath -ne "/" -or $BaseUrl.Query -or $BaseUrl.Fragment -or $BaseUrl.UserInfo) {
            throw "Utilise uniquement l'adresse locale de SAPHIR, par exemple http://localhost:8081/."
        }
        if (-not $Credential) {
            $username = Read-Host "Identifiant du super admin SAPHIR"
            $secret = Read-Host "Mot de passe" -AsSecureString
            $Credential = [PSCredential]::new($username, $secret)
        }
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.UseProxy = $false
        $handler.UseCookies = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $client.BaseAddress = $BaseUrl
        $client.Timeout = [TimeSpan]::FromSeconds(120)
        try {
            $login = (Invoke-EmployeeImportRequest $client POST "auth/login" @{
                username = $Credential.UserName; password = $Credential.GetNetworkCredential().Password
            }).Data
        }
        catch { throw "Connexion à SAPHIR impossible. Vérifie que le lanceur indique En ligne et vérifie tes identifiants. $($_.Exception.Message)" }
        $token = [string]$login.token
        if (-not $token -or $login.user.role -ne "superAdmin" -or $login.user.mustChangePassword -ne $false) {
            throw "Connecte-toi avec un compte super admin dont le mot de passe temporaire a déjà été changé."
        }
        $directory = Invoke-EmployeeImportRequest $client GET "employees?scope=all&includeStats=false" -Token $token
        if (-not $directory.IsArray) { throw "SAPHIR n'a pas retourné le répertoire des comptes." }
        if ($Apply -and -not $directory.SupportsCreateOnly) {
            if (-not $AllowLegacyServer) {
                throw "Cette version de SAPHIR ne garantit pas une création sans réactivation. Mets SAPHIR à jour ou, sans gestion de comptes en parallèle, relance avec -Apply -AllowLegacyServer."
            }
            Write-Warning "Ancienne version SAPHIR : ne crée ni n'archive ces mêmes comptes en même temps que l'import."
        }
        foreach ($employee in $directory.Data) {
            if (-not $employee) { continue }
            if (-not $employee.code -or $employee.archived -isnot [bool]) { throw "Répertoire SAPHIR incomplet. Aucun compte n'a été créé." }
            $existingCode = [string]$employee.code
            if ($existingCode -match '^[0-9]{1,9}$') { $existingCode = $existingCode.PadLeft(9, '0') }
            $existing[$existingCode] = if ($employee.archived) { "Archivé, ignoré" } else { "Existant, ignoré" }
            $pri = ([string]$employee.gc179Profile.pri) -replace '\s+', ''
            if ($pri -match '^[0-9]{9}$') {
                if (-not $existingPri.ContainsKey($pri)) { $existingPri[$pri] = @() }
                $existingPri[$pri] += $existingCode
            }
        }
    }

    $conflicts = @($book.Rows | Where-Object {
        -not $existing.ContainsKey($_.Account.code) -and $existingPri.ContainsKey($_.Account.gc179Profile.pri)
    })
    if ($conflicts.Count -gt 0) {
        $numbers = ($conflicts.Row -join ", ")
        throw "Rangée(s) $numbers : le CIDP est déjà associé à un autre SIGRH dans SAPHIR. Aucun compte n'a été créé."
    }
    $plan = foreach ($row in $book.Rows) {
        $profile = $row.Account.gc179Profile
        [PSCustomObject]@{
            Rangée = $row.Row
            Nom = $row.Account.name
            Classification = "$($profile.group)-$($profile.subGroup), échelon $($profile.level)"
            Comprimé = if ($profile.compressedWorkWeek) { "Oui" } else { "Non" }
            Statut = if ($existing.ContainsKey($row.Account.code)) { $existing[$row.Account.code] }
                elseif ($Apply -or $CheckExisting) { "À créer" } else { "Valide (SAPHIR non vérifié)" }
        }
    }
    $plan | Format-Table -AutoSize -Wrap | Out-Host
    $pending = @($book.Rows | Where-Object { -not $existing.ContainsKey($_.Account.code) })
    if ($Apply -and $pending.Count -gt 0) {
        if (-not $SessionOnly -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            $local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
            if (-not $local) { throw "Dossier local introuvable. Aucun compte n'a été créé." }
            $folder = Join-Path $local "SAPHIR\imports"
            [void][IO.Directory]::CreateDirectory($folder)
            $passwordPath = Join-Path $folder ("comptes-" + [guid]::NewGuid().ToString("N") + ".clixml")
            # Verify local write access before creating any accounts.
            Export-Clixml -LiteralPath $passwordPath -InputObject @()
        }
        foreach ($row in $pending) {
            try {
                $reply = (Invoke-EmployeeImportRequest $client POST "employees" $row.Account $token).Data
                if ($reply.employeeCode -ne $row.Account.code -or -not $reply.temporaryPassword -or
                    ($reply.createdAccount -ne $true -and $reply.reactivatedAccount -ne $true)) {
                    throw "SAPHIR n'a pas confirmé la création du compte."
                }
                $created.Add([PSCredential]::new($row.Account.code, (ConvertTo-SecureString ([string]$reply.temporaryPassword) -AsPlainText -Force)))
                if ($passwordPath) { Export-Clixml -LiteralPath $passwordPath -InputObject $created.ToArray() }
                if ($reply.reactivatedAccount -eq $true) {
                    throw "SAPHIR a réactivé un compte archivé après la vérification du répertoire. Vérifie la situation avant de poursuivre."
                }
                if ($reply.warnings) { Write-Warning "Rangée $($row.Row) : compte créé; SAPHIR signale un problème secondaire (consulte ses journaux)." }
                Write-Host "Rangée $($row.Row) : compte créé."
            }
            catch {
                $failures.Add([PSCustomObject]@{ Rangée = $row.Row; Problème = $_.Exception.Message })
                Write-Warning "Import interrompu à la rangée $($row.Row). Vérifie cette rangée dans Personnel avant de relancer. Aucun nouvel essai automatique."
                break
            }
        }
    }
}
finally {
    if ($token -and $client) {
        try { $null = Invoke-EmployeeImportRequest $client POST "auth/logout" -Token $token }
        catch { Write-Warning "Impossible de fermer la session du script." }
    }
    if ($client) { $client.Dispose() }
}

[PSCustomObject]@{
    Mode = if ($Apply) { "Import" } else { "Aperçu" }
    LignesValides = $book.Rows.Count
    ComptesExistants = $book.Rows.Count - $pending.Count
    ComptesCréés = $created.Count
    Interrompu = $failures.Count -gt 0
    Erreurs = $failures.ToArray()
    CredentialPath = $passwordPath
    Credentials = $created.ToArray()
}
