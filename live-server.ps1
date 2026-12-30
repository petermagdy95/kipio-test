param(
    [int]$Port = 48721,
    [switch]$OpenBrowser,
    [switch]$LocalUI,
    [string]$LiveUrl = 'https://petermagdy95.github.io/kipio-test/',
    [string[]]$AllowedOrigins = @('https://petermagdy95.github.io')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$HtmlPath = Join-Path $ScriptDir 'iws-tracker.html'
$ConfigPath = Join-Path $ScriptDir 'watcher-config.json'
$SampleLogPath = Join-Path $ScriptDir 'sample-iws.log'
$LocalLogFilesDir = Join-Path $ScriptDir 'Log files'
$MaxTailBytes = 2 * 1024 * 1024 # 2 MB safety cap for generic non-IWS logs

# In-memory cache keyed by "FullName|LastWriteTimeUtcTicks|Length"
$script:FileExtractCache = @{}

function Get-DetectedIwsFolders {
    $candidates = @(
        'D:\GCTI\Interaction Workspace',
        'C:\GCTI\Interaction Workspace',
        $LocalLogFilesDir,
        (Join-Path $env:APPDATA 'Genesys Telecommunication Laboratories\InteractionWorkspace\logs'),
        (Join-Path $env:LOCALAPPDATA 'Genesys Telecommunication Laboratories\InteractionWorkspace\logs'),
        (Join-Path $env:APPDATA 'Genesys\InteractionWorkspace\logs'),
        (Join-Path $env:LOCALAPPDATA 'Genesys\InteractionWorkspace\logs'),
        $ScriptDir
    )
    $found = @()
    $seen = @{}
    foreach ($dir in $candidates) {
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $norm = $dir.TrimEnd('\').ToLowerInvariant()
            if (-not $seen.ContainsKey($norm)) {
                $seen[$norm] = $true
                $found += $dir
            }
        }
    }
    return $found
}

function Load-WatcherConfig {
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try {
            $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
            $parsed = $raw | ConvertFrom-Json
            if ($parsed -and $parsed.watchMode -and $parsed.watchPath) {
                $cfg = @{
                    watchMode = [string]$parsed.watchMode
                    watchPath = [string]$parsed.watchPath
                }
                if ($parsed.PSObject.Properties['allowedOrigins'] -and $null -ne $parsed.allowedOrigins) {
                    $cfg.allowedOrigins = @($parsed.allowedOrigins | ForEach-Object { [string]$_ })
                }
                return $cfg
            }
        } catch {
            Write-Warning "Could not read watcher-config.json, falling back to default: $_"
        }
    }

    if (Test-Path -LiteralPath $LocalLogFilesDir -PathType Container) {
        return @{
            watchMode = 'folder'
            watchPath = $LocalLogFilesDir
        }
    }
    if (Test-Path -LiteralPath 'D:\GCTI\Interaction Workspace' -PathType Container) {
        return @{
            watchMode = 'folder'
            watchPath = 'D:\GCTI\Interaction Workspace'
        }
    }
    if (Test-Path -LiteralPath $SampleLogPath -PathType Leaf) {
        return @{
            watchMode = 'file'
            watchPath = $SampleLogPath
        }
    }
    return @{
        watchMode = 'folder'
        watchPath = $ScriptDir
    }
}

function Save-WatcherConfig {
    param([hashtable]$Config)
    $json = $Config | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($ConfigPath, $json, [System.Text.Encoding]::UTF8)
}

function Is-SipEndpointLog {
    param([string]$Name)
    return ($Name -match '^IWSIPEndpoint_')
}

function Get-FolderLogSelection {
    param([string]$Dir)
    $empty = @{
        files           = @()
        skippedSipCount = 0
        signature       = ''
    }
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) {
        return $empty
    }

    $allFiles = @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue)
    $skippedSipCount = 0
    $iwsMatches = @()
    $genericMatches = @()

    foreach ($f in $allFiles) {
        if (Is-SipEndpointLog -Name $f.Name) {
            $skippedSipCount++
            continue
        }
        if ($f.Name -match '^log\..*\.log(\.\d+)?$') {
            $iwsMatches += $f
        } elseif ($f.Name -match '\.(log|txt)(\.\d+)?$') {
            $genericMatches += $f
        }
    }

    $pool = if ($iwsMatches.Count -gt 0) { $iwsMatches } else { $genericMatches }
    if ($pool.Count -eq 0) {
        return @{
            files           = @()
            skippedSipCount = $skippedSipCount
            signature       = 'empty'
        }
    }

    $selected = @($pool | Sort-Object Name)

    $sigParts = @()
    foreach ($sf in $selected) {
        $sigParts += "$($sf.Name)|$($sf.LastWriteTimeUtc.Ticks)|$($sf.Length)"
    }
    $sig = $sigParts -join ';'

    return @{
        files           = $selected
        skippedSipCount = $skippedSipCount
        signature       = $sig
    }
}

function Read-SharedExtractedLog {
    param([string]$Path)
    $info = [System.IO.FileInfo]::new($Path)
    $cacheKey = "$($info.FullName)|$($info.LastWriteTimeUtc.Ticks)|$($info.Length)"
    if ($script:FileExtractCache.ContainsKey($cacheKey)) {
        return $script:FileExtractCache[$cacheKey]
    }

    $stream = $null
    $reader = $null
    try {
        $fileShare = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.FileStream]::new(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            $fileShare
        )
        $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true, 65536)

        $isIws85 = $false
        $truncated = $false
        $content = ''

        if ($info.Length -le (50 * 1024 * 1024)) {
            $text = $reader.ReadToEnd()
            $headerLines = [System.Collections.Generic.List[string]]::new()

            $hPos = 0
            for ($h = 0; $h -lt 12 -and $hPos -lt $text.Length; $h++) {
                $nl = $text.IndexOf("`n", $hPos)
                if ($nl -lt 0) {
                    $hline = $text.Substring($hPos)
                    $hPos = $text.Length
                } else {
                    $hline = $text.Substring($hPos, $nl - $hPos)
                    $hPos = $nl + 1
                }
                $hline = $hline.TrimEnd("`r")
                $headerLines.Add($hline)
                if ($hline.IndexOf('Application version:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    $hline.IndexOf('InteractionWorkspace', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $isIws85 = $true
                }
            }

            if (-not $isIws85 -and $text.IndexOf('ice.Voice.MediaVoice', [System.StringComparison]::Ordinal) -ge 0) {
                $isIws85 = $true
            }

            if ($isIws85) {
                $outSb = [System.Text.StringBuilder]::new(16384)
                foreach ($hl in $headerLines) { [void]$outSb.AppendLine($hl) }

                $markers = @(
                    'ice.Voice.MediaVoice - [AgentEvent',
                    'Processing msg [Name] EventDialing',
                    'Processing msg [Name] EventReleased',
                    '.OnChannelDisconnected is invoking.',
                    '.OnChannelOpened is invoking.'
                )
                $seenStarts = [System.Collections.Generic.HashSet[int]]::new()
                $matched = [System.Collections.Generic.List[object]]::new()

                foreach ($marker in $markers) {
                    $pos = $hPos
                    $isDisc = ($marker -eq '.OnChannelDisconnected is invoking.')
                    $isOpen = ($marker -eq '.OnChannelOpened is invoking.')
                    while ($pos -lt $text.Length) {
                        $idx = $text.IndexOf($marker, $pos, [System.StringComparison]::Ordinal)
                        if ($idx -lt 0) { break }
                        $lineStart = $text.LastIndexOf("`n", $idx)
                        if ($lineStart -lt 0) { $lineStart = 0 } else { $lineStart++ }
                        $lineEnd = $text.IndexOf("`n", $idx)
                        if ($lineEnd -lt 0) { $lineEnd = $text.Length }
                        if ($seenStarts.Add($lineStart)) {
                            $matchedLine = $text.Substring($lineStart, $lineEnd - $lineStart).TrimEnd("`r")
                            $skip = $false
                            if ($isDisc -or $isOpen) {
                                if ($matchedLine.IndexOf('[WS_CS]', [System.StringComparison]::Ordinal) -ge 0) {
                                    $skip = $true
                                } elseif ($isDisc -and $matchedLine.IndexOf('Cause=null', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                                    $skip = $true
                                }
                            }
                            if (-not $skip) {
                                $matched.Add([PSCustomObject]@{ Pos = $lineStart; Line = $matchedLine })
                            }
                        }
                        $pos = $lineEnd + 1
                    }
                }

                if ($matched.Count -gt 1) {
                    $matched.Sort([System.Comparison[object]]{ param($a, $b) $a.Pos.CompareTo($b.Pos) })
                }
                foreach ($item in $matched) {
                    [void]$outSb.AppendLine($item.Line)
                }
                $content = $outSb.ToString()
            } elseif ($info.Length -le $MaxTailBytes) {
                $content = $text
            } else {
                $stream.Seek($info.Length - $MaxTailBytes, [System.IO.SeekOrigin]::Begin) | Out-Null
                $reader.DiscardBufferedData()
                $null = $reader.ReadLine()
                $content = $reader.ReadToEnd()
                $truncated = $true
            }
        } else {
            $sb = [System.Text.StringBuilder]::new(16384)
            $headerLines = [System.Collections.Generic.List[string]]::new()
            $eventLines = [System.Collections.Generic.List[string]]::new()
            $lineIndex = 0

            while (-not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                $lineIndex++

                if ($lineIndex -le 12) {
                    $headerLines.Add($line)
                    if ($line.IndexOf('Application version:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        $line.IndexOf('InteractionWorkspace', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        $isIws85 = $true
                    }
                }

                if ($line.IndexOf('ice.Voice.MediaVoice', [System.StringComparison]::Ordinal) -ge 0) {
                    $isIws85 = $true
                    if ($line.IndexOf('[AgentEvent', [System.StringComparison]::Ordinal) -ge 0) {
                        $eventLines.Add($line)
                    }
                } elseif ($line.IndexOf('Processing msg [Name] EventDialing', [System.StringComparison]::Ordinal) -ge 0 -or
                          $line.IndexOf('Processing msg [Name] EventReleased', [System.StringComparison]::Ordinal) -ge 0) {
                    $eventLines.Add($line)
                } elseif ($line.IndexOf('.OnChannelDisconnected is invoking.', [System.StringComparison]::Ordinal) -ge 0 -and
                          $line.IndexOf('[WS_CS]', [System.StringComparison]::Ordinal) -lt 0 -and
                          $line.IndexOf('Cause=null', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                    $eventLines.Add($line)
                } elseif ($line.IndexOf('.OnChannelOpened is invoking.', [System.StringComparison]::Ordinal) -ge 0 -and
                          $line.IndexOf('[WS_CS]', [System.StringComparison]::Ordinal) -lt 0) {
                    $eventLines.Add($line)
                } elseif ($line.IndexOf('Action Code:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                          $line.IndexOf('EventAgentLogin', [System.StringComparison]::Ordinal) -ge 0 -or
                          $line.IndexOf('EventAgentLogout', [System.StringComparison]::Ordinal) -ge 0 -or
                          $line.IndexOf('EventAgentReady', [System.StringComparison]::Ordinal) -ge 0 -or
                          $line.IndexOf('EventAgentNotReady', [System.StringComparison]::Ordinal) -ge 0) {
                    $eventLines.Add($line)
                } elseif (-not $isIws85 -and $info.Length -le $MaxTailBytes) {
                    [void]$sb.AppendLine($line)
                }
            }

            if ($isIws85) {
                $outSb = [System.Text.StringBuilder]::new()
                foreach ($h in $headerLines) { [void]$outSb.AppendLine($h) }
                foreach ($ev in $eventLines) { [void]$outSb.AppendLine($ev) }
                $content = $outSb.ToString()
            } elseif ($info.Length -gt $MaxTailBytes) {
                $stream.Seek($info.Length - $MaxTailBytes, [System.IO.SeekOrigin]::Begin) | Out-Null
                $reader.DiscardBufferedData()
                $null = $reader.ReadLine()
                $content = $reader.ReadToEnd()
                $truncated = $true
            } else {
                $content = $sb.ToString()
            }
        }

        $result = @{
            name          = $info.Name
            fullPath      = $info.FullName
            sizeBytes     = $info.Length
            lastWriteTime = $info.LastWriteTimeUtc.ToString('o')
            truncated     = $truncated
            isIws85       = $isIws85
            content       = $content
        }

        # Keep cache bounded
        if ($script:FileExtractCache.Count -gt 1000) {
            $script:FileExtractCache.Clear()
        }
        $script:FileExtractCache[$cacheKey] = $result
        return $result
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Send-BytesResponse {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [byte[]]$Bytes,
        [string]$ContentType,
        [int]$StatusCode = 200
    )
    try {
        $Response.StatusCode = $StatusCode
        $Response.ContentType = $ContentType
        $Response.Headers['Cache-Control'] = 'no-store, no-cache, must-revalidate'
        $Response.ContentLength64 = $Bytes.Length
        if ($Bytes.Length -gt 0) {
            $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
        }
    } finally {
        $Response.OutputStream.Close()
        $Response.Close()
    }
}

function Send-JsonResponse {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [object]$Data,
        [int]$StatusCode = 200
    )
    $json = $Data | ConvertTo-Json -Depth 6 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-BytesResponse -Response $Response -Bytes $bytes -ContentType 'application/json; charset=utf-8' -StatusCode $StatusCode
}

function Get-StatusPayload {
    param([hashtable]$Config)
    $exists = $false
    $fileName = ''
    $mtime = ''
    $size = 0
    $fileCount = 0
    $skippedSip = 0
    $resolvedPath = ''

    if ($Config.watchMode -eq 'folder') {
        $sel = Get-FolderLogSelection -Dir $Config.watchPath
        $fileCount = $sel.files.Count
        $skippedSip = $sel.skippedSipCount
        if ($fileCount -gt 0) {
            $exists = $true
            $resolvedPath = $Config.watchPath
            $fileName = "$fileCount log files"
            $newest = $sel.files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
            $mtime = $newest.LastWriteTimeUtc.ToString('o')
            $size = ($sel.files | Measure-Object -Property Length -Sum).Sum
        }
    } else {
        if ($Config.watchPath -and (Test-Path -LiteralPath $Config.watchPath -PathType Leaf)) {
            $info = [System.IO.FileInfo]::new($Config.watchPath)
            $exists = $true
            $resolvedPath = $info.FullName
            $fileName = $info.Name
            $mtime = $info.LastWriteTimeUtc.ToString('o')
            $size = $info.Length
            $fileCount = 1
        }
    }

    return @{
        ok                 = $true
        serverVersion      = '2.3'
        watchMode          = $Config.watchMode
        watchPath          = $Config.watchPath
        resolvedPath       = $resolvedPath
        fileName           = $fileName
        fileCount          = $fileCount
        skippedSipCount    = $skippedSip
        exists             = $exists
        lastWriteTime      = $mtime
        sizeBytes          = $size
        detectedIwsFolders = @(Get-DetectedIwsFolders)
    }
}

function Read-RequestBody {
    param([System.Net.HttpListenerRequest]$Request)
    $reader = [System.IO.StreamReader]::new($Request.InputStream, [System.Text.Encoding]::UTF8)
    try {
        return $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }
}

function Get-QueryParam {
    param(
        [System.Net.HttpListenerRequest]$Request,
        [string]$Name
    )
    $val = $Request.QueryString[$Name]
    if ($null -eq $val) { return '' }
    return [string]$val
}

function Initialize-OriginAllowlist {
    param(
        [int]$Port,
        [string[]]$ExtraOrigins,
        [hashtable]$Config
    )
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    [void]$set.Add("http://localhost:$Port")
    [void]$set.Add("http://127.0.0.1:$Port")

    foreach ($o in @($ExtraOrigins)) {
        if ($o) {
            $norm = ([string]$o).Trim().TrimEnd('/')
            if ($norm -and $norm -ne '*' -and $norm -ne 'null') {
                [void]$set.Add($norm)
            }
        }
    }
    if ($Config.ContainsKey('allowedOrigins') -and $null -ne $Config.allowedOrigins) {
        foreach ($o in @($Config.allowedOrigins)) {
            if ($o) {
                $norm = ([string]$o).Trim().TrimEnd('/')
                if ($norm -and $norm -ne '*' -and $norm -ne 'null') {
                    [void]$set.Add($norm)
                }
            }
        }
    }
    return $set
}

function Test-RequestOrigin {
    param([System.Net.HttpListenerRequest]$Request)
    $origin = $Request.Headers['Origin']
    if ([string]::IsNullOrEmpty($origin)) {
        return @{ allowed = $true; origin = '' }
    }
    $norm = ([string]$origin).Trim().TrimEnd('/')
    if ($script:OriginAllowlist.Contains($norm)) {
        return @{ allowed = $true; origin = $norm }
    }
    return @{ allowed = $false; origin = $norm }
}

function Apply-CorsHeaders {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [string]$AllowedOrigin
    )
    if ($AllowedOrigin) {
        $Response.Headers['Access-Control-Allow-Origin'] = $AllowedOrigin
        $Response.Headers['Vary'] = 'Origin'
        $Response.Headers['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS'
        $Response.Headers['Access-Control-Allow-Headers'] = 'Content-Type'
        $Response.Headers['Access-Control-Allow-Private-Network'] = 'true'
        $Response.Headers['Access-Control-Max-Age'] = '600'
    }
}

$config = Load-WatcherConfig
$script:OriginAllowlist = Initialize-OriginAllowlist -Port $Port -ExtraOrigins $AllowedOrigins -Config $config
$prefix = "http://localhost:$Port/"
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
} catch {
    Write-Host "ERROR: Could not start local server on $prefix" -ForegroundColor Red
    Write-Host "Reason: $_" -ForegroundColor Yellow
    Write-Host "Tip: Another instance may already be running, or corporate policy may block local listeners."
    Write-Host "Fallback: Open $LiveUrl (with Watch Files) or double-click iws-tracker.html offline."
    exit 1
}

Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host " IWS Log Tracker v2.3 - Local Live Watcher" -ForegroundColor Cyan
Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host " Local API: $prefix"
Write-Host " Live UI:   $LiveUrl"
Write-Host " Mode:      $($config.watchMode)"
Write-Host " Watching:  $($config.watchPath)"
Write-Host " Origins:   $(@($script:OriginAllowlist) -join ', ')"
Write-Host " Keep this window open while tracking. Press Ctrl+C to stop."
Write-Host ""

if ($OpenBrowser) {
    $targetUrl = if ($LocalUI) { $prefix } else { $LiveUrl }
    try {
        Start-Process $targetUrl
    } catch {
        Write-Warning "Could not auto-open browser. Open $targetUrl manually."
    }
}

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response
        $path = $request.Url.AbsolutePath.ToLowerInvariant()
        $method = $request.HttpMethod.ToUpperInvariant()

        try {
            $originCheck = Test-RequestOrigin -Request $request
            if (-not $originCheck.allowed) {
                Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'Origin not allowed.' } -StatusCode 403
                continue
            }
            if ($originCheck.origin) {
                Apply-CorsHeaders -Response $response -AllowedOrigin $originCheck.origin
            }
            if ($method -eq 'OPTIONS') {
                Send-BytesResponse -Response $response -Bytes @() -ContentType 'text/plain' -StatusCode 204
                continue
            }

            if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/iws-tracker.html' -or $path -eq '/index.html')) {
                if (Test-Path -LiteralPath $HtmlPath -PathType Leaf) {
                    $bytes = [System.IO.File]::ReadAllBytes($HtmlPath)
                    Send-BytesResponse -Response $response -Bytes $bytes -ContentType 'text/html; charset=utf-8'
                } elseif ($LiveUrl) {
                    $response.RedirectLocation = $LiveUrl
                    Send-BytesResponse -Response $response -Bytes @() -ContentType 'text/plain' -StatusCode 302
                } else {
                    Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'iws-tracker.html not found next to live-server.ps1' } -StatusCode 404
                }
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/status') {
                Send-JsonResponse -Response $response -Data (Get-StatusPayload -Config $config)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/log') {
                $since = Get-QueryParam -Request $request -Name 'since'
                if ($config.watchMode -eq 'folder') {
                    $sel = Get-FolderLogSelection -Dir $config.watchPath
                    if ($sel.files.Count -eq 0) {
                        Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'No matching log files found in configured folder.' } -StatusCode 404
                    } elseif ($since -and $since -eq $sel.signature) {
                        Send-JsonResponse -Response $response -Data @{
                            ok              = $true
                            unchanged       = $true
                            multiFile       = $true
                            signature       = $sel.signature
                            fileCount       = $sel.files.Count
                            skippedSipCount = $sel.skippedSipCount
                        }
                    } else {
                        $outFiles = @()
                        foreach ($f in $sel.files) {
                            $outFiles += Read-SharedExtractedLog -Path $f.FullName
                        }
                        Send-JsonResponse -Response $response -Data @{
                            ok              = $true
                            multiFile       = $true
                            signature       = $sel.signature
                            fileCount       = $outFiles.Count
                            skippedSipCount = $sel.skippedSipCount
                            files           = $outFiles
                        }
                    }
                } else {
                    if (-not $config.watchPath -or -not (Test-Path -LiteralPath $config.watchPath -PathType Leaf)) {
                        Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'Configured log file not found.' } -StatusCode 404
                    } else {
                        $info = [System.IO.FileInfo]::new($config.watchPath)
                        $sig = "$($info.FullName)|$($info.LastWriteTimeUtc.Ticks)|$($info.Length)"
                        if ($since -and $since -eq $sig) {
                            Send-JsonResponse -Response $response -Data @{
                                ok            = $true
                                unchanged     = $true
                                multiFile     = $false
                                signature     = $sig
                                fileName      = $info.Name
                                fullPath      = $info.FullName
                                lastWriteTime = $info.LastWriteTimeUtc.ToString('o')
                                sizeBytes     = $info.Length
                            }
                        } else {
                            $item = Read-SharedExtractedLog -Path $info.FullName
                            Send-JsonResponse -Response $response -Data @{
                                ok            = $true
                                multiFile     = $false
                                signature     = $sig
                                fileName      = $item.name
                                fullPath      = $item.fullPath
                                lastWriteTime = $item.lastWriteTime
                                sizeBytes     = $item.sizeBytes
                                truncated     = $item.truncated
                                content       = $item.content
                            }
                        }
                    }
                }
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/list-logs') {
                $dir = Get-QueryParam -Request $request -Name 'dir'
                if (-not $dir) {
                    if ($config.watchMode -eq 'folder') {
                        $dir = $config.watchPath
                    } else {
                        $dir = Split-Path -Parent $config.watchPath
                    }
                }
                if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
                    Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'Directory does not exist.'; dir = $dir; files = @() } -StatusCode 404
                } else {
                    $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                        Where-Object { ($_.Name -match '\.(log|txt)(\.\d+)?$') -and (-not (Is-SipEndpointLog -Name $_.Name)) } |
                        Sort-Object LastWriteTimeUtc -Descending |
                        Select-Object -First 200 |
                        ForEach-Object {
                            @{
                                name          = $_.Name
                                fullPath      = $_.FullName
                                sizeBytes     = $_.Length
                                lastWriteTime = $_.LastWriteTimeUtc.ToString('o')
                            }
                        })
                    Send-JsonResponse -Response $response -Data @{ ok = $true; dir = $dir; files = $files }
                }
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/config') {
                $body = Read-RequestBody -Request $request
                $incoming = $body | ConvertFrom-Json
                $newMode = if ($incoming.watchMode -eq 'folder') { 'folder' } else { 'file' }
                $newPath = ([string]$incoming.watchPath).Trim().Trim('"')
                if (-not $newPath) {
                    Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'watchPath cannot be empty.' } -StatusCode 400
                } else {
                    $config = @{
                        watchMode = $newMode
                        watchPath = $newPath
                    }
                    Save-WatcherConfig -Config $config
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Config updated: mode=$newMode path=$newPath"
                    Send-JsonResponse -Response $response -Data (Get-StatusPayload -Config $config)
                }
            }
            elseif ($method -eq 'GET' -and $path -eq '/favicon.ico') {
                Send-BytesResponse -Response $response -Bytes @() -ContentType 'image/x-icon' -StatusCode 204
            }
            else {
                Send-JsonResponse -Response $response -Data @{ ok = $false; error = 'Not found' } -StatusCode 404
            }
        } catch {
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Request error on $path : $_" -ForegroundColor Yellow
            try {
                Send-JsonResponse -Response $response -Data @{ ok = $false; error = "$_" } -StatusCode 500
            } catch {
                # Response may already be closed
            }
        }
    }
} finally {
    if ($listener) {
        $listener.Stop()
        $listener.Close()
    }
}
