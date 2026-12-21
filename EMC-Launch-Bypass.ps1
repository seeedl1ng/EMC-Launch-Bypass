#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Main', 'Check', 'Prepare')]
    [string]$Mode = 'Main',
    [switch]$Offline
)

function Remove-AbandonedDownloadedModsTempDirectories {
    param([Parameter(Mandatory = $true)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return 0 }

    $removed = 0
    $temporaryDirectories = @(Get-ChildItem -LiteralPath $Root -Directory -Force -Filter '.DownloadedMods.tmp-*' -ErrorAction SilentlyContinue)
    foreach ($directory in $temporaryDirectories) {
        $ownerPath = Join-Path $directory.FullName '.emc-bypass-temp-owner.json'
        $directoryAgeSeconds = ([DateTime]::UtcNow - $directory.LastWriteTimeUtc).TotalSeconds
        $isActive = $false
        $owner = $null

        if (Test-Path -LiteralPath $ownerPath -PathType Leaf) {
            try {
                $owner = Get-Content -LiteralPath $ownerPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            }
            catch {
                # A partially written owner marker can occur only during directory creation.
                if ($directoryAgeSeconds -lt 5) { $isActive = $true }
            }
        }
        elseif ($directoryAgeSeconds -lt 5) {
            # Avoid racing another preparation in the tiny interval between creating
            # its staging directory and writing the owner marker.
            $isActive = $true
        }

        if ($null -ne $owner) {
            $ownerProcessId = 0
            $ownerStartTicks = 0L
            $validOwner = [int]::TryParse([string]$owner.ProcessId, [ref]$ownerProcessId) -and
                [long]::TryParse([string]$owner.ProcessStartTimeUtcTicks, [ref]$ownerStartTicks) -and
                $ownerProcessId -gt 0 -and $ownerStartTicks -gt 0

            if ($validOwner) {
                $ownerProcess = $null
                try { $ownerProcess = Get-Process -Id $ownerProcessId -ErrorAction Stop }
                catch { $ownerProcess = $null }

                if ($null -ne $ownerProcess) {
                    try {
                        $actualStartTicks = [long]$ownerProcess.StartTime.ToUniversalTime().Ticks
                        if ($actualStartTicks -eq $ownerStartTicks) {
                            $isActive = $true
                        }
                    }
                    catch {
                        # If process identity cannot be checked safely, preserve the directory.
                        $isActive = $true
                    }
                }
            }
            elseif ($directoryAgeSeconds -lt 5) {
                $isActive = $true
            }
        }

        if ($isActive) { continue }

        try {
            Remove-Item -LiteralPath $directory.FullName -Recurse -Force -ErrorAction Stop
            $removed++
            Write-Host ("Удалён временный каталог незавершённой подготовки: {0}" -f $directory.Name) -ForegroundColor Yellow
        }
        catch {
            Write-Warning ("Не удалось удалить временный каталог '{0}': {1}" -f $directory.FullName, $_.Exception.Message)
        }
    }

    return $removed
}

function Get-ClientModNormalizationKey {
    param([AllowEmptyString()][string]$ProjectUrl = '')

    if ([string]::IsNullOrWhiteSpace($ProjectUrl)) { return '' }
    try {
        $uri = [Uri]$ProjectUrl
        return $uri.GetLeftPart([System.UriPartial]::Path).TrimEnd('/').ToLowerInvariant()
    }
    catch { return $ProjectUrl.Trim().TrimEnd('/').ToLowerInvariant() }
}

function Get-ClientModIdWithoutTrailingSuffix {
    param([AllowEmptyString()][string]$CandidateId = '')

    if ([string]::IsNullOrWhiteSpace($CandidateId)) { return '' }
    $lastHyphen = $CandidateId.LastIndexOf('-')
    $lastUnderscore = $CandidateId.LastIndexOf('_')
    $separatorIndex = [Math]::Max($lastHyphen, $lastUnderscore)
    if ($separatorIndex -le 0) { return '' }
    return $CandidateId.Substring(0, $separatorIndex)
}

function Get-ClientModIdInitials {
    param([AllowEmptyString()][string]$CandidateId = '')

    if ([string]::IsNullOrWhiteSpace($CandidateId)) { return '' }
    $segments = @($CandidateId -split '[-_]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($segments.Count -lt 2) { return '' }
    return (($segments | ForEach-Object { $_.Substring(0, 1) }) -join '')
}

function Read-ClientModIdNormalizationMap {
    param([Parameter(Mandatory = $true)][string]$Path)

    $map = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $map }

    try {
        $document = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ([int]$document.Schema -ne 1) { throw 'unsupported schema' }
        foreach ($entry in @($document.Mappings)) {
            $key = Get-ClientModNormalizationKey -ProjectUrl ([string]$entry.ProjectUrl)
            $candidateId = [string]$entry.CandidateId
            $fabricModId = [string]$entry.FabricModId
            $matchRule = [string]$entry.MatchRule
            # Older map files predate MatchRule and therefore use the original
            # separator-normalization behavior.
            if ([string]::IsNullOrWhiteSpace($matchRule)) { $matchRule = 'remove-hyphens-and-underscores' }
            if ($matchRule -notin @('remove-hyphens-and-underscores', 'trim-final-separator-suffix', 'trim-final-suffix-then-remove-separators', 'first-letters-of-segments', 'trim-final-suffix-then-first-letters')) {
                throw "unsupported match rule '$matchRule'"
            }
            if ($key -and $candidateId -match '^[A-Za-z0-9_.-]+$' -and $fabricModId -match '^[A-Za-z0-9_.-]+$') {
                $map[$key] = [pscustomobject]@{
                    ProjectUrl = [string]$entry.ProjectUrl
                    CandidateId = $candidateId
                    FabricModId = $fabricModId
                    MatchRule = $matchRule
                    RecordedUtc = [string]$entry.RecordedUtc
                }
            }
        }
    }
    catch {
        throw "Не удалось прочитать файл правил нормализации '$Path': $($_.Exception.Message). Исправь или удали этот JSON-файл."
    }

    return $map
}

function Save-ClientModIdNormalizationMap {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Mappings
    )

    $parentDirectory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parentDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $parentDirectory -Force | Out-Null
    }

    $entries = @()
    foreach ($key in @($Mappings.Keys | Sort-Object)) {
        $entry = $Mappings[$key]
        $entries += [pscustomobject]@{
            ProjectUrl = [string]$entry.ProjectUrl
            CandidateId = [string]$entry.CandidateId
            FabricModId = [string]$entry.FabricModId
            MatchRule = if ([string]$entry.MatchRule -in @('remove-hyphens-and-underscores', 'trim-final-separator-suffix', 'trim-final-suffix-then-remove-separators', 'first-letters-of-segments', 'trim-final-suffix-then-first-letters')) { [string]$entry.MatchRule } else { 'remove-hyphens-and-underscores' }
            RecordedUtc = if ([string]::IsNullOrWhiteSpace([string]$entry.RecordedUtc)) { [DateTime]::UtcNow.ToString('o') } else { [string]$entry.RecordedUtc }
        }
    }

    $document = [pscustomobject]@{ Schema = 1; Mappings = @($entries) }
    $json = $document | ConvertTo-Json -Depth 5
    $temporaryPath = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
    }
    finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-ClientModSourceMatch {
    param(
        [AllowEmptyString()][string]$ExplicitModId = '',
        [AllowEmptyString()][string]$CandidateId = '',
        [AllowEmptyString()][string]$ProjectUrl = '',
        [object[]]$SourceMetadata = @(),
        [hashtable]$KnownMappings = @{}
    )

    $lookupId = if (-not [string]::IsNullOrWhiteSpace($ExplicitModId)) { $ExplicitModId } else { $CandidateId }
    if ([string]::IsNullOrWhiteSpace($lookupId)) {
        return [pscustomobject]@{ Status = 'Missing'; Mod = $null; MatchType = 'missing Fabric mod ID'; Candidates = @(); NeedsMapping = $false }
    }

    # An ID explicitly written in config is authoritative and must match exactly.
    if (-not [string]::IsNullOrWhiteSpace($ExplicitModId)) {
        $exactExplicit = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $ExplicitModId })
        if ($exactExplicit.Count -eq 1) { return [pscustomobject]@{ Status = 'Found'; Mod = $exactExplicit[0]; MatchType = 'explicit Fabric mod ID'; Candidates = @($exactExplicit); NeedsMapping = $false } }
        if ($exactExplicit.Count -gt 1) { return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'explicit Fabric mod ID'; Candidates = $exactExplicit; NeedsMapping = $false } }
        return [pscustomobject]@{ Status = 'Missing'; Mod = $null; MatchType = 'explicit Fabric mod ID'; Candidates = @(); NeedsMapping = $false }
    }

    # For URLs successfully resolved before, use the saved Fabric ID directly.
    # The saved rule is tied to the full project URL, not merely to a possibly
    # colliding slug from another provider.
    $mappingKey = Get-ClientModNormalizationKey -ProjectUrl $ProjectUrl
    if ($mappingKey -and $KnownMappings.ContainsKey($mappingKey)) {
        $savedEntry = $KnownMappings[$mappingKey]
        $savedCandidate = [string]$savedEntry.CandidateId
        $savedId = [string]$savedEntry.FabricModId
        $savedRule = [string]$savedEntry.MatchRule
        if ([string]::IsNullOrWhiteSpace($savedRule)) { $savedRule = 'remove-hyphens-and-underscores' }
        $mappingStillValid = $false
        if ($savedCandidate -ceq $CandidateId) {
            if ($savedRule -eq 'remove-hyphens-and-underscores') {
                $savedCandidateNormalized = $savedCandidate -replace '[-_]', ''
                $savedIdNormalized = $savedId -replace '[-_]', ''
                $mappingStillValid = ($savedCandidateNormalized -ceq $savedIdNormalized)
            }
            elseif ($savedRule -eq 'trim-final-separator-suffix') {
                $savedPrefix = Get-ClientModIdWithoutTrailingSuffix -CandidateId $savedCandidate
                $mappingStillValid = $savedPrefix -and ($savedPrefix -ceq $savedId)
            }
            elseif ($savedRule -eq 'trim-final-suffix-then-remove-separators') {
                $savedPrefix = Get-ClientModIdWithoutTrailingSuffix -CandidateId $savedCandidate
                if (-not [string]::IsNullOrWhiteSpace($savedPrefix)) {
                    $savedPrefixNormalized = $savedPrefix -replace '[-_]', ''
                    $savedIdNormalized = $savedId -replace '[-_]', ''
                    $mappingStillValid = ($savedPrefixNormalized -ceq $savedIdNormalized)
                }
            }
            elseif ($savedRule -eq 'first-letters-of-segments') {
                $savedInitials = Get-ClientModIdInitials -CandidateId $savedCandidate
                $mappingStillValid = $savedInitials -and ($savedInitials -ceq $savedId)
            }
            elseif ($savedRule -eq 'trim-final-suffix-then-first-letters') {
                $savedPrefix = Get-ClientModIdWithoutTrailingSuffix -CandidateId $savedCandidate
                $savedInitials = Get-ClientModIdInitials -CandidateId $savedPrefix
                $mappingStillValid = $savedInitials -and ($savedInitials -ceq $savedId)
            }
        }
        if ($mappingStillValid) {
            $saved = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $savedId })
            $savedMatchType = if ($savedRule -eq 'trim-final-suffix-then-first-letters') { 'saved suffix-trim + initials rule' } elseif ($savedRule -eq 'first-letters-of-segments') { 'saved initials rule' } elseif ($savedRule -eq 'trim-final-suffix-then-remove-separators') { 'saved suffix-trim + separator-normalization rule' } elseif ($savedRule -eq 'trim-final-separator-suffix') { 'saved final-suffix rule' } else { 'saved separator-normalization rule' }
            if ($saved.Count -eq 1) { return [pscustomobject]@{ Status = 'Found'; Mod = $saved[0]; MatchType = $savedMatchType; MatchRule = $savedRule; Candidates = @($saved); NeedsMapping = $false } }
            if ($saved.Count -gt 1) { return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = $savedMatchType; MatchRule = $savedRule; Candidates = $saved; NeedsMapping = $false } }
        }
        # A stale or inconsistent saved mapping is not trusted; normal resolution continues.
    }

    # First retain the ordinary exact slug-to-Fabric-ID behavior.
    $exact = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $CandidateId })
    if ($exact.Count -eq 1) {
        return [pscustomobject]@{ Status = 'Found'; Mod = $exact[0]; MatchType = 'exact project slug / Fabric ID'; Candidates = @($exact); NeedsMapping = $false }
    }
    if ($exact.Count -gt 1) { return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'exact Fabric mod ID'; Candidates = $exact; NeedsMapping = $false } }

    # Only after an exact miss, compare IDs after removing every '-' and '_'
    # from both sides. This also handles the reverse case where only the local
    # Fabric ID contains separators. Letter case remains significant.
    $normalizedCandidate = $CandidateId -replace '[-_]', ''
    $normalizedMatches = @($SourceMetadata | Where-Object {
        $sourceId = [string]$_.Id
        -not [string]::IsNullOrWhiteSpace($sourceId) -and (($sourceId -replace '[-_]', '') -ceq $normalizedCandidate)
    })
    if ($normalizedMatches.Count -eq 1) {
        return [pscustomobject]@{ Status = 'Found'; Mod = $normalizedMatches[0]; MatchType = 'normalized by removing hyphens and underscores'; MatchRule = 'remove-hyphens-and-underscores'; Candidates = @($normalizedMatches); NeedsMapping = $true }
    }
    if ($normalizedMatches.Count -gt 1) {
        return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'separator-normalized Fabric mod ID'; Candidates = $normalizedMatches; NeedsMapping = $false }
    }

    # Last fallback: after the exact and separator-insensitive rules fail,
    # remove only the final suffix segment introduced by '-' or '_'. This
    # handles project slugs such as 'modernfix-mvus' -> Fabric ID 'modernfix'.
    # The prefix must match a local Fabric ID exactly and uniquely.
    $trimmedCandidate = Get-ClientModIdWithoutTrailingSuffix -CandidateId $CandidateId
    if (-not [string]::IsNullOrWhiteSpace($trimmedCandidate)) {
        $trimmedMatches = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $trimmedCandidate })
        if ($trimmedMatches.Count -eq 1) {
            return [pscustomobject]@{ Status = 'Found'; Mod = $trimmedMatches[0]; MatchType = 'matched after trimming final hyphen/underscore suffix'; MatchRule = 'trim-final-separator-suffix'; Candidates = @($trimmedMatches); NeedsMapping = $true }
        }
        if ($trimmedMatches.Count -gt 1) {
            return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'final-suffix-trimmed Fabric mod ID'; Candidates = $trimmedMatches; NeedsMapping = $false }
        }
    }

    # Additional fallback: first trim the final suffix from the original slug,
    # then remove '-' and '_' from the remaining prefix on both sides.
    # Example: 'brewin-and-chewin-fly' -> 'brewin-and-chewin' -> 'brewinandchewin'.
    # This is deliberately attempted only after the previous rules found no match.
    if (-not [string]::IsNullOrWhiteSpace($trimmedCandidate)) {
        $trimmedNormalizedCandidate = $trimmedCandidate -replace '[-_]', ''
        $trimmedNormalizedMatches = @($SourceMetadata | Where-Object {
            $sourceId = [string]$_.Id
            -not [string]::IsNullOrWhiteSpace($sourceId) -and (($sourceId -replace '[-_]', '') -ceq $trimmedNormalizedCandidate)
        })
        if ($trimmedNormalizedMatches.Count -eq 1) {
            return [pscustomobject]@{ Status = 'Found'; Mod = $trimmedNormalizedMatches[0]; MatchType = 'matched after trimming final suffix and removing hyphens/underscores'; MatchRule = 'trim-final-suffix-then-remove-separators'; Candidates = @($trimmedNormalizedMatches); NeedsMapping = $true }
        }
        if ($trimmedNormalizedMatches.Count -gt 1) {
            return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'suffix-trimmed separator-normalized Fabric mod ID'; Candidates = $trimmedNormalizedMatches; NeedsMapping = $false }
        }
    }

    # Additional fallback: use the first letter of each hyphen/underscore-
    # separated word. Example: 'custom-player-models' -> 'cpm'.
    # This is attempted only after all full-ID and suffix rules fail.
    $candidateInitials = Get-ClientModIdInitials -CandidateId $CandidateId
    if (-not [string]::IsNullOrWhiteSpace($candidateInitials)) {
        $initialMatches = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $candidateInitials })
        if ($initialMatches.Count -eq 1) {
            return [pscustomobject]@{ Status = 'Found'; Mod = $initialMatches[0]; MatchType = 'matched by first letters of slug segments'; MatchRule = 'first-letters-of-segments'; Candidates = @($initialMatches); NeedsMapping = $true }
        }
        if ($initialMatches.Count -gt 1) {
            return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'initials-derived Fabric mod ID'; Candidates = $initialMatches; NeedsMapping = $false }
        }
    }

    # Final fallback: remove the final suffix first, then take the initials.
    # This supports slugs such as 'custom-player-models-fabric' -> 'cpm'.
    if (-not [string]::IsNullOrWhiteSpace($trimmedCandidate)) {
        $trimmedInitials = Get-ClientModIdInitials -CandidateId $trimmedCandidate
        if (-not [string]::IsNullOrWhiteSpace($trimmedInitials)) {
            $trimmedInitialMatches = @($SourceMetadata | Where-Object { [string]$_.Id -ceq $trimmedInitials })
            if ($trimmedInitialMatches.Count -eq 1) {
                return [pscustomobject]@{ Status = 'Found'; Mod = $trimmedInitialMatches[0]; MatchType = 'matched by initials after trimming final suffix'; MatchRule = 'trim-final-suffix-then-first-letters'; Candidates = @($trimmedInitialMatches); NeedsMapping = $true }
            }
            if ($trimmedInitialMatches.Count -gt 1) {
                return [pscustomobject]@{ Status = 'Ambiguous'; Mod = $null; MatchType = 'suffix-trimmed initials-derived Fabric mod ID'; Candidates = $trimmedInitialMatches; NeedsMapping = $false }
            }
        }
    }

    return [pscustomobject]@{ Status = 'Missing'; Mod = $null; MatchType = 'exact, separator-normalized, suffix-trimmed and initials-derived Fabric mod ID'; Candidates = @(); NeedsMapping = $false }
}

if ($Mode -eq 'Check') {
# Internal checker. Inputs: ELB_ROOT and ELB_RESULT environment variables.
$ErrorActionPreference='Stop'; if (-not (Get-Command -Name Get-FileHash -ErrorAction SilentlyContinue)) { function Get-FileHash { param([Parameter(Mandatory=$true)][string]$LiteralPath,[Parameter(Mandatory=$true)][ValidateSet('SHA1','SHA256','SHA512')][string]$Algorithm); $stream=$null; $hasher=$null; try { $algorithmName=$Algorithm.ToUpperInvariant(); if($algorithmName -eq 'SHA1'){$hasher=[System.Security.Cryptography.SHA1]::Create()} elseif($algorithmName -eq 'SHA256'){$hasher=[System.Security.Cryptography.SHA256]::Create()} elseif($algorithmName -eq 'SHA512'){$hasher=[System.Security.Cryptography.SHA512]::Create()} else {throw ('Unsupported hash algorithm: '+$Algorithm)}; $stream=[System.IO.File]::OpenRead($LiteralPath); $hashBytes=$hasher.ComputeHash($stream); return [pscustomobject]@{Algorithm=$Algorithm;Hash=[BitConverter]::ToString($hashBytes).Replace('-','');Path=$LiteralPath} } finally { if($null -ne $stream){$stream.Dispose()}; if($null -ne $hasher){$hasher.Dispose()} } } }; Add-Type -AssemblyName System.IO.Compression.FileSystem; function Test-LinkExcluded($link,$keywords){$parts=@();if($link.Label){$parts+=([string]$link.Label)};if($link.Id){$parts+=([string]$link.Id)};try{$u=[uri]$link.Url;$segs=@($u.AbsolutePath.Trim('/') -split '/'|Where-Object{$_ -ne ''});$slug='';if($u.DnsSafeHost -in @('modrinth.com','www.modrinth.com')){if($segs.Count -ge 2 -and $segs[0] -in @('mod','plugin')){$slug=[uri]::UnescapeDataString($segs[1])}}elseif($u.DnsSafeHost -in @('curseforge.com','www.curseforge.com','minecraft.curseforge.com')){if($segs.Count -ge 3 -and $segs[0] -eq 'minecraft' -and $segs[1] -eq 'mc-mods'){$slug=[uri]::UnescapeDataString($segs[2])}}elseif($u.DnsSafeHost -in @('github.com','www.github.com')){if($segs.Count -ge 2){$slug=[uri]::UnescapeDataString($segs[0])+'/'+[uri]::UnescapeDataString($segs[1])}}elseif([IO.Path]::GetExtension($u.AbsolutePath) -ieq '.jar'){$slug=[uri]::UnescapeDataString([IO.Path]::GetFileName($u.AbsolutePath))};if($slug){$parts+=$slug}}catch{};foreach($kwv in $keywords){$kw=[string]$kwv;if(!$kw){continue};foreach($partv in $parts){$part=[string]$partv;if($part -and $part.IndexOf($kw,[System.StringComparison]::OrdinalIgnoreCase) -ge 0){return $true}}};return $false}; function Get-ClientModIdFromUrl($url){try{$u=[uri]$url;$segs=@($u.AbsolutePath.Trim('/') -split '/'|Where-Object{$_ -ne ''});if($u.DnsSafeHost -in @('github.com','www.github.com') -and $segs.Count -ge 2){$candidate=[uri]::UnescapeDataString($segs[1]);if($candidate.EndsWith('.git',[StringComparison]::OrdinalIgnoreCase)){$candidate=$candidate.Substring(0,$candidate.Length-4)};if($candidate -match '^[A-Za-z0-9_.-]+$'){return $candidate}};if($u.DnsSafeHost -in @('modrinth.com','www.modrinth.com') -and $segs.Count -ge 2 -and $segs[0] -in @('mod','plugin')){$candidate=[uri]::UnescapeDataString($segs[1]);if($candidate -match '^[A-Za-z0-9_.-]+$'){return $candidate}};if($u.DnsSafeHost -in @('curseforge.com','www.curseforge.com','minecraft.curseforge.com') -and $segs.Count -ge 3 -and $segs[0] -eq 'minecraft' -and $segs[1] -eq 'mc-mods'){$candidate=[uri]::UnescapeDataString($segs[2]);if($candidate -match '^[A-Za-z0-9_.-]+$'){return $candidate}}}catch{};return ''}; try { $root=$env:ELB_ROOT; $cfgPath=Join-Path $root 'config.cfg'; if(!(Test-Path -LiteralPath $cfgPath -PathType Leaf)){throw 'config.cfg not found'}; $sec=''; $inside=$false; $gameV=''; $targetName='';  $launcherV=''; $cooldown=3600.0; $show='true'; $mc='26.3'; $loader='fabric'; $pre='false'; $excludeValue=''; $links=@(); foreach($raw in [IO.File]::ReadAllLines($cfgPath,[Text.Encoding]::UTF8)){ $t=$raw.Trim(); if($t -match '^\[([^\]]+)\]$'){ if($inside){throw 'ModLinks block is not closed'}; $sec=$Matches[1]; continue }; if(!$t -or $t.StartsWith('#') -or $t.StartsWith(';')){continue}; if($sec -in @('ModLinks','ClientModLinks')){ if($t -eq '>'){if($inside){throw ('Nested '+$sec+' block')};$inside=$true;continue}; if($t -eq '<'){if(!$inside){throw ('Unexpected '+$sec+' terminator')};$inside=$false;continue}; if($inside){ if($t -match '^([A-Za-z0-9_.-]+)\s+([^:\s]+)\s*:\s*(https://\S+)$'){$cid=if($sec -eq 'ClientModLinks'){$Matches[1]}else{''};$links += [pscustomobject]@{Id=$cid;Label=$Matches[1];Version=$Matches[2];Url=$Matches[3];Type=$sec}} elseif($t -match '^([A-Za-z0-9_.-]+)\s*:\s*(https://\S+)$'){$cid=if($sec -eq 'ClientModLinks'){$Matches[1]}else{''};$links += [pscustomobject]@{Id=$cid;Label=$Matches[1];Version='';Url=$Matches[2];Type=$sec}} elseif($t -match '^https://\S+$'){$links += [pscustomobject]@{Id='';Label='';Version='';Url=$t;Type=$sec}} else {throw ('Invalid '+$sec+' entry: '+$t)}; continue } }; if($sec -eq 'Paths'){if($t -match '^GameDirectory\s*=\s*(.*)$'){$gameV=$Matches[1].Trim()};if($t -match '^TargetModsFolderName\s*=\s*(.*)$'){$targetName=$Matches[1].Trim()};if($t -match '^LauncherExecutable\s*=\s*(.*)$'){$launcherV=$Matches[1].Trim()}}; if($sec -eq 'Downloads'){if($t -match '^MinecraftVersion\s*=\s*(.*)$'){$mc=$Matches[1].Trim()};if($t -match '^ModLoader\s*=\s*(.*)$'){$loader=$Matches[1].Trim()};if($t -match '^AllowPrerelease\s*=\s*(.*)$'){$pre=$Matches[1].Trim().ToLowerInvariant()}}; if($sec -eq 'ModFilters'){if($t -match '^ExcludeKeywords\s*=\s*(.*)$'){$excludeValue=$Matches[1].Trim()}}; if($sec -eq 'Options'){if($t -match '^UpdateCheckCooldown\s*=\s*(.*)$'){$cooldown=[double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)};if($t -match '^ShowRecommendations\s*=\s*(.*)$'){$show=$Matches[1].Trim().ToLowerInvariant()}} }; if($inside){throw 'ModLinks block is not closed'}; $excludeKeywords=@($excludeValue -split ','|ForEach-Object{$_.Trim()}|Where-Object{$_});$links=@($links|Where-Object{-not (Test-LinkExcluded $_ $excludeKeywords)});$duplicateUrls=@($links|Group-Object{$_.Url.TrimEnd('/')}|Where-Object{$_.Count -gt 1});if($duplicateUrls.Count -gt 0){throw ('Duplicate project links across link blocks: '+(($duplicateUrls|ForEach-Object{$_.Name}) -join ', '))};$explicitIds=@($links|Where-Object{$_.Id}|ForEach-Object{$_.Id});$duplicateIds=@($explicitIds|Group-Object|Where-Object{$_.Count -gt 1});if($duplicateIds.Count -gt 0){throw ('Duplicate Fabric mod IDs across link blocks: '+(($duplicateIds|ForEach-Object{$_.Name}) -join ', '))};if(!$gameV -or !$targetName){throw 'GameDirectory or TargetModsFolderName is missing'};if($targetName -match '[\\/:]' -or $targetName -in @('.','..')){throw 'Invalid TargetModsFolderName'};if($loader -ine 'fabric'){throw 'Only Fabric is supported'};if($pre -notin @('true','false') -or $show -notin @('true','false')){throw 'Boolean config value must be true or false'};if($cooldown -lt 0 -or [double]::IsNaN($cooldown) -or [double]::IsInfinity($cooldown)){throw 'UpdateCheckCooldown must be 0 or a positive number'}; $game=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($gameV));$target=Join-Path $game $targetName;$source=Join-Path $game 'mods';if(!(Test-Path -LiteralPath $source -PathType Container)){throw ('Source mods folder not found: '+$source)};$launcher='-';if($launcherV){$launcher=[Environment]::ExpandEnvironmentVariables($launcherV);if(![IO.Path]::IsPathRooted($launcher)){$launcher=Join-Path $root $launcher};$launcher=[IO.Path]::GetFullPath($launcher);if(!(Test-Path -LiteralPath $launcher -PathType Leaf)){throw ('LauncherExecutable not found: '+$launcher)}}; function Get-Mods($d){$r=@();if(!(Test-Path -LiteralPath $d -PathType Container)){return $r};foreach($f in Get-ChildItem -LiteralPath $d -File -Recurse -Filter '*.jar' -Force){$z=$null;$s=$null;$rd=$null;try{$z=[IO.Compression.ZipFile]::OpenRead($f.FullName);$e=$z.GetEntry('fabric.mod.json');if($e){$s=$e.Open();$rd=New-Object IO.StreamReader($s);$m=ConvertFrom-Json -InputObject $rd.ReadToEnd() -ErrorAction Stop;if($m.id -and $m.version){$r += [pscustomobject]@{Id=[string]$m.id;Version=[string]$m.version;DisplayName=[string]$m.name;Name=[string]$m.name;FileName=[string]$f.Name;FullName=[string]$f.FullName}}}}catch{}finally{if($rd){$rd.Dispose()}elseif($s){$s.Dispose()};if($z){$z.Dispose()}}};return $r}; $sourceMetadata=@(Get-Mods $source);$normalizationMap=Read-ClientModIdNormalizationMap -Path (Join-Path (Join-Path (Join-Path $root 'Mods') '.download-cache') 'ClientModIdNormalization.json');$filteredLinks=@();foreach($l in $links){if($l.Type -eq 'ClientModLinks'){$explicitId=[string]$l.Id;$candidateId=if($explicitId){$explicitId}else{Get-ClientModIdFromUrl $l.Url};if(!$candidateId){continue};$resolution=Resolve-ClientModSourceMatch -ExplicitModId $explicitId -CandidateId $candidateId -ProjectUrl ([string]$l.Url) -SourceMetadata $sourceMetadata -KnownMappings $normalizationMap;if($resolution.Status -eq 'Ambiguous'){throw ('Ambiguous local Fabric mod ID '+$candidateId+': '+(($resolution.Candidates|ForEach-Object{$_.Id+' ('+$_.FileName+')'}) -join ', '))};if($resolution.Status -ne 'Found'){continue};$l.Id=[string]$resolution.Mod.Id;if([string]::IsNullOrWhiteSpace([string]$l.Label)){$l.Label=$candidateId};$foundSource=@($sourceMetadata|Where-Object{$_.Id -ieq [string]$l.Id});if($foundSource.Count -ne 1){continue}};$filteredLinks+=$l};$links=@($filteredLinks);$postResolveIds=@($links|Where-Object{$_.Id}|ForEach-Object{$_.Id});$postResolveDuplicates=@($postResolveIds|Group-Object|Where-Object{$_.Count -gt 1});if($postResolveDuplicates.Count -gt 0){throw ('Duplicate Fabric mod IDs in active links: '+(($postResolveDuplicates|ForEach-Object{$_.Name}) -join ', '))}; function Hash-Text($v){$h=[Security.Cryptography.SHA256]::Create();try{return [BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($v))).Replace('-','').ToLowerInvariant()}finally{$h.Dispose()}};function Get-PreparationConfigHash($p){$text=[Text.UTF8Encoding]::new($false).GetString([IO.File]::ReadAllBytes($p));$ev=[Text.RegularExpressions.MatchEvaluator]{param($m);$body=[regex]::Replace($m.Groups[2].Value,'(?im)^[ \t]*JavaArguments[ \t]*=[^\r\n]*(?:\r?\n|$)','');return ($m.Groups[1].Value+$body)};$norm=[regex]::Replace($text,'(?ims)(^\[Options\][ \t]*\r?\n)(.*?)(?=^\[|\z)',$ev);return (Hash-Text $norm)}; $resolved=@();$manual=Join-Path $root 'Mods';$newCache=Join-Path $manual '.download-cache';$cache=$newCache;$legacyCache=Join-Path $root 'DownloadedMods';$legacyCacheManaged=(Test-Path -LiteralPath (Join-Path $legacyCache '.emc-bypass-downloads-managed') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $legacyCache '.emc-download-manifest.json') -PathType Leaf);if(!(Test-Path -LiteralPath $newCache -PathType Container) -and $legacyCacheManaged){$cache=$legacyCache};$cacheOk=($links.Count -eq 0);if($links.Count -gt 0){$mp=Join-Path $cache '.emc-download-manifest.json';$mk=Join-Path $cache '.emc-bypass-downloads-managed';if((Test-Path -LiteralPath $mp -PathType Leaf) -and (Test-Path -LiteralPath $mk -PathType Leaf)){try{$man=Get-Content -LiteralPath $mp -Raw -Encoding UTF8|ConvertFrom-Json -ErrorAction Stop;$ml=@($man.Links);$mf=@($man.Files);$cacheOk=([int]$man.Schema -eq 2 -and [string]$man.MinecraftVersion -ceq $mc -and [string]$man.ModLoader -ieq $loader -and [bool]$man.AllowPrerelease -eq ($pre -eq 'true') -and $ml.Count -eq $mf.Count);$jars=@(Get-ChildItem -LiteralPath $cache -File -Recurse -Filter '*.jar' -Force);if($cacheOk){foreach($l in $links){$identity=if($l.Label){[string]$l.Label}else{[string]$l.Id};$key=if($l.Type -eq 'ClientModLinks'){('ClientModLinks|{0} {1}: {2}' -f $identity,$l.Version,$l.Url)}else{('{0} {1}: {2}' -f $identity,$l.Version,$l.Url)};$idx=@();for($mi=0;$mi -lt $ml.Count;$mi++){if([string]$ml[$mi] -ceq $key){$idx+=$mi}};if($idx.Count -ne 1){$cacheOk=$false;break};$en=$mf[$idx[0]];if([string]$en.SourceUrl -cne $l.Url -or !$en.ModId -or !$en.ExpectedVersion){$cacheOk=$false;break};if($l.Id -and [string]$en.ModId -ine $l.Id){$cacheOk=$false;break};if($l.Version -and [string]$en.Version -cne $l.Version -and [string]$en.Version -notmatch ('(?i)(?<![0-9A-Za-z])'+[regex]::Escape($l.Version)+'(?![0-9A-Za-z])')){$cacheOk=$false;break};if([bool]$en.InstalledMatch){if(!$en.ReleaseId){$cacheOk=$false;break};$localMods=@(Get-Mods $source)+@(Get-Mods $manual|Where-Object{-not $_.FullName.StartsWith(($cache.TrimEnd([char[]]@([char]92,[char]47))+[IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase)});$sm=@($localMods|Where-Object{$_.Id -ieq [string]$en.ModId});if($sm.Count -ne 1 -or $sm[0].Version -cne [string]$en.ExpectedVersion){$cacheOk=$false;break};$resolved += [pscustomobject]@{Id=[string]$en.ModId;Version=[string]$en.ExpectedVersion};continue};$fn=[string]$en.FileName;if(!$fn -or [IO.Path]::GetFileName($fn) -cne $fn){$cacheOk=$false;break};$fp=Join-Path $cache $fn;if(!(Test-Path -LiteralPath $fp -PathType Leaf)){$cacheOk=$false;break};$fi=Get-Item -LiteralPath $fp;if([long]$fi.Length -ne [long]$en.Length -or (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant() -cne [string]$en.Sha256){$cacheOk=$false;break};$cm=@(Get-Mods $cache|Where-Object{$_.Id -ieq [string]$en.ModId});if($cm.Count -ne 1 -or $cm[0].Version -cne [string]$en.ExpectedVersion){$cacheOk=$false;break};$resolved += [pscustomobject]@{Id=[string]$en.ModId;Version=[string]$en.ExpectedVersion}}}}catch{$cacheOk=$false}}}; $versionsOk=$true;if($links.Count -gt 0){$mods=@(Get-Mods $target);for($i=0;$i -lt $links.Count;$i++){$l=$links[$i];if($cacheOk){$id=$resolved[$i].Id;$ver=$resolved[$i].Version;$strict=$true}elseif($l.Id -and $l.Version){$id=$l.Id;$ver=$l.Version;$strict=$false}else{$versionsOk=$false;break};$found=@($mods|Where-Object{$_.Id -ieq $id});if($found.Count -ne 1){$versionsOk=$false;break};if($strict){if($found[0].Version -cne $ver){$versionsOk=$false;break}}elseif($found[0].Version -cne $ver -and $found[0].Version -notmatch ('^'+[regex]::Escape($ver)+'[+_-].*')){$versionsOk=$false;break}}};if($versionsOk -and $links.Count -gt 0){$sourceMetadata=@(Get-Mods $source);for($i=0;$i -lt $links.Count;$i++){$l=$links[$i];if($l.Type -eq 'ClientModLinks'){$id=if($cacheOk){[string]$resolved[$i].Id}else{[string]$l.Id};if(!$id){$versionsOk=$false;break};$foundSource=@($sourceMetadata|Where-Object{$_.Id -ieq $id});if($foundSource.Count -ne 1){$versionsOk=$false;break}}}};$inputBuilder=New-Object Text.StringBuilder;foreach($f in Get-ChildItem -LiteralPath $source -File -Recurse -Force|Sort-Object FullName){$rel=$f.FullName.Substring($source.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$inputBuilder.Append(([char]10+'SRC|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))};$manual=Join-Path $root 'Mods';if(Test-Path -LiteralPath $manual -PathType Container){$cachePrefix=$cache.TrimEnd([char[]]@([char]92,[char]47))+[IO.Path]::DirectorySeparatorChar;foreach($f in Get-ChildItem -LiteralPath $manual -File -Recurse -Filter '*.jar' -Force|Where-Object{-not $_.FullName.StartsWith($cachePrefix,[System.StringComparison]::OrdinalIgnoreCase)}|Sort-Object FullName){$rel=$f.FullName.Substring($manual.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$inputBuilder.Append(([char]10+'MANUAL|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))}};$inputHash=Hash-Text $inputBuilder.ToString();$cfgHash=Get-PreparationConfigHash $cfgPath;$owner=$target+'.managed-by-goldfrite-script';$cf=Join-Path $target '.emc-bypass-config-sha256';$inf=Join-Path $target '.emc-bypass-inputs-sha256';$thf=Join-Path $target '.emc-bypass-target-sha256';$targetHashOk=$false;if(Test-Path -LiteralPath $thf -PathType Leaf){$tb=New-Object Text.StringBuilder;foreach($f in Get-ChildItem -LiteralPath $target -File -Recurse -Force|Where-Object{$_.FullName -ine $thf}|Sort-Object FullName){$rel=$f.FullName.Substring($target.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$tb.Append(([char]10+'TARGET|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))};$targetHashOk=((Get-Content -LiteralPath $thf -Raw).Trim() -ceq (Hash-Text $tb.ToString()))};$ready=(Test-Path -LiteralPath $target -PathType Container) -and (Test-Path -LiteralPath $owner -PathType Leaf) -and (Test-Path -LiteralPath $cf -PathType Leaf) -and (Test-Path -LiteralPath $inf -PathType Leaf) -and $targetHashOk -and ((Get-Content -LiteralPath $cf -Raw).Trim() -ceq $cfgHash) -and ((Get-Content -LiteralPath $inf -Raw).Trim() -ceq $inputHash) -and $versionsOk;$legacyExtra=Join-Path $root 'ExtraMods';$legacyExtraJars=@();if(Test-Path -LiteralPath $legacyExtra -PathType Container){$legacyExtraJars=@(Get-ChildItem -LiteralPath $legacyExtra -File -Recurse -Filter '*.jar' -Force)};if(($legacyCacheManaged -and -not (Test-Path -LiteralPath $newCache -PathType Container)) -or $legacyExtraJars.Count -gt 0){$ready=$false}; $cooling=$false;$statePath=Join-Path $root 'UpdateCheckState.json';if($cooldown -gt 0 -and (Test-Path -LiteralPath $statePath -PathType Leaf)){try{$st=Get-Content -LiteralPath $statePath -Raw -Encoding UTF8|ConvertFrom-Json;$last=[DateTime]::Parse([string]$st.LastCheckUtc).ToUniversalTime();$cooling=([int]$st.ClientModResolver -eq 9) -and ($last.AddSeconds($cooldown) -gt [DateTime]::UtcNow)}catch{}};$status='PREPARE_ONLINE';if($links.Count -eq 0){if($ready){$status='READY'}else{$status='PREPARE_OFFLINE'}}elseif($ready -and ($cooling -or $env:ELB_AFTER_PREPARATION -eq '1')){$status='READY'}elseif($cooling){if($cacheOk){$status='PREPARE_OFFLINE'}else{$status='COOLDOWN_BLOCKED'}}; $record=$status+'|'+$target+'|'+$launcher+'|'+$show+'|OK';[IO.File]::WriteAllText($env:ELB_RESULT,$record,[Text.UTF8Encoding]::new($false)) } catch { $msg=$_.Exception.Message -replace '[\r\n|]+',' ';[IO.File]::WriteAllText($env:ELB_RESULT,('ERROR|-|-|false|'+$msg),[Text.UTF8Encoding]::new($false));[Console]::Error.WriteLine($msg);exit 1 }
}
elseif ($Mode -eq 'Prepare') {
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
[void](Remove-AbandonedDownloadedModsTempDirectories -Root $scriptRoot)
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
            Provides = @($metadata.provides | ForEach-Object { [string]$_ })
        }
    }
    catch { return $null }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $zip) { $zip.Dispose() }
    }
}

function Test-ReleaseVersionMatch {
    param([string]$ReleaseVersion, [string]$ExpectedVersion)

    if ([string]::IsNullOrWhiteSpace($ExpectedVersion)) { return $true }
    if ($ReleaseVersion -ceq $ExpectedVersion) { return $true }
    # The configured pin refers to the version label on Modrinth/CurseForge,
    # not necessarily to fabric.mod.json's internal mod version.
    # Token boundaries allow pins such as 0.9.6 to match mc26.3-0.9.6+fabric,
    # while preventing 2.2.3 from matching 2.2.30.
    $pattern = '(?i)(?<![0-9A-Za-z])' + [regex]::Escape($ExpectedVersion) + '(?![0-9A-Za-z])'
    return [regex]::IsMatch([string]$ReleaseVersion, $pattern)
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

function Get-ModLinkIdentityParts {
    param([Parameter(Mandatory = $true)][object]$Link)

    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace([string]$Link.LinkLabel)) {
        $parts += [string]$Link.LinkLabel
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Link.ModId)) {
        $parts += [string]$Link.ModId
    }

    try {
        $uri = [Uri][string]$Link.Url
        $segments = @($uri.AbsolutePath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
        $slug = ''
        if ($uri.DnsSafeHost -in @('modrinth.com', 'www.modrinth.com')) {
            if ($segments.Count -ge 2 -and $segments[0] -in @('mod', 'plugin')) {
                $slug = [Uri]::UnescapeDataString($segments[1])
            }
        }
        elseif ($uri.DnsSafeHost -in @('curseforge.com', 'www.curseforge.com', 'minecraft.curseforge.com')) {
            if ($segments.Count -ge 3 -and $segments[0] -eq 'minecraft' -and $segments[1] -eq 'mc-mods') {
                $slug = [Uri]::UnescapeDataString($segments[2])
            }
        }
        elseif ($uri.DnsSafeHost -in @('github.com', 'www.github.com')) {
            if ($segments.Count -ge 2) {
                $slug = [Uri]::UnescapeDataString($segments[0]) + '/' + [Uri]::UnescapeDataString($segments[1])
            }
        }
        elseif ([System.IO.Path]::GetExtension($uri.AbsolutePath) -ieq '.jar') {
            $slug = [Uri]::UnescapeDataString([System.IO.Path]::GetFileName($uri.AbsolutePath))
        }
        if (-not [string]::IsNullOrWhiteSpace($slug)) { $parts += $slug }
    }
    catch {
        # Invalid or unsupported URLs are rejected by the downloader if they are not filtered.
    }

    return $parts
}

function Get-ClientModIdFromUrl {
    param([Parameter(Mandatory = $true)][string]$Url)

    try {
        $uri = [Uri]$Url
        $segments = @($uri.AbsolutePath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
        $candidate = ''
        if ($uri.DnsSafeHost -in @('github.com', 'www.github.com') -and $segments.Count -ge 2) {
            # GitHub project links may also point at /releases/download/...;
            # the repository remains the second path segment.
            $candidate = [Uri]::UnescapeDataString($segments[1])
            if ($candidate.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
                $candidate = $candidate.Substring(0, $candidate.Length - 4)
            }
        }
        elseif ($uri.DnsSafeHost -in @('modrinth.com', 'www.modrinth.com') -and
            $segments.Count -ge 2 -and $segments[0] -in @('mod', 'plugin')) {
            $candidate = [Uri]::UnescapeDataString($segments[1])
        }
        elseif ($uri.DnsSafeHost -in @('curseforge.com', 'www.curseforge.com', 'minecraft.curseforge.com') -and
            $segments.Count -ge 3 -and $segments[0] -eq 'minecraft' -and $segments[1] -eq 'mc-mods') {
            $candidate = [Uri]::UnescapeDataString($segments[2])
        }

        if ($candidate -match '^[A-Za-z0-9_.-]+$') { return $candidate }
    }
    catch {
        # Unsupported URL shapes need an explicit mod ID in the config.
    }
    return ''
}

function Find-ModLinkExcludeKeyword {
    param([Parameter(Mandatory = $true)][object]$Link, [string[]]$Keywords = @())

    $identityParts = @(Get-ModLinkIdentityParts -Link $Link)
    foreach ($keywordValue in $Keywords) {
        $keyword = [string]$keywordValue
        if ([string]::IsNullOrWhiteSpace($keyword)) { continue }
        foreach ($partValue in $identityParts) {
            $part = [string]$partValue
            if (-not [string]::IsNullOrWhiteSpace($part) -and
                $part.IndexOf($keyword, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $keyword
            }
        }
    }
    return $null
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
    if ($Service -eq 'GitHub' -and $hostName -notin @('github.com', 'www.github.com')) {
        throw "GitHub вернул неожиданный домен загрузки: $hostName"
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

function Get-LocalModById {
    param([object]$Config, [string]$ModId)

    if ([string]::IsNullOrWhiteSpace($ModId)) { return $null }

    $matches = @()
    $directories = @([string]$Config.SourceModsDirectory, [string]$Config.ManualModsDirectory) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique
    $cacheDirectory = [string]$Config.DownloadDirectory
    $cachePrefix = ''
    if (-not [string]::IsNullOrWhiteSpace($cacheDirectory)) {
        $cachePrefix = ([IO.Path]::GetFullPath($cacheDirectory)).TrimEnd([char[]]@([char]92, [char]47)) + [IO.Path]::DirectorySeparatorChar
    }

    foreach ($directory in $directories) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($file in Get-ChildItem -LiteralPath $directory -File -Recurse -Filter '*.jar' -Force) {
            if ($cachePrefix -and $file.FullName.StartsWith($cachePrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $metadata = Get-FabricModMetadata -Path $file.FullName
            if ($null -ne $metadata -and $metadata.Id -ieq $ModId) {
                $matches += [pscustomobject]@{
                    Id = [string]$metadata.Id
                    Version = [string]$metadata.Version
                    Name = [string]$metadata.Name
                    FileName = [string]$file.Name
                    FullName = [string]$file.FullName
                }
            }
        }
    }

    if ($matches.Count -ne 1) { return $null }
    return $matches[0]
}

function Get-CachedInstalledLocalMatch {
    param(
        [object]$CachedEntry,
        [string]$CurrentReleaseId,
        [object]$Link,
        [object]$Config
    )

    # The source mods folder and the user's manual Mods folder survive a
    # prepared-folder rebuild, so a duplicate payload is unnecessary there.
    if ($null -eq $CachedEntry) { return $null }
    if ([string]::IsNullOrWhiteSpace([string]$CurrentReleaseId) -or
        [string]$CachedEntry.ReleaseId -cne $CurrentReleaseId -or
        [string]::IsNullOrWhiteSpace([string]$CachedEntry.ModId) -or
        [string]::IsNullOrWhiteSpace([string]$CachedEntry.ExpectedVersion)) {
        return $null
    }

    $sourceMod = Get-LocalModById -Config $Config -ModId ([string]$CachedEntry.ModId)
    if ($null -eq $sourceMod -or $sourceMod.Version -cne [string]$CachedEntry.ExpectedVersion) {
        return $null
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Link.ModId) -and
        $sourceMod.Id -ine [string]$Link.ModId) {
        return $null
    }

    return [pscustomobject]@{
        SourceUrl = [string]$Link.Url
        FileName = ''
        Version = [string]$CachedEntry.Version
        ReleaseId = $CurrentReleaseId
        Title = [string]$CachedEntry.Title
        Sha256 = ''
        Length = 0L
        ModId = [string]$sourceMod.Id
        ExpectedVersion = [string]$sourceMod.Version
        InstalledMatch = $true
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
            $matchingVersions = @($versions | Where-Object {
                Test-ReleaseVersionMatch -ReleaseVersion ([string]$_.version_number) -ExpectedVersion $expectedVersion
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
    if ($null -ne $cachedEntry) {
        $installedMatch = Get-CachedInstalledLocalMatch -CachedEntry $cachedEntry -CurrentReleaseId ([string]$version.id) -Link $Config.ModLinks[$Index - 1] -Config $Config
        if ($null -ne $installedMatch) {
            Write-Host ("  [SKIP] Мод {0} уже установлен ({1}); JAR не копируется в кэш." -f $installedMatch.ModId, $installedMatch.ExpectedVersion) -ForegroundColor DarkGray
            return $installedMatch
        }
    }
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
    if ($null -ne $cachedEntry) {
        $installedMatch = Get-CachedInstalledLocalMatch -CachedEntry $cachedEntry -CurrentReleaseId ([string]$file.id) -Link $Config.ModLinks[$Index - 1] -Config $Config
        if ($null -ne $installedMatch) {
            Write-Host ("  [SKIP] Мод {0} уже установлен ({1}); JAR не копируется в кэш." -f $installedMatch.ModId, $installedMatch.ExpectedVersion) -ForegroundColor DarkGray
            return $installedMatch
        }
    }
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

function Test-IgnoredGitHubAssetName {
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return $true }
    # Ignore GitHub source archives and non-runtime helper artifacts.
    # This intentionally matches separator variants such as sources.jar,
    # source-code.zip, source_code.jar and mod-shadow.jar.
    return [regex]::IsMatch($Name, '(?i)(?<![a-z0-9])(?:source[\s._-]*code|sources?|shadow)(?![a-z0-9])')
}

function Test-GitHubReleaseVersionMatch {
    param([string]$ReleaseVersion, [string]$ExpectedVersion)

    $releaseCandidate = [string]$ReleaseVersion
    $expectedCandidate = [string]$ExpectedVersion
    if ($releaseCandidate -match '^[vV](?=\d)') { $releaseCandidate = $releaseCandidate.Substring(1) }
    if ($expectedCandidate -match '^[vV](?=\d)') { $expectedCandidate = $expectedCandidate.Substring(1) }
    return Test-ReleaseVersionMatch -ReleaseVersion $releaseCandidate -ExpectedVersion $expectedCandidate
}

function Get-GitHubFile {
    param([string]$ProjectUrl, [string]$DestinationDirectory, [int]$Index, [object]$Config)

    $uri = [Uri]$ProjectUrl
    if ($uri.DnsSafeHost -notin @('github.com', 'www.github.com')) {
        throw "Это не ссылка GitHub: $ProjectUrl"
    }

    $segments = @($uri.AbsolutePath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
    if ($segments.Count -lt 2) {
        throw "Ожидается ссылка GitHub вида https://github.com/owner/repository: $ProjectUrl"
    }

    $owner = [Uri]::UnescapeDataString($segments[0])
    $repository = [Uri]::UnescapeDataString($segments[1])
    if ($repository.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
        $repository = $repository.Substring(0, $repository.Length - 4)
    }
    if ($owner -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$' -or
        $repository -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "Не удалось разобрать владельца или репозиторий GitHub: $ProjectUrl"
    }

    $pinnedTag = $null
    if ($segments.Count -ge 4 -and $segments[2] -eq 'releases' -and $segments[3] -eq 'tag') {
        if ($segments.Count -lt 5) { throw "В ссылке GitHub не указан tag релиза: $ProjectUrl" }
        $pinnedTag = [Uri]::UnescapeDataString($segments[4])
    }
    elseif ($segments.Count -gt 2) {
        $validReleasePage = ($segments.Count -eq 3 -and $segments[2] -eq 'releases') -or
            ($segments.Count -eq 4 -and $segments[2] -eq 'releases' -and $segments[3] -eq 'latest')
        if (-not $validReleasePage) {
            throw "Поддерживаются ссылки на репозиторий, страницу releases или конкретный tag: $ProjectUrl"
        }
    }

    $headers = @{
        'Accept' = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2026-03-10'
    }
    $apiBase = 'https://api.github.com/repos/{0}/{1}' -f [Uri]::EscapeDataString($owner), [Uri]::EscapeDataString($repository)
    $expectedVersion = [string]$Config.ModLinks[$Index - 1].ExpectedVersion
    $release = $null

    if (-not [string]::IsNullOrWhiteSpace($pinnedTag)) {
        $tagUri = '{0}/releases/tags/{1}' -f $apiBase, [Uri]::EscapeDataString($pinnedTag)
        $release = Invoke-ApiGet -Uri $tagUri -Headers $headers -ServiceName 'GitHub'
    }
    elseif (-not [string]::IsNullOrWhiteSpace($expectedVersion) -or [bool]$Config.AllowPrerelease) {
        $releasesUri = $apiBase + '/releases?per_page=100'
        $releasesResponse = Invoke-ApiGet -Uri $releasesUri -Headers $headers -ServiceName 'GitHub'
        $releases = @(Expand-ApiResponseItems -Response $releasesResponse | Where-Object {
            $_.draft -ne $true -and (([bool]$Config.AllowPrerelease) -or $_.prerelease -ne $true)
        })
        if (-not [string]::IsNullOrWhiteSpace($expectedVersion)) {
            $releases = @($releases | Where-Object {
                (Test-GitHubReleaseVersionMatch -ReleaseVersion ([string]$_.tag_name) -ExpectedVersion $expectedVersion) -or
                (Test-GitHubReleaseVersionMatch -ReleaseVersion ([string]$_.name) -ExpectedVersion $expectedVersion)
            })
        }
        if ($releases.Count -eq 0) {
            if ($expectedVersion) {
                throw "GitHub не нашёл релиз '$expectedVersion' для $owner/$repository."
            }
            throw "GitHub не вернул подходящих релизов для $owner/$repository."
        }
        $release = Select-LatestApiItem -Items $releases -DateProperty 'published_at' -ServiceName 'GitHub'
    }
    else {
        $release = Invoke-ApiGet -Uri ($apiBase + '/releases/latest') -Headers $headers -ServiceName 'GitHub'
    }

    if ($null -eq $release -or $release.draft -eq $true) {
        throw "GitHub не вернул опубликованный релиз для $owner/$repository."
    }
    if ($release.prerelease -eq $true -and -not [bool]$Config.AllowPrerelease) {
        throw "Релиз '$($release.tag_name)' для $owner/$repository является prerelease. Включи AllowPrerelease = true или выбери стабильный tag."
    }
    if ($expectedVersion -and
        -not (Test-GitHubReleaseVersionMatch -ReleaseVersion ([string]$release.tag_name) -ExpectedVersion $expectedVersion) -and
        -not (Test-GitHubReleaseVersionMatch -ReleaseVersion ([string]$release.name) -ExpectedVersion $expectedVersion)) {
        throw "Релиз GitHub '$($release.tag_name)' не совпадает с указанной версией '$expectedVersion'."
    }

    $assets = @($release.assets | Where-Object {
        $_.state -eq 'uploaded' -and
            [System.IO.Path]::GetExtension([string]$_.name) -ieq '.jar' -and
            -not (Test-IgnoredGitHubAssetName -Name ([string]$_.name)) -and
            -not [string]::IsNullOrWhiteSpace([string]$_.browser_download_url)
    })

    # If the release provides several JARs, prefer the Fabric-labelled one.
    # Never guess between multiple remaining candidates: the user can use a
    # direct releases/download/...jar URL to select an exact asset.
    $fabricAssets = @($assets | Where-Object { [string]$_.name -match '(?i)fabric' })
    if ($fabricAssets.Count -gt 0) { $assets = $fabricAssets }
    if ($assets.Count -eq 0) {
        throw "В релизе '$($release.tag_name)' для $owner/$repository нет подходящего JAR. Игнорируются source code, sources и shadow."
    }
    if ($assets.Count -gt 1) {
        $assetNames = @($assets | ForEach-Object { [string]$_.name }) -join ', '
        throw "В релизе GitHub найдено несколько подходящих JAR: $assetNames. Укажи прямую ссылку на нужный файл в [ModLinks]."
    }

    $asset = $assets[0]
    $downloadUrl = Test-AllowedDownloadUrl -Url ([string]$asset.browser_download_url) -Service 'GitHub'
    $destinationName = Get-SafeJarName -Name ([string]$asset.name) -Index $Index
    $destinationPath = Join-Path $DestinationDirectory $destinationName
    $releaseId = '{0}:{1}' -f [string]$release.id, [string]$asset.id

    $cachedEntry = $null
    $cachedFiles = @($Config.CachedFiles)
    if ($cachedFiles.Count -ge $Index) { $cachedEntry = $cachedFiles[$Index - 1] }
    $cachedPath = $null
    if ($null -ne $cachedEntry) {
        $installedMatch = Get-CachedInstalledLocalMatch -CachedEntry $cachedEntry -CurrentReleaseId $releaseId -Link $Config.ModLinks[$Index - 1] -Config $Config
        if ($null -ne $installedMatch) {
            Write-Host ("  [SKIP] Мод {0} уже установлен ({1}); JAR не копируется в кэш." -f $installedMatch.ModId, $installedMatch.ExpectedVersion) -ForegroundColor DarkGray
            return $installedMatch
        }
    }
    if ($null -ne $cachedEntry -and
        [string]$cachedEntry.ReleaseId -ceq $releaseId -and
        -not [string]::IsNullOrWhiteSpace([string]$Config.CachedDirectory) -and
        -not [string]::IsNullOrWhiteSpace([string]$cachedEntry.FileName)) {
        $cachedPath = Join-Path ([string]$Config.CachedDirectory) ([string]$cachedEntry.FileName)
    }

    if ($cachedPath -and (Test-Path -LiteralPath $cachedPath -PathType Leaf)) {
        Copy-Item -LiteralPath $cachedPath -Destination $destinationPath -Force
        Write-Host '  Релиз GitHub не изменился: используется проверенный JAR из кэша.' -ForegroundColor DarkGray
    }
    else {
        Invoke-WebRequest -Method Get -Uri $downloadUrl -OutFile $destinationPath -UseBasicParsing -TimeoutSec 300 -Headers @{} -UserAgent 'EMC-Launch-Bypass/1.0 (mod installer)' -ErrorAction Stop
    }

    Test-JarArchive -Path $destinationPath
    $metadata = Get-FabricModMetadata -Path $destinationPath
    if ($null -eq $metadata) {
        throw "GitHub asset '$($asset.name)' не содержит корректный fabric.mod.json."
    }

    $assetSize = 0L
    if ([long]::TryParse([string]$asset.size, [ref]$assetSize) -and $assetSize -gt 0) {
        if ([long](Get-Item -LiteralPath $destinationPath).Length -ne $assetSize) {
            throw "Размер скачанного GitHub asset '$($asset.name)' не совпадает с размером из API."
        }
    }

    $assetDigest = [string]$asset.digest
    if ($assetDigest -match '^sha256:([0-9a-fA-F]{64})$') {
        $expectedDigest = [string]$Matches[1]
        $actualDigest = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualDigest -ne $expectedDigest.ToLowerInvariant()) {
            throw "SHA-256 GitHub asset '$($asset.name)' не совпадает с digest из API."
        }
    }

    $releaseVersion = [string]$release.tag_name
    if ([string]::IsNullOrWhiteSpace($releaseVersion)) { $releaseVersion = [string]$release.name }
    $releaseTitle = [string]$release.name
    if ([string]::IsNullOrWhiteSpace($releaseTitle)) { $releaseTitle = "$owner/$repository" }
    return [pscustomobject]@{
        SourceUrl = $ProjectUrl
        FileName = $destinationName
        Version = $releaseVersion
        ReleaseId = $releaseId
        Title = $releaseTitle
        Sha256 = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Length = (Get-Item -LiteralPath $destinationPath).Length
    }
}

function Get-DirectJarFile {
    param([string]$DownloadUrl, [string]$DestinationDirectory, [int]$Index)

    try { $uri = [Uri]$DownloadUrl }
    catch { throw "Некорректная прямая ссылка на JAR: $DownloadUrl" }
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https') {
        throw "Прямая ссылка на мод должна использовать HTTPS: $DownloadUrl"
    }

    $fileName = [Uri]::UnescapeDataString([System.IO.Path]::GetFileName($uri.AbsolutePath))
    if ([System.IO.Path]::GetExtension($fileName) -ine '.jar') {
        throw "Прямая ссылка должна вести на файл .jar: $DownloadUrl"
    }
    if (Test-IgnoredGitHubAssetName -Name $fileName) {
        throw "Файл '$fileName' пропущен: source code, sources и shadow не загружаются как моды."
    }

    $destinationName = Get-SafeJarName -Name $fileName -Index $Index
    $destinationPath = Join-Path $DestinationDirectory $destinationName
    Invoke-WebRequest -Method Get -Uri $uri.AbsoluteUri -OutFile $destinationPath -UseBasicParsing -TimeoutSec 300 -Headers @{} -UserAgent 'EMC-Launch-Bypass/1.0 (mod installer)' -ErrorAction Stop

    Test-JarArchive -Path $destinationPath
    $metadata = Get-FabricModMetadata -Path $destinationPath
    if ($null -eq $metadata) {
        throw "По прямой ссылке '$DownloadUrl' скачан JAR без корректного fabric.mod.json."
    }

    $modTitle = [string]$metadata.Name
    if ([string]::IsNullOrWhiteSpace($modTitle)) { $modTitle = [string]$metadata.Id }
    return [pscustomobject]@{
        SourceUrl = $DownloadUrl
        FileName = $destinationName
        Version = [string]$metadata.Version
        ReleaseId = 'sha256:' + (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Title = $modTitle
        Sha256 = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Length = (Get-Item -LiteralPath $destinationPath).Length
    }
}

function Get-ModLinkManifestKey {
    param([object]$Link)

    $identity = [string]$Link.ModId
    if (-not [string]::IsNullOrWhiteSpace([string]$Link.LinkLabel)) {
        $identity = [string]$Link.LinkLabel
    }
    if ([string]$Link.LinkType -eq 'ClientModLinks') {
        return ('ClientModLinks|{0} {1}: {2}' -f $identity, [string]$Link.ExpectedVersion, [string]$Link.Url)
    }
    return ('{0} {1}: {2}' -f $identity, [string]$Link.ExpectedVersion, [string]$Link.Url)
}

function Find-ManifestEntryForLink {
    param([Parameter(Mandatory = $true)][object]$Manifest, [Parameter(Mandatory = $true)][object]$Link)

    $manifestLinks = @($Manifest.Links)
    $manifestFiles = @($Manifest.Files)
    $key = Get-ModLinkManifestKey -Link $Link
    $matchingIndexes = @()
    for ($i = 0; $i -lt $manifestLinks.Count; $i++) {
        if ([string]$manifestLinks[$i] -ceq $key) { $matchingIndexes += $i }
    }
    if ($matchingIndexes.Count -ne 1) { return $null }
    if ($matchingIndexes[0] -ge $manifestFiles.Count) { return $null }
    return $manifestFiles[$matchingIndexes[0]]
}

function Set-ResolvedModLinksFromManifest {
    param([string]$DownloadDirectory, [object]$Config)

    $manifestPath = Join-Path $DownloadDirectory '.emc-download-manifest.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    foreach ($link in @($Config.ModLinks)) {
        $entry = Find-ManifestEntryForLink -Manifest $manifest -Link $link
        if ($null -eq $entry) {
            throw "В кэше нет однозначной записи для ссылки '$($link.Url)'."
        }
        $link | Add-Member -NotePropertyName ResolvedModId -NotePropertyValue ([string]$entry.ModId) -Force
        $link | Add-Member -NotePropertyName ResolvedVersion -NotePropertyValue ([string]$entry.ExpectedVersion) -Force
    }
}

function Prune-DownloadedModsCache {
    param([string]$DownloadDirectory, [object]$Config)

    $manifestPath = Join-Path $DownloadDirectory '.emc-download-manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    $activeKeys = @(@($Config.ModLinks) | ForEach-Object { Get-ModLinkManifestKey -Link $_ })
    $activeEntries = @()
    $activeFiles = @()

    foreach ($link in @($Config.ModLinks)) {
        $entry = Find-ManifestEntryForLink -Manifest $manifest -Link $link
        if ($null -eq $entry) { throw "В кэше нет записи для активной ссылки '$($link.Url)'." }
        $activeEntries += $entry
        $activeFiles += [string]$entry.FileName
    }

    $oldLinks = @($manifest.Links)
    $oldEntries = @($manifest.Files)
    for ($i = 0; $i -lt $oldLinks.Count -and $i -lt $oldEntries.Count; $i++) {
        if ($activeKeys -cnotcontains [string]$oldLinks[$i]) {
            $oldName = [string]$oldEntries[$i].FileName
            if (-not [string]::IsNullOrWhiteSpace($oldName) -and
                [System.IO.Path]::GetFileName($oldName) -ceq $oldName -and
                $activeFiles -notcontains $oldName) {
                $oldPath = Join-Path $DownloadDirectory $oldName
                if (Test-Path -LiteralPath $oldPath -PathType Leaf) {
                    Remove-Item -LiteralPath $oldPath -Force
                }
            }
        }
    }

    $manifest.Links = [object[]]$activeKeys
    $manifest.Files = [object[]]$activeEntries
    $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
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
            @($manifest.Links).Count -ne @($manifest.Files).Count) { return $false }

        foreach ($link in $links) {
            $entry = Find-ManifestEntryForLink -Manifest $manifest -Link $link
            if ($null -eq $entry) { return $false }
            if ([string]::IsNullOrWhiteSpace([string]$entry.ModId) -or
                [string]::IsNullOrWhiteSpace([string]$entry.ExpectedVersion) -or
                [string]$entry.SourceUrl -cne [string]$link.Url) { return $false }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and [string]$entry.ModId -ine [string]$link.ModId) { return $false }
            if (-not (Test-ReleaseVersionMatch -ReleaseVersion ([string]$entry.Version) -ExpectedVersion ([string]$link.ExpectedVersion))) { return $false }

            if ([bool]$entry.InstalledMatch) {
                if ([string]::IsNullOrWhiteSpace([string]$entry.ReleaseId)) { return $false }
                $sourceMod = Get-LocalModById -Config $Config -ModId ([string]$entry.ModId)
                if ($null -eq $sourceMod -or $sourceMod.Version -cne [string]$entry.ExpectedVersion) { return $false }
                continue
            }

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
            $normalizationMap = Join-Path $DownloadDirectory 'ClientModIdNormalization.json'
            if (Test-Path -LiteralPath $marker -PathType Leaf) {
                if (Test-Path -LiteralPath $normalizationMap -PathType Leaf) {
                    Get-ChildItem -LiteralPath $DownloadDirectory -Force |
                        Where-Object { $_.FullName -ine $normalizationMap } |
                        Remove-Item -Recurse -Force
                }
                else {
                    Remove-Item -LiteralPath $DownloadDirectory -Recurse -Force
                }
            }
        }
        return
    }

    if ($Offline) {
        if (-not (Test-DownloadedModsCache -DownloadDirectory $DownloadDirectory -Config $Config)) {
            throw 'Кулдаун активен, а локальный кэш не содержит требуемые версии модов. Сетевой запрос не выполнялся. Дождись окончания кулдауна или установи UpdateCheckCooldown = 0.'
        }
        Set-ResolvedModLinksFromManifest -DownloadDirectory $DownloadDirectory -Config $Config
        Prune-DownloadedModsCache -DownloadDirectory $DownloadDirectory -Config $Config
        Write-Host 'Кулдаун активен: используются проверенные версии из локального кэша; сетевые запросы не выполнялись.' -ForegroundColor Yellow
        return
    }

    $previousCacheIsValid = Test-DownloadedModsCache -DownloadDirectory $DownloadDirectory -Config $Config
    $previousManifest = $null
    if ($previousCacheIsValid) {
        $previousManifest = Get-Content -LiteralPath (Join-Path $DownloadDirectory '.emc-download-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $activeCachedFiles = @()
        foreach ($link in $links) {
            $entry = Find-ManifestEntryForLink -Manifest $previousManifest -Link $link
            if ($null -eq $entry) { throw "В кэше нет записи для активной ссылки '$($link.Url)'." }
            $activeCachedFiles += $entry
        }
        $Config | Add-Member -NotePropertyName CachedFiles -NotePropertyValue @($activeCachedFiles) -Force
        $Config | Add-Member -NotePropertyName CachedDirectory -NotePropertyValue $DownloadDirectory -Force
    }
    else {
        $Config | Add-Member -NotePropertyName CachedFiles -NotePropertyValue @() -Force
        $Config | Add-Member -NotePropertyName CachedDirectory -NotePropertyValue '' -Force
    }

    $tempDirectory = Join-Path $scriptRoot ('.DownloadedMods.tmp-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null
    $tempOwnerMarker = Join-Path $tempDirectory '.emc-bypass-temp-owner.json'
    $currentProcess = Get-Process -Id $PID -ErrorAction Stop
    $tempOwnerInfo = [pscustomobject]@{
        ProcessId = [int]$PID
        ProcessStartTimeUtcTicks = [long]$currentProcess.StartTime.ToUniversalTime().Ticks
    }
    [IO.File]::WriteAllText($tempOwnerMarker, ($tempOwnerInfo | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
    $manifestFiles = @()
    try {
        Write-Section 'Загрузка модов по ссылкам'
        for ($i = 0; $i -lt $links.Count; $i++) {
            $link = $links[$i]
            $projectUrl = [string]$link.Url
            $linkGroup = if ([string]$link.LinkType -eq 'ClientModLinks') { 'ClientModLinks' } else { 'ModLinks' }
            $linkName = if (-not [string]::IsNullOrWhiteSpace([string]$link.LinkLabel)) { [string]$link.LinkLabel } elseif (-not [string]::IsNullOrWhiteSpace([string]$link.ModId)) { [string]$link.ModId } else { $projectUrl }
            if ($projectUrl -match '^https://(www\.)?modrinth\.com/') {
                $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$link.ExpectedVersion)) { 'latest' } else { [string]$link.ExpectedVersion }
                Write-Host ('[{0}/{1}] [{2}] Modrinth: {3} [{4}]' -f ($i + 1), $links.Count, $linkGroup, $linkName, $versionLabel)
                $downloadInfo = Get-ModrinthFile -ProjectUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1) -Config $Config
            }
            elseif ($projectUrl -match '^https://(www\.|minecraft\.)?curseforge\.com/') {
                $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$link.ExpectedVersion)) { 'latest' } else { [string]$link.ExpectedVersion }
                Write-Host ('[{0}/{1}] [{2}] CurseForge: {3} [{4}]' -f ($i + 1), $links.Count, $linkGroup, $linkName, $versionLabel)
                $downloadInfo = Get-CurseForgeFile -ProjectUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1) -Config $Config
            }
            elseif ($projectUrl -match '^https://(www\.)?github\.com/' -and [System.IO.Path]::GetExtension(([Uri]$projectUrl).AbsolutePath) -ine '.jar') {
                $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$link.ExpectedVersion)) { 'latest release' } else { [string]$link.ExpectedVersion }
                Write-Host ('[{0}/{1}] [{2}] GitHub: {3} [{4}]' -f ($i + 1), $links.Count, $linkGroup, $linkName, $versionLabel)
                $downloadInfo = Get-GitHubFile -ProjectUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1) -Config $Config
            }
            elseif ([System.IO.Path]::GetExtension(([Uri]$projectUrl).AbsolutePath) -ieq '.jar') {
                Write-Host ('[{0}/{1}] [{2}] Direct JAR: {3}' -f ($i + 1), $links.Count, $linkGroup, $linkName)
                $downloadInfo = Get-DirectJarFile -DownloadUrl $projectUrl -DestinationDirectory $tempDirectory -Index ($i + 1)
            }
            else {
                throw "Неподдерживаемая ссылка. Разрешены страницы Modrinth/CurseForge, репозитории GitHub и прямые HTTPS-ссылки на JAR: $projectUrl"
            }

            $downloadPath = if (-not [string]::IsNullOrWhiteSpace([string]$downloadInfo.FileName)) {
                Join-Path $tempDirectory ([string]$downloadInfo.FileName)
            }
            else { '' }

            if ([bool]$downloadInfo.InstalledMatch) {
                $metadata = [pscustomobject]@{
                    Id = [string]$downloadInfo.ModId
                    Version = [string]$downloadInfo.ExpectedVersion
                    Name = [string]$downloadInfo.Title
                }
            }
            else {
                $metadata = Get-FabricModMetadata -Path $downloadPath
                if ($null -eq $metadata) {
                    throw "В загруженном JAR для ссылки '$linkName' не найден корректный fabric.mod.json: $($downloadInfo.FileName)"
                }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and $metadata.Id -ine [string]$link.ModId) {
                throw "Mod ID не совпадает: в config.cfg указано '$($link.ModId)', а в fabric.mod.json найдено '$($metadata.Id)' ($($downloadInfo.FileName))."
            }
            if (-not (Test-ReleaseVersionMatch -ReleaseVersion ([string]$downloadInfo.Version) -ExpectedVersion ([string]$link.ExpectedVersion))) {
                throw "Версия релиза '$linkName' не совпадает: в config.cfg указано '$($link.ExpectedVersion)', а источник выбрал '$($downloadInfo.Version)'. Проверь закреплённую версию и ссылку."
            }
            $downloadInfo | Add-Member -NotePropertyName ModId -NotePropertyValue $metadata.Id -Force
            # Version = provider release label (Modrinth/CurseForge).
            # ExpectedVersion = actual version from fabric.mod.json.
            $downloadInfo | Add-Member -NotePropertyName ExpectedVersion -NotePropertyValue $metadata.Version -Force

            if (-not [bool]$downloadInfo.InstalledMatch) {
                $sourceMod = Get-LocalModById -Config $Config -ModId ([string]$metadata.Id)
                if ($null -ne $sourceMod -and $sourceMod.Version -ceq [string]$metadata.Version) {
                    if ($downloadPath -and (Test-Path -LiteralPath $downloadPath -PathType Leaf)) {
                        Remove-Item -LiteralPath $downloadPath -Force
                    }
                    $downloadInfo.FileName = ''
                    $downloadInfo.Sha256 = ''
                    $downloadInfo.Length = 0L
                    $downloadInfo | Add-Member -NotePropertyName InstalledMatch -NotePropertyValue $true -Force
                    Write-Host ("[SKIP] Мод {0} уже установлен ({1}); JAR не сохраняется в .download-cache." -f $metadata.Id, $metadata.Version) -ForegroundColor DarkGray
                }
                else {
                    $downloadInfo | Add-Member -NotePropertyName InstalledMatch -NotePropertyValue $false -Force
                }
            }
            else {
                $downloadInfo | Add-Member -NotePropertyName InstalledMatch -NotePropertyValue ([bool]$downloadInfo.InstalledMatch) -Force
            }

            if (-not [bool]$downloadInfo.InstalledMatch) {
                Write-Host ('  Загружен: {0} ({1} {2})' -f $downloadInfo.FileName, $metadata.Id, $metadata.Version) -ForegroundColor Green
            }
            $manifestFiles += $downloadInfo
        }

        $resolvedDuplicates = @($manifestFiles | Group-Object { [string]$_.ModId } | Where-Object { $_.Count -gt 1 })
        if ($resolvedDuplicates.Count -gt 0) {
            throw ('Несколько ссылок в [ModLinks] / [ClientModLinks] указывают на один Fabric mod ID: ' + (($resolvedDuplicates | ForEach-Object { $_.Name }) -join ', '))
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

        # The normalization map lives inside the managed cache, but it is independent
        # of downloaded JAR payloads. Carry it forward when the cache is rebuilt.
        $normalizationMapPath = Join-Path $DownloadDirectory 'ClientModIdNormalization.json'
        if (Test-Path -LiteralPath $normalizationMapPath -PathType Leaf) {
            Copy-Item -LiteralPath $normalizationMapPath -Destination (Join-Path $tempDirectory 'ClientModIdNormalization.json') -Force
        }

        # When the resolved JAR payloads are unchanged, keep the existing cache files and
        # refresh only the manifest. This avoids needless downloads and preserves timestamps.
        $samePayloads = $previousCacheIsValid
        if ($samePayloads) {
            for ($i = 0; $i -lt $manifestFiles.Count; $i++) {
                $oldEntry = $Config.CachedFiles[$i]
                $newEntry = $manifestFiles[$i]
                if ([string]$oldEntry.FileName -cne [string]$newEntry.FileName -or
                    [string]$oldEntry.SourceUrl -cne [string]$newEntry.SourceUrl -or
                    [string]$oldEntry.ModId -cne [string]$newEntry.ModId -or
                    [string]$oldEntry.Version -cne [string]$newEntry.Version -or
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
            $activeFileNames = @($manifestFiles | ForEach-Object { [string]$_.FileName })
            foreach ($oldEntry in @($previousManifest.Files)) {
                $oldName = [string]$oldEntry.FileName
                if (-not [string]::IsNullOrWhiteSpace($oldName) -and
                    [System.IO.Path]::GetFileName($oldName) -ceq $oldName -and
                    $activeFileNames -notcontains $oldName) {
                    $oldPath = Join-Path $DownloadDirectory $oldName
                    if (Test-Path -LiteralPath $oldPath -PathType Leaf) { Remove-Item -LiteralPath $oldPath -Force }
                }
            }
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
        if (Test-Path -LiteralPath $tempOwnerMarker -PathType Leaf) {
            Remove-Item -LiteralPath $tempOwnerMarker -Force -ErrorAction Stop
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
        $state = [pscustomobject]@{ LastCheckUtc = [DateTime]::UtcNow.ToString('o'); ClientModResolver = 9 }
        $state | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $statePath -Encoding UTF8
    }
    catch { Write-Warning ("Не удалось сохранить время последней онлайн-проверки: " + $_.Exception.Message) }
}

function Get-PreparationConfigHash {
    param([Parameter(Mandatory = $true)][string]$Path)

    # JavaArguments affects only JVM launch options, not the prepared mod contents.
    # Keep the original file bytes (including a UTF-8 BOM, if present) in the hash,
    # except for the JavaArguments assignment in [Options].
    $text = [System.Text.UTF8Encoding]::new($false).GetString([System.IO.File]::ReadAllBytes($Path))
    $pattern = '(?ims)(^\[Options\][ \t]*\r?\n)(.*?)(?=^\[|\z)'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
        param($match)
        $body = [regex]::Replace($match.Groups[2].Value, '(?im)^[ \t]*JavaArguments[ \t]*=[^\r\n]*(?:\r?\n|$)', '')
        return ($match.Groups[1].Value + $body)
    }
    $normalized = [regex]::Replace($text, $pattern, $evaluator)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($normalized)
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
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
            if ($insideModLinksBlock) { throw "Блок [$currentSection] не закрыт перед следующей секцией." }
            $currentSection = $Matches[1].Trim()
            $insideModLinksBlock = $false
            if ([string]::IsNullOrWhiteSpace($currentSection)) {
                throw "Пустое название секции в config.cfg, строка $lineNumber."
            }
            if (-not $sections.ContainsKey($currentSection)) { $sections[$currentSection] = @{} }
            if ($currentSection -in @('ModLinks', 'ClientModLinks')) { $sections[$currentSection]['Links'] = @() }
            continue
        }

        if ($line.Length -eq 0 -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        if ($null -eq $currentSection) {
            throw "Параметр вне секции в config.cfg, строка $lineNumber. Сначала укажи секцию в квадратных скобках."
        }

        if ($currentSection -in @('ModLinks', 'ClientModLinks')) {
            if ($line -eq '>') { if ($insideModLinksBlock) { throw "Вложенный блок [$currentSection], строка $lineNumber." }; $insideModLinksBlock = $true; continue }
            if ($line -eq '<') { if (-not $insideModLinksBlock) { throw "Лишний символ < в [$currentSection], строка $lineNumber." }; $insideModLinksBlock = $false; continue }
            if ($insideModLinksBlock) {
                if ($line -match '^([A-Za-z0-9_.-]+)\s+([^:\s]+)\s*:\s*(https://\S+)$') {
                    $parsedModId = ''
                    if ($currentSection -eq 'ClientModLinks') { $parsedModId = [string]$Matches[1] }
                    $link = [pscustomobject]@{ ModId = $parsedModId; LinkLabel = [string]$Matches[1]; ExpectedVersion = [string]$Matches[2]; Url = [string]$Matches[3]; LinkType = [string]$currentSection }
                }
                elseif ($line -match '^([A-Za-z0-9_.-]+)\s*:\s*(https://\S+)$') {
                    $parsedModId = ''
                    if ($currentSection -eq 'ClientModLinks') { $parsedModId = [string]$Matches[1] }
                    $link = [pscustomobject]@{ ModId = $parsedModId; LinkLabel = [string]$Matches[1]; ExpectedVersion = ''; Url = [string]$Matches[2]; LinkType = [string]$currentSection }
                }
                elseif ($line -match '^https://\S+$') {
                    # Bare ClientModLinks URLs use the provider slug as a candidate.
                    # Prepare tries exact ID first, then a unique match after removing
                    # '-' and '_' and persists that confirmed mapping by project URL.
                    $link = [pscustomobject]@{ ModId = ''; LinkLabel = ''; ExpectedVersion = ''; Url = [string]$line; LinkType = [string]$currentSection }
                }
                else { throw "Некорректная запись в [$currentSection], строка $lineNumber`: '$line'. Ожидается URL, 'название: URL' или 'название версия: URL'." }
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

    if ($insideModLinksBlock) { throw "Блок [$currentSection] не закрыт. Добавь отдельную строку < после последней ссылки." }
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
    if (-not $cfg.ContainsKey('ModLinks')) { $cfg['ModLinks'] = @{ Links = @() } }
    if (-not $cfg.ContainsKey('ClientModLinks')) { $cfg['ClientModLinks'] = @{ Links = @() } }
    $allConfiguredLinks = @($cfg['ModLinks']['Links']) + @($cfg['ClientModLinks']['Links'])
    $excludeKeywords = @(ConvertFrom-CfgList -Value (Get-CfgValue -Sections $cfg -Section 'ModFilters' -Key 'ExcludeKeywords'))
    $activeConfiguredLinks = @()
    $excludedConfiguredLinks = @()
    foreach ($configuredLink in $allConfiguredLinks) {
        $matchedKeyword = Find-ModLinkExcludeKeyword -Link $configuredLink -Keywords $excludeKeywords
        if (-not [string]::IsNullOrWhiteSpace([string]$matchedKeyword)) {
            $excludedConfiguredLinks += $configuredLink
            $linkGroup = if ([string]$configuredLink.LinkType -eq 'ClientModLinks') { 'ClientModLinks' } else { 'ModLinks' }
            Write-Host ("Пропущена ссылка до скачивания [{0}] по ExcludeKeywords '{1}': {2}" -f $linkGroup, $matchedKeyword, [string]$configuredLink.Url) -ForegroundColor Yellow
        }
        else {
            $activeConfiguredLinks += $configuredLink
        }
    }

    $duplicateUrls = @($activeConfiguredLinks | Group-Object { ([string]$_.Url).TrimEnd('/') } | Where-Object { $_.Count -gt 1 })
    if ($duplicateUrls.Count -gt 0) {
        $duplicateUrlList = @($duplicateUrls | ForEach-Object { $_.Name }) -join ', '
        throw ("Одинаковые ссылки повторяются в [ModLinks] / [ClientModLinks]: $duplicateUrlList. Удали дубликаты из config.cfg.")
    }

    $configuredModIds = @($activeConfiguredLinks | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ModId) } | ForEach-Object { [string]$_.ModId })
    $duplicateModIds = @($configuredModIds | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($duplicateModIds.Count -gt 0) {
        throw ('В активных ссылках [ModLinks] и [ClientModLinks] повторяются Fabric mod ID: ' + (($duplicateModIds | ForEach-Object { $_.Name }) -join ', '))
    }

    # Папка исходных модов EMC имеет стандартное имя mods.
    # В CFG настраивается только отдельная папка, которую создаёт этот скрипт.
    $config = [pscustomobject]@{
        GameDirectory = (Get-CfgValue -Sections $cfg -Section 'Paths' -Key 'GameDirectory')
        SourceModsFolderName = 'mods'
        TargetModsFolderName = (Get-CfgValue -Sections $cfg -Section 'Paths' -Key 'TargetModsFolderName')
        ManualModsDirectory = 'Mods'
        DownloadedModsDirectory = '.download-cache'
        ExcludeKeywords = @($excludeKeywords)
        # Необязательный параметр: можно добавить RemoveKeywords в [ModFilters], если понадобится.
        RemoveKeywords = @(ConvertFrom-CfgList -Value (Get-CfgValue -Sections $cfg -Section 'ModFilters' -Key 'RemoveKeywords'))
        MinecraftVersion = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'MinecraftVersion' -Default '26.3')
        ModLoader = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'ModLoader' -Default 'fabric')
        CurseForgeApiKey = (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'CurseForgeApiKey')
        AllowPrerelease = (ConvertFrom-CfgBoolean -Value (Get-CfgValue -Sections $cfg -Section 'Downloads' -Key 'AllowPrerelease' -Default 'false') -SettingName 'AllowPrerelease')
        ModLinks = @($activeConfiguredLinks)
        ClientModLinks = @($activeConfiguredLinks | Where-Object { [string]$_.LinkType -eq 'ClientModLinks' })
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
    if ($excludeKeywords.Count -gt 0) {
        Write-Host ("Фильтр ссылок до скачивания: {0}; пропущено ссылок: {1}; осталось: {2}" -f ($excludeKeywords -join ', '), $excludedConfiguredLinks.Count, $activeConfiguredLinks.Count) -ForegroundColor Cyan
    }

    # [ClientModLinks] is update-only. Resolve by exact Fabric ID first, then separator normalization, suffix trimming,
    # suffix + separator normalization, and finally initials-based fallbacks.
    # A unique normalized match is persisted by project URL for future runs.
    $sourceMetadata = @()
    if (@($config.ClientModLinks).Count -gt 0) {
        foreach ($sourceJar in @(Get-ChildItem -LiteralPath $sourceMods -File -Recurse -Filter '*.jar' -Force)) {
            $sourceMod = Get-FabricModMetadata -Path $sourceJar.FullName
            if ($null -ne $sourceMod) {
                $sourceMetadata += [pscustomobject]@{
                    Id = [string]$sourceMod.Id
                    Version = [string]$sourceMod.Version
                    Name = [string]$sourceMod.Name
                    FileName = [string]$sourceJar.Name
                    FullName = [string]$sourceJar.FullName
                }
            }
        }

        $normalizationMapPath = Join-Path $downloadedMods 'ClientModIdNormalization.json'
        $legacyNormalizationMapPath = Join-Path $scriptRoot 'ClientModIdNormalization.json'
        if (Test-Path -LiteralPath $legacyNormalizationMapPath -PathType Leaf) {
            if (-not (Test-Path -LiteralPath $normalizationMapPath -PathType Leaf)) {
                New-Item -ItemType Directory -Path $downloadedMods -Force | Out-Null
                Move-Item -LiteralPath $legacyNormalizationMapPath -Destination $normalizationMapPath
                Write-Host 'Файл ClientModIdNormalization.json перенесён в Mods\.download-cache.' -ForegroundColor Yellow
            }
            else {
                Remove-Item -LiteralPath $legacyNormalizationMapPath -Force
                Write-Host 'Используется файл ClientModIdNormalization.json из Mods\.download-cache; старый файл рядом со скриптом удалён.' -ForegroundColor DarkGray
            }
        }
        $clientModIdMappings = Read-ClientModIdNormalizationMap -Path $normalizationMapPath
        $activeClientLinks = @()
        foreach ($clientLink in @($config.ClientModLinks)) {
            $explicitModId = [string]$clientLink.ModId
            $candidateModId = if (-not [string]::IsNullOrWhiteSpace($explicitModId)) {
                $explicitModId
            }
            else {
                Get-ClientModIdFromUrl -Url ([string]$clientLink.Url)
            }

            if ([string]::IsNullOrWhiteSpace($candidateModId)) {
                Write-Host ("[SKIP] [ClientModLinks] Не удалось получить ID из ссылки: {0}. Открой локальный JAR, найди fabric.mod.json и добавь в [ClientModLinks] строку: <id>: <URL>." -f $clientLink.Url) -ForegroundColor Yellow
                continue
            }

            $resolution = Resolve-ClientModSourceMatch -ExplicitModId $explicitModId -CandidateId $candidateModId -ProjectUrl ([string]$clientLink.Url) -SourceMetadata $sourceMetadata -KnownMappings $clientModIdMappings
            if ($resolution.Status -eq 'Ambiguous') {
                $candidateList = @($resolution.Candidates | ForEach-Object { '{0} ({1})' -f $_.Id, $_.FileName }) -join ', '
                throw "В исходной папке EMC найдено несколько JAR с Fabric Mod ID '$candidateModId': $candidateList. Устрани дубликаты перед обновлением."
            }
            if ($resolution.Status -ne 'Found') {
                Write-Host ("[SKIP] [ClientModLinks] Не найден локальный JAR с Fabric ID '{0}' (кандидат из ссылки: '{1}'). Скопируй реальное значение 'id' из fabric.mod.json и добавь в [ClientModLinks]: <id>: {2}. Скачивание пропущено." -f $candidateModId, $candidateModId, $clientLink.Url) -ForegroundColor Yellow
                continue
            }

            $clientModId = [string]$resolution.Mod.Id
            if ($resolution.NeedsMapping) {
                $mappingKey = Get-ClientModNormalizationKey -ProjectUrl ([string]$clientLink.Url)
                $clientModIdMappings[$mappingKey] = [pscustomobject]@{
                    ProjectUrl = [string]$clientLink.Url
                    CandidateId = [string]$candidateModId
                    FabricModId = $clientModId
                    MatchRule = [string]$resolution.MatchRule
                    RecordedUtc = [DateTime]::UtcNow.ToString('o')
                }
                try {
                    Save-ClientModIdNormalizationMap -Path $normalizationMapPath -Mappings $clientModIdMappings
                    Write-Host ("[MAP] Сохранено правило для '{0}': '{1}' -> Fabric ID '{2}'. В следующих запусках будет использоваться сохранённый ID." -f $clientLink.Url, $candidateModId, $clientModId) -ForegroundColor DarkCyan
                }
                catch {
                    Write-Warning ("Не удалось сохранить правило нормализации для '{0}': {1}. В следующий раз сопоставление будет повторено." -f $clientLink.Url, $_.Exception.Message)
                }
            }
            elseif ($resolution.MatchType -in @('saved separator-normalization rule', 'saved final-suffix rule', 'saved suffix-trim + separator-normalization rule', 'saved initials rule', 'saved suffix-trim + initials rule')) {
                Write-Host ("[MAP] Для '{0}' использовано сохранённое соответствие: {1} -> {2}." -f $clientLink.Url, $candidateModId, $clientModId) -ForegroundColor DarkGray
            }
            $clientLink.ModId = $clientModId
            if ([string]::IsNullOrWhiteSpace([string]$clientLink.LinkLabel)) {
                $clientLink.LinkLabel = $candidateModId
            }
            $matchesInSource = @($sourceMetadata | Where-Object { $_.Id -ieq $clientModId })
            if ($matchesInSource.Count -gt 1) {
                throw "В исходной папке EMC найдено несколько JAR с Fabric Mod ID '$clientModId'. Устрани дубликаты перед обновлением."
            }

            $activeClientLinks += $clientLink
            Write-Host ("Клиентский мод найден: {0} ({1}, {2}); ссылка будет проверена." -f $resolution.Mod.FileName, $clientModId, $resolution.Mod.Version) -ForegroundColor Cyan
        }

        $nonClientLinks = @($config.ModLinks | Where-Object { [string]$_.LinkType -ne 'ClientModLinks' })
        $effectiveIds = @(@($nonClientLinks) + @($activeClientLinks) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.ModId) } | ForEach-Object { [string]$_.ModId })
        $effectiveDuplicates = @($effectiveIds | Group-Object | Where-Object { $_.Count -gt 1 })
        if ($effectiveDuplicates.Count -gt 0) {
            throw ('В активных ссылках повторяются Fabric mod ID: ' + (($effectiveDuplicates | ForEach-Object { $_.Name }) -join ', '))
        }
        $config.ClientModLinks = @($activeClientLinks)
        $config.ModLinks = @($nonClientLinks + $activeClientLinks)
    }

    $config | Add-Member -NotePropertyName SourceModsDirectory -NotePropertyValue $sourceMods -Force
    $config | Add-Member -NotePropertyName ManualModsDirectory -NotePropertyValue $manualMods -Force
    $config | Add-Member -NotePropertyName DownloadDirectory -NotePropertyValue $downloadedMods -Force
    Sync-LinkedMods -DownloadDirectory $downloadedMods -Config $config -Offline:$Offline

    foreach ($clientLink in @($config.ClientModLinks)) {
        $sourceMatch = @($sourceMetadata | Where-Object { $_.Id -ieq [string]$clientLink.ModId })
        if ($sourceMatch.Count -eq 1) {
            Write-Host ("Клиентский мод обновлён: {0} ({1}) -> {2}." -f $sourceMatch[0].Name, $clientLink.ResolvedModId, $clientLink.ResolvedVersion) -ForegroundColor Green
        }
    }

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
        $expectedConfigHash = Get-PreparationConfigHash -Path $configPath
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
            # Online metadata was still refreshed above; persist its timestamp even when no rebuild was needed.
            Save-UpdateCheckState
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
    Set-Content -LiteralPath $ownerMarker -Value 'Managed by EMC-Launch-Bypass.ps1.' -Encoding UTF8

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
        # Do not replace an installed JAR when the resolved upstream Fabric
        # version is identical. Keep its bytes and timestamp untouched, and
        # avoid copying the duplicate JAR from the download cache.
        $unchangedLinkedModIds = @()
        foreach ($linkedMod in @($config.ModLinks)) {
            $existingFiles = @(Get-ChildItem -LiteralPath $targetMods -File -Recurse -Filter '*.jar' -Force)
            foreach ($existingFile in $existingFiles) {
                $existingMetadata = Get-FabricModMetadata -Path $existingFile.FullName
                if ($null -ne $existingMetadata -and $existingMetadata.Id -ieq [string]$linkedMod.ResolvedModId) {
                    if ([string]$existingMetadata.Version -ceq [string]$linkedMod.ResolvedVersion) {
                        if ($unchangedLinkedModIds -notcontains [string]$linkedMod.ResolvedModId) {
                            $unchangedLinkedModIds += [string]$linkedMod.ResolvedModId
                        }
                        Write-Host ("[SKIP] Мод {0} уже актуален ({1}); существующий JAR не изменяется." -f $linkedMod.ResolvedModId, $existingMetadata.Version) -ForegroundColor DarkGray
                    }
                    else {
                        Remove-Item -LiteralPath $existingFile.FullName -Force
                        Write-Host ("Заменён исходный мод {0}: {1} -> {2}." -f $linkedMod.ResolvedModId, $existingMetadata.Version, $linkedMod.ResolvedVersion) -ForegroundColor Yellow
                    }
                }
            }
        }
        $downloadedCopied = 0
        $downloadedFiles = @(Get-ChildItem -LiteralPath $downloadedMods -File -Recurse -Filter '*.jar' -Force)
        foreach ($file in $downloadedFiles) {
            $downloadMetadata = Get-FabricModMetadata -Path $file.FullName
            if ($null -ne $downloadMetadata -and $unchangedLinkedModIds -contains [string]$downloadMetadata.Id) {
                continue
            }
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
    $configHash = Get-PreparationConfigHash -Path $configPath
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

    Save-UpdateCheckState
    Write-Host 'Подготовка завершена. Контроллер EMC-Launch-Bypass.ps1 продолжит запуск GoldFrite.' -ForegroundColor Green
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
}
else {
$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
[void](Remove-AbandonedDownloadedModsTempDirectories -Root $scriptRoot)
$configPath = Join-Path $scriptRoot 'config.cfg'
$powerShellExeName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
$powerShellExe = Join-Path -Path $PSHOME -ChildPath $powerShellExeName
if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) {
    $powerShellCommand = Get-Command -Name $powerShellExeName -CommandType Application -ErrorAction Stop
    $powerShellExe = $powerShellCommand.Source
}

function Invoke-LocalStateCheck {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$PowerShellPath,
        [switch]$AfterPreparation
    )

    $token = [Guid]::NewGuid().ToString('N')
    $statePath = Join-Path ([IO.Path]::GetTempPath()) ('EMC-LB-state-' + $token + '.txt')
    $logPath = Join-Path ([IO.Path]::GetTempPath()) ('EMC-LB-check-' + $token + '.log')
    $hadRoot = Test-Path Env:ELB_ROOT
    $oldRoot = $env:ELB_ROOT
    $hadResult = Test-Path Env:ELB_RESULT
    $oldResult = $env:ELB_RESULT
    $hadAfterPreparation = Test-Path Env:ELB_AFTER_PREPARATION
    $oldAfterPreparation = $env:ELB_AFTER_PREPARATION

    try {
        $env:ELB_ROOT = $Root
        $env:ELB_RESULT = $statePath
        if ($AfterPreparation) { $env:ELB_AFTER_PREPARATION = '1' }
        else { Remove-Item Env:ELB_AFTER_PREPARATION -ErrorAction SilentlyContinue }
        & $PowerShellPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Mode Check *> $logPath
        $checkerExit = $LASTEXITCODE

        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            $details = if (Test-Path -LiteralPath $logPath) { (Get-Content -LiteralPath $logPath -Raw -ErrorAction SilentlyContinue) } else { '' }
            throw ("Local checker did not create its result file (exit code $checkerExit).`n$details")
        }

        $record = [IO.File]::ReadAllText($statePath, [Text.Encoding]::UTF8)
        $parts = [regex]::Split($record, '\|', 5)
        if ($parts.Count -lt 5) { throw "Invalid local checker result: $record" }
        if ($checkerExit -ne 0 -or $parts[0] -eq 'ERROR') {
            $details = if (Test-Path -LiteralPath $logPath) { (Get-Content -LiteralPath $logPath -Raw -ErrorAction SilentlyContinue) } else { '' }
            throw ("Local checker failed: $($parts[4])`n$details")
        }

        return [pscustomobject]@{
            Status = [string]$parts[0]
            TargetMods = [string]$parts[1]
            Launcher = [string]$parts[2]
            ShowRecommendations = [string]$parts[3]
            Message = [string]$parts[4]
        }
    }
    finally {
        if ($hadRoot) { $env:ELB_ROOT = $oldRoot } else { Remove-Item Env:ELB_ROOT -ErrorAction SilentlyContinue }
        if ($hadResult) { $env:ELB_RESULT = $oldResult } else { Remove-Item Env:ELB_RESULT -ErrorAction SilentlyContinue }
        if ($hadAfterPreparation) { $env:ELB_AFTER_PREPARATION = $oldAfterPreparation } else { Remove-Item Env:ELB_AFTER_PREPARATION -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $statePath, $logPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-ModPreparation {
    param(
        [Parameter(Mandatory = $true)][string]$PowerShellPath,
        [switch]$Offline
    )

    $arguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Mode', 'Prepare')
    if ($Offline) { $arguments += '-Offline' }
    & $PowerShellPath @arguments
    $prepareExit = $LASTEXITCODE
    if ($prepareExit -ne 0) {
        throw "Mod preparation failed with exit code $prepareExit."
    }
}

function Read-ConfigOptions {
    param([Parameter(Mandatory = $true)][string]$Path)

    $section = ''
    $javaArguments = ''
    $minecraftVersion = '26.3'
    $fabricLoaderVersion = 'latest'
    $patchedLauncherRoot = Join-Path $env:LOCALAPPDATA 'EMC-Launch-Bypass\GoldFrite-Patched'
    $recommendations = @()
    foreach ($line in [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8)) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[([^\]]+)\]$') {
            $section = $Matches[1]
            continue
        }
        if (-not $trimmed -or $trimmed.StartsWith('#') -or $trimmed.StartsWith(';')) { continue }
        if ($section -ieq 'Options' -and $trimmed -match '^JavaArguments\s*=\s*(.*)$') {
            $javaArguments = $Matches[1].Trim()
        }
        elseif ($section -ieq 'Downloads' -and $trimmed -match '^MinecraftVersion\s*=\s*(.*)$') {
            $minecraftVersion = $Matches[1].Trim()
        }
        elseif ($section -ieq 'Downloads' -and $trimmed -match '^FabricLoaderVersion\s*=\s*(.*)$') {
            $fabricLoaderVersion = $Matches[1].Trim()
        }
        elseif ($section -ieq 'Paths' -and $trimmed -match '^PatchedLauncherRoot\s*=\s*(.*)$') {
            if ($Matches[1].Trim()) { $patchedLauncherRoot = [Environment]::ExpandEnvironmentVariables($Matches[1].Trim()) }
        }
        elseif ($section -ieq 'Recommendations' -and $trimmed -match '^\d+\s*=\s*(.*)$') {
            $recommendations += $Matches[1].Trim()
        }
    }

    if ($minecraftVersion -notmatch '^[0-9]+(?:\.[0-9A-Za-z_-]+)+$') {
        throw "Invalid MinecraftVersion: '$minecraftVersion'."
    }
    if ($fabricLoaderVersion -ine 'latest' -and $fabricLoaderVersion -notmatch '^[0-9]+(?:\.[0-9]+){2}(?:[-+][0-9A-Za-z.-]+)?$') {
        throw "Invalid FabricLoaderVersion: '$fabricLoaderVersion'. Use 'latest' or an explicit version such as '0.20.1'."
    }
    if ([string]::IsNullOrWhiteSpace($patchedLauncherRoot)) {
        throw 'PatchedLauncherRoot cannot be empty.'
    }

    return [pscustomobject]@{
        JavaArguments = $javaArguments
        MinecraftVersion = $minecraftVersion
        FabricLoaderVersion = $fabricLoaderVersion
        PatchedLauncherRoot = $patchedLauncherRoot
        Recommendations = @($recommendations)
    }
}

function Select-LauncherExecutable {
    param([Parameter(Mandatory = $true)][string]$PowerShellPath)

    $resultPath = Join-Path ([IO.Path]::GetTempPath()) ('EMC-LB-launcher-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $hadResult = Test-Path Env:ELB_PICKER_RESULT
    $oldResult = $env:ELB_PICKER_RESULT
    $pickerCode = @'
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.OpenFileDialog
$dialog.Title = 'Выбери файл EMC Launcher.exe'
$dialog.Filter = 'Исполняемые файлы (*.exe)|*.exe|Все файлы (*.*)|*.*'
$dialog.CheckFileExists = $true
$dialog.Multiselect = $false
try {
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        [IO.File]::WriteAllText($env:ELB_PICKER_RESULT, $dialog.FileName, [Text.UTF8Encoding]::new($false))
    }
}
finally {
    $dialog.Dispose()
}
'@

    try {
        $env:ELB_PICKER_RESULT = $resultPath
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pickerCode))
        & $PowerShellPath -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -EncodedCommand $encoded
        $pickerExit = $LASTEXITCODE
        if ($pickerExit -ne 0) { throw "Launcher picker failed with exit code $pickerExit." }
        if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) { return $null }
        return [IO.File]::ReadAllText($resultPath, [Text.Encoding]::UTF8).Trim()
    }
    finally {
        if ($hadResult) { $env:ELB_PICKER_RESULT = $oldResult } else { Remove-Item Env:ELB_PICKER_RESULT -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    }
}

function Set-LauncherConsoleUtf8 {
    $chcpPath = Join-Path $env:SystemRoot 'System32\chcp.com'
    if (-not (Test-Path -LiteralPath $chcpPath -PathType Leaf)) {
        Write-Warning 'chcp.com was not found. GoldFrite will use the default console code page.'
        return $false
    }

    try {
        & $chcpPath 65001 > $null 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "chcp.com returned exit code $LASTEXITCODE."
        }

        $utf8 = [System.Text.UTF8Encoding]::new($false)
        [Console]::InputEncoding = $utf8
        [Console]::OutputEncoding = $utf8

        Write-Host '[INFO] Console code page set to UTF-8 (65001).' -ForegroundColor Cyan
        return $true
    }
    catch {
        Write-Warning ('Could not switch the console to UTF-8: ' + $_.Exception.Message)
        return $false
    }
}

function Get-ByteArraySha256 {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-FileSha256Hex {
    param([Parameter(Mandatory = $true)][string]$Path)

    $stream = $null
    $sha = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $sha = [Security.Cryptography.SHA256]::Create()
        return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $sha) { $sha.Dispose() }
    }
}

function Initialize-LauncherBinaryPatchHelper {
    if ('EMCLaunchBypass.BinaryPatch' -as [type]) { return }

    Add-Type -TypeDefinition @'
using System;
using System.IO;

namespace EMCLaunchBypass
{
    public static class BinaryPatch
    {
        public static long FindUniqueSequence(string path, byte[] pattern)
        {
            if (pattern == null || pattern.Length == 0)
                throw new ArgumentException("The byte pattern cannot be empty.", "pattern");

            const int chunkSize = 1024 * 1024;
            byte[] buffer = new byte[chunkSize + pattern.Length];
            int carry = 0;
            long bytesRead = 0;
            long found = -1;

            using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                while (true)
                {
                    int read = stream.Read(buffer, carry, buffer.Length - carry);
                    int total = carry + read;

                    if (total >= pattern.Length)
                    {
                        int last = total - pattern.Length;
                        for (int i = 0; i <= last; i++)
                        {
                            if (buffer[i] != pattern[0]) continue;
                            int j = 1;
                            for (; j < pattern.Length; j++)
                            {
                                if (buffer[i + j] != pattern[j]) break;
                            }
                            if (j == pattern.Length)
                            {
                                long position = bytesRead - carry + i;
                                if (found >= 0)
                                    throw new InvalidDataException("The integrity hash occurs more than once in the executable.");
                                found = position;
                            }
                        }
                    }

                    if (read == 0) break;
                    carry = Math.Min(pattern.Length - 1, total);
                    Array.Copy(buffer, total - carry, buffer, 0, carry);
                    bytesRead += read;
                }
            }
            return found;
        }
    }
}
'@
}

function Resolve-FabricLoaderVersion {
    param(
        [Parameter(Mandatory = $true)][string]$GameDirectory,
        [Parameter(Mandatory = $true)][string]$MinecraftVersion,
        [Parameter(Mandatory = $true)][string]$FabricLoaderVersion
    )

    if ($FabricLoaderVersion -ine 'latest') {
        return $FabricLoaderVersion
    }

    # Fabric Meta returns compatible Loader builds newest-first. Select the newest stable entry.
    $versionsUrl = 'https://meta.fabricmc.net/v2/versions/loader/{0}' -f [uri]::EscapeDataString($MinecraftVersion)
    $cacheDirectory = Join-Path $GameDirectory 'versions\.emc-launch-bypass'
    $safeMinecraftVersion = $MinecraftVersion -replace '[^0-9A-Za-z._-]', '_'
    $cachePath = Join-Path $cacheDirectory ('fabric-loader-latest-' + $safeMinecraftVersion + '.json')
    $apiError = $null
    $selectedVersion = $null

    try {
        Write-Host ("[INFO] Resolving latest stable Fabric Loader for Minecraft {0}..." -f $MinecraftVersion) -ForegroundColor Cyan

        # Parse the raw JSON explicitly instead of relying on Invoke-RestMethod's
        # pipeline enumeration. In Windows PowerShell 5.1, a top-level JSON array
        # can arrive as one nested collection; member enumeration such as
        # $items.loader.version then joins every version into a single string.
        $apiResponse = Invoke-WebRequest -Method Get -Uri $versionsUrl -TimeoutSec 45 -UserAgent 'EMC-Launch-Bypass/1.4' -UseBasicParsing -ErrorAction Stop
        $apiJson = [string]$apiResponse.Content
        if ([string]::IsNullOrWhiteSpace($apiJson)) {
            throw 'Fabric Meta returned an empty response.'
        }

        $apiEntries = ConvertFrom-Json -InputObject $apiJson -ErrorAction Stop
        $pendingEntries = New-Object System.Collections.Queue
        [object]$apiRoot = $apiEntries
        $pendingEntries.Enqueue($apiRoot)
        $entryCount = 0

        # Flatten top-level/nested arrays explicitly while preserving API order.
        # Fabric Meta documents that compatible Loader versions are newest-first.
        while ($pendingEntries.Count -gt 0) {
            $entry = $pendingEntries.Dequeue()
            if ($null -eq $entry) { continue }

            if ($entry -is [System.Array] -or $entry -is [System.Collections.IList]) {
                foreach ($nestedEntry in $entry) {
                    $pendingEntries.Enqueue($nestedEntry)
                }
                continue
            }

            $entryCount++
            $loaderProperty = $entry.PSObject.Properties['loader']
            if ($null -eq $loaderProperty -or $null -eq $loaderProperty.Value) { continue }

            $loaderMetadata = $loaderProperty.Value
            $versionProperty = $loaderMetadata.PSObject.Properties['version']
            $stableProperty = $loaderMetadata.PSObject.Properties['stable']
            if ($null -eq $versionProperty -or $null -eq $stableProperty) { continue }

            $stableValue = $stableProperty.Value
            $isStable = (($stableValue -is [bool]) -and $stableValue) -or ([string]$stableValue -ieq 'true')
            $candidateVersion = ([string]$versionProperty.Value).Trim()
            if ($isStable -and -not [string]::IsNullOrWhiteSpace($candidateVersion)) {
                $selectedVersion = $candidateVersion
                break
            }
        }

        if ([string]::IsNullOrWhiteSpace($selectedVersion)) {
            throw "Fabric Meta returned no stable Loader versions compatible with Minecraft $MinecraftVersion (parsed $entryCount entries)."
        }
    }
    catch {
        $apiError = $_.Exception.Message
        if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
            try {
                $cachedRecord = [IO.File]::ReadAllText($cachePath, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                $cachedVersion = [string]$cachedRecord.FabricLoaderVersion
                if ([string]$cachedRecord.MinecraftVersion -cne $MinecraftVersion -or
                    $cachedRecord.Stable -ne $true -or
                    $cachedVersion -notmatch '^[0-9]+(?:\.[0-9]+){2}(?:[-+][0-9A-Za-z.-]+)?$' -or
                    [Text.Encoding]::UTF8.GetByteCount($cachedVersion) -gt 6) {
                    throw 'The cached latest-version record is invalid or belongs to another Minecraft version.'
                }
                $selectedVersion = $cachedVersion
                Write-Warning ("Fabric Meta is unavailable; using the last cached stable Fabric Loader {0}. Details: {1}" -f $selectedVersion, $apiError)
            }
            catch {
                throw ("Could not resolve FabricLoaderVersion=latest and the cached resolution is invalid. URL: {0}. Error: {1}. Cache error: {2}" -f $versionsUrl, $apiError, $_.Exception.Message)
            }
        }
        else {
            throw ("Could not resolve FabricLoaderVersion=latest and no previous resolution is cached. URL: {0}. Error: {1}" -f $versionsUrl, $apiError)
        }
    }

    if ($selectedVersion -notmatch '^[0-9]+(?:\.[0-9]+){2}(?:[-+][0-9A-Za-z.-]+)?$') {
        throw "Fabric Meta returned an invalid Loader version: '$selectedVersion'."
    }
    if ([Text.Encoding]::UTF8.GetByteCount($selectedVersion) -gt 6) {
        throw "The latest stable Fabric Loader is '$selectedVersion', but this GoldFrite bundle patch currently supports Loader version strings up to 6 bytes. No launcher files were changed."
    }

    $temporaryCachePath = $null
    try {
        if (-not (Test-Path -LiteralPath $cacheDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $cacheDirectory -Force | Out-Null
        }
        $cacheRecord = [pscustomobject]@{
            MinecraftVersion = $MinecraftVersion
            FabricLoaderVersion = $selectedVersion
            Stable = $true
            Source = $versionsUrl
            ResolvedAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        $temporaryCachePath = $cachePath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        [IO.File]::WriteAllText($temporaryCachePath, (ConvertTo-Json -InputObject $cacheRecord -Depth 5), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporaryCachePath -Destination $cachePath -Force
    }
    catch {
        Write-Warning ("Could not cache the latest Fabric Loader resolution; this launch can continue. Details: {0}" -f $_.Exception.Message)
    }
    finally {
        if ($temporaryCachePath) {
            Remove-Item -LiteralPath $temporaryCachePath -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host ("[OK] Latest stable Fabric Loader for Minecraft {0}: {1}" -f $MinecraftVersion, $selectedVersion) -ForegroundColor Green
    return $selectedVersion
}

function Ensure-FabricLoaderProfile {
    param(
        [Parameter(Mandatory = $true)][string]$GameDirectory,
        [Parameter(Mandatory = $true)][string]$MinecraftVersion,
        [Parameter(Mandatory = $true)][string]$FabricLoaderVersion
    )

    $versionDirectory = Join-Path $GameDirectory ('versions\fabric-' + $FabricLoaderVersion)
    $profilePath = Join-Path $versionDirectory ($MinecraftVersion + '-fabric-' + $FabricLoaderVersion + '.json')
    $profileUrl = 'https://meta.fabricmc.net/v2/versions/loader/{0}/{1}/profile/json' -f `
        [uri]::EscapeDataString($MinecraftVersion), [uri]::EscapeDataString($FabricLoaderVersion)

    $profile = $null
    try {
        Write-Host ("[INFO] Downloading Fabric Loader {0} profile for Minecraft {1}..." -f $FabricLoaderVersion, $MinecraftVersion) -ForegroundColor Cyan
        $profile = Invoke-RestMethod -Method Get -Uri $profileUrl -TimeoutSec 45 -UserAgent 'EMC-Launch-Bypass/1.2' -ErrorAction Stop
        if ([string]$profile.inheritsFrom -cne $MinecraftVersion -or $null -eq $profile.libraries -or @($profile.libraries).Count -lt 1) {
            throw 'Fabric Meta API returned a profile with an unexpected Minecraft version or no libraries.'
        }

        if (-not (Test-Path -LiteralPath $versionDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $versionDirectory -Force | Out-Null
        }
        $json = ConvertTo-Json -InputObject $profile -Depth 100
        [IO.File]::WriteAllText($profilePath, $json, [Text.UTF8Encoding]::new($false))
        Write-Host ("[OK] Fabric profile cached: {0}" -f $profilePath) -ForegroundColor Green
    }
    catch {
        $downloadError = $_.Exception.Message
        if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
            throw ("Could not download Fabric profile and no local cache exists. URL: {0}. Error: {1}" -f $profileUrl, $downloadError)
        }

        try {
            $profile = [IO.File]::ReadAllText($profilePath, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if ([string]$profile.inheritsFrom -cne $MinecraftVersion -or $null -eq $profile.libraries -or @($profile.libraries).Count -lt 1) {
                throw 'Cached Fabric profile does not match the configured Minecraft version or has no libraries.'
            }
            Write-Warning ("Fabric Meta API is unavailable; using cached profile {0}. Details: {1}" -f $profilePath, $downloadError)
        }
        catch {
            throw ("Fabric profile download failed and the cached profile is invalid: {0}" -f $_.Exception.Message)
        }
    }

    return $profilePath
}

function New-OrUpdatePatchedLauncherCopy {
    param(
        [Parameter(Mandatory = $true)][string]$SourceExecutable,
        [Parameter(Mandatory = $true)][string]$PatchedRoot,
        [Parameter(Mandatory = $true)][string]$MinecraftVersion,
        [Parameter(Mandatory = $true)][string]$FabricLoaderVersion
    )

    Initialize-LauncherBinaryPatchHelper

    $sourceExecutable = [IO.Path]::GetFullPath($SourceExecutable)
    $sourceDirectory = [IO.Path]::GetFullPath((Split-Path -Parent $sourceExecutable))
    $PatchedRoot = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($PatchedRoot))
    $sourceAsar = Join-Path $sourceDirectory 'resources\app.asar'
    if (-not (Test-Path -LiteralPath $sourceAsar -PathType Leaf)) {
        throw "resources\app.asar was not found beside the selected launcher: $sourceAsar"
    }

    $signature = Get-AuthenticodeSignature -FilePath $sourceExecutable
    if ($signature.Status.ToString() -ne 'NotSigned') {
        throw ("The selected launcher signature status is '{0}'. Only an unsigned launcher can be patched safely; the original installation was not modified." -f $signature.Status)
    }

    $sourceExeInfo = Get-Item -LiteralPath $sourceExecutable
    $sourceAsarInfo = Get-Item -LiteralPath $sourceAsar
    $pathHash = Get-ByteArraySha256 ([Text.Encoding]::UTF8.GetBytes($sourceExecutable.ToLowerInvariant()))
    $copyDirectory = [IO.Path]::GetFullPath((Join-Path $PatchedRoot $pathHash.Substring(0, 16)))

    $sourcePrefix = $sourceDirectory.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) + [IO.Path]::DirectorySeparatorChar
    $copyPrefix = $copyDirectory.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) + [IO.Path]::DirectorySeparatorChar
    if ($copyDirectory.Equals($sourceDirectory, [StringComparison]::OrdinalIgnoreCase) -or
        $copyDirectory.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase) -or
        $sourceDirectory.StartsWith($copyPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The isolated launcher copy must not be located inside the original launcher directory, or contain the original installation.'
    }

    $copyExecutable = Join-Path $copyDirectory (Split-Path -Leaf $sourceExecutable)
    $copyAsar = Join-Path $copyDirectory 'resources\app.asar'
    $copyProcess = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try {
            $processPath = $_.Path
            -not [string]::IsNullOrWhiteSpace([string]$processPath) -and
                [IO.Path]::GetFullPath($processPath).Equals($copyExecutable, [StringComparison]::OrdinalIgnoreCase)
        }
        catch { $false }
    })
    if ($copyProcess.Count -gt 0) {
        throw 'The isolated GoldFrite copy is running. Close it completely before Bypass updates or launches it.'
    }
    $ownedMarker = Join-Path $copyDirectory '.emc-bypass-owned'
    $stateMarker = Join-Path $copyDirectory '.emc-bypass-patched-copy.json'

    $expectedSource = [pscustomobject]@{
        SourceExecutable = $sourceExecutable
        SourceExeLength = [long]$sourceExeInfo.Length
        SourceExeWriteTicks = [long]$sourceExeInfo.LastWriteTimeUtc.Ticks
        SourceAsarLength = [long]$sourceAsarInfo.Length
        SourceAsarWriteTicks = [long]$sourceAsarInfo.LastWriteTimeUtc.Ticks
        MinecraftVersion = $MinecraftVersion
        FabricLoaderVersion = $FabricLoaderVersion
        PatchVersion = 4
    }

    if ((Test-Path -LiteralPath $stateMarker -PathType Leaf) -and
        (Test-Path -LiteralPath $copyExecutable -PathType Leaf) -and
        (Test-Path -LiteralPath $copyAsar -PathType Leaf)) {
        try {
            $oldState = Get-Content -LiteralPath $stateMarker -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $copyExeInfo = Get-Item -LiteralPath $copyExecutable
            $copyAsarInfo = Get-Item -LiteralPath $copyAsar
            $reusable = ([string]$oldState.SourceExecutable -ceq $expectedSource.SourceExecutable) -and
                ([long]$oldState.SourceExeLength -eq $expectedSource.SourceExeLength) -and
                ([long]$oldState.SourceExeWriteTicks -eq $expectedSource.SourceExeWriteTicks) -and
                ([long]$oldState.SourceAsarLength -eq $expectedSource.SourceAsarLength) -and
                ([long]$oldState.SourceAsarWriteTicks -eq $expectedSource.SourceAsarWriteTicks) -and
                ([string]$oldState.MinecraftVersion -ceq $MinecraftVersion) -and
                ([string]$oldState.FabricLoaderVersion -ceq $FabricLoaderVersion) -and
                ([int]$oldState.PatchVersion -eq 4) -and
                ([long]$oldState.PatchedExeLength -eq [long]$copyExeInfo.Length) -and
                ([long]$oldState.PatchedExeWriteTicks -eq [long]$copyExeInfo.LastWriteTimeUtc.Ticks) -and
                ([long]$oldState.PatchedAsarLength -eq [long]$copyAsarInfo.Length) -and
                ([long]$oldState.PatchedAsarWriteTicks -eq [long]$copyAsarInfo.LastWriteTimeUtc.Ticks)
            if ($reusable) {
                Write-Host ("[OK] Reusing isolated GoldFrite copy: {0}" -f $copyExecutable) -ForegroundColor Green
                return $copyExecutable
            }
        }
        catch {
            Write-Warning ('The existing isolated launcher copy will be rebuilt: ' + $_.Exception.Message)
        }
    }

    if (Test-Path -LiteralPath $copyDirectory -PathType Container) {
        if (-not (Test-Path -LiteralPath $ownedMarker -PathType Leaf)) {
            throw "Refusing to delete an existing directory not created by EMC-Launch-Bypass: $copyDirectory"
        }
        Remove-Item -LiteralPath $copyDirectory -Recurse -Force
    }

    if (-not (Test-Path -LiteralPath $PatchedRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $PatchedRoot -Force | Out-Null
    }
    New-Item -ItemType Directory -Path $copyDirectory -Force | Out-Null
    [IO.File]::WriteAllText($ownedMarker, 'Managed by EMC-Launch-Bypass. Do not remove while the patched copy exists.', [Text.UTF8Encoding]::new($false))

    Write-Host '[INFO] Creating an isolated GoldFrite copy. The original installation will not be modified...' -ForegroundColor Cyan
    $robocopy = Join-Path $env:SystemRoot 'System32\robocopy.exe'
    if (-not (Test-Path -LiteralPath $robocopy -PathType Leaf)) { throw 'robocopy.exe was not found.' }
    & $robocopy $sourceDirectory $copyDirectory /E /COPY:DAT /DCOPY:DAT /R:2 /W:1 /MT:4 /NFL /NDL /NJH /NJS /NP /XD 'Cache' 'GPUCache' 'Code Cache' 'DawnCache' 'Crashpad' 'logs' 'temp' 'Temp' | Out-Null
    $copyExitCode = $LASTEXITCODE
    if ($copyExitCode -ge 8) { throw "Could not copy the GoldFrite installation (robocopy exit code $copyExitCode)." }
    if (-not (Test-Path -LiteralPath $copyExecutable -PathType Leaf) -or -not (Test-Path -LiteralPath $copyAsar -PathType Leaf)) {
        throw 'The isolated GoldFrite copy is missing EMC Launcher.exe or resources\app.asar.'
    }

    # The current GoldFrite Electron build has ASAR integrity enabled. Preserve
    # that check by updating the embedded header hash in the copied executable.
    $asarBytes = [IO.File]::ReadAllBytes($copyAsar)
    if ($asarBytes.Length -lt 32) { throw 'app.asar is too small to be a valid ASAR archive.' }
    $headerPickleSize = [BitConverter]::ToUInt32($asarBytes, 4)
    $jsonLength = [BitConverter]::ToUInt32($asarBytes, 12)
    $headerStart = 16
    $headerEnd = [long]$headerStart + [long]$jsonLength
    $dataStart = 8L + [long]$headerPickleSize
    if ($headerEnd -gt $asarBytes.LongLength -or $dataStart -gt $asarBytes.LongLength -or $dataStart -lt $headerEnd) {
        throw 'app.asar header boundaries are invalid.'
    }

    $headerText = [Text.Encoding]::UTF8.GetString($asarBytes, $headerStart, [int]$jsonLength)
    $asarHeader = $headerText | ConvertFrom-Json -ErrorAction Stop
    # The production Electron main bundle contains a bundled copy of eml-lib.
    # Patching node_modules/eml-lib alone has no effect on the running launcher.
    $entry = $asarHeader.files.'dist-electron'.files.'main.js'
    if ($null -eq $entry) { throw 'The expected dist-electron/main.js entry was not found in app.asar.' }

    $fileOffset = [long]::Parse([string]$entry.offset, [Globalization.CultureInfo]::InvariantCulture)
    $fileSize = [int]$entry.size
    $fileStart = $dataStart + $fileOffset
    if ($fileStart -lt $dataStart -or $fileStart + $fileSize -gt $asarBytes.LongLength) {
        throw 'The dist-electron/main.js entry points outside the ASAR data section.'
    }

    $sourceBytes = New-Object byte[] $fileSize
    [Array]::Copy($asarBytes, [int]$fileStart, $sourceBytes, 0, $fileSize)
    $sourceText = [Text.Encoding]::UTF8.GetString($sourceBytes)
    $oldFileHash = Get-ByteArraySha256 $sourceBytes
    if ([string]$entry.integrity.hash -cne $oldFileHash) {
        throw 'The dist-electron/main.js hash does not match its ASAR integrity metadata. The launcher version may have changed.'
    }

    # GoldFrite builds the launcher profile from the remote catalog value g.fabric.
    # Replace only the Fabric version argument passed into eml-lib. Keep the byte
    # length unchanged so every ASAR data offset remains valid. Shorter version
    # strings are padded with JavaScript whitespace after the template literal.
    $oldSnippet = 'version:g.fabric'
    $newVersionLiteral = [string]([char]96) + $FabricLoaderVersion + [string]([char]96)
    $newSnippet = 'version:' + $newVersionLiteral
    $oldSnippetLength = [Text.Encoding]::UTF8.GetByteCount($oldSnippet)
    $newSnippetLength = [Text.Encoding]::UTF8.GetByteCount($newSnippet)
    if ($newSnippetLength -gt $oldSnippetLength) {
        throw "The configured FabricLoaderVersion '$FabricLoaderVersion' cannot be patched in-place. This GoldFrite bundle currently supports version strings up to 6 bytes."
    }
    if ($newSnippetLength -lt $oldSnippetLength) {
        $newSnippet += (' ' * ($oldSnippetLength - $newSnippetLength))
    }

    $snippetOccurrences = [regex]::Matches($sourceText, [regex]::Escape($oldSnippet)).Count
    if ($snippetOccurrences -ne 1) {
        throw "Expected exactly one Fabric catalog-version assignment in dist-electron/main.js, found $snippetOccurrences. The launcher build may have changed."
    }

    $patchedSourceText = $sourceText.Replace($oldSnippet, $newSnippet)
    $patchedSourceBytes = [Text.Encoding]::UTF8.GetBytes($patchedSourceText)
    if ($patchedSourceBytes.Length -ne $fileSize) {
        throw ("The main bundle patch changed its size ({0} -> {1}); the fixed-offset ASAR patch was cancelled." -f $fileSize, $patchedSourceBytes.Length)
    }

    $newFileHash = Get-ByteArraySha256 $patchedSourceBytes
    [Array]::Copy($patchedSourceBytes, 0, $asarBytes, [int]$fileStart, $patchedSourceBytes.Length)

    $hashOccurrences = [regex]::Matches($headerText, [regex]::Escape($oldFileHash)).Count
    if ($hashOccurrences -ne 2) {
        throw "Expected two ASAR integrity hash references for dist-electron/main.js, found $hashOccurrences. Refusing to modify the header."
    }
    $newHeaderText = $headerText.Replace($oldFileHash, $newFileHash)
    $newHeaderBytes = [Text.Encoding]::UTF8.GetBytes($newHeaderText)
    if ($newHeaderBytes.Length -ne [int]$jsonLength) { throw 'Updating ASAR integrity metadata changed the header length.' }
    [Array]::Copy($newHeaderBytes, 0, $asarBytes, $headerStart, $newHeaderBytes.Length)

    $oldEmbeddedHeaderHash = Get-ByteArraySha256 ([Text.Encoding]::UTF8.GetBytes($headerText))
    $newEmbeddedHeaderHash = Get-ByteArraySha256 $newHeaderBytes
    $exeHashOffset = [EMCLaunchBypass.BinaryPatch]::FindUniqueSequence($copyExecutable, [Text.Encoding]::ASCII.GetBytes($oldEmbeddedHeaderHash))
    if ($exeHashOffset -lt 0) {
        throw 'The copied executable does not contain the expected embedded app.asar header hash. The Electron build may have changed.'
    }

    [IO.File]::WriteAllBytes($copyAsar, $asarBytes)
    $exeStream = $null
    try {
        $exeStream = [IO.File]::Open($copyExecutable, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        $exeStream.Position = $exeHashOffset
        $newHeaderHashBytes = [Text.Encoding]::ASCII.GetBytes($newEmbeddedHeaderHash)
        $exeStream.Write($newHeaderHashBytes, 0, $newHeaderHashBytes.Length)
        $exeStream.Flush()
    }
    finally {
        if ($null -ne $exeStream) { $exeStream.Dispose() }
    }

    # Verify both the bundled-main entry hash and Electron's embedded header hash.
    $verifyAsar = [IO.File]::ReadAllBytes($copyAsar)
    $verifyHeader = [Text.Encoding]::UTF8.GetString($verifyAsar, $headerStart, [int]$jsonLength)
    if ((Get-ByteArraySha256 ([Text.Encoding]::UTF8.GetBytes($verifyHeader))) -cne $newEmbeddedHeaderHash) {
        throw 'The patched ASAR header hash verification failed.'
    }
    $verifyFileStart = [int]($dataStart + $fileOffset)
    $verifyFileBytes = New-Object byte[] $fileSize
    [Array]::Copy($verifyAsar, $verifyFileStart, $verifyFileBytes, 0, $fileSize)
    if ((Get-ByteArraySha256 $verifyFileBytes) -cne $newFileHash) {
        throw 'The patched dist-electron/main.js entry verification failed.'
    }
    $verifyExeOffset = [EMCLaunchBypass.BinaryPatch]::FindUniqueSequence($copyExecutable, [Text.Encoding]::ASCII.GetBytes($newEmbeddedHeaderHash))
    if ($verifyExeOffset -lt 0) { throw 'The patched executable embedded hash verification failed.' }
    $copyExeInfo = Get-Item -LiteralPath $copyExecutable
    $copyAsarInfo = Get-Item -LiteralPath $copyAsar
    $state = [pscustomobject]@{
        SourceExecutable = $expectedSource.SourceExecutable
        SourceExeLength = $expectedSource.SourceExeLength
        SourceExeWriteTicks = $expectedSource.SourceExeWriteTicks
        SourceAsarLength = $expectedSource.SourceAsarLength
        SourceAsarWriteTicks = $expectedSource.SourceAsarWriteTicks
        MinecraftVersion = $MinecraftVersion
        FabricLoaderVersion = $FabricLoaderVersion
        PatchVersion = 4
        PatchedExeLength = [long]$copyExeInfo.Length
        PatchedExeWriteTicks = [long]$copyExeInfo.LastWriteTimeUtc.Ticks
        PatchedAsarLength = [long]$copyAsarInfo.Length
        PatchedAsarWriteTicks = [long]$copyAsarInfo.LastWriteTimeUtc.Ticks
        AsarHeaderSha256 = $newEmbeddedHeaderHash
        MainBundleSha256 = $newFileHash
    }
    [IO.File]::WriteAllText($stateMarker, (ConvertTo-Json -InputObject $state -Depth 5), [Text.UTF8Encoding]::new($false))
    Write-Host '[OK] Isolated GoldFrite copy patched. The original launcher files were left untouched.' -ForegroundColor Green
    return $copyExecutable
}

function Start-ConfiguredLauncher {
    param(
        [Parameter(Mandatory = $true)][string]$LauncherPath,
        [Parameter(Mandatory = $true)][string]$ModsPath,
        [Parameter(Mandatory = $true)][string]$PowerShellArguments,
        [Parameter(Mandatory = $true)][string]$MinecraftVersion,
        [Parameter(Mandatory = $true)][string]$FabricLoaderVersion,
        [Parameter(Mandatory = $true)][string]$PatchedLauncherRoot
    )

    if ($LauncherPath -eq '-') {
        $LauncherPath = Select-LauncherExecutable -PowerShellPath $powerShellExe
        if ([string]::IsNullOrWhiteSpace($LauncherPath)) {
            Write-Host '[INFO] Launcher selection was cancelled.' -ForegroundColor Yellow
            return $false
        }
    }

    $launcherFullPath = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($LauncherPath))
    $modsFullPath = [IO.Path]::GetFullPath($ModsPath)
    if (-not (Test-Path -LiteralPath $launcherFullPath -PathType Leaf)) { throw "Launcher executable was not found: $launcherFullPath" }
    if (-not (Test-Path -LiteralPath $modsFullPath -PathType Container)) { throw "Prepared mods folder was not found: $modsFullPath" }

    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try {
            $processPath = $_.Path
            -not [string]::IsNullOrWhiteSpace([string]$processPath) -and
                [IO.Path]::GetFullPath($processPath).Equals($launcherFullPath, [StringComparison]::OrdinalIgnoreCase)
        }
        catch { $false }
    })
    if ($running.Count -gt 0) {
        throw 'The original GoldFrite is already running. Close it completely, including its system tray icon, before using Bypass.'
    }

    $gameDirectory = Split-Path -Parent $modsFullPath
    $resolvedFabricLoaderVersion = Resolve-FabricLoaderVersion -GameDirectory $gameDirectory -MinecraftVersion $MinecraftVersion -FabricLoaderVersion $FabricLoaderVersion
    $profilePath = Ensure-FabricLoaderProfile -GameDirectory $gameDirectory -MinecraftVersion $MinecraftVersion -FabricLoaderVersion $resolvedFabricLoaderVersion
    $patchedLauncher = New-OrUpdatePatchedLauncherCopy -SourceExecutable $launcherFullPath -PatchedRoot $PatchedLauncherRoot -MinecraftVersion $MinecraftVersion -FabricLoaderVersion $resolvedFabricLoaderVersion

    $patchedRunning = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try {
            $processPath = $_.Path
            -not [string]::IsNullOrWhiteSpace([string]$processPath) -and
                [IO.Path]::GetFullPath($processPath).Equals($patchedLauncher, [StringComparison]::OrdinalIgnoreCase)
        }
        catch { $false }
    })
    if ($patchedRunning.Count -gt 0) {
        throw 'The isolated GoldFrite copy is already running. Close it completely, including its system tray icon, before retrying.'
    }

    $hadJavaToolOptions = Test-Path Env:JAVA_TOOL_OPTIONS
    $oldJavaToolOptions = $env:JAVA_TOOL_OPTIONS
    try {
        $pattern = '(?<!\S)-Dfabric\.modsFolder=(?:"[^"]*"|\S+)'
        $baseOptions = ([string]$oldJavaToolOptions -replace $pattern, '').Trim()
        $newOptions = @()
        if ($baseOptions) { $newOptions += $baseOptions }
        if ($PowerShellArguments) { $newOptions += $PowerShellArguments }
        $newOptions += ('-Dfabric.modsFolder="' + $modsFullPath + '"')
        $env:JAVA_TOOL_OPTIONS = $newOptions -join ' '
        [void](Set-LauncherConsoleUtf8)
        $process = Start-Process -FilePath $patchedLauncher -WorkingDirectory (Split-Path -Parent $patchedLauncher) -NoNewWindow -PassThru -ErrorAction Stop
        Write-Host ("[OK] Isolated GoldFrite started. PID: {0}" -f $process.Id) -ForegroundColor Green
        Write-Host ("[INFO] Isolated launcher executable: {0}" -f $patchedLauncher) -ForegroundColor Cyan
        Write-Host ("[INFO] Fabric Loader {0} override is embedded in the isolated GoldFrite main bundle." -f $resolvedFabricLoaderVersion) -ForegroundColor Cyan
        Write-Host ("[INFO] Its official profile is cached locally for eml-lib fallback: {0}" -f $profilePath) -ForegroundColor Cyan
        Write-Host '[INFO] Original EMC Launcher installation was not modified.' -ForegroundColor Cyan
    }
    finally {
        if ($hadJavaToolOptions) { $env:JAVA_TOOL_OPTIONS = $oldJavaToolOptions }
        else { Remove-Item Env:JAVA_TOOL_OPTIONS -ErrorAction SilentlyContinue }
    }

    return $true
}

$exitCode = 0
try {
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "config.cfg was not found: $configPath" }

    Set-Location -LiteralPath $scriptRoot
    Write-Host '[EMC Launch Bypass] Checking local configuration and prepared mods...' -ForegroundColor Cyan
    $state = Invoke-LocalStateCheck -Root $scriptRoot -PowerShellPath $powerShellExe

    switch ($state.Status) {
        'READY' {
            Write-Host '[OK] Prepared mods are up to date. No preparation is needed.' -ForegroundColor Green
        }
        'PREPARE_ONLINE' {
            Write-Host '[INFO] Update-check cooldown expired. Preparing mods and checking linked versions online...' -ForegroundColor Cyan
            Invoke-ModPreparation -PowerShellPath $powerShellExe
            Write-Host '[INFO] Verifying the prepared mods folder...' -ForegroundColor Cyan
            $state = Invoke-LocalStateCheck -Root $scriptRoot -PowerShellPath $powerShellExe -AfterPreparation
            if ($state.Status -ne 'READY') { throw "Preparation finished, but local verification status is '$($state.Status)'." }
        }
        'PREPARE_OFFLINE' {
            Write-Host '[INFO] Update-check cooldown is active. Preparing mods from the verified local cache...' -ForegroundColor Yellow
            Invoke-ModPreparation -PowerShellPath $powerShellExe -Offline
            Write-Host '[INFO] Verifying the prepared mods folder...' -ForegroundColor Cyan
            $state = Invoke-LocalStateCheck -Root $scriptRoot -PowerShellPath $powerShellExe -AfterPreparation
            if ($state.Status -ne 'READY') { throw "Preparation finished, but local verification status is '$($state.Status)'." }
        }
        'COOLDOWN_BLOCKED' {
            throw 'Update-check cooldown is active, but the verified local cache cannot satisfy the configured mod versions. Wait for cooldown expiration or set UpdateCheckCooldown = 0 in config.cfg.'
        }
        default { throw "Unknown local checker status: '$($state.Status)'" }
    }

    $configOptions = Read-ConfigOptions -Path $configPath
    if ($state.ShowRecommendations -ieq 'true' -and $configOptions.Recommendations.Count -gt 0) {
        Write-Host ''
        Write-Host '--- Recommendations ---' -ForegroundColor Cyan
        foreach ($recommendation in $configOptions.Recommendations) { Write-Host ('  - ' + $recommendation) }
    }

    Write-Host ''
    Write-Host '[INFO] Starting EMC Launcher automatically...' -ForegroundColor Cyan
    [void](Start-ConfiguredLauncher -LauncherPath $state.Launcher -ModsPath $state.TargetMods -PowerShellArguments $configOptions.JavaArguments -MinecraftVersion $configOptions.MinecraftVersion -FabricLoaderVersion $configOptions.FabricLoaderVersion -PatchedLauncherRoot $configOptions.PatchedLauncherRoot)
}
catch {
    $exitCode = 1
    Write-Host ''
    Write-Host '[ERROR] EMC Launch Bypass stopped. GoldFrite was not started.' -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host ''
    try { [void](Read-Host 'Press Enter to close') } catch { }
}

exit $exitCode
}
