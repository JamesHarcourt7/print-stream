#
# printstream.ps1 - Windows port of ./printstream, one-button start/stop for
# the Bambu printer camera wall.
#
#   .\printstream.ps1 setup      one-time: download the go2rtc binary into .\bin
#   .\printstream.ps1 discover   find Bambu printers on the current subnet
#   .\printstream.ps1 start      start streaming, print the wall URL
#   .\printstream.ps1 stop       stop streaming (use this overnight)
#   .\printstream.ps1 status     is it running, and are the printers online
#   .\printstream.ps1 restart
#
# Mirrors the behavior of the Bash script (`printstream`) command-for-command.
# See that file for the canonical logic if the two ever drift.
#
param(
  [Parameter(Position = 0)]
  [string]$Command
)

Set-Location -Path $PSScriptRoot

$Go2rtcVersion = if ($env:GO2RTC_VERSION) { $env:GO2RTC_VERSION } else { "v1.9.14" }
$Bin       = ".\bin\go2rtc.exe"
$Config    = "go2rtc.yaml"
$ConfigExample = "go2rtc.yaml.example"
$PidFile   = ".printstream.pid"
$LogFile   = "logs\go2rtc.log"
$ErrLogFile = "logs\go2rtc.err.log"
$Port      = 1984

# ---------------------------------------------------------------- output helpers

function Info($msg) { Write-Host $msg }
function Ok($msg) {
  Write-Host -NoNewline "[OK] " -ForegroundColor Green
  Write-Host $msg
}
function WarnMsg($msg) {
  Write-Host -NoNewline "[!] " -ForegroundColor Yellow
  Write-Host $msg
}
function Die($msg) {
  Write-Host -NoNewline "[X] " -ForegroundColor Red
  Write-Host $msg
  exit 1
}

# ---------------------------------------------------------------- helpers

# The default-route interface and this machine's IPv4 address on it -
# equivalent to `route -n get default` + `ipconfig getifaddr` on mac.
function Get-DefaultRoute {
  try {
    Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
      Sort-Object -Property RouteMetric |
      Select-Object -First 1
  } catch {
    $null
  }
}

function Get-DefaultInterfaceAlias {
  $route = Get-DefaultRoute
  if ($route) { return $route.InterfaceAlias }
  return $null
}

function Get-LocalIPv4 {
  $route = Get-DefaultRoute
  if (-not $route) { return $null }
  try {
    $ipInfo = Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4 -ErrorAction Stop |
      Where-Object { $_.IPAddress -notlike "169.254.*" } |
      Select-Object -First 1
    if ($ipInfo) { return $ipInfo.IPAddress }
  } catch {}
  return $null
}

function Test-Running {
  if (-not (Test-Path $PidFile)) { return $false }
  $procId = Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $procId) { return $false }
  return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

function Assert-BinaryInstalled {
  if (-not (Test-Path $Bin)) { Die "go2rtc not installed. Run: .\printstream.ps1 setup" }
}

function Assert-ConfigReady {
  if (-not (Test-Path $Config)) {
    Die "$Config not found. Copy the template: copy $ConfigExample $Config"
  }
  $content = Get-Content $Config -Raw
  if ($content -match 'ACCESS_CODE') {
    Die "$Config still has placeholder values. Edit it, or run: .\printstream.ps1 discover"
  }
  if ($content -notmatch '(?m)^\s+\w+:\s*rtsp') {
    Die "$Config has no streams defined."
  }
}

# ---------------------------------------------------------------- setup

function Invoke-Setup {
  $arch = $env:PROCESSOR_ARCHITECTURE
  if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
  $asset = switch ($arch) {
    "AMD64" { "go2rtc_win64.zip" }
    "ARM64" { "go2rtc_win_arm64.zip" }
    "x86"   { "go2rtc_win32.zip" }
    default { Die "Unsupported architecture: $arch"; return }
  }

  if (Test-Path $Bin) {
    $verOutput = (& $Bin -version 2>&1 | Select-Object -First 1)
    Ok "go2rtc already installed: $verOutput"
  } else {
    $url = "https://github.com/AlexxIT/go2rtc/releases/download/$Go2rtcVersion/$asset"
    Info "Downloading go2rtc $Go2rtcVersion ($arch)..."
    New-Item -ItemType Directory -Force -Path "bin" | Out-Null

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ([System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $zipPath = Join-Path $tmp $asset

    try {
      Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
    } catch {
      Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
      Die "download failed: $url"
    }
    try {
      Expand-Archive -Path $zipPath -DestinationPath "bin" -Force
    } catch {
      Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
      Die "unzip failed"
    }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    Ok "Installed $Bin"
  }

  # Setting api.static_dir makes go2rtc serve www/ *instead of* its embedded
  # assets, so the player's JS has to live there too. Pinned to the same
  # version as the binary.
  New-Item -ItemType Directory -Force -Path "www" | Out-Null
  foreach ($f in @("video-stream.js", "video-rtc.js")) {
    $dest = Join-Path "www" $f
    if (-not (Test-Path $dest)) {
      try {
        Invoke-WebRequest -Uri "https://raw.githubusercontent.com/AlexxIT/go2rtc/$Go2rtcVersion/www/$f" -OutFile $dest -UseBasicParsing
        Ok "Fetched www/$f"
      } catch {
        Die "could not fetch www/$f"
      }
    }
  }

  if (-not (Test-Path $Config)) {
    Copy-Item $ConfigExample $Config
    WarnMsg "Created $Config from the template - edit it with your printers' IPs and access codes."
  }

  New-Item -ItemType Directory -Force -Path "logs" | Out-Null
  Info ""
  Info "Next: .\printstream.ps1 start"
}

# ---------------------------------------------------------------- discover

# Scan the current /24 for port 322 (Bambu RTSPS) using a runspace pool for
# concurrency - equivalent to `xargs -P 128 nc -z` on mac, but works on
# Windows PowerShell 5.1 without needing ForEach-Object -Parallel (PS7+).
function Find-Port322Hosts {
  param([string]$Base)

  $ips = 1..254 | ForEach-Object { "$Base.$_" }
  $results = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

  $pool = [runspacefactory]::CreateRunspacePool(1, 64)
  $pool.Open()
  try {
    $jobs = foreach ($targetIp in $ips) {
      $ps = [powershell]::Create()
      $ps.RunspacePool = $pool
      [void]$ps.AddScript({
        param($ip, $port, $bag)
        try {
          $client = [System.Net.Sockets.TcpClient]::new()
          $iar = $client.BeginConnect($ip, $port, $null, $null)
          if ($iar.AsyncWaitHandle.WaitOne(1500) -and $client.Connected) {
            $bag.Add($ip)
          }
          $client.Close()
        } catch {}
      }).AddArgument($targetIp).AddArgument(322).AddArgument($results)
      [PSCustomObject]@{ Pipe = $ps; Handle = $ps.BeginInvoke() }
    }
    foreach ($j in $jobs) {
      $j.Pipe.EndInvoke($j.Handle) | Out-Null
      $j.Pipe.Dispose()
    }
  } finally {
    $pool.Close()
    $pool.Dispose()
  }

  $results.ToArray() | Sort-Object { [int]($_.Split('.')[3]) }
}

function Invoke-Discover {
  $ip = Get-LocalIPv4
  if (-not $ip) { Die "Could not determine this machine's IP address." }
  $ifaceName = Get-DefaultInterfaceAlias
  $base = $ip.Substring(0, $ip.LastIndexOf('.'))

  Info "This machine: $ip (interface $ifaceName)"
  Info "Scanning $base.0/24 for Bambu printers on port 322..."

  $found = Find-Port322Hosts -Base $base

  if (-not $found -or $found.Count -eq 0) {
    WarnMsg "No printers found on $base.0/24."
    Info ""
    Info "Check that each printer is on this same network, and that LAN Mode Liveview"
    Info "(X1 series) or LAN Only Live View (H2 series) is enabled in its settings."
    return 1
  }

  # name:code pairs already known from the config, so we can label what we find.
  $codes = [ordered]@{}
  if (Test-Path $Config) {
    foreach ($line in Get-Content $Config) {
      if ($line -match '^\s+([A-Za-z0-9_-]+):\s*rtsps://bblp:([^@]+)@') {
        $codes[$matches[1]] = $matches[2]
      }
    }
  }

  $ffprobeAvailable = [bool](Get-Command ffprobe -ErrorAction SilentlyContinue)

  Info ""
  foreach ($targetHost in $found) {
    $labelled = $false
    if ($codes.Count -gt 0 -and $ffprobeAvailable) {
      foreach ($name in $codes.Keys) {
        $code = $codes[$name]
        $probeUrl = "rtsps://bblp:${code}@${targetHost}:322/streaming/live/1"
        $probeOutput = & ffprobe -v error -rtsp_transport tcp -rw_timeout 8000000 `
          -i $probeUrl -select_streams v:0 -show_entries stream=width,height `
          -of csv=p=0 2>$null | Select-Object -First 1
        if ($probeOutput -match '^\s*(\d+),(\d+)\s*$') {
          Ok "$targetHost -> $name  ($($matches[1])x$($matches[2]), access code $code)"
          $labelled = $true
          break
        }
      }
    }
    if (-not $labelled) {
      WarnMsg "$targetHost -> Bambu printer, but no access code in $Config matches it"
    }
  }

  Info ""
  Info "Update $Config if any address changed, then: .\printstream.ps1 restart"
  return 0
}

# ---------------------------------------------------------------- start / stop

function Invoke-Start {
  Assert-BinaryInstalled
  Assert-ConfigReady

  if (Test-Running) {
    WarnMsg "Already running (pid $(Get-Content $PidFile))."
    Show-Url
    return
  }

  # A stale process not tracked by our pidfile would hold port 1984.
  if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
    Die "Port $Port is already in use by another process. Run: Get-NetTCPConnection -LocalPort $Port -State Listen"
  }

  New-Item -ItemType Directory -Force -Path "logs" | Out-Null

  # go2rtc logs to stdout, so $LogFile is the primary source of truth;
  # $ErrLogFile normally stays empty unless go2rtc crashes hard.
  $proc = Start-Process -FilePath $Bin -ArgumentList @("-config", $Config) `
    -WindowStyle Hidden -RedirectStandardOutput $LogFile -RedirectStandardError $ErrLogFile -PassThru
  Set-Content -Path $PidFile -Value $proc.Id -NoNewline

  # Wait for the API to accept connections before declaring success.
  for ($i = 0; $i -lt 40; $i++) {
    try {
      Invoke-WebRequest -Uri "http://127.0.0.1:$Port/api/streams" -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop | Out-Null
      Ok "Streaming started (pid $($proc.Id))."
      Info ""
      Show-Url
      return
    } catch {
      if (-not (Test-Running)) {
        Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
        Write-Host "go2rtc exited immediately. Last lines of ${LogFile}:" -ForegroundColor Red
        Get-Content $LogFile -Tail 15 -ErrorAction SilentlyContinue
        exit 1
      }
      Start-Sleep -Milliseconds 250
    }
  }

  Die "go2rtc did not become ready within 10s. Check $LogFile"
}

function Invoke-Stop {
  if (-not (Test-Running)) {
    Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
    Info "Not running."
    return
  }
  $procId = Get-Content $PidFile
  Stop-Process -Id $procId -ErrorAction SilentlyContinue

  for ($i = 0; $i -lt 20; $i++) {
    if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 250
  }
  Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
  Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
  Ok "Stopped. The printers' cameras are free for Bambu Studio / Handy again."
}

function Invoke-Restart { Invoke-Stop; Invoke-Start }

# ---------------------------------------------------------------- status / url

function Show-Url {
  $lan = Get-LocalIPv4
  Info "  Wall:      http://localhost:$Port/wall.html"
  if ($lan) { Info "  On LAN:    http://${lan}:$Port/wall.html" }
  Info "  Dashboard: http://localhost:$Port/"
  Info ""
  Info "  Stop with: .\printstream.ps1 stop"
}

function Invoke-Status {
  if (-not (Test-Running)) {
    Info "Stopped."
    return 1
  }
  Ok "Running (pid $(Get-Content $PidFile))."
  Info ""

  try {
    $json = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/streams" -TimeoutSec 5 -ErrorAction Stop
  } catch {
    WarnMsg "API not responding on port $Port."
    return 1
  }

  $names = @($json.PSObject.Properties.Name | Sort-Object)
  if ($names.Count -eq 0) {
    WarnMsg "No streams configured in $Config."
    return 1
  }

  # go2rtc only dials a printer when something is watching, so an unwatched
  # stream tells us nothing about health. Pull an actual frame instead.
  Info "Checking each printer (pulls one live frame)..."
  $rc = 0
  foreach ($name in $names) {
    $bytes = 0
    try {
      $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/api/frame.jpeg?src=$name" -TimeoutSec 20 -UseBasicParsing -ErrorAction Stop
      $bytes = $resp.RawContentLength
      if (-not $bytes) { $bytes = $resp.Content.Length }
    } catch { $bytes = 0 }

    if ($bytes -gt 1000) {
      Write-Host -NoNewline "  "
      Write-Host -NoNewline "*" -ForegroundColor Green
      Write-Host (" live  {0,-10} ({1} KB frame)" -f $name, [int]($bytes / 1024))
    } else {
      Write-Host -NoNewline "  "
      Write-Host -NoNewline "*" -ForegroundColor Red
      Write-Host (" down  {0,-10} no frame - is the printer on and on this network?" -f $name)
      $rc = 1
    }
  }

  Info ""
  Show-Url
  return $rc
}

# ---------------------------------------------------------------- help

function Show-Help {
  Info "printstream.ps1 - one-button start/stop for the Bambu printer camera wall."
  Info ""
  Info "  .\printstream.ps1 setup      one-time: download the go2rtc binary into .\bin"
  Info "  .\printstream.ps1 discover   find Bambu printers on the current subnet"
  Info "  .\printstream.ps1 start      start streaming, print the wall URL"
  Info "  .\printstream.ps1 stop       stop streaming (use this overnight)"
  Info "  .\printstream.ps1 status     is it running, and are the printers online"
  Info "  .\printstream.ps1 restart"
}

# ---------------------------------------------------------------- dispatch

if (-not $Command) { $Command = "" }

switch ($Command) {
  "setup"    { Invoke-Setup }
  "discover" { exit (Invoke-Discover) }
  "start"    { Invoke-Start }
  "stop"     { Invoke-Stop }
  "restart"  { Invoke-Restart }
  "status"   { exit (Invoke-Status) }
  "url"      { Show-Url }
  { $_ -in @("", "-h", "--help", "help") } { Show-Help }
  default    { Die "Unknown command: $Command  (try: .\printstream.ps1 help)" }
}
