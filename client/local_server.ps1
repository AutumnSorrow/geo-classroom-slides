param(
    [string]$RootDir = "",
    [int]$Port = 18765,
    [int]$IdleMinutes = 240
)
$ErrorActionPreference = "SilentlyContinue"

if (-not $RootDir) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $RootDir = Join-Path $ScriptDir "site_cache"
}
$RootFull = [System.IO.Path]::GetFullPath($RootDir)
if (-not (Test-Path $RootFull)) {
    New-Item -ItemType Directory -Path $RootFull -Force | Out-Null
}

$ParentDir = Split-Path -Parent $RootFull
$PortFile = Join-Path $ParentDir "runtime_port.txt"

$ServerVer = "unknown"
try {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($MyInvocation.MyCommand.Path)
    try {
        $hb = $sha.ComputeHash($fs)
        $ServerVer = ([System.BitConverter]::ToString($hb).Replace("-", "").ToLowerInvariant()).Substring(0, 16)
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
} catch {}

$MimeMap = @{
    ".html" = "text/html; charset=utf-8"
    ".js"   = "application/javascript; charset=utf-8"
    ".css"  = "text/css; charset=utf-8"
    ".json" = "application/json; charset=utf-8"
    ".webp" = "image/webp"
    ".png"  = "image/png"
    ".jpg"  = "image/jpeg"
    ".jpeg" = "image/jpeg"
    ".svg"  = "image/svg+xml"
    ".ico"  = "image/x-icon"
    ".woff2"= "font/woff2"
}

$Listener = $null
$BoundPort = 0
for ($p = $Port; $p -lt ($Port + 20); $p++) {
    try {
        $tryL = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $p)
        $tryL.Start()
        $Listener = $tryL
        $BoundPort = $p
        break
    } catch {
        if ($tryL) { try { $tryL.Stop() } catch {} }
    }
}
if (-not $Listener) { exit 1 }

Set-Content -Path $PortFile -Value "$BoundPort" -Encoding ASCII -Force

function Send-HttpResponse {
    param(
        [System.Net.Sockets.NetworkStream]$Stream,
        [int]$StatusCode,
        [string]$StatusText,
        [string]$ContentType,
        [byte[]]$Body,
        [string]$CacheControl = "no-cache"
    )
    if ($null -eq $Body) { $Body = [byte[]]@() }
    $header = "HTTP/1.1 $StatusCode $StatusText`r`n" +
              "Content-Type: $ContentType`r`n" +
              "Content-Length: $($Body.Length)`r`n" +
              "Cache-Control: $CacheControl`r`n" +
              "Connection: close`r`n`r`n"
    $hBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $Stream.Write($hBytes, 0, $hBytes.Length)
    if ($Body.Length -gt 0) {
        $Stream.Write($Body, 0, $Body.Length)
    }
    $Stream.Flush()
}

$LastActivity = Get-Date
$StopRequested = $false
try {
    while (-not $StopRequested) {
        if (-not $Listener.Pending()) {
            if (((Get-Date) - $LastActivity).TotalMinutes -ge $IdleMinutes) {
                break
            }
            Start-Sleep -Milliseconds 30
            continue
        }
        $LastActivity = Get-Date
        $client = $Listener.AcceptTcpClient()
        try {
            $client.ReceiveTimeout = 2000
            $client.SendTimeout = 5000
            $stream = $client.GetStream()
            $buf = New-Object byte[] 8192
            $read = $stream.Read($buf, 0, $buf.Length)
            if ($read -le 0) { continue }
            $reqText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
            $firstLine = ($reqText -split "`r`n")[0]
            $parts = $firstLine -split " "
            if ($parts.Length -lt 2) { continue }
            $method = $parts[0].ToUpperInvariant()
            $rawUrl = $parts[1]
            $qIdx = $rawUrl.IndexOf("?")
            $urlPath = if ($qIdx -ge 0) { $rawUrl.Substring(0, $qIdx) } else { $rawUrl }
            $urlPath = [System.Uri]::UnescapeDataString($urlPath)

            if ($urlPath -eq "/__ping") {
                $payload = (@{ ok = $true; port = $BoundPort; pid = $PID; root = $RootFull; server_ver = $ServerVer } | ConvertTo-Json -Compress)
                Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($payload)) "no-store"
                continue
            }

            if ($urlPath -eq "/__shutdown") {
                Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true,"stopping":true}')) "no-store"
                $StopRequested = $true
                continue
            }

            if ($urlPath -eq "/__local_sync_status") {
                $stFile = Join-Path $RootFull "data\sync_status.json"
                if (Test-Path $stFile) {
                    $b = [System.IO.File]::ReadAllBytes($stFile)
                    Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" $b "no-store"
                } else {
                    $fallback = '{"state":"idle","message":"本地极速模式"}'
                    Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($fallback)) "no-store"
                }
                continue
            }

            if ($urlPath -eq "/__progress") {
                $progFile = Join-Path $RootFull "data\local_progress.json"
                if ($method -eq "POST") {
                    # Parse Content-Length & read full UTF-8 JSON body across packet boundaries
                    $sep = [byte[]]@(13, 10, 13, 10)
                    $headerEnd = -1
                    for ($idx = 0; $idx -le ($read - 4); $idx++) {
                        if ($buf[$idx] -eq 13 -and $buf[$idx+1] -eq 10 -and $buf[$idx+2] -eq 13 -and $buf[$idx+3] -eq 10) {
                            $headerEnd = $idx + 4
                            break
                        }
                    }
                    $contentLen = 0
                    if ($reqText -match "(?i)Content-Length:\s*(\d+)") {
                        $contentLen = [int]$Matches[1]
                    }
                    if ($headerEnd -gt 0 -and $contentLen -gt 0 -and $contentLen -lt 524288) {
                        $ms = New-Object System.IO.MemoryStream
                        $initBodyLen = $read - $headerEnd
                        if ($initBodyLen -gt 0) {
                            $ms.Write($buf, $headerEnd, $initBodyLen)
                        }
                        while ($ms.Length -lt $contentLen) {
                            $more = $stream.Read($buf, 0, [Math]::Min($buf.Length, $contentLen - [int]$ms.Length))
                            if ($more -le 0) { break }
                            $ms.Write($buf, 0, $more)
                        }
                        $bodyBytes = $ms.ToArray()
                        $ms.Dispose()
                        $dataDir = Split-Path -Parent $progFile
                        if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
                        [System.IO.File]::WriteAllBytes($progFile, $bodyBytes)
                    }
                    Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes('{"ok":true}')) "no-store"
                } else {
                    if (Test-Path $progFile) {
                        $b = [System.IO.File]::ReadAllBytes($progFile)
                        Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" $b "no-store"
                    } else {
                        Send-HttpResponse $stream 200 "OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes('{"records":{},"lastKey":""}')) "no-store"
                    }
                }
                continue
            }

            if ($urlPath -eq "/" -or $urlPath -eq "") {
                $urlPath = "/index.html"
            }

            $rel = $urlPath.TrimStart("/").Replace("/", "\")
            if ($rel -match "\.\.") {
                Send-HttpResponse $stream 403 "Forbidden" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Forbidden"))
                continue
            }
            $filePath = [System.IO.Path]::GetFullPath((Join-Path $RootFull $rel))
            if (-not $filePath.StartsWith($RootFull, [System.StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path $filePath -PathType Leaf)) {
                Send-HttpResponse $stream 404 "Not Found" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Not Found"))
                continue
            }

            $ext = [System.IO.Path]::GetExtension($filePath).ToLowerInvariant()
            $ct = if ($MimeMap.ContainsKey($ext)) { $MimeMap[$ext] } else { "application/octet-stream" }
            $cc = if ($urlPath.StartsWith("/media/") -or $urlPath.StartsWith("/assets/")) { "public, max-age=86400" } else { "no-cache" }
            $bytes = [System.IO.File]::ReadAllBytes($filePath)
            Send-HttpResponse $stream 200 "OK" $ct $bytes $cc
        } catch {
            # Ignore client abort errors
        } finally {
            try { $client.Close() } catch {}
        }
    }
} finally {
    try { $Listener.Stop() } catch {}
}
