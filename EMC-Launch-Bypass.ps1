#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Main', 'Check', 'Prepare')]
    [string]$Mode = 'Main',
    [switch]$Offline
)

if ($Mode -eq 'Check') {
# Internal checker. Inputs: ELB_ROOT and ELB_RESULT environment variables.
$ErrorActionPreference='Stop'; if (-not (Get-Command -Name Get-FileHash -ErrorAction SilentlyContinue)) { function Get-FileHash { param([Parameter(Mandatory=$true)][string]$LiteralPath,[Parameter(Mandatory=$true)][ValidateSet('SHA1','SHA256','SHA512')][string]$Algorithm); $stream=$null; $hasher=$null; try { $algorithmName=$Algorithm.ToUpperInvariant(); if($algorithmName -eq 'SHA1'){$hasher=[System.Security.Cryptography.SHA1]::Create()} elseif($algorithmName -eq 'SHA256'){$hasher=[System.Security.Cryptography.SHA256]::Create()} elseif($algorithmName -eq 'SHA512'){$hasher=[System.Security.Cryptography.SHA512]::Create()} else {throw ('Unsupported hash algorithm: '+$Algorithm)}; $stream=[System.IO.File]::OpenRead($LiteralPath); $hashBytes=$hasher.ComputeHash($stream); return [pscustomobject]@{Algorithm=$Algorithm;Hash=[BitConverter]::ToString($hashBytes).Replace('-','');Path=$LiteralPath} } finally { if($null -ne $stream){$stream.Dispose()}; if($null -ne $hasher){$hasher.Dispose()} } } }; Add-Type -AssemblyName System.IO.Compression.FileSystem; function Test-LinkExcluded($link,$keywords){$parts=@();if($link.Label){$parts+=([string]$link.Label)};if($link.Id){$parts+=([string]$link.Id)};try{$u=[uri]$link.Url;$segs=@($u.AbsolutePath.Trim('/') -split '/'|Where-Object{$_ -ne ''});$slug='';if($u.DnsSafeHost -in @('modrinth.com','www.modrinth.com')){if($segs.Count -ge 2 -and $segs[0] -in @('mod','plugin')){$slug=[uri]::UnescapeDataString($segs[1])}}elseif($u.DnsSafeHost -in @('curseforge.com','www.curseforge.com','minecraft.curseforge.com')){if($segs.Count -ge 3 -and $segs[0] -eq 'minecraft' -and $segs[1] -eq 'mc-mods'){$slug=[uri]::UnescapeDataString($segs[2])}};if($slug){$parts+=$slug}}catch{};foreach($kwv in $keywords){$kw=[string]$kwv;if(!$kw){continue};foreach($partv in $parts){$part=[string]$partv;if($part -and $part.IndexOf($kw,[System.StringComparison]::OrdinalIgnoreCase) -ge 0){return $true}}};return $false}; try { $root=$env:ELB_ROOT; $cfgPath=Join-Path $root 'config.cfg'; if(!(Test-Path -LiteralPath $cfgPath -PathType Leaf)){throw 'config.cfg not found'}; $sec=''; $inside=$false; $gameV=''; $targetName='';  $launcherV=''; $cooldown=3600.0; $show='true'; $mc='26.3'; $loader='fabric'; $pre='false'; $excludeValue=''; $links=@(); foreach($raw in [IO.File]::ReadAllLines($cfgPath,[Text.Encoding]::UTF8)){ $t=$raw.Trim(); if($t -match '^\[([^\]]+)\]$'){ if($inside){throw 'ModLinks block is not closed'}; $sec=$Matches[1]; continue }; if(!$t -or $t.StartsWith('#') -or $t.StartsWith(';')){continue}; if($sec -in @('ModLinks','ClientModLinks')){ if($t -eq '>'){if($inside){throw ('Nested '+$sec+' block')};$inside=$true;continue}; if($t -eq '<'){if(!$inside){throw ('Unexpected '+$sec+' terminator')};$inside=$false;continue}; if($inside){ if($t -match '^([A-Za-z0-9_.-]+)\s+([^:\s]+)\s*:\s*(https://\S+)$'){$links += [pscustomobject]@{Id='';Label=$Matches[1];Version=$Matches[2];Url=$Matches[3];Type=$sec}} elseif($t -match '^([A-Za-z0-9_.-]+)\s*:\s*(https://\S+)$'){$links += [pscustomobject]@{Id='';Label=$Matches[1];Version='';Url=$Matches[2];Type=$sec}} elseif($t -match '^https://\S+$'){$links += [pscustomobject]@{Id='';Label='';Version='';Url=$t;Type=$sec}} else {throw ('Invalid '+$sec+' entry: '+$t)}; continue } }; if($sec -eq 'Paths'){if($t -match '^GameDirectory\s*=\s*(.*)$'){$gameV=$Matches[1].Trim()};if($t -match '^TargetModsFolderName\s*=\s*(.*)$'){$targetName=$Matches[1].Trim()};if($t -match '^LauncherExecutable\s*=\s*(.*)$'){$launcherV=$Matches[1].Trim()}}; if($sec -eq 'Downloads'){if($t -match '^MinecraftVersion\s*=\s*(.*)$'){$mc=$Matches[1].Trim()};if($t -match '^ModLoader\s*=\s*(.*)$'){$loader=$Matches[1].Trim()};if($t -match '^AllowPrerelease\s*=\s*(.*)$'){$pre=$Matches[1].Trim().ToLowerInvariant()}}; if($sec -eq 'ModFilters'){if($t -match '^ExcludeKeywords\s*=\s*(.*)$'){$excludeValue=$Matches[1].Trim()}}; if($sec -eq 'Options'){if($t -match '^UpdateCheckCooldown\s*=\s*(.*)$'){$cooldown=[double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)};if($t -match '^ShowRecommendations\s*=\s*(.*)$'){$show=$Matches[1].Trim().ToLowerInvariant()}} }; if($inside){throw 'ModLinks block is not closed'}; $excludeKeywords=@($excludeValue -split ','|ForEach-Object{$_.Trim()}|Where-Object{$_});$links=@($links|Where-Object{-not (Test-LinkExcluded $_ $excludeKeywords)});$duplicateUrls=@($links|Group-Object{$_.Url.TrimEnd('/')}|Where-Object{$_.Count -gt 1});if($duplicateUrls.Count -gt 0){throw ('Duplicate project links across link blocks: '+(($duplicateUrls|ForEach-Object{$_.Name}) -join ', '))};$explicitIds=@($links|Where-Object{$_.Id}|ForEach-Object{$_.Id});$duplicateIds=@($explicitIds|Group-Object|Where-Object{$_.Count -gt 1});if($duplicateIds.Count -gt 0){throw ('Duplicate Fabric mod IDs across link blocks: '+(($duplicateIds|ForEach-Object{$_.Name}) -join ', '))};if(!$gameV -or !$targetName){throw 'GameDirectory or TargetModsFolderName is missing'};if($targetName -match '[\\/:]' -or $targetName -in @('.','..')){throw 'Invalid TargetModsFolderName'};if($loader -ine 'fabric'){throw 'Only Fabric is supported'};if($pre -notin @('true','false') -or $show -notin @('true','false')){throw 'Boolean config value must be true or false'};if($cooldown -lt 0 -or [double]::IsNaN($cooldown) -or [double]::IsInfinity($cooldown)){throw 'UpdateCheckCooldown must be 0 or a positive number'}; $game=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($gameV));$target=Join-Path $game $targetName;$source=Join-Path $game 'mods';if(!(Test-Path -LiteralPath $source -PathType Container)){throw ('Source mods folder not found: '+$source)};$launcher='-';if($launcherV){$launcher=[Environment]::ExpandEnvironmentVariables($launcherV);if(![IO.Path]::IsPathRooted($launcher)){$launcher=Join-Path $root $launcher};$launcher=[IO.Path]::GetFullPath($launcher);if(!(Test-Path -LiteralPath $launcher -PathType Leaf)){throw ('LauncherExecutable not found: '+$launcher)}}; function Get-Mods($d){$r=@();if(!(Test-Path -LiteralPath $d -PathType Container)){return $r};foreach($f in Get-ChildItem -LiteralPath $d -File -Recurse -Filter '*.jar' -Force){$z=$null;$s=$null;$rd=$null;try{$z=[IO.Compression.ZipFile]::OpenRead($f.FullName);$e=$z.GetEntry('fabric.mod.json');if($e){$s=$e.Open();$rd=New-Object IO.StreamReader($s);$m=ConvertFrom-Json -InputObject $rd.ReadToEnd() -ErrorAction Stop;if($m.id -and $m.version){$r += [pscustomobject]@{Id=[string]$m.id;Version=[string]$m.version}}}}catch{}finally{if($rd){$rd.Dispose()}elseif($s){$s.Dispose()};if($z){$z.Dispose()}}};return $r}; function Hash-Text($v){$h=[Security.Cryptography.SHA256]::Create();try{return [BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($v))).Replace('-','').ToLowerInvariant()}finally{$h.Dispose()}};function Get-PreparationConfigHash($p){$text=[Text.UTF8Encoding]::new($false).GetString([IO.File]::ReadAllBytes($p));$ev=[Text.RegularExpressions.MatchEvaluator]{param($m);$body=[regex]::Replace($m.Groups[2].Value,'(?im)^[ \t]*JavaArguments[ \t]*=[^\r\n]*(?:\r?\n|$)','');return ($m.Groups[1].Value+$body)};$norm=[regex]::Replace($text,'(?ims)(^\[Options\][ \t]*\r?\n)(.*?)(?=^\[|\z)',$ev);return (Hash-Text $norm)}; $resolved=@();$manual=Join-Path $root 'Mods';$newCache=Join-Path $manual '.download-cache';$cache=$newCache;$legacyCache=Join-Path $root 'DownloadedMods';$legacyCacheManaged=(Test-Path -LiteralPath (Join-Path $legacyCache '.emc-bypass-downloads-managed') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $legacyCache '.emc-download-manifest.json') -PathType Leaf);if(!(Test-Path -LiteralPath $newCache -PathType Container) -and $legacyCacheManaged){$cache=$legacyCache};$cacheOk=($links.Count -eq 0);if($links.Count -gt 0){$mp=Join-Path $cache '.emc-download-manifest.json';$mk=Join-Path $cache '.emc-bypass-downloads-managed';if((Test-Path -LiteralPath $mp -PathType Leaf) -and (Test-Path -LiteralPath $mk -PathType Leaf)){try{$man=Get-Content -LiteralPath $mp -Raw -Encoding UTF8|ConvertFrom-Json -ErrorAction Stop;$ml=@($man.Links);$mf=@($man.Files);$cacheOk=([int]$man.Schema -eq 2 -and [string]$man.MinecraftVersion -ceq $mc -and [string]$man.ModLoader -ieq $loader -and [bool]$man.AllowPrerelease -eq ($pre -eq 'true') -and $ml.Count -eq $mf.Count);$jars=@(Get-ChildItem -LiteralPath $cache -File -Recurse -Filter '*.jar' -Force);if($jars.Count -lt $links.Count){$cacheOk=$false};if($cacheOk){foreach($l in $links){$identity=if($l.Label){[string]$l.Label}else{[string]$l.Id};$key=if($l.Type -eq 'ClientModLinks'){('ClientModLinks|{0} {1}: {2}' -f $identity,$l.Version,$l.Url)}else{('{0} {1}: {2}' -f $identity,$l.Version,$l.Url)};$idx=@();for($mi=0;$mi -lt $ml.Count;$mi++){if([string]$ml[$mi] -ceq $key){$idx+=$mi}};if($idx.Count -ne 1){$cacheOk=$false;break};$en=$mf[$idx[0]];if([string]$en.SourceUrl -cne $l.Url -or !$en.ModId -or !$en.ExpectedVersion){$cacheOk=$false;break};if($l.Id -and [string]$en.ModId -ine $l.Id){$cacheOk=$false;break};if($l.Version -and [string]$en.Version -cne $l.Version -and [string]$en.Version -notmatch ('(?i)(?<![0-9A-Za-z])'+[regex]::Escape($l.Version)+'(?![0-9A-Za-z])')){$cacheOk=$false;break};$fn=[string]$en.FileName;if(!$fn -or [IO.Path]::GetFileName($fn) -cne $fn){$cacheOk=$false;break};$fp=Join-Path $cache $fn;if(!(Test-Path -LiteralPath $fp -PathType Leaf)){$cacheOk=$false;break};$fi=Get-Item -LiteralPath $fp;if([long]$fi.Length -ne [long]$en.Length -or (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant() -cne [string]$en.Sha256){$cacheOk=$false;break};$cm=@(Get-Mods $cache|Where-Object{$_.Id -ieq [string]$en.ModId});if($cm.Count -ne 1 -or $cm[0].Version -cne [string]$en.ExpectedVersion){$cacheOk=$false;break};$resolved += [pscustomobject]@{Id=[string]$en.ModId;Version=[string]$en.ExpectedVersion}}}}catch{$cacheOk=$false}}}; $versionsOk=$true;if($links.Count -gt 0){$mods=@(Get-Mods $target);for($i=0;$i -lt $links.Count;$i++){$l=$links[$i];if($cacheOk){$id=$resolved[$i].Id;$ver=$resolved[$i].Version;$strict=$true}elseif($l.Id -and $l.Version){$id=$l.Id;$ver=$l.Version;$strict=$false}else{$versionsOk=$false;break};$found=@($mods|Where-Object{$_.Id -ieq $id});if($found.Count -ne 1){$versionsOk=$false;break};if($strict){if($found[0].Version -cne $ver){$versionsOk=$false;break}}elseif($found[0].Version -cne $ver -and $found[0].Version -notmatch ('^'+[regex]::Escape($ver)+'[+_-].*')){$versionsOk=$false;break}}};if($versionsOk -and $links.Count -gt 0){$sourceMetadata=@(Get-Mods $source);for($i=0;$i -lt $links.Count;$i++){$l=$links[$i];if($l.Type -eq 'ClientModLinks'){$id=if($cacheOk){[string]$resolved[$i].Id}else{[string]$l.Id};if(!$id){$versionsOk=$false;break};$foundSource=@($sourceMetadata|Where-Object{$_.Id -ieq $id});if($foundSource.Count -ne 1){$versionsOk=$false;break}}}};$inputBuilder=New-Object Text.StringBuilder;foreach($f in Get-ChildItem -LiteralPath $source -File -Recurse -Force|Sort-Object FullName){$rel=$f.FullName.Substring($source.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$inputBuilder.Append(([char]10+'SRC|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))};$manual=Join-Path $root 'Mods';if(Test-Path -LiteralPath $manual -PathType Container){$cachePrefix=$cache.TrimEnd([char[]]@([char]92,[char]47))+[IO.Path]::DirectorySeparatorChar;foreach($f in Get-ChildItem -LiteralPath $manual -File -Recurse -Filter '*.jar' -Force|Where-Object{-not $_.FullName.StartsWith($cachePrefix,[System.StringComparison]::OrdinalIgnoreCase)}|Sort-Object FullName){$rel=$f.FullName.Substring($manual.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$inputBuilder.Append(([char]10+'MANUAL|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))}};$inputHash=Hash-Text $inputBuilder.ToString();$cfgHash=Get-PreparationConfigHash $cfgPath;$owner=$target+'.managed-by-goldfrite-script';$cf=Join-Path $target '.emc-bypass-config-sha256';$inf=Join-Path $target '.emc-bypass-inputs-sha256';$thf=Join-Path $target '.emc-bypass-target-sha256';$targetHashOk=$false;if(Test-Path -LiteralPath $thf -PathType Leaf){$tb=New-Object Text.StringBuilder;foreach($f in Get-ChildItem -LiteralPath $target -File -Recurse -Force|Where-Object{$_.FullName -ine $thf}|Sort-Object FullName){$rel=$f.FullName.Substring($target.TrimEnd([char[]]@([char]92,[char]47)).Length).TrimStart([char[]]@([char]92,[char]47));[void]$tb.Append(([char]10+'TARGET|'+$rel+'|'+$f.Length+'|'+$f.LastWriteTimeUtc.Ticks))};$targetHashOk=((Get-Content -LiteralPath $thf -Raw).Trim() -ceq (Hash-Text $tb.ToString()))};$ready=(Test-Path -LiteralPath $target -PathType Container) -and (Test-Path -LiteralPath $owner -PathType Leaf) -and (Test-Path -LiteralPath $cf -PathType Leaf) -and (Test-Path -LiteralPath $inf -PathType Leaf) -and $targetHashOk -and ((Get-Content -LiteralPath $cf -Raw).Trim() -ceq $cfgHash) -and ((Get-Content -LiteralPath $inf -Raw).Trim() -ceq $inputHash) -and $versionsOk;$legacyExtra=Join-Path $root 'ExtraMods';$legacyExtraJars=@();if(Test-Path -LiteralPath $legacyExtra -PathType Container){$legacyExtraJars=@(Get-ChildItem -LiteralPath $legacyExtra -File -Recurse -Filter '*.jar' -Force)};if(($legacyCacheManaged -and -not (Test-Path -LiteralPath $newCache -PathType Container)) -or $legacyExtraJars.Count -gt 0){$ready=$false}; $cooling=$false;$statePath=Join-Path $root 'UpdateCheckState.json';if($cooldown -gt 0 -and (Test-Path -LiteralPath $statePath -PathType Leaf)){try{$st=Get-Content -LiteralPath $statePath -Raw -Encoding UTF8|ConvertFrom-Json;$last=[DateTime]::Parse([string]$st.LastCheckUtc).ToUniversalTime();$cooling=($last.AddSeconds($cooldown) -gt [DateTime]::UtcNow)}catch{}};$status='PREPARE_ONLINE';if($links.Count -eq 0){if($ready){$status='READY'}else{$status='PREPARE_OFFLINE'}}elseif($ready -and ($cooling -or $env:ELB_AFTER_PREPARATION -eq '1')){$status='READY'}elseif($cooling){if($cacheOk){$status='PREPARE_OFFLINE'}else{$status='COOLDOWN_BLOCKED'}}; $record=$status+'|'+$target+'|'+$launcher+'|'+$show+'|OK';[IO.File]::WriteAllText($env:ELB_RESULT,$record,[Text.UTF8Encoding]::new($false)) } catch { $msg=$_.Exception.Message -replace '[\r\n|]+',' ';[IO.File]::WriteAllText($env:ELB_RESULT,('ERROR|-|-|false|'+$msg),[Text.UTF8Encoding]::new($false));[Console]::Error.WriteLine($msg);exit 1 }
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
        if (-not [string]::IsNullOrWhiteSpace($slug)) { $parts += $slug }
    }
    catch {
        # Invalid or unsupported URLs are rejected by the downloader if they are not filtered.
    }

    return $parts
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

        $cachedJars = @(Get-ChildItem -LiteralPath $DownloadDirectory -File -Recurse -Filter '*.jar' -Force)
        if ($cachedJars.Count -lt $links.Count) { return $false }

        foreach ($link in $links) {
            $entry = Find-ManifestEntryForLink -Manifest $manifest -Link $link
            if ($null -eq $entry) { return $false }
            if ([string]::IsNullOrWhiteSpace([string]$entry.ModId) -or
                [string]::IsNullOrWhiteSpace([string]$entry.ExpectedVersion) -or
                [string]$entry.SourceUrl -cne [string]$link.Url) { return $false }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and [string]$entry.ModId -ine [string]$link.ModId) { return $false }
            if (-not (Test-ReleaseVersionMatch -ReleaseVersion ([string]$entry.Version) -ExpectedVersion ([string]$link.ExpectedVersion))) { return $false }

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
            else {
                throw "Неподдерживаемая ссылка. Разрешены только страницы модов Modrinth и CurseForge: $projectUrl"
            }

            $downloadPath = Join-Path $tempDirectory ([string]$downloadInfo.FileName)
            $metadata = Get-FabricModMetadata -Path $downloadPath
            if ($null -eq $metadata) {
                throw "В загруженном JAR для ссылки '$linkName' не найден корректный fabric.mod.json: $($downloadInfo.FileName)"
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$link.ModId) -and $metadata.Id -ine [string]$link.ModId) {
                throw "Mod ID не совпадает: в config.cfg указано '$($link.ModId)', а в fabric.mod.json найдено '$($metadata.Id)' ($($downloadInfo.FileName))."
            }
            if (-not (Test-ReleaseVersionMatch -ReleaseVersion ([string]$downloadInfo.Version) -ExpectedVersion ([string]$link.ExpectedVersion))) {
                throw "Версия релиза '$linkName' не совпадает: в config.cfg указано '$($link.ExpectedVersion)', а источник выбрал '$($downloadInfo.Version)'. Проверь закреплённую версию и ссылку."
            }
            $downloadInfo | Add-Member -NotePropertyName ModId -NotePropertyValue $metadata.Id
            # Version = provider release label (Modrinth/CurseForge).
            # ExpectedVersion = actual version from fabric.mod.json.
            $downloadInfo | Add-Member -NotePropertyName ExpectedVersion -NotePropertyValue $metadata.Version
            Write-Host ('  Загружен: {0} ({1} {2})' -f $downloadInfo.FileName, $metadata.Id, $metadata.Version) -ForegroundColor Green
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
                    $link = [pscustomobject]@{ ModId = ''; LinkLabel = [string]$Matches[1]; ExpectedVersion = [string]$Matches[2]; Url = [string]$Matches[3]; LinkType = [string]$currentSection }
                }
                elseif ($line -match '^([A-Za-z0-9_.-]+)\s*:\s*(https://\S+)$') {
                    $link = [pscustomobject]@{ ModId = ''; LinkLabel = [string]$Matches[1]; ExpectedVersion = ''; Url = [string]$Matches[2]; LinkType = [string]$currentSection }
                }
                elseif ($line -match '^https://\S+$') {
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

    Sync-LinkedMods -DownloadDirectory $downloadedMods -Config $config -Offline:$Offline

    if (@($config.ClientModLinks).Count -gt 0) {
        $sourceMetadata = @()
        foreach ($sourceJar in @(Get-ChildItem -LiteralPath $sourceMods -File -Recurse -Filter '*.jar' -Force)) {
            $sourceMod = Get-FabricModMetadata -Path $sourceJar.FullName
            if ($null -ne $sourceMod) { $sourceMetadata += $sourceMod }
        }
        foreach ($clientLink in @($config.ClientModLinks)) {
            $matchesInSource = @($sourceMetadata | Where-Object { $_.Id -ieq [string]$clientLink.ResolvedModId })
            if ($matchesInSource.Count -eq 0) {
                $script:OnlineLookupPerformed = $false
                throw "[ClientModLinks] содержит '$($clientLink.ResolvedModId)', но такого Fabric Mod ID нет в исходной папке EMC. Этот блок предназначен только для обновления уже установленных модов."
            }
            if ($matchesInSource.Count -gt 1) {
                $script:OnlineLookupPerformed = $false
                throw "В исходной папке EMC найдено несколько JAR с Fabric Mod ID '$($clientLink.ResolvedModId)'. Устрани дубликаты перед обновлением."
            }
            Write-Host ("Клиентский мод найден: {0} ({1}); обновление до {2}." -f $matchesInSource[0].Name, $clientLink.ResolvedModId, $clientLink.ResolvedVersion) -ForegroundColor Cyan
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
        elseif ($section -ieq 'Recommendations' -and $trimmed -match '^\d+\s*=\s*(.*)$') {
            $recommendations += $Matches[1].Trim()
        }
    }

    return [pscustomobject]@{
        JavaArguments = $javaArguments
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

function Start-ConfiguredLauncher {
    param(
        [Parameter(Mandatory = $true)][string]$LauncherPath,
        [Parameter(Mandatory = $true)][string]$ModsPath,
        [Parameter(Mandatory = $true)][string]$PowerShellArguments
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
                [IO.Path]::GetFullPath($processPath) -ieq $launcherFullPath
        }
        catch { $false }
    })
    if ($running.Count -gt 0) {
        throw 'GoldFrite is already running. Close it completely, including its system tray icon, and retry.'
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
        $process = Start-Process -FilePath $launcherFullPath -WorkingDirectory (Split-Path -Parent $launcherFullPath) -NoNewWindow -PassThru -ErrorAction Stop
        Write-Host ("[OK] GoldFrite started. PID: {0}" -f $process.Id) -ForegroundColor Green
        Write-Host '[INFO] JavaArguments and fabric.modsFolder were passed through JAVA_TOOL_OPTIONS.' -ForegroundColor Cyan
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
    $answer = Read-Host 'Start EMC Launcher now? [Y/N]'
    if ($answer -notmatch '^(?i:y|yes)$') {
        Write-Host '[INFO] Launch cancelled. GoldFrite was not started.' -ForegroundColor Yellow
        exit 0
    }

    [void](Start-ConfiguredLauncher -LauncherPath $state.Launcher -ModsPath $state.TargetMods -PowerShellArguments $configOptions.JavaArguments)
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
