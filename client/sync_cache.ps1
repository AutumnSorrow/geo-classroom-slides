param(
    [string]$CacheDir = "",
    [string]$UrlOverride = "",
    [switch]$Interactive
)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls
} catch {}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $ScriptDir "config.json"
if (-not $CacheDir) {
    $CacheDir = Join-Path $ScriptDir "site_cache"
}
New-Item -ItemType Directory -Path (Join-Path $CacheDir "data") -Force | Out-Null
$StatusPath = Join-Path $CacheDir "data\sync_status.json"

function Write-SyncStatus {
    param([string]$State, [string]$Message, [int]$Done = 0, [int]$Total = 0)
    $obj = [ordered]@{
        state      = $State
        message    = $Message
        done       = $Done
        total      = $Total
        updated_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }
    $json = $obj | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($StatusPath, $json, [System.Text.UTF8Encoding]::new($false))
    if ($Interactive) {
        Write-Host "[$State] $Message" -ForegroundColor Cyan
    }
}

function Get-FileSha256Prefix {
    param([string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes).Replace("-", "").ToLowerInvariant()).Substring(0, 16)
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

$SiteUrl = $UrlOverride
$MirrorUrls = @()
if (Test-Path $CfgPath) {
    try {
        $cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $SiteUrl -and $cfg.site_url) { $SiteUrl = $cfg.site_url }
        if ($cfg.mirror_urls) { $MirrorUrls = @($cfg.mirror_urls) }
    } catch {}
}
if (-not $SiteUrl) { $SiteUrl = "https://autumnsorrow.github.io/geo-classroom-slides/" }
$SiteUrl = $SiteUrl.TrimEnd("/") + "/"
$MirrorUrls = @($MirrorUrls | ForEach-Object { ($_.ToString().TrimEnd("/")) + "/" } | Where-Object { $_ -and $_ -ne $SiteUrl })

Write-SyncStatus -State "checking" -Message "后台检查云端课件更新中..."

$ReqHeaders = @{
    "User-Agent"    = "ANClassroom/2.0"
    "Cache-Control" = "no-cache"
}

# 1. Fetch authoritative remote manifest.json (10s timeout)
$RemoteManifestRaw = $null
$ManifestCandidates = @($SiteUrl) + $MirrorUrls
foreach ($base in $ManifestCandidates) {
    try {
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $resp = Invoke-WebRequest -Uri "${base}data/manifest.json?t=$ts" -Headers $ReqHeaders -UseBasicParsing -TimeoutSec 10
        if ($resp.StatusCode -eq 200 -and $resp.Content) {
            $RemoteManifestRaw = $resp.Content
            break
        }
    } catch {
        continue
    }
}

if (-not $RemoteManifestRaw) {
    Write-SyncStatus -State "offline" -Message "离线极速模式（已使用本地课件）"
    exit 0
}

try {
    $RemoteManifest = $RemoteManifestRaw | ConvertFrom-Json
} catch {
    Write-SyncStatus -State "error" -Message "云端清单解析失败，继续使用本地课件"
    exit 0
}

if (-not $RemoteManifest.files) {
    Write-SyncStatus -State "up_to_date" -Message "本地极速模式 · 已就绪"
    exit 0
}

# 2. Load local manifest if present
$LocalManifestPath = Join-Path $CacheDir "data\manifest.json"
$LocalFiles = @{}
if (Test-Path $LocalManifestPath) {
    try {
        $lm = Get-Content $LocalManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($lm.files) {
            foreach ($prop in $lm.files.PSObject.Properties) {
                $LocalFiles[$prop.Name] = $prop.Value.sha256
            }
        }
    } catch {}
}

# 3. Compute minimal delta (only missing or changed files)
$RemoteFiles = @{}
$ToDownload = New-Object System.Collections.Generic.List[object]
foreach ($prop in $RemoteManifest.files.PSObject.Properties) {
    $rel = $prop.Name
    $expectedHash = [string]$prop.Value.sha256
    $RemoteFiles[$rel] = $expectedHash
    $localFile = Join-Path $CacheDir ($rel.Replace("/", "\"))
    $same = ($LocalFiles.ContainsKey($rel) -and $LocalFiles[$rel] -eq $expectedHash -and (Test-Path $localFile -PathType Leaf))
    if (-not $same) {
        $ToDownload.Add([pscustomobject]@{ rel = $rel; sha256 = $expectedHash })
    }
}

if ($ToDownload.Count -eq 0) {
    Write-SyncStatus -State "up_to_date" -Message "本地极速模式 · 已是最新"
    exit 0
}

# 4. Download delta files with strict SHA-256 verification.
#    Immutable media/assets: CDN mirror first. Freshness-critical files (data/*.json, index.html, sw.js, client/):
#    primary first, because the mirror's @main branch cache can lag behind a fresh publish.
#    Order: media/assets -> decks -> other files -> exams.json/index.html/sw.js, so the list never points at missing files.
function Get-SyncPriority {
    param([string]$Rel)
    if ($Rel.StartsWith("media/") -or $Rel.StartsWith("assets/")) { return 0 }
    if ($Rel.StartsWith("data/decks/")) { return 1 }
    if ($Rel -eq "data/exams.json" -or $Rel -eq "index.html" -or $Rel -eq "sw.js") { return 3 }
    return 2
}
$ToDownload = @($ToDownload | Sort-Object -Property @{ Expression = { Get-SyncPriority $_.rel } }, rel)
$ImmutableBases = @($MirrorUrls) + @($SiteUrl)
$FreshBases = @($SiteUrl) + @($MirrorUrls)
$SyncedHashes = @{}
$done = 0
$total = $ToDownload.Count
$failed = 0

foreach ($item in $ToDownload) {
    $rel = $item.rel
    $expected = $item.sha256
    $DownloadBases = if ((Get-SyncPriority $rel) -eq 0) { $ImmutableBases } else { $FreshBases }
    $targetPath = Join-Path $CacheDir ($rel.Replace("/", "\"))
    $targetDir = Split-Path -Parent $targetPath
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }
    $tmpPath = "$targetPath.tmp"
    $ok = $false

    Write-SyncStatus -State "downloading" -Message "后台同步新课件 ($done/$total)..." -Done $done -Total $total

    foreach ($base in $DownloadBases) {
        try {
            $url = "${base}${rel}"
            Invoke-WebRequest -Uri $url -OutFile $tmpPath -Headers $ReqHeaders -UseBasicParsing -TimeoutSec 18 | Out-Null
            if (Test-Path $tmpPath) {
                $actual = Get-FileSha256Prefix $tmpPath
                if (-not $expected -or $actual -eq $expected) {
                    Move-Item -Path $tmpPath -Destination $targetPath -Force
                    $ok = $true
                    break
                } else {
                    Remove-Item $tmpPath -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {
            Remove-Item $tmpPath -Force -ErrorAction SilentlyContinue
            continue
        }
    }

    if ($ok) {
        $done += 1
        $SyncedHashes[$rel] = $expected
    } else {
        $failed += 1
    }
}

if ($failed -eq 0) {
    # Hot self-update local launcher scripts if newer verified versions arrived in client/
    $ServerScriptUpdated = $false
    $ClientUpdatesDir = Join-Path $CacheDir "client"
    if (Test-Path $ClientUpdatesDir) {
        foreach ($scriptName in @("launch.ps1", "local_server.ps1", "sync_cache.ps1")) {
            $srcScript = Join-Path $ClientUpdatesDir $scriptName
            if (Test-Path $srcScript -PathType Leaf) {
                $dstScript = Join-Path $ScriptDir $scriptName
                try {
                    if (-not (Test-Path $dstScript) -or (Get-FileSha256Prefix $srcScript) -ne (Get-FileSha256Prefix $dstScript)) {
                        Copy-Item -Path $srcScript -Destination $dstScript -Force
                        if ($scriptName -eq "local_server.ps1") { $ServerScriptUpdated = $true }
                    }
                } catch {}
            }
        }
    }

    # Smoothly hot-restart local_server.ps1 on the same port if its running code is older than disk
    try {
        $SrvPath = Join-Path $ScriptDir "local_server.ps1"
        $PortFile = Join-Path $ScriptDir "runtime_port.txt"
        if ((Test-Path $SrvPath) -and (Test-Path $PortFile)) {
            $ExpectedVer = Get-FileSha256Prefix $SrvPath
            $CurPortStr = (Get-Content $PortFile -Raw -ErrorAction SilentlyContinue).Trim()
            if ($CurPortStr -match "^\d+$") {
                $CurPort = [int]$CurPortStr
                $pingResp = Invoke-WebRequest -Uri "http://127.0.0.1:$CurPort/__ping" -UseBasicParsing -TimeoutSec 1 -ErrorAction SilentlyContinue
                if ($pingResp -and $pingResp.StatusCode -eq 200) {
                    $pingObj = $pingResp.Content | ConvertFrom-Json
                    if ($pingObj.ok -and $pingObj.root -eq [System.IO.Path]::GetFullPath($CacheDir) -and ($ServerScriptUpdated -or ($pingObj.server_ver -ne $ExpectedVer))) {
                        try { Invoke-WebRequest -Uri "http://127.0.0.1:$CurPort/__shutdown" -UseBasicParsing -TimeoutSec 1 -ErrorAction SilentlyContinue | Out-Null } catch {}
                        Start-Sleep -Milliseconds 180
                        if ($pingObj.pid) {
                            Stop-Process -Id ([int]$pingObj.pid) -Force -ErrorAction SilentlyContinue
                        }
                        Start-Sleep -Milliseconds 220
                        Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
                            "-NoProfile", "-ExecutionPolicy", "Bypass",
                            "-File", "`"$SrvPath`"",
                            "-RootDir", "`"$CacheDir`"",
                            "-Port", "$CurPort"
                        )
                    }
                }
            }
        }
    } catch {}

    # Remove stale files that were dropped in the new build (never touch local_progress.json)
    foreach ($oldRel in $LocalFiles.Keys) {
        if ($oldRel -eq "data/local_progress.json" -or $oldRel -eq "data/sync_status.json") { continue }
        if (-not $RemoteFiles.ContainsKey($oldRel)) {
            $oldPath = Join-Path $CacheDir ($oldRel.Replace("/", "\"))
            if (Test-Path $oldPath -PathType Leaf) {
                Remove-Item $oldPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
    [System.IO.File]::WriteAllText($LocalManifestPath, $RemoteManifestRaw, [System.Text.UTF8Encoding]::new($false))
    Write-SyncStatus -State "updated" -Message "已同步最新课件（更新 $done 个文件）" -Done $done -Total $total
    if ($Interactive) {
        Write-Host ""
        Write-Host "[完成] 本地课件已更新到最新版本，打开桌面图标即可零延迟授课！" -ForegroundColor Green
    }
} else {
    # Persist partial progress so the next run only retries failed files (instead of re-downloading everything)
    try {
        $merged = [ordered]@{}
        foreach ($k in $LocalFiles.Keys) { $merged[$k] = @{ sha256 = $LocalFiles[$k] } }
        foreach ($k in $SyncedHashes.Keys) { $merged[$k] = @{ sha256 = $SyncedHashes[$k] } }
        $keepVer = ""
        if ($lm -and $lm.version) { $keepVer = [string]$lm.version }
        $partial = [ordered]@{ version = $keepVer; partial = $true; files = $merged }
        $partialJson = $partial | ConvertTo-Json -Depth 5 -Compress
        [System.IO.File]::WriteAllText($LocalManifestPath, $partialJson, [System.Text.UTF8Encoding]::new($false))
    } catch {}
    Write-SyncStatus -State "offline" -Message "部分文件同步中断（已保留本地课件）" -Done $done -Total $total
    if ($Interactive) {
        Write-Host "[提示] 有 $failed 个文件未能下载，请稍后重试或检查教室网络。" -ForegroundColor Yellow
    }
}
