#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command -Name Get-FileHash -ErrorAction SilentlyContinue)) {
    function Get-FileHash {
        param(
            [Parameter(Mandatory = $true)][string]$LiteralPath,
            [Parameter(Mandatory = $true)][ValidateSet('SHA1', 'SHA256', 'SHA512')][string]$Algorithm
        )

        $stream = $null
        $hasher = $null
        try {
            switch ($Algorithm.ToUpperInvariant()) {
                'SHA1'   { $hasher = [System.Security.Cryptography.SHA1]::Create() }
                'SHA256' { $hasher = [System.Security.Cryptography.SHA256]::Create() }
                'SHA512' { $hasher = [System.Security.Cryptography.SHA512]::Create() }
            }
            $stream = [System.IO.File]::OpenRead($LiteralPath)
            $hashBytes = $hasher.ComputeHash($stream)
            return [pscustomobject]@{
                Algorithm = $Algorithm
                Hash = [BitConverter]::ToString($hashBytes).Replace('-', '')
                Path = $LiteralPath
            }
        }
        finally {
            if ($null -ne $stream) { $stream.Dispose() }
            if ($null -ne $hasher) { $hasher.Dispose() }
        }
    }
}

$script:OnlineLookupPerformed = $false
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $scriptRoot 'config.cfg'
$config = $null

function Write-Section {
    param([string]$Title)
    Write-Host ''
    Write-Host ('--- ' + $Title + ' ---') -ForegroundColor Cyan
}

function Get-FabricModMetadata {
    param([Parameter(Mandatory = $true)][string]$Path)

    $zip = $null
    $stream = $null
    $reader = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        $entry = $zip.GetEntry('fabric.mod.json')
        if ($null -eq $entry) { return $null }
        $stream = $entry.Open()
        $reader = New-Object System.IO.StreamReader($stream)
        $metadata = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace([string]$metadata.id) -or
            [string]::IsNullOrWhiteSpace([string]$metadata.version)) { return $null }
        return [pscustomobject]@{
            Id = [string]$metadata.id
            Version = [string]$metadata.version
            Name = [string]$metadata.name
        }
    }
    catch { return $null }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $zip) { $zip.Dispose() }
    }
}

function Test-ModVersionMatch {
    param([string]$ActualVersion, [string]$ExpectedVersion)

    if ([string]::IsNullOrWhiteSpace($ExpectedVersion)) { return $true }
    if ($ActualVersion -ceq $ExpectedVersion) { return $true }
    $pattern = '^' + [regex]::Escape($ExpectedVersion) + '[+_-].*$'
    return ($ActualVersion -cmatch $pattern)
}

function Get-ModIdentity {
    param([Parameter(Mandatory = $true)][System.IO.FileInfo]$File)

    $parts = @($File.Name, [System.IO.Path]::GetFileNameWithoutExtension($File.Name))
    if ($File.Extension -ieq '.jar') {
        $metadata = Get-FabricModMetadata -Path $File.FullName
        if ($null -ne $metadata) {
            $parts += $metadata.Id
            $parts += $metadata.Name
        }
    }
    return $parts
}

function Test-KeywordMatch {
    param([string[]]$IdentityParts, [string[]]$Keywords)
    foreach ($keywordValue in $Keywords) {
        $keyword = [string]$keywordValue
        if ([string]::IsNullOrWhiteSpace($keyword)) { continue }
        foreach ($partValue in $IdentityParts) {
            $part = [string]$partValue
            if (-not [string]::IsNullOrWhiteSpace($part) -and
                $part.IndexOf($keyword, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $true
            }
        }
    }
    return $false
}

function Copy-FilteredFile {
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo]$File,
        [Parameter(Mandatory = $true)][string]$BaseDirectory,
        [Parameter(Mandatory = $true)][string]$DestinationDirectory,
        [string[]]$Keywords = @(),
        [Parameter(Mandatory = $true)][ref]$Counter,
        [string]$SourceLabel = 'file'
    )

    $identity = @(Get-ModIdentity -File $File)
    if (Test-KeywordMatch -IdentityParts $identity -Keywords $Keywords) {
        Write-Host ("Пропущен по ключевому слову ({0}): {1}" -f $SourceLabel, $File.Name) -ForegroundColor Yellow
        return
    }

    $base = $BaseDirectory.TrimEnd([char[]]@([char]92, [char]47))
    $relativePath = $File.FullName.Substring($base.Length).TrimStart([char[]]@([char]92, [char]47))
    $destinationPath = Join-Path $DestinationDirectory $relativePath
    $destinationParent = Split-Path -Parent $destinationPath
    if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
        New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
    }
    if (Test-Path -LiteralPath $destinationPath -PathType Leaf) {
        Write-Host ("Файл с таким именем будет заменён: {0}" -f $relativePath) -ForegroundColor DarkYellow
    }
    Copy-Item -LiteralPath $File.FullName -Destination $destinationPath -Force
    $Counter.Value = [int]$Counter.Value + 1
}


function Get-CurseForgeLoaderType {
    param([string]$Loader)

    if ($Loader -ieq 'fabric') { return 4 }
    throw "Текущая версия EMC Launch Bypass поддерживает только Fabric; указано: '$Loader'."
}

function Invoke-ApiGet {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [hashtable]$Headers = @{},
        [string]$ServiceName = 'API'
    )

    try {
        return Invoke-RestMethod -Method Get -Uri $Uri -Headers $Headers -UserAgent 'EMC-Launch-Bypass/1.0 (mod installer)' -TimeoutSec 45 -ErrorAction Stop
    }
    catch {
        $message = $_.Exception.Message
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $message = ('HTTP {0}: {1}' -f [int]$_.Exception.Response.StatusCode, $message)
        }
        throw "Ошибка запроса к $ServiceName (`'$Uri`'): $message"
    }
}

function Expand-ApiResponseItems {
    param([AllowNull()][object]$Response)

    # Windows PowerShell 5.1 can preserve a JSON root array as one nested
    # Object[] value when it crosses a function boundary. Flatten nested
    # arrays/lists so callers always filter and inspect individual API records.
    $expanded = New-Object 'System.Collections.Generic.List[object]'
    $pending = New-Object 'System.Collections.Generic.Stack[object]'
    if ($null -ne $Response) { $pending.Push($Response) }

    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        if ($null -eq $current) { continue }

        if ($current -is [System.Array] -or
            ($current -is [System.Collections.IList] -and $current -isnot [string])) {
            for ($i = $current.Count - 1; $i -ge 0; $i--) {
                $pending.Push($current[$i])
            }
            continue
        }

        [void]$expanded.Add($current)
    }

    return $expanded.ToArray()
}

function ConvertTo-ApiUtcDateTime {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return [DateTime]::MinValue }

    # Invoke-RestMethod/ConvertFrom-Json may already materialize ISO-8601
    # values as DateTime objects. Handle those without converting them back
    # to locale-dependent strings.
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime() }

    $dateText = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($dateText)) { return [DateTime]::MinValue }

    $parsed = [DateTimeOffset]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([DateTimeOffset]::TryParse(
        $dateText,
        [Globalization.CultureInfo]::InvariantCulture,
        $styles,
        [ref]$parsed
    )) {
        return $parsed.UtcDateTime
    }

    # An unparseable date must not abort the whole mod preparation. It sorts
    # behind every valid API timestamp; if all dates are invalid, callers use
    # the first result returned by the API.
    return [DateTime]::MinValue
}

function Select-LatestApiItem {
    param(
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][string]$DateProperty,
        [string]$ServiceName = 'API'
    )

    # Normalize nested API arrays here as a second line of defense. Without
    # this, $Items[0] could itself be the complete version array, causing
    # property access such as $version.version_number to join every version.
    $Items = @(Expand-ApiResponseItems -Response $Items)
    if ($Items.Count -eq 0) { return $null }

    $datedItems = @(
        foreach ($item in $Items) {
            $dateMember = $item.PSObject.Properties[$DateProperty]
            $dateValue = $null
            if ($null -ne $dateMember) { $dateValue = $dateMember.Value }
            [pscustomobject]@{
                Item = $item
                PublishedUtc = ConvertTo-ApiUtcDateTime -Value $dateValue
            }
        }
    )

    $validDates = @($datedItems | Where-Object { $_.PublishedUtc -gt [DateTime]::MinValue })
    if ($validDates.Count -eq 0) {
        Write-Warning ("{0} returned an unrecognized '{1}' date format; using the first compatible result from the API." -f $ServiceName, $DateProperty)
        return $Items[0]
    }

    return ($validDates | Sort-Object -Property PublishedUtc -Descending | Select-Object -First 1).Item
}

function Test-AllowedDownloadUrl {
    param([string]$Url, [string]$Service)

    try { $downloadUri = [Uri]$Url }
    catch { throw "Сервис $Service вернул некорректную ссылку на скачивание." }
    if (-not $downloadUri.IsAbsoluteUri -or $downloadUri.Scheme -ne 'https') {
        throw "Сервис $Service вернул некорректную ссылку на скачивание."
    }

    $hostName = $downloadUri.DnsSafeHost.ToLowerInvariant()
    if ($Service -eq 'Modrinth' -and $hostName -ne 'cdn.modrinth.com') {
        throw "Modrinth вернул неожиданный домен загрузки: $hostName"
    }
    if ($Service -eq 'CurseForge' -and -not ($hostName.EndsWith('.forgecdn.net') -or $hostName -eq 'forgecdn.net')) {
        throw "CurseForge вернул неожиданный домен загрузки: $hostName"
    }
    return $downloadUri.AbsoluteUri
}

function Get-SafeJarName {
    param([string]$Name, [int]$Index)

    $leaf = [System.IO.Path]::GetFileName($Name)
    if ([string]::IsNullOrWhiteSpace($leaf) -or [System.IO.Path]::GetExtension($leaf) -ine '.jar') {
        throw "Ссылка ведёт не на JAR-файл: '$Name'."
    }
    $safe = [regex]::Replace($leaf, '[^\p{L}\p{Nd}._+()\-]', '_')
    return ('{0:D2}-{1}' -f $Index, $safe)
}

function Test-JarArchive {
    param([Parameter(Mandatory = $true)][string]$Path)

    $archive = $null
    try {
        $archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
        if ($archive.Entries.Count -eq 0) { throw 'Архив не содержит файлов.' }
    }
    catch {
        throw "Загруженный файл не является корректным JAR-архивом: $Path ($($_.Exception.Message))"
    }
    finally {
        if ($null -ne $archive) { $archive.Dispose() }
    }
}

function Get-ModrinthFile {
    param([string]$ProjectUrl, [string]$DestinationDirectory, [int]$Index, [object]$Config)

    $uri = [Uri]$ProjectUrl
    if ($uri.DnsSafeHost -notin @('modrinth.com', 'www.modrinth.com')) {
        throw "Это не ссылка Modrinth: $ProjectUrl"
    }
    $segments = @($uri.AbsolutePath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
    if ($segments.Count -lt 2 -or $segments[0] -notin @('mod', 'plugin')) {
        throw "Ожидается ссылка вида https://modrinth.com/mod/название или /plugin/название; также поддерживается ссылка на конкретную версию: $ProjectUrl"
    }

    $slug = [Uri]::UnescapeDataString($segments[1])
    $headers = @{}
    $version = $null
    $versionId = $null
    if ($segments.Count -ge 4 -and $segments[2] -in @('version', 'versions')) {
        $versionId = [Uri]::UnescapeDataString($segments[3])
    }

    if ($versionId) {
        $apiUri = 'https://api.modrinth.com/v2/project/{0}/version/{1}' -f [Uri]::EscapeDataString($slug), [Uri]::EscapeDataString($versionId)
        $version = Invoke-ApiGet -Uri $apiUri -Headers $headers -ServiceName 'Modrinth'
        if (@($version.game_versions) -notcontains [string]$Config.MinecraftVersion -or @($version.loaders) -notcontains ([string]$Config.ModLoader).ToLowerInvariant()) {
            throw "Выбранная версия Modrinth '$($version.name)' не поддерживает Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader)."
        }
    }
    else {
        $loadersJson = ConvertTo-Json -InputObject @(([string]$Config.ModLoader).ToLowerInvariant()) -Compress
        $versionsJson = ConvertTo-Json -InputObject @([string]$Config.MinecraftVersion) -Compress
        $apiUri = 'https://api.modrinth.com/v2/project/{0}/version?loaders={1}&game_versions={2}&include_changelog=false' -f `
            [Uri]::EscapeDataString($slug), [Uri]::EscapeDataString($loadersJson), [Uri]::EscapeDataString($versionsJson)
        $versionsResponse = Invoke-ApiGet -Uri $apiUri -Headers $headers -ServiceName 'Modrinth'
        $versions = @(Expand-ApiResponseItems -Response $versionsResponse)
        if ($versions.Count -eq 0) {
            throw "Modrinth не вернул версии '$slug' для Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader). Проверь совместимость мода на Modrinth."
        }

        $expectedVersion = [string]$Config.ModLinks[$Index - 1].ExpectedVersion
        if (-not [string]::IsNullOrWhiteSpace($expectedVersion)) {
            $versionPattern = '^' + [regex]::Escape($expectedVersion) + '([+_-].*)?$'
            $matchingVersions = @($versions | Where-Object {
                ([string]$_.version_number -ceq $expectedVersion) -or
                ([string]$_.version_number -cmatch $versionPattern)
            })
            if ($matchingVersions.Count -eq 0) {
                throw "Modrinth не нашёл версию '$expectedVersion' проекта '$slug' для Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader)."
            }
            $versions = $matchingVersions
        }

        # Select the newest compatible version regardless of its release channel
        # (release, beta or alpha). An explicit version in [ModLinks] remains pinned.
        $version = Select-LatestApiItem -Items $versions -DateProperty 'date_published' -ServiceName 'Modrinth'
        if ($null -eq $version) {
            throw "Modrinth не смог выбрать версию '$slug' для Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader)."
        }
    }

    Write-Host ("  Выбрана версия: {0} ({1})" -f [string]$version.version_number, [string]$version.version_type) -ForegroundColor DarkGray

    $files = @($version.files | Where-Object { [System.IO.Path]::GetExtension([string]$_.filename) -ieq '.jar' })
    if ($files.Count -eq 0) { throw "В версии Modrinth '$($version.name)' не найден JAR-файл." }
    $file = $files | Where-Object { $_.primary -eq $true } | Select-Object -First 1
    if ($null -eq $file) { $file = $files | Select-Object -First 1 }

    $downloadUrl = Test-AllowedDownloadUrl -Url ([string]$file.url) -Service 'Modrinth'
    $destinationName = Get-SafeJarName -Name ([string]$file.filename) -Index $Index
    $destinationPath = Join-Path $DestinationDirectory $destinationName
    $cachedEntry = $null
    $cachedFiles = @($Config.CachedFiles)
    if ($cachedFiles.Count -ge $Index) { $cachedEntry = $cachedFiles[$Index - 1] }
    $cachedPath = $null
    if ($null -ne $cachedEntry -and
        -not [string]::IsNullOrWhiteSpace([string]$cachedEntry.ReleaseId) -and
        [string]$cachedEntry.ReleaseId -ceq [string]$version.id -and
        -not [string]::IsNullOrWhiteSpace([string]$Config.CachedDirectory) -and
        -not [string]::IsNullOrWhiteSpace([string]$cachedEntry.FileName)) {
        $cachedPath = Join-Path ([string]$Config.CachedDirectory) ([string]$cachedEntry.FileName)
    }
    if ($cachedPath -and (Test-Path -LiteralPath $cachedPath -PathType Leaf)) {
        Copy-Item -LiteralPath $cachedPath -Destination $destinationPath -Force
        Write-Host '  Релиз не изменился: используется проверенный JAR из кэша.' -ForegroundColor DarkGray
    }
    else {
        Invoke-WebRequest -Method Get -Uri $downloadUrl -OutFile $destinationPath -UseBasicParsing -TimeoutSec 300 -Headers $headers -UserAgent 'EMC-Launch-Bypass/1.0 (mod installer)' -ErrorAction Stop
    }
    Test-JarArchive -Path $destinationPath

    if ($file.hashes.sha512) {
        $actualHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA512).Hash.ToLowerInvariant()
        if ($actualHash -ne ([string]$file.hashes.sha512).ToLowerInvariant()) {
            throw "Контрольная сумма SHA-512 не совпала для $destinationName."
        }
    }
    elseif ($file.hashes.sha1) {
        $actualHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA1).Hash.ToLowerInvariant()
        if ($actualHash -ne ([string]$file.hashes.sha1).ToLowerInvariant()) {
            throw "Контрольная сумма SHA-1 не совпала для $destinationName."
        }
    }

    return [pscustomobject]@{
        SourceUrl = $ProjectUrl
        FileName = $destinationName
        Version = [string]$version.version_number
        ReleaseId = [string]$version.id
        Title = [string]$version.name
        Sha256 = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Length = (Get-Item -LiteralPath $destinationPath).Length
    }
}

function Get-CurseForgeFile {
    param([string]$ProjectUrl, [string]$DestinationDirectory, [int]$Index, [object]$Config)

    $uri = [Uri]$ProjectUrl
    if ($uri.DnsSafeHost -notin @('curseforge.com', 'www.curseforge.com', 'minecraft.curseforge.com')) {
        throw "Это не ссылка CurseForge: $ProjectUrl"
    }
    if ([string]::IsNullOrWhiteSpace([string]$Config.CurseForgeApiKey)) {
        throw 'Для загрузки с CurseForge необходим CurseForgeApiKey в секции [Downloads]. Modrinth работает без API-ключа.'
    }

    $segments = @($uri.AbsolutePath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
    if ($segments.Count -lt 3 -or $segments[0] -ne 'minecraft' -or $segments[1] -ne 'mc-mods') {
        throw "Ожидается ссылка CurseForge вида https://www.curseforge.com/minecraft/mc-mods/название: $ProjectUrl"
    }
    $slug = [Uri]::UnescapeDataString($segments[2])
    $fileId = $null
    for ($i = 3; $i -lt ($segments.Count - 1); $i++) {
        if ($segments[$i] -in @('files', 'download') -and $segments[$i + 1] -match '^\d+$') {
            $fileId = [long]$segments[$i + 1]
            break
        }
    }

    $headers = @{
        'Accept' = 'application/json'
        'x-api-key' = [string]$Config.CurseForgeApiKey
    }
    $searchUri = 'https://api.curseforge.com/v1/mods/search?gameId=432&classId=6&slug={0}&pageSize=50' -f [Uri]::EscapeDataString($slug)
    $search = Invoke-ApiGet -Uri $searchUri -Headers $headers -ServiceName 'CurseForge'
    $mods = @($search.data | Where-Object { ([string]$_.slug).Equals($slug, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($mods.Count -ne 1) {
        throw "CurseForge не смог однозначно определить мод '$slug' по ссылке."
    }
    $modId = [long]$mods[0].id
    $loaderType = Get-CurseForgeLoaderType -Loader ([string]$Config.ModLoader)
    $gameVersionEncoded = [Uri]::EscapeDataString([string]$Config.MinecraftVersion)

    $expectedVersion = [string]$Config.ModLinks[$Index - 1].ExpectedVersion
    $versionPattern = $null
    if (-not [string]::IsNullOrWhiteSpace($expectedVersion)) {
        $versionPattern = '(?i)(^|[^0-9A-Za-z])' + [regex]::Escape($expectedVersion) + '($|[^0-9A-Za-z])'
    }
    $allFiles = @()
    $pageIndex = 0
    $totalCount = 0
    $foundRequestedFile = $false
    do {
        $filesUri = 'https://api.curseforge.com/v1/mods/{0}/files?gameVersion={1}&modLoaderType={2}&pageSize=50&index={3}' -f $modId, $gameVersionEncoded, $loaderType, $pageIndex
        $page = Invoke-ApiGet -Uri $filesUri -Headers $headers -ServiceName 'CurseForge'
        $pageFiles = @($page.data)
        if ($page.pagination -and $page.pagination.totalCount) { $totalCount = [int]$page.pagination.totalCount }
        $allFiles += $pageFiles
        $pageIndex += 50
        if ($fileId -ne $null) {
            $foundRequestedFile = @($allFiles | Where-Object { [long]$_.id -eq [long]$fileId }).Count -gt 0
        }
        else {
            $eligibleFiles = @($allFiles | Where-Object { $_.isAvailable -ne $false })
            if ($null -eq $versionPattern) { $foundRequestedFile = $eligibleFiles.Count -gt 0 }
            else {
                $foundRequestedFile = @($eligibleFiles | Where-Object {
                    ([string]$_.displayName -match $versionPattern) -or ([string]$_.fileName -match $versionPattern)
                }).Count -gt 0
            }
        }
    } while ($pageFiles.Count -gt 0 -and $pageIndex -lt [Math]::Min([Math]::Max($totalCount, 50), 10000) -and -not $foundRequestedFile)

    if ($fileId -ne $null) {
        $file = $allFiles | Where-Object { [long]$_.id -eq [long]$fileId } | Select-Object -First 1
        if ($null -eq $file) {
            throw "Файл CurseForge $fileId не найден среди версий для Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader). Проверь ссылку и совместимость."
        }
    }
    else {
        $candidateFiles = @($allFiles | Where-Object { $_.isAvailable -ne $false })
        if ($null -eq $versionPattern) { $matchingFiles = $candidateFiles }
        else {
            $matchingFiles = @($candidateFiles | Where-Object {
                ([string]$_.displayName -match $versionPattern) -or ([string]$_.fileName -match $versionPattern)
            })
        }
        $file = Select-LatestApiItem -Items $matchingFiles -DateProperty 'fileDate' -ServiceName 'CurseForge'
        if ($null -eq $file) {
            if ($expectedVersion) { throw "CurseForge не нашёл файл версии '$expectedVersion' для '$slug' и Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader)." }
            throw "CurseForge не нашёл совместимый файл для '$slug' и Minecraft $($Config.MinecraftVersion) / $($Config.ModLoader)."
        }
    }

    $downloadUrl = [string]$file.downloadUrl
    if ([string]::IsNullOrWhiteSpace($downloadUrl)) {
        $downloadResponseUri = 'https://api.curseforge.com/v1/mods/{0}/files/{1}/download-url' -f $modId, [long]$file.id
        $downloadResponse = Invoke-ApiGet -Uri $downloadResponseUri -Headers $headers -ServiceName 'CurseForge'
        $downloadUrl = [string]$downloadResponse.data
    }
    $downloadUrl = Test-AllowedDownloadUrl -Url $downloadUrl -Service 'CurseForge'

    $destinationName = Get-SafeJarName -Name ([string]$file.fileName) -Index $Index
    $destinationPath = Join-Path $DestinationDirectory $destinationName
    $cachedEntry = $null
    $cachedFiles = @($Config.CachedFiles)
    if ($cachedFiles.Count -ge $Index) { $cachedEntry = $cachedFiles[$Index - 1] }
    $cachedPath = $null
    if ($null -ne $cachedEntry -and
        -not [string]::IsNullOrWhiteSpace([string]$cachedEntry.ReleaseId) -and
        [string]$cachedEntry.ReleaseId -ceq [string]$file.id -and
        -not [string]::IsNullOrWhiteSpace([string]$Config.CachedDirectory) -and
        -not [string]::IsNullOrWhiteSpace([string]$cachedEntry.FileName)) {
        $cachedPath = Join-Path ([string]$Config.CachedDirectory) ([string]$cachedEntry.FileName)
    }
    if ($cachedPath -and (Test-Path -LiteralPath $cachedPath -PathType Leaf)) {
        Copy-Item -LiteralPath $cachedPath -Destination $destinationPath -Force
        Write-Host '  Релиз не изменился: используется проверенный JAR из кэша.' -ForegroundColor DarkGray
    }
    else {
        Invoke-WebRequest -Method Get -Uri $downloadUrl -OutFile $destinationPath -UseBasicParsing -TimeoutSec 300 -Headers @{} -UserAgent 'EMC-Launch-Bypass/1.0 (mod installer)' -ErrorAction Stop
    }
    Test-JarArchive -Path $destinationPath

    $sha1Hash = $null
    foreach ($hash in @($file.hashes)) {
        if ([int]$hash.algo -eq 1) { $sha1Hash = [string]$hash.value; break }
    }
    if ($sha1Hash) {
        $actualHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA1).Hash.ToLowerInvariant()
        if ($actualHash -ne $sha1Hash.ToLowerInvariant()) { throw "Контрольная сумма SHA-1 не совпала для $destinationName." }
    }

    return [pscustomobject]@{
        SourceUrl = $ProjectUrl
        FileName = $destinationName
        Version = [string]$file.displayName
        ReleaseId = [string]$file.id
        Title = [string]$mods[0].name
        Sha256 = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Length = (Get-Item -LiteralPath $destinationPath).Length
    }
}

function Get-ModLinkManifestKey {
    param([object]$Link)
    return ('{0} {1}: {2}' -f [string]$Link.ModId, [string]$Link.ExpectedVersion, [string]$Link.Url)
}

function Set-ResolvedModLinksFromManifest {
    param([string]$DownloadDirectory, [object]$Config)

    $manifestPath = Join-Path $DownloadDirectory '.emc-download-manifest.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    for ($i = 0; $i -lt @($Config.ModLinks).Count; $i++) {
        $entry = $manifest.Files[$i]
        $link = $Config.ModLinks[$i]
        $link | Add-Member -NotePropertyName ResolvedModId -NotePropertyValue ([string]$entry.ModId) -Force
        $link | Add-Member -NotePropertyName ResolvedVersion -NotePropertyValue ([string]$entry.ExpectedVersion) -Force
    }
}

function Test-DownloadedModsCache {
    param([string]$DownloadDirectory, [object]$Config)

    $links = @($Config.ModLinks)
    if ($links.Count -eq 0) { return $true }
    $marker = Join-Path $DownloadDirectory '.emc-bypass-downloads-managed'
    $manifestPath = Join-Path $DownloadDirectory '.emc-download-manifest.json'
    if (-not (Test-Path -LiteralPath $DownloadDirectory -PathType Container) -or
        -not (Test-Path -LiteralPath $marker -PathType Leaf) -or
        -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $false }

    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ([int]$manifest.Schema -ne 2 -or
            [string]$manifest.MinecraftVersion -ne [string]$Config.MinecraftVersion -or
            [string]$manifest.ModLoader -ne [string]$Config.ModLoader -or
            [bool]$manifest.AllowPrerelease -ne [bool]$Config.AllowPrerelease -or
            @($manifest.Links).Count -ne $links.Count -or
            @($manifest.Files).Count -ne $links.Count) { return $false }

        $cachedJars = @(Get-ChildItem -LiteralPath $DownloadDirectory -File -Recurse -Filter '*.jar' -Force)
        if ($cachedJars.Count -ne $links.Count) { return $false }

        for ($i = 0; $i -lt $links.Count; $i++) {
            $link = $links[$i]
            if ([string]$manifest.Links[$i] -ne (Get-ModLinkManifestKey -Link $link)) { return $false }
            $entry = $manifest.Files[$i]
            if ([string]::IsNullOrWhiteSpace([string]$entry.ModId) -or
                [string]::IsNullOrWhiteSpace([string]$entry.ExpectedVersion) -or
                [string]$entry.SourceUrl -cne [string]$link.Url) { return $false }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and [string]$entry.ModId -ine [string]$link.ModId) { return $false }
            if (-not (Test-ModVersionMatch -ActualVersion ([string]$entry.ExpectedVersion) -ExpectedVersion ([string]$link.ExpectedVersion))) { return $false }

            $fileName = [string]$entry.FileName
            if ([string]::IsNullOrWhiteSpace($fileName) -or [System.IO.Path]::GetFileName($fileName) -cne $fileName) { return $false }
            $filePath = Join-Path $DownloadDirectory $fileName
            if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { return $false }
            $fileInfo = Get-Item -LiteralPath $filePath
            if ([long]$fileInfo.Length -ne [long]$entry.Length) { return $false }
            $hash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($hash -ne [string]$entry.Sha256) { return $false }
            $metadata = Get-FabricModMetadata -Path $filePath
            if ($null -eq $metadata -or $metadata.Id -ine [string]$entry.ModId -or
                $metadata.Version -cne [string]$entry.ExpectedVersion) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Sync-LinkedMods {
    param([string]$DownloadDirectory, [object]$Config, [switch]$Offline)

    $links = @($Config.ModLinks)
    if ($links.Count -eq 0) {
        if (Test-Path -LiteralPath $DownloadDirectory -PathType Container) {
            $marker = Join-Path $DownloadDirectory '.emc-bypass-downloads-managed'
            if (Test-Path -LiteralPath $marker -PathType Leaf) {
                Remove-Item -LiteralPath $DownloadDirectory -Recurse -Force
            }
        }
        return
    }

    if ($Offline) {
        if (-not (Test-DownloadedModsCache -DownloadDirectory $DownloadDirectory -Config $Config)) {
            throw 'Кулдаун активен, а локальный кэш не содержит требуемые версии модов. Сетевой запрос не выполнялся. Дождись окончания кулдауна или установи UpdateCheckCooldown = 0.'
        }
        Set-ResolvedModLinksFromManifest -DownloadDirectory $DownloadDirectory -Config $Config
        Write-Host 'Кулдаун активен: используются проверенные версии из локального кэша; сетевые запросы не выполнялись.' -ForegroundColor Yellow
        return
    }

    $previousCacheIsValid = Test-DownloadedModsCache -DownloadDirectory $DownloadDirectory -Config $Config
    $previousManifest = $null
    if ($previousCacheIsValid) {
        $previousManifest = Get-Content -LiteralPath (Join-Path $DownloadDirectory '.emc-download-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $Config | Add-Member -NotePropertyName CachedFiles -NotePropertyValue @($previousManifest.Files) -Force
        $Config | Add-Member -NotePropertyName CachedDirectory -NotePropertyValue $DownloadDirectory -Force
    }
    else {
        $Config | Add-Member -NotePropertyName CachedFiles -NotePropertyValue @() -Force
        $Config | Add-Member -NotePropertyName CachedDirectory -NotePropertyValue '' -Force
    }

    $tempDirectory = Join-Path $scriptRoot ('.DownloadedMods.tmp-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null
    $manifestFiles = @()
    try {
        Write-Section 'Загрузка модов по ссылкам'
        for ($i = 0; $i -lt $links.Count; $i++) {
            $link = $links[$i]
            $projectUrl = [string]$link.Url
            if ($projectUrl -match '^https://(www\.)?modrinth\.com/') {
                $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$link.ExpectedVersion)) { 'latest' } else { [string]$link.ExpectedVersion }
                Write-Host ('[{0}/{1}] Modrinth: {2} [{3}]' -f ($i + 1), $links.Count, $projectUrl, $versionLabel)
                $downloadInfo = Get-ModrinthFile -ProjectUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1) -Config $Config
            }
            elseif ($projectUrl -match '^https://(www\.|minecraft\.)?curseforge\.com/') {
                $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$link.ExpectedVersion)) { 'latest' } else { [string]$link.ExpectedVersion }
                Write-Host ('[{0}/{1}] CurseForge: {2} [{3}]' -f ($i + 1), $links.Count, $projectUrl, $versionLabel)
                $downloadInfo = Get-CurseForgeFile -ProjectUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1) -Config $Config
            }
            else {
                throw "Неподдерживаемая ссылка. Разрешены только страницы модов Modrinth и CurseForge: $projectUrl"
            }

            $downloadPath = Join-Path $tempDirectory ([string]$downloadInfo.FileName)
            $metadata = Get-FabricModMetadata -Path $downloadPath
            if ($null -eq $metadata) {
                throw "В загруженном JAR не найден корректный fabric.mod.json: $($downloadInfo.FileName)"
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and $metadata.Id -ine [string]$link.ModId) {
                throw "Mod ID не совпадает: в config.cfg указано '$($link.ModId)', а в fabric.mod.json найдено '$($metadata.Id)' ($($downloadInfo.FileName))."
            }
            if (-not (Test-ModVersionMatch -ActualVersion $metadata.Version -ExpectedVersion ([string]$link.ExpectedVersion))) {
                throw "Версия мода не совпадает: для '$($link.ModId)' указано '$($link.ExpectedVersion)', а в fabric.mod.json найдено '$($metadata.Version)'. Проверь версию в config.cfg и ссылку."
            }
            $downloadInfo | Add-Member -NotePropertyName ModId -NotePropertyValue $metadata.Id
            $downloadInfo | Add-Member -NotePropertyName ExpectedVersion -NotePropertyValue $metadata.Version
            Write-Host ('  Загружен: {0} ({1} {2})' -f $downloadInfo.FileName, $metadata.Id, $metadata.Version) -ForegroundColor Green
            $manifestFiles += $downloadInfo
        }

        $resolvedDuplicates = @($manifestFiles | Group-Object { [string]$_.ModId } | Where-Object { $_.Count -gt 1 })
        if ($resolvedDuplicates.Count -gt 0) {
            throw ('Несколько ссылок в [ModLinks] указывают на один Fabric mod ID: ' + (($resolvedDuplicates | ForEach-Object { $_.Name }) -join ', '))
        }

        Set-Content -LiteralPath (Join-Path $tempDirectory '.emc-bypass-downloads-managed') -Value 'Managed by EMC Launch Bypass.' -Encoding ASCII
        $manifest = [pscustomobject]@{
            Schema = 2
            MinecraftVersion = [string]$Config.MinecraftVersion
            ModLoader = [string]$Config.ModLoader
            AllowPrerelease = [bool]$Config.AllowPrerelease
            Links = @($links | ForEach-Object { Get-ModLinkManifestKey -Link $_ })
            Files = @($manifestFiles)
            DownloadedAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $tempDirectory '.emc-download-manifest.json') -Encoding UTF8

        # When the resolved JAR payloads are unchanged, keep the existing cache files and
        # refresh only the manifest. This avoids needless downloads and preserves timestamps.
        $samePayloads = $previousCacheIsValid
        if ($samePayloads) {
            for ($i = 0; $i -lt $manifestFiles.Count; $i++) {
                $oldEntry = $previousManifest.Files[$i]
                $newEntry = $manifestFiles[$i]
                if ([string]$oldEntry.FileName -cne [string]$newEntry.FileName -or
                    [string]$oldEntry.SourceUrl -cne [string]$newEntry.SourceUrl -or
                    [string]$oldEntry.ModId -cne [string]$newEntry.ModId -or
                    [string]$oldEntry.ExpectedVersion -cne [string]$newEntry.ExpectedVersion -or
                    [long]$oldEntry.Length -ne [long]$newEntry.Length -or
                    [string]$oldEntry.Sha256 -cne [string]$newEntry.Sha256) {
                    $samePayloads = $false
                    break
                }
            }
        }
        if ($samePayloads) {
            Remove-Item -LiteralPath $tempDirectory -Recurse -Force
            $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $DownloadDirectory '.emc-download-manifest.json') -Encoding UTF8
            Set-ResolvedModLinksFromManifest -DownloadDirectory $DownloadDirectory -Config $Config
            $script:OnlineLookupPerformed = $true
            Write-Host 'Новые версии не обнаружены. Существующие JAR оставлены без повторной загрузки.' -ForegroundColor Green
            return
        }

        if (Test-Path -LiteralPath $DownloadDirectory -PathType Container) {
            $oldMarker = Join-Path $DownloadDirectory '.emc-bypass-downloads-managed'
            if (Test-Path -LiteralPath $oldMarker -PathType Leaf) {
                Remove-Item -LiteralPath $DownloadDirectory -Recurse -Force
            }
            else {
                $backup = $DownloadDirectory + '.backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
                Move-Item -LiteralPath $DownloadDirectory -Destination $backup
                Write-Host "Папка без маркера сохранена: $backup" -ForegroundColor Yellow
            }
        }
        Move-Item -LiteralPath $tempDirectory -Destination $DownloadDirectory
        Set-ResolvedModLinksFromManifest -DownloadDirectory $DownloadDirectory -Config $Config
        $script:OnlineLookupPerformed = $true
    }
    catch {
        if (Test-Path -LiteralPath $tempDirectory -PathType Container) {
            Remove-Item -LiteralPath $tempDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Import-LegacyExtraMods {
    param([string]$LegacyDirectory, [string]$ManualDirectory, [string]$DownloadDirectory)

    if (-not (Test-Path -LiteralPath $LegacyDirectory -PathType Container)) { return 0 }
    $legacyFiles = @(Get-ChildItem -LiteralPath $LegacyDirectory -File -Recurse -Filter '*.jar' -Force | Sort-Object FullName)
    if ($legacyFiles.Count -eq 0) { return 0 }

    $copied = 0
    foreach ($file in $legacyFiles) {
        $sourceHash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $existingManual = @(Get-ChildItem -LiteralPath $ManualDirectory -File -Recurse -Filter '*.jar' -Force |
            Where-Object { -not $_.FullName.StartsWith($DownloadDirectory.TrimEnd([char[]]@([char]92, [char]47)) + [System.IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) })
        $sameFile = $null
        foreach ($candidate in $existingManual) {
            if ((Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -eq $sourceHash) {
                $sameFile = $candidate
                break
            }
        }

        if ($null -ne $sameFile) {
            # The exact JAR is already in Mods; remove only the duplicate legacy copy.
            Remove-Item -LiteralPath $file.FullName -Force
            continue
        }

        $relative = $file.FullName.Substring($LegacyDirectory.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
        $destinationPath = Join-Path $ManualDirectory $relative
        $destinationDirectory = Split-Path -Parent $destinationPath
        if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
        }
        if (Test-Path -LiteralPath $destinationPath -PathType Leaf) {
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
            $extension = [System.IO.Path]::GetExtension($file.Name)
            $destinationPath = Join-Path $destinationDirectory ($baseName + '.from-ExtraMods-' + $sourceHash.Substring(0, 8) + $extension)
            $suffix = 1
            while (Test-Path -LiteralPath $destinationPath -PathType Leaf) {
                $destinationPath = Join-Path $destinationDirectory ($baseName + '.from-ExtraMods-' + $sourceHash.Substring(0, 8) + '-' + $suffix + $extension)
                $suffix++
            }
        }

        Copy-Item -LiteralPath $file.FullName -Destination $destinationPath -Force
        $copiedHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($copiedHash -ne $sourceHash) {
            throw "Не удалось безопасно перенести старый мод в Mods: $($file.FullName)"
        }
        Remove-Item -LiteralPath $file.FullName -Force
        $copied++
    }

    # Remove empty legacy directories only. Non-JAR user files are left untouched.
    Get-ChildItem -LiteralPath $LegacyDirectory -Directory -Recurse -Force |
        Sort-Object FullName -Descending |
        ForEach-Object {
            if (@(Get-ChildItem -LiteralPath $_.FullName -Force).Count -eq 0) {
                Remove-Item -LiteralPath $_.FullName -Force
            }
        }
    if (@(Get-ChildItem -LiteralPath $LegacyDirectory -Force).Count -eq 0) {
        Remove-Item -LiteralPath $LegacyDirectory -Force
    }

    if ($copied -gt 0) {
        Write-Host ("Перенесено из старой ExtraMods в единую папку Mods: {0}" -f $copied) -ForegroundColor Yellow
    }
    return $copied
}

function Move-LegacyDownloadedModsCache {
    param([string]$LegacyDirectory, [string]$DownloadDirectory)

    if (Test-Path -LiteralPath $DownloadDirectory -PathType Container) { return }
    $marker = Join-Path $LegacyDirectory '.emc-bypass-downloads-managed'
    $manifest = Join-Path $LegacyDirectory '.emc-download-manifest.json'
    if ((Test-Path -LiteralPath $LegacyDirectory -PathType Container) -and
        (Test-Path -LiteralPath $marker -PathType Leaf) -and
        (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        Move-Item -LiteralPath $LegacyDirectory -Destination $DownloadDirectory
        Write-Host 'Старый кэш DownloadedMods перенесён внутрь Mods\.download-cache.' -ForegroundColor Yellow
    }
}

function Set-CacheDirectoryVisible {
    param([string]$Directory)

    if (Test-Path -LiteralPath $Directory -PathType Container) {
        try {
            $item = Get-Item -LiteralPath $Directory -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                $item.Attributes = $item.Attributes -band (-bnot [System.IO.FileAttributes]::Hidden)
            }
        }
        catch {
            Write-Warning ("Не удалось сделать папку кэша видимой: " + $_.Exception.Message)
        }
    }
}

function Get-InputFingerprint {
    param([string]$SourceMods, [string]$ManualMods, [string]$DownloadedMods)

    $builder = New-Object System.Text.StringBuilder
    $sourceFiles = @(Get-ChildItem -LiteralPath $SourceMods -File -Recurse -Force | Sort-Object FullName)
    foreach ($file in $sourceFiles) {
        $relative = $file.FullName.Substring($SourceMods.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
        [void]$builder.Append("`nSRC|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
    }

    if (Test-Path -LiteralPath $ManualMods -PathType Container) {
        $downloadPrefix = $DownloadedMods.TrimEnd([char[]]@([char]92, [char]47)) + [System.IO.Path]::DirectorySeparatorChar
        $manualFiles = @(Get-ChildItem -LiteralPath $ManualMods -File -Recurse -Filter '*.jar' -Force |
            Where-Object { -not $_.FullName.StartsWith($downloadPrefix, [StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object FullName)
        foreach ($file in $manualFiles) {
            $relative = $file.FullName.Substring($ManualMods.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
            [void]$builder.Append("`nMANUAL|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
        }
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($builder.ToString())
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Get-TargetFolderFingerprint {
    param([Parameter(Mandatory = $true)][string]$Directory)

    $markerPath = Join-Path $Directory '.emc-bypass-target-sha256'
    $builder = New-Object System.Text.StringBuilder
    $files = @(Get-ChildItem -LiteralPath $Directory -File -Recurse -Force |
        Where-Object { $_.FullName -ine $markerPath } |
        Sort-Object FullName)

    foreach ($file in $files) {
        $relative = $file.FullName.Substring($Directory.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
        [void]$builder.Append("`nTARGET|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($builder.ToString())
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Save-UpdateCheckState {
    if (-not $script:OnlineLookupPerformed) { return }
    try {
        $statePath = Join-Path $scriptRoot 'UpdateCheckState.json'
        $state = [pscustomobject]@{ LastCheckUtc = [DateTime]::UtcNow.ToString('o') }
        $state | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $statePath -Encoding UTF8
    }
    catch { Write-Warning ("Не удалось сохранить время последней онлайн-проверки: " + $_.Exception.Message) }
}

function Get-PreparationFingerprint {
    param(
        [object]$Config,
        [string]$SourceMods,
        [string]$ManualMods,
        [string]$DownloadedMods
    )

    # User-supplied JARs live in one folder. The linked-mod cache is an internal subfolder.
    $settings = [ordered]@{
        GameDirectory = [string]$Config.GameDirectory
        SourceModsFolderName = [string]$Config.SourceModsFolderName
        TargetModsFolderName = [string]$Config.TargetModsFolderName
        ManualModsDirectory = [string]$Config.ManualModsDirectory
        DownloadedModsDirectory = [string]$Config.DownloadedModsDirectory
        ExcludeKeywords = @($Config.ExcludeKeywords)
        RemoveKeywords = @($Config.RemoveKeywords)
        MinecraftVersion = [string]$Config.MinecraftVersion
        ModLoader = [string]$Config.ModLoader
        ModLinks = @($Config.ModLinks)
        AllowPrerelease = [bool]$Config.AllowPrerelease
    }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append(($settings | ConvertTo-Json -Depth 10 -Compress))

    $sourceFiles = @(Get-ChildItem -LiteralPath $SourceMods -File -Recurse -Force | Sort-Object FullName)
    foreach ($file in $sourceFiles) {
        $relative = $file.FullName.Substring($SourceMods.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
        [void]$builder.Append("`nSRC|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
    }

    if (Test-Path -LiteralPath $ManualMods -PathType Container) {
        $downloadPrefix = $DownloadedMods.TrimEnd([char[]]@([char]92, [char]47)) + [System.IO.Path]::DirectorySeparatorChar
        $manualFiles = @(Get-ChildItem -LiteralPath $ManualMods -File -Recurse -Filter '*.jar' -Force |
            Where-Object { -not $_.FullName.StartsWith($downloadPrefix, [StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object FullName)
        foreach ($file in $manualFiles) {
            $relative = $file.FullName.Substring($ManualMods.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
            [void]$builder.Append("`nMANUAL|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
        }
    }

    if (@($Config.ModLinks).Count -gt 0 -and (Test-Path -LiteralPath $DownloadedMods -PathType Container)) {
        $downloadedFiles = @(Get-ChildItem -LiteralPath $DownloadedMods -File -Recurse -Filter '*.jar' -Force | Sort-Object FullName)
        foreach ($file in $downloadedFiles) {
            $relative = $file.FullName.Substring($DownloadedMods.TrimEnd([char[]]@([char]92, [char]47)).Length).TrimStart([char[]]@([char]92, [char]47))
            [void]$builder.Append("`nDOWNLOAD|$relative|$($file.Length)|$($file.LastWriteTimeUtc.Ticks)")
        }
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($builder.ToString())
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Read-CfgFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $sections = @{}
    $currentSection = $null
    $lineNumber = 0
    $insideModLinksBlock = $false

    foreach ($rawLine in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $lineNumber++
        $line = $rawLine.Trim()

        if ($line -match '^\[([^\]]+)\]$') {
            if ($insideModLinksBlock) { throw 'Блок [ModLinks] не закрыт перед следующей секцией.' }
            $currentSection = $Matches[1].Trim()
            $insideModLinksBlock = $false
            if ([string]::IsNullOrWhiteSpace($currentSection)) {
                throw "Пустое название секции в config.cfg, строка $lineNumber."
            }
            if (-not $sections.ContainsKey($currentSection)) { $sections[$currentSection] = @{} }
            if ($currentSection -eq 'ModLinks') { $sections[$currentSection]['Links'] = @() }
            continue
        }

        if ($line.Length -eq 0 -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        if ($null -eq $currentSection) {
            throw "Параметр вне секции в config.cfg, строка $lineNumber. Сначала укажи секцию в квадратных скобках."
        }

        if ($currentSection -eq 'ModLinks') {
            if ($line -eq '>') { if ($insideModLinksBlock) { throw "Вложенный блок [ModLinks], строка $lineNumber." }; $insideModLinksBlock = $true; continue }
            if ($line -eq '<') { if (-not $insideModLinksBlock) { throw "Лишний символ < в [ModLinks], строка $lineNumber." }; $insideModLinksBlock = $false; continue }
            if ($insideModLinksBlock) {
                if ($line -match '^([A-Za-z0-9_.-]+)\s+([^:\s]+)\s*:\s*(https://\S+)$') {
                    $link = [pscustomobject]@{ ModId = [string]$Matches[1]; ExpectedVersion = [string]$Matches[2]; Url = [string]$Matches[3] }
                }
                elseif ($line -match '^https://\S+$') {
                    $link = [pscustomobject]@{ ModId = ''; ExpectedVersion = ''; Url = [string]$line }
                }
                else { throw "Некорректная запись в [ModLinks], строка $lineNumber`: '$line'. Ожидается URL или 'modid version: https://...'" }
                $sections[$currentSection]['Links'] += $link
                continue
            }
        }

        $separator = $line.IndexOf('=')
        if ($separator -lt 1) { throw "Некорректная строка config.cfg ($lineNumber): ожидался формат Параметр = значение." }
        $key = $line.Substring(0, $separator).Trim()
        $value = $line.Substring($separator + 1).Trim()
        if ([string]::IsNullOrWhiteSpace($key)) { throw "Пустое имя параметра в config.cfg, строка $lineNumber." }
        $sections[$currentSection][$key] = $value
    }

    if ($insideModLinksBlock) { throw 'Блок [ModLinks] не закрыт. Добавь отдельную строку < после последней ссылки.' }
    return $sections
}

function Get-CfgValue {
    param(
        [hashtable]$Sections,
        [string]$Section,
        [string]$Key,
        [string]$Default = ''
    )

    if ($Sections.ContainsKey($Section) -and $Sections[$Section].ContainsKey($Key)) {
        return [string]$Sections[$Section][$Key]
    }
    return $Default
}

function ConvertFrom-CfgList {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    return @($Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function ConvertFrom-CfgBoolean {
    param([string]$Value, [string]$SettingName)

    $parsed = $false
    if (-not [bool]::TryParse($Value, [ref]$parsed)) {
        throw "Параметр $SettingName должен иметь значение true или false (сейчас: '$Value')."
    }
    return $parsed
}

try {
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "Не найден файл конфигурации: $configPath" }
    $cfg = Read-CfgFile -Path $configPath
    $configuredModIds = @($cfg['ModLinks']['Links'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ModId) } | ForEach-Object { [string]$_.ModId })
    $duplicateModIds = @($configuredModIds | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($duplicateModIds.Count -gt 0) {
        throw ('В [ModLinks] повторяются Fabric mod ID: ' + (($duplicateModIds | ForEach-Object { $_.Name }) -join ', '))
    }

    # Папка исходных модов EMC имеет стандартное имя mods.
    # В CFG настраивается только отдельная папка, которую создаёт этот скрипт.
    $config = [pscustomobject]@{
        GameDirectory = (Get-CfgValue -Sections $cfg -Section 'Paths' -Key 'GameDirectory')
        SourceModsFolderName = 'mods'
        TargetModsFolderName = (Get-CfgValue -Sections $cfg -Section 'Paths' -Key 'TargetModsFolderName')
        ManualModsDirectory = 'Mods'
        DownloadedModsDirectory = '.download-cache'
        ExcludeKeywords = @(ConvertFrom-CfgList -Value (Get-CfgValue -Sections $cfg -Section 'ModFilters' -Key 'ExcludeKeywords'))
        # Необязательный параметр: можно добавить RemoveKeywords в [ModFilters], если понадобится.
        RemoveKeywords = @(ConvertFrom-CfgList -Value (Get-CfgValue -Sections $cfg -Section 'ModFilters' -Key 'RemoveKeywords'))
        MinecraftVersion = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'MinecraftVersion' -Default '26.3')
        ModLoader = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'ModLoader' -Default 'fabric')
        CurseForgeApiKey = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'CurseForgeApiKey')
        AllowPrerelease = (ConvertFrom-CfgBoolean -Value (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'AllowPrerelease' -Default 'false') -SettingName 'AllowPrerelease')
        ModLinks = @($cfg['ModLinks']['Links'])
    }

    $gameDirectoryValue = [Environment]::ExpandEnvironmentVariables([string]$config.GameDirectory)
    if ([string]::IsNullOrWhiteSpace($gameDirectoryValue)) { throw 'Параметр GameDirectory не задан в config.cfg.' }
    $gameDirectory = [System.IO.Path]::GetFullPath($gameDirectoryValue)

    $sourceFolderName = [string]$config.SourceModsFolderName
    $targetFolderName = [string]$config.TargetModsFolderName
    foreach ($folderName in @($sourceFolderName, $targetFolderName)) {
        if ([string]::IsNullOrWhiteSpace($folderName) -or $folderName -match '[\\/:]' -or $folderName -eq '.' -or $folderName -eq '..') {
            throw "Некорректное имя папки модов: '$folderName'"
        }
    }
    if ($sourceFolderName -ieq $targetFolderName) { throw 'Исходная и итоговая папки модов должны иметь разные имена.' }

    $sourceMods = Join-Path $gameDirectory $sourceFolderName
    $targetMods = Join-Path $gameDirectory $targetFolderName
    if (-not (Test-Path -LiteralPath $sourceMods -PathType Container)) { throw "Не найдена исходная папка модов: $sourceMods" }

    $manualMods = Join-Path $scriptRoot ([string]$config.ManualModsDirectory)
    if (-not (Test-Path -LiteralPath $manualMods -PathType Container)) {
        New-Item -ItemType Directory -Path $manualMods -Force | Out-Null
    }

    $downloadedMods = Join-Path $manualMods ([string]$config.DownloadedModsDirectory)
    $legacyDownloadedMods = Join-Path $scriptRoot 'DownloadedMods'
    $legacyExtraMods = Join-Path $scriptRoot 'ExtraMods'
    Move-LegacyDownloadedModsCache -LegacyDirectory $legacyDownloadedMods -DownloadDirectory $downloadedMods
    [void](Import-LegacyExtraMods -LegacyDirectory $legacyExtraMods -ManualDirectory $manualMods -DownloadDirectory $downloadedMods)
    if (@($config.ModLinks).Count -gt 0) {
        if ([string]::IsNullOrWhiteSpace([string]$config.MinecraftVersion)) { throw 'Укажи MinecraftVersion в секции [Downloads].' }
        if ([string]::IsNullOrWhiteSpace([string]$config.ModLoader)) { throw 'Укажи ModLoader в секции [Downloads].' }
        if ([string]$config.ModLoader -ine 'fabric') {
            throw 'В текущем варианте EMC Launch Bypass поддерживается только Fabric: параметр папки модов передаётся через fabric.modsFolder.'
        }
    }

    # Windows PowerShell 5.1 may otherwise negotiate obsolete TLS defaults.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $excludeKeywords = @($config.ExcludeKeywords | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    $removeKeywords = @($config.RemoveKeywords | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $ownerMarker = $targetMods + '.managed-by-goldfrite-script'
    $fingerprintFile = Join-Path $targetMods '.emc-bypass-fingerprint'
    $configHashFile = Join-Path $targetMods '.emc-bypass-config-sha256'
    $inputHashFile = Join-Path $targetMods '.emc-bypass-inputs-sha256'

    Write-Section 'Пути'
    Write-Host "Исходные моды : $sourceMods"
    Write-Host "Новая папка   : $targetMods"
    Write-Host "Папка модов   : $manualMods"
    Write-Host "Кэш ссылок    : $downloadedMods"
    Write-Host 'Исходная папка модов не будет изменена.' -ForegroundColor Green

    Sync-LinkedMods -DownloadDirectory $downloadedMods -Config $config -Offline:$Offline
    Set-CacheDirectoryVisible -Directory $downloadedMods

    # An online check can complete without changing any input JAR. In that case the
    # prepared folder remains valid, so do not delete and recreate it unnecessarily.
    if ((Test-Path -LiteralPath $targetMods -PathType Container) -and
        (Test-Path -LiteralPath $ownerMarker -PathType Leaf) -and
        (Test-Path -LiteralPath $fingerprintFile -PathType Leaf) -and
        (Test-Path -LiteralPath $configHashFile -PathType Leaf) -and
        (Test-Path -LiteralPath $inputHashFile -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $targetMods '.emc-bypass-target-sha256') -PathType Leaf)) {
        $expectedFingerprint = Get-PreparationFingerprint -Config $config -SourceMods $sourceMods -ManualMods $manualMods -DownloadedMods $downloadedMods
        $expectedConfigHash = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $expectedInputHash = Get-InputFingerprint -SourceMods $sourceMods -ManualMods $manualMods -DownloadedMods $downloadedMods
        $expectedTargetHash = Get-TargetFolderFingerprint -Directory $targetMods
        $storedFingerprint = (Get-Content -LiteralPath $fingerprintFile -Raw).Trim()
        $storedConfigHash = (Get-Content -LiteralPath $configHashFile -Raw).Trim()
        $storedInputHash = (Get-Content -LiteralPath $inputHashFile -Raw).Trim()
        $storedTargetHash = (Get-Content -LiteralPath (Join-Path $targetMods '.emc-bypass-target-sha256') -Raw).Trim()
        if ($storedFingerprint -ceq $expectedFingerprint -and
            $storedConfigHash -ceq $expectedConfigHash -and
            $storedInputHash -ceq $expectedInputHash -and
            $storedTargetHash -ceq $expectedTargetHash) {
            Write-Host 'Подготовленная папка уже актуальна. Повторная сборка не требуется.' -ForegroundColor Green
            exit 0
        }
    }

    if (Test-Path -LiteralPath $targetMods -PathType Container) {
        if (Test-Path -LiteralPath $ownerMarker -PathType Leaf) {
            Remove-Item -LiteralPath $targetMods -Recurse -Force
        }
        else {
            $backupPath = $targetMods + '.backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
            Move-Item -LiteralPath $targetMods -Destination $backupPath
            Write-Host "Папка без маркера сохранена в резервную копию: $backupPath" -ForegroundColor Yellow
        }
    }

    New-Item -ItemType Directory -Path $targetMods -Force | Out-Null
    Set-Content -LiteralPath $ownerMarker -Value 'Managed by Start-GoldFrite.ps1.' -Encoding UTF8

    Write-Section 'Подготовка модов'
    $sourceCopied = 0
    $manualCopied = 0
    $removed = 0
    $sourceFiles = @(Get-ChildItem -LiteralPath $sourceMods -File -Recurse -Force)
    foreach ($file in $sourceFiles) {
        Copy-FilteredFile -File $file -BaseDirectory $sourceMods -DestinationDirectory $targetMods `
            -Keywords $excludeKeywords -Counter ([ref]$sourceCopied) -SourceLabel 'ExcludeKeywords'
    }

    $downloadPrefix = $downloadedMods.TrimEnd([char[]]@([char]92, [char]47)) + [System.IO.Path]::DirectorySeparatorChar
    $manualFiles = @(Get-ChildItem -LiteralPath $manualMods -File -Recurse -Filter '*.jar' -Force |
        Where-Object { -not $_.FullName.StartsWith($downloadPrefix, [StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object FullName)
    foreach ($file in $manualFiles) {
        $manualMetadata = Get-FabricModMetadata -Path $file.FullName
        if ($null -ne $manualMetadata) {
            $targetFiles = @(Get-ChildItem -LiteralPath $targetMods -File -Recurse -Filter '*.jar' -Force)
            foreach ($targetFile in $targetFiles) {
                $targetMetadata = Get-FabricModMetadata -Path $targetFile.FullName
                if ($null -ne $targetMetadata -and $targetMetadata.Id -ieq $manualMetadata.Id) {
                    Remove-Item -LiteralPath $targetFile.FullName -Force
                    Write-Host ("Ручной мод {0} заменяет существующую версию {1}." -f $manualMetadata.Id, $targetMetadata.Version) -ForegroundColor Yellow
                }
            }
        }
        Copy-FilteredFile -File $file -BaseDirectory $manualMods -DestinationDirectory $targetMods `
            -Keywords $excludeKeywords -Counter ([ref]$manualCopied) -SourceLabel 'ExcludeKeywords'
    }

    if (@($config.ModLinks).Count -gt 0) {
        foreach ($linkedMod in @($config.ModLinks)) {
            $existingFiles = @(Get-ChildItem -LiteralPath $targetMods -File -Recurse -Filter '*.jar' -Force)
            foreach ($existingFile in $existingFiles) {
                $existingMetadata = Get-FabricModMetadata -Path $existingFile.FullName
                if ($null -ne $existingMetadata -and $existingMetadata.Id -ieq [string]$linkedMod.ResolvedModId) {
                    Remove-Item -LiteralPath $existingFile.FullName -Force
                    Write-Host ("Заменён исходный мод {0}; будет использована версия {1}." -f $linkedMod.ResolvedModId, $linkedMod.ResolvedVersion) -ForegroundColor Yellow
                }
            }
        }
        $downloadedCopied = 0
        $downloadedFiles = @(Get-ChildItem -LiteralPath $downloadedMods -File -Recurse -Filter '*.jar' -Force)
        foreach ($file in $downloadedFiles) {
            Copy-FilteredFile -File $file -BaseDirectory $downloadedMods -DestinationDirectory $targetMods `
                -Keywords @() -Counter ([ref]$downloadedCopied) -SourceLabel 'ModLinks'
        }
    }
    else { $downloadedCopied = 0 }

    if ($removeKeywords.Count -gt 0) {
        $finalFiles = @(Get-ChildItem -LiteralPath $targetMods -File -Recurse -Force)
        foreach ($file in $finalFiles) {
            $identity = @(Get-ModIdentity -File $file)
            $fileMetadata = if ($file.Extension -ieq '.jar') { Get-FabricModMetadata -Path $file.FullName } else { $null }
            $isExplicitlyLinked = $false
            if ($null -ne $fileMetadata) {
                $isExplicitlyLinked = @($config.ModLinks | Where-Object { [string]$_.ResolvedModId -ieq $fileMetadata.Id }).Count -gt 0
            }
            if (-not $isExplicitlyLinked -and (Test-KeywordMatch -IdentityParts $identity -Keywords $removeKeywords)) {
                Remove-Item -LiteralPath $file.FullName -Force
                $removed++
                Write-Host "Удалён из подготовленной папки: $($file.Name)" -ForegroundColor Yellow
            }
        }
    }

    # Recalculate the unified Mods folder and linked-mod cache before stamping the completed folder.
    $currentFingerprint = Get-PreparationFingerprint -Config $config -SourceMods $sourceMods -ManualMods $manualMods -DownloadedMods $downloadedMods
    Set-Content -LiteralPath $fingerprintFile -Value $currentFingerprint -Encoding ASCII
    $configHash = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath $configHashFile -Value $configHash -Encoding ASCII -NoNewline
    $inputHash = Get-InputFingerprint -SourceMods $sourceMods -ManualMods $manualMods -DownloadedMods $downloadedMods
    Set-Content -LiteralPath $inputHashFile -Value $inputHash -Encoding ASCII -NoNewline
    $targetHashFile = Join-Path $targetMods '.emc-bypass-target-sha256'
    $targetHash = Get-TargetFolderFingerprint -Directory $targetMods
    Set-Content -LiteralPath $targetHashFile -Value $targetHash -Encoding ASCII -NoNewline

    Write-Host ''
    Write-Host "Скопировано из исходной папки : $sourceCopied"
    Write-Host "Скопировано из Mods           : $manualCopied"
    Write-Host "Загружено по ссылкам          : $downloadedCopied"
    Write-Host "Удалено по RemoveKeywords     : $removed"
    Write-Host "ExcludeKeywords               : $($excludeKeywords -join ', ')"
    Write-Host "RemoveKeywords                : $($removeKeywords -join ', ')"

    Write-Host 'Подготовка завершена. Запуск GoldFrite будет выполнен BAT-файлом.' -ForegroundColor Green
}
catch {
    Write-Host ''
    Write-Host 'ОШИБКА:' -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host ''
    Write-Host 'Проверь config.cfg и указанные выше пути. Исходная папка модов не изменяется.' -ForegroundColor Yellow
    exit 1
}
finally {
    Save-UpdateCheckState
}

exit 0
