# OpenTalking native Windows launcher (no WSL required).
#
# The upstream scripts under scripts/quickstart/*.sh assume a POSIX layout
# (.venv/bin/activate, setsid, /proc). This launcher drives the same two
# processes with a Windows venv layout instead:
#   API + in-process worker : .venv\Scripts\python.exe -m apps.unified.main
#   Web UI (vite preview)   : npm run build / vite preview
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts\start_windows.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\start_windows.ps1 -Stop
#   powershell -ExecutionPolicy Bypass -File scripts\start_windows.ps1 -ApiOnly

[CmdletBinding()]
param(
    [int]$ApiPort = 8210,
    [int]$WebPort = 5173,
    [string]$BindHost = '0.0.0.0',
    [switch]$ApiOnly,
    [switch]$Stop
)

$ErrorActionPreference = 'Stop'

$Root     = Split-Path -Parent $PSScriptRoot
$RunDir   = Join-Path $Root 'run'
$LogDir   = Join-Path $Root 'logs'
$ApiPid   = Join-Path $RunDir "windows-api-$ApiPort.pid"
$WebPid   = Join-Path $RunDir "windows-web-$WebPort.pid"
$ApiLog   = Join-Path $LogDir "windows-api-$ApiPort.log"
$WebLog   = Join-Path $LogDir "windows-web-$WebPort.log"
$Python   = Join-Path $Root '.venv\Scripts\python.exe'
$WebDir   = Join-Path $Root 'apps\web'

New-Item -ItemType Directory -Force -Path $RunDir, $LogDir | Out-Null

function Stop-ByPidFile {
    param([string]$PidFile, [string]$Label)
    if (-not (Test-Path $PidFile)) {
        Write-Host "  $Label : no pid file, skipped"
        return
    }
    $procId = (Get-Content $PidFile -Raw).Trim()
    if ($procId -match '^\d+$') {
        $proc = Get-Process -Id ([int]$procId) -ErrorAction SilentlyContinue
        if ($proc) {
            # Kill children first (npm.cmd spawns node.exe), then the parent.
            Get-CimInstance Win32_Process -Filter "ParentProcessId = $procId" -ErrorAction SilentlyContinue |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            Stop-Process -Id ([int]$procId) -Force -ErrorAction SilentlyContinue
            Write-Host "  $Label : stopped pid $procId"
        }
        else {
            Write-Host "  $Label : pid $procId already gone"
        }
    }
    Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
}

function Stop-PortListener {
    # Fallback: kill whatever still LISTENs on the port even if the pid file
    # entry is gone (the uvicorn server can outlive its recorded parent).
    param([int]$Port, [string]$Label)
    $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $conns) {
        Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue
        Write-Host "  $Label : stopped port $Port listener pid $($c.OwningProcess)"
    }
}

if ($Stop) {
    Write-Host 'Stopping OpenTalking ...'
    Stop-ByPidFile -PidFile $WebPid -Label 'Web UI'
    Stop-ByPidFile -PidFile $ApiPid -Label 'API'
    Stop-PortListener -Port $ApiPort -Label 'API'
    Stop-PortListener -Port $WebPort -Label 'Web UI'
    Write-Host 'Done.'
    exit 0
}

if (-not (Test-Path $Python)) {
    Write-Error "Virtualenv missing: $Python`nRun first: uv venv --python 3.11 .venv ; uv pip install -e . --index-url https://mirrors.aliyun.com/pypi/simple/"
}

Write-Host 'Starting OpenTalking API + worker'
Write-Host "  root : $Root"
Write-Host "  host : $BindHost"
Write-Host "  port : $ApiPort"
Write-Host "  log  : $ApiLog"

$ApiEnv = @{
    OPENTALKING_API_HOST        = $BindHost
    OPENTALKING_API_PORT        = "$ApiPort"
    OPENTALKING_UNIFIED_HOST    = $BindHost
    OPENTALKING_UNIFIED_PORT    = "$ApiPort"
    OPENTALKING_AVATARS_DIR     = (Join-Path $Root 'examples\avatars')
    OPENTALKING_TORCH_DEVICE    = $env:OPENTALKING_TORCH_DEVICE
    OPENTALKING_FFMPEG_BIN      = $env:OPENTALKING_FFMPEG_BIN
    # MuseTalk local runtime (set these before launching to enable musetalk)
    OPENTALKING_MUSETALK_BACKEND                = $env:OPENTALKING_MUSETALK_BACKEND
    OPENTALKING_MUSETALK_MODEL_ROOT        = $env:OPENTALKING_MUSETALK_MODEL_ROOT
    OPENTALKING_MUSETALK_REPO              = $env:OPENTALKING_MUSETALK_REPO
    OPENTALKING_MUSETALK_PREPROCESS_PYTHON = $env:OPENTALKING_MUSETALK_PREPROCESS_PYTHON
}
foreach ($k in $ApiEnv.Keys) {
    if ($ApiEnv[$k]) { Set-Item -Path "Env:$k" -Value $ApiEnv[$k] }
}

# MuseTalk local defaults (Settings declares no musetalk_backend field, so
# .env values for these are ignored; only real process env vars take effect).
if (-not $env:OPENTALKING_MUSETALK_BACKEND) {
    $env:OPENTALKING_MUSETALK_BACKEND = 'local'
}
if (-not $env:OPENTALKING_MUSETALK_MODEL_ROOT) {
    $env:OPENTALKING_MUSETALK_MODEL_ROOT = Join-Path $Root 'models'
}
if (-not $env:OPENTALKING_MUSETALK_REPO) {
    $env:OPENTALKING_MUSETALK_REPO = Join-Path $Root 'model-repos\MuseTalk'
}
if (-not $env:OPENTALKING_MUSETALK_PREPROCESS_PYTHON) {
    $env:OPENTALKING_MUSETALK_PREPROCESS_PYTHON = Join-Path $Root 'runtimes\musetalk-preprocess\venv\Scripts\python.exe'
}

$apiProc = Start-Process -FilePath $Python `
    -ArgumentList '-m', 'apps.unified.main', '--host', $BindHost, '--port', "$ApiPort" `
    -WorkingDirectory $Root `
    -RedirectStandardOutput $ApiLog `
    -RedirectStandardError "$ApiLog.err" `
    -WindowStyle Hidden -PassThru
$apiProc.Id | Set-Content -Path $ApiPid -Encoding ascii
Write-Host "  pid  : $($apiProc.Id)"

$ready = $false
foreach ($i in 1..60) {
    Start-Sleep -Seconds 1
    if ($apiProc.HasExited) {
        Write-Warning "API exited during startup (exit code $($apiProc.ExitCode)). Tail of $ApiLog :"
        if (Test-Path $ApiLog) { Get-Content $ApiLog -Tail 40 }
        if (Test-Path "$ApiLog.err") { Get-Content "$ApiLog.err" -Tail 40 }
        Remove-Item $ApiPid -Force -ErrorAction SilentlyContinue
        exit 1
    }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$ApiPort/models"
        if ($r.StatusCode -eq 200) { $ready = $true; break }
    }
    catch { }
}
if (-not $ready) {
    Write-Warning "API did not answer /models within 60s. Tail of $ApiLog :"
    if (Test-Path $ApiLog) { Get-Content $ApiLog -Tail 40 }
    exit 1
}
Write-Host "  OpenTalking API is up: http://127.0.0.1:$ApiPort"

if ($ApiOnly) {
    Write-Host ''
    Write-Host 'API-only mode, Web UI not started.'
    exit 0
}

if (-not (Test-Path (Join-Path $WebDir 'node_modules'))) {
    Write-Host 'Installing frontend dependencies (npm ci) ...'
    Push-Location $WebDir
    & npm ci
    Pop-Location
}

Write-Host 'Starting OpenTalking Web UI'
Write-Host "  url  : http://127.0.0.1:$WebPort"
Write-Host "  log  : $WebLog"

$env:VITE_BACKEND_PORT = "$ApiPort"

$NodeBin = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $NodeBin) {
    Write-Error 'Node.js not found in PATH. Node 18+ is required for the Web UI.'
}
$ViteJs = Join-Path $WebDir 'node_modules\vite\bin\vite.js'

# Drive vite through node directly so no cmd.exe wrapper is involved.
Write-Host 'Building frontend bundle ...'
Push-Location $WebDir
# node writes Browserslist etc. to stderr; with EAP=Stop the 2>&1 redirect turns
# those warnings into terminating errors and kills the build. Relax it here.
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& $NodeBin $ViteJs build 2>&1 | Out-File -FilePath $WebLog -Encoding utf8 -Append
$buildCode = $LASTEXITCODE
$ErrorActionPreference = $prevEAP
Pop-Location
if ($buildCode -ne 0) {
    Write-Error "vite build failed (exit $buildCode), see $WebLog"
}

$webProc = Start-Process -FilePath $NodeBin `
    -ArgumentList $ViteJs, 'preview', '--host', $BindHost, '--port', "$WebPort", '--strictPort' `
    -WorkingDirectory $WebDir `
    -RedirectStandardOutput "$WebLog.out" `
    -RedirectStandardError "$WebLog.err" `
    -WindowStyle Hidden -PassThru
$webProc.Id | Set-Content -Path $WebPid -Encoding ascii
Write-Host "  pid  : $($webProc.Id)"

$webReady = $false
foreach ($i in 1..60) {
    Start-Sleep -Seconds 1
    try {
        $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$WebPort"
        if ($r.StatusCode -eq 200) { $webReady = $true; break }
    }
    catch { }
}
if ($webReady) {
    Write-Host "  OpenTalking Web UI is up: http://127.0.0.1:$WebPort"
}
else {
    Write-Warning "Web UI did not answer within 60s. Tail of $WebLog.err :"
    if (Test-Path "$WebLog.err") { Get-Content "$WebLog.err" -Tail 40 }
}

Write-Host ''
Write-Host 'Open the app:'
Write-Host "  http://127.0.0.1:$WebPort"
Write-Host ''
Write-Host 'Stop with:'
Write-Host "  powershell -ExecutionPolicy Bypass -File scripts\start_windows.ps1 -Stop"
