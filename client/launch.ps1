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

function Test-LocalServer {
    param([int]$Port, [string]$ExpectedRoot)
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/__ping" -UseBasicParsing -TimeoutSec 1
        if ($resp.StatusCode -eq 200) {
            $obj = $resp.Content | ConvertFrom-Json
            if ($obj.ok -and $obj.root -eq [System.IO.Path]::GetFullPath($ExpectedRoot)) {
                return $true
            }
        }
    } catch {}
    return $false
}

$TargetUrl = $SiteUrl

# Local Mirror Mode (0 ms open & 0 ms slide flips, works completely offline + silent background sync)
if (-not $UrlOverride -and (Test-Path (Join-Path $CacheDir "index.html")) -and (Test-Path $ServerScript)) {
    $ActivePort = 0
    if (Test-Path $PortFile) {
        $saved = (Get-Content $PortFile -Raw).Trim()
        if ($saved -match "^\d+$" -and (Test-LocalServer -Port ([int]$saved) -ExpectedRoot $CacheDir)) {
            $ActivePort = [int]$saved
        }
    }
    if ($ActivePort -eq 0) {
        if (Test-LocalServer -Port 18765 -ExpectedRoot $CacheDir) {
            $ActivePort = 18765
        } else {
            Remove-Item $PortFile -Force -ErrorAction SilentlyContinue
            Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
                "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", "`"$ServerScript`"",
                "-RootDir", "`"$CacheDir`"",
                "-Port", "18765"
            )
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Milliseconds 100
                if (Test-Path $PortFile) {
                    $pStr = (Get-Content $PortFile -Raw).Trim()
                    if ($pStr -match "^\d+$" -and (Test-LocalServer -Port ([int]$pStr) -ExpectedRoot $CacheDir)) {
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
