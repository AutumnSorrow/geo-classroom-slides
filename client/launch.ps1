param(
    [string]$UrlOverride = ""
)
$ErrorActionPreference = "SilentlyContinue"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$CfgPath = Join-Path $ScriptDir "config.json"
$CacheDir = Join-Path $ScriptDir "site_cache"
$PortFile = Join-Path $ScriptDir "runtime_port.txt"
$ServerScript = Join-Path $ScriptDir "local_server.ps1"
$SyncScript = Join-Path $ScriptDir "sync_cache.ps1"

$SiteUrl = $UrlOverride
if (-not $SiteUrl -and (Test-Path $CfgPath)) {
    try {
        $cfg = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $SiteUrl = $cfg.site_url
    } catch {}
}
if (-not $SiteUrl) {
    $SiteUrl = "https://autumnsorrow.github.io/geo-classroom-slides/"
}

function Get-ScriptHashPrefix {
    param([string]$FilePath)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $fs = [System.IO.File]::OpenRead($FilePath)
        try {
            $hb = $sha.ComputeHash($fs)
            return ([System.BitConverter]::ToString($hb).Replace("-", "").ToLowerInvariant()).Substring(0, 16)
        } finally {
            $fs.Dispose()
            $sha.Dispose()
        }
    } catch {
        return ""
    }
}

function Get-LocalServerInfo {
    param([int]$Port, [string]$ExpectedRoot)
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/__ping" -UseBasicParsing -TimeoutSec 1
        if ($resp.StatusCode -eq 200) {
            $obj = $resp.Content | ConvertFrom-Json
            if ($obj.ok -and $obj.root -eq [System.IO.Path]::GetFullPath($ExpectedRoot)) {
                return $obj
            }
        }
    } catch {}
    return $null
}

function Stop-StaleLocalServer {
    param([int]$Port, $InfoObj)
    try { Invoke-WebRequest -Uri "http://127.0.0.1:$Port/__shutdown" -UseBasicParsing -TimeoutSec 1 | Out-Null } catch {}
    Start-Sleep -Milliseconds 150
    if ($InfoObj -and $InfoObj.pid) {
        Stop-Process -Id ([int]$InfoObj.pid) -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 200
}

$TargetUrl = $SiteUrl

# Local Mirror Mode (0 ms open & 0 ms slide flips, works completely offline + silent background sync)
if (-not $UrlOverride -and (Test-Path (Join-Path $CacheDir "index.html")) -and (Test-Path $ServerScript)) {
    $ExpectedServerVer = Get-ScriptHashPrefix $ServerScript
    $ActivePort = 0
    $PreferPort = 18765

    $CandidatePorts = @()
    if (Test-Path $PortFile) {
        $saved = (Get-Content $PortFile -Raw).Trim()
        if ($saved -match "^\d+$") { $CandidatePorts += [int]$saved }
    }
    if ($CandidatePorts -notcontains 18765) { $CandidatePorts += 18765 }

    foreach ($candPort in $CandidatePorts) {
        $info = Get-LocalServerInfo -Port $candPort -ExpectedRoot $CacheDir
        if ($info) {
            if ($ExpectedServerVer -and ($info.server_ver -eq $ExpectedServerVer)) {
                $ActivePort = $candPort
                break
            } else {
                # Stale server process from older version: stop it cleanly and restart on the same port
                $PreferPort = $candPort
                Stop-StaleLocalServer -Port $candPort -InfoObj $info
            }
        }
    }

    if ($ActivePort -eq 0) {
        Remove-Item $PortFile -Force -ErrorAction SilentlyContinue
        Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
            "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", "`"$ServerScript`"",
            "-RootDir", "`"$CacheDir`"",
            "-Port", "$PreferPort"
        )
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Milliseconds 100
            if (Test-Path $PortFile) {
                $pStr = (Get-Content $PortFile -Raw).Trim()
                if ($pStr -match "^\d+$") {
                    $info = Get-LocalServerInfo -Port ([int]$pStr) -ExpectedRoot $CacheDir
                    if ($info) {
                        $ActivePort = [int]$pStr
                        break
                    }
                }
            }
        }
    }
    if ($ActivePort -gt 0) {
        $TargetUrl = "http://127.0.0.1:$ActivePort/"
        # Kick off silent background incremental sync without blocking classroom launch
        if (Test-Path $SyncScript) {
            Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
                "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", "`"$SyncScript`"",
                "-CacheDir", "`"$CacheDir`""
            )
        }
    }
}

# Locate best Chromium browser on classroom Windows smartboard for native App-Window mode
$Candidates = @(
    "$env:ProgramFiles(x86)\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "$env:ProgramFiles(x86)\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
)

$BrowserExe = $null
foreach ($c in $Candidates) {
    if ($c -and (Test-Path $c)) {
        $BrowserExe = $c
        break
    }
}

if ($BrowserExe) {
    $ProfileDir = Join-Path $ScriptDir "browser_profile"
    if (-not (Test-Path $ProfileDir)) {
        New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
    }
    $Args = @(
        "--app=$TargetUrl",
        "--start-maximized",
        "--user-data-dir=$ProfileDir",
        "--no-first-run",
        "--no-default-browser-check"
    )
    Start-Process -FilePath $BrowserExe -ArgumentList $Args
} else {
    Start-Process $TargetUrl
}
