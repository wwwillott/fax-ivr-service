# =============================================================================
# fax-ivr-service - Local development launcher
# =============================================================================
# Runs the Flask IVR service on http://127.0.0.1:<port> and opens a public
# HTTPS tunnel so Twilio can reach it during a live call.
#
# Default tunnel: Cloudflare Quick Tunnel (cloudflared trycloudflare.com).
#   - No signup, no account, no auth token required.
#   - URL rotates per restart (paste the fresh URL back into Bridge each time).
#   - Install once with:   winget install Cloudflare.cloudflared
#
# Alternative: ngrok (requires a free signup + auth token).
#   .\start-local.ps1 -Tunnel ngrok
#
# Usage:
#   .\start-local.ps1                       # start service + Cloudflare quick tunnel
#   .\start-local.ps1 -Tunnel ngrok         # use ngrok instead of cloudflared
#   .\start-local.ps1 -NoTunnel             # skip the tunnel (already have one)
#   .\start-local.ps1 -Setup                # create venv + install deps, then start
#   .\start-local.ps1 -ApiKey "abcd"        # generate .env with this API key if missing
#   .\start-local.ps1 -Port 5050            # bind Flask to a non-default port
#
# Output: the script prints the public URL + API key in copy-paste-ready
# blocks for Bridge -> Settings -> Fax verification.
# =============================================================================

param(
    [switch]$Setup,
    [ValidateSet('cloudflared','ngrok')]
    [string]$Tunnel = 'cloudflared',
    [switch]$NoTunnel,
    [string]$ApiKey,
    [int]$Port = 5000
)

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir

function Write-Info($msg) { Write-Host "[fax-ivr] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[fax-ivr] $msg" -ForegroundColor Yellow }
function Write-Err($msg)  { Write-Host "[fax-ivr] $msg" -ForegroundColor Red }
function Write-Ok($msg)   { Write-Host "[fax-ivr] $msg" -ForegroundColor Green }

# --- Ensure .env exists -------------------------------------------------------
$EnvPath = Join-Path $ScriptDir '.env'
if (-not (Test-Path $EnvPath)) {
    Write-Warn ".env not found - creating from .env.example"
    Copy-Item (Join-Path $ScriptDir '.env.example') $EnvPath
    if (-not $ApiKey) {
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $ApiKey = ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
        Write-Info "Generated random API_KEY"
    }
    (Get-Content $EnvPath) `
        -replace '^API_KEY=$', "API_KEY=$ApiKey" `
        | Set-Content $EnvPath
    Write-Warn "Your API_KEY is: $ApiKey"
    Write-Warn "Paste it into Bridge -> Settings -> Fax verification -> Fax IVR service API key."
    Write-Info "Re-run .\start-local.ps1 to start the service + tunnel."
    exit 0
}

# --- Setup venv ---------------------------------------------------------------
$VenvPath = Join-Path $ScriptDir '.venv'
$VenvPython = Join-Path $VenvPath 'Scripts\python.exe'

if ($Setup -or -not (Test-Path $VenvPython)) {
    Write-Info "Creating Python venv at .venv"
    if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
        Write-Err "python is not on PATH. Install Python 3.10+ from https://www.python.org/"
        exit 1
    }
    & python -m venv $VenvPath
    Write-Info "Installing dependencies"
    & $VenvPython -m pip install --quiet --upgrade pip
    & $VenvPython -m pip install --quiet -r (Join-Path $ScriptDir 'requirements.txt')
}

# --- Load .env into this process ---------------------------------------------
function Read-DotEnv($path) {
    $map = [ordered]@{}
    foreach ($line in Get-Content $path) {
        $trim = $line.Trim()
        if ($trim -eq '' -or $trim.StartsWith('#')) { continue }
        $kv = $trim -split '=', 2
        if ($kv.Count -eq 2) {
            $map[$kv[0]] = $kv[1].Trim('"').Trim("'")
        }
    }
    return $map
}
function Write-DotEnv($path, $map) {
    $lines = foreach ($k in $map.Keys) { "$k=$($map[$k])" }
    Set-Content -Path $path -Value $lines -Encoding UTF8
}

$envMap = Read-DotEnv $EnvPath
foreach ($k in $envMap.Keys) {
    Set-Item -Path "Env:$k" -Value $envMap[$k]
}

foreach ($req in @('API_KEY')) {
    if (-not $envMap[$req]) {
        Write-Err "$req is empty in .env - fill it in and re-run."
        exit 1
    }
}

# --- Tunnel discovery helpers -------------------------------------------------
function Find-Cloudflared {
    $cmd = Get-Command cloudflared -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    foreach ($p in @(
        (Join-Path ${env:ProgramFiles(x86)} 'cloudflared\cloudflared.exe'),
        (Join-Path $env:ProgramFiles 'cloudflared\cloudflared.exe'),
        (Join-Path $env:LOCALAPPDATA 'cloudflared\cloudflared.exe')
    )) {
        if ($p -and (Test-Path $p)) { return $p }
    }

    $wingetRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $wingetRoot) {
        $hit = Get-ChildItem -Path $wingetRoot -Filter cloudflared.exe -Recurse -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

function Find-Ngrok {
    $cmd = Get-Command ngrok -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $wingetRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $wingetRoot) {
        $hit = Get-ChildItem -Path $wingetRoot -Filter ngrok.exe -Recurse -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    foreach ($p in @(
        (Join-Path $env:ProgramFiles 'ngrok\ngrok.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'ngrok\ngrok.exe'),
        (Join-Path $env:USERPROFILE 'ngrok\ngrok.exe')
    )) {
        if ($p -and (Test-Path $p)) { return $p }
    }
    return $null
}

# --- Start the chosen tunnel --------------------------------------------------
$TunnelProc = $null
$LogPath = $null
$publicUrl = $null

if (-not $NoTunnel) {
    switch ($Tunnel) {
        'cloudflared' {
            $exe = Find-Cloudflared
            if (-not $exe) {
                Write-Err "cloudflared is not installed."
                Write-Err "  Install:  winget install Cloudflare.cloudflared"
                Write-Err "  Or use ngrok: .\start-local.ps1 -Tunnel ngrok"
                exit 1
            }
            Write-Info "Using cloudflared at: $exe"
            $LogPath = Join-Path $ScriptDir '.cloudflared.log'
            if (Test-Path $LogPath) { Remove-Item $LogPath -Force }

            Write-Info "Launching Cloudflare quick tunnel on port $Port (no signup needed)"
            $TunnelProc = Start-Process -FilePath $exe `
                -ArgumentList @('tunnel','--no-autoupdate','--url', "http://127.0.0.1:$Port") `
                -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput $LogPath `
                -RedirectStandardError "$LogPath.err"

            # cloudflared prints the trycloudflare URL within ~5 seconds.
            for ($i = 0; $i -lt 60; $i++) {
                Start-Sleep -Milliseconds 500
                if (Test-Path $LogPath) {
                    $content = Get-Content $LogPath -Raw -ErrorAction SilentlyContinue
                    if ($content -and ($content -match 'https://[a-z0-9\-]+\.trycloudflare\.com')) {
                        $publicUrl = $Matches[0]
                        break
                    }
                }
                if (Test-Path "$LogPath.err") {
                    $err = Get-Content "$LogPath.err" -Raw -ErrorAction SilentlyContinue
                    if ($err -and ($err -match 'https://[a-z0-9\-]+\.trycloudflare\.com')) {
                        $publicUrl = $Matches[0]
                        break
                    }
                }
            }

            if (-not $publicUrl) {
                Write-Err "Could not detect cloudflared tunnel URL. Check $LogPath and $LogPath.err."
                if ($TunnelProc) { Stop-Process -Id $TunnelProc.Id -Force -ErrorAction SilentlyContinue }
                exit 1
            }
            Write-Ok "Cloudflare tunnel up: $publicUrl"
        }

        'ngrok' {
            $exe = Find-Ngrok
            if (-not $exe) {
                Write-Err "ngrok is not installed."
                Write-Err "  Install:  winget install Ngrok.Ngrok"
                Write-Err "  Then:     & '<ngrok.exe>' config add-authtoken <YOUR_TOKEN>"
                Write-Err "  Token:    https://dashboard.ngrok.com/get-started/your-authtoken"
                exit 1
            }
            $NgrokConfig = Join-Path $env:LOCALAPPDATA 'ngrok\ngrok.yml'
            if (-not (Test-Path $NgrokConfig)) {
                Write-Err "ngrok is installed but not authenticated."
                Write-Err "  1. Sign up free at https://dashboard.ngrok.com/signup"
                Write-Err "  2. Copy your token from https://dashboard.ngrok.com/get-started/your-authtoken"
                Write-Err "  3. Run:   & '$exe' config add-authtoken <YOUR_TOKEN>"
                Write-Err "  4. Re-run this script."
                Write-Err "  (Easier: use the default Cloudflare quick tunnel - no signup.)"
                exit 1
            }
            Write-Info "Using ngrok at: $exe"
            $LogPath = Join-Path $ScriptDir '.ngrok.log'
            Write-Info "Launching ngrok tunnel on port $Port"
            $TunnelProc = Start-Process -FilePath $exe `
                -ArgumentList "http", "$Port", "--log=stdout", "--log-format=json" `
                -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput $LogPath

            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Milliseconds 500
                try {
                    $tunnels = Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 2
                    $publicUrl = ($tunnels.tunnels | Where-Object { $_.proto -eq 'https' } | Select-Object -First 1).public_url
                    if ($publicUrl) { break }
                } catch { }
            }
            if (-not $publicUrl) {
                Write-Err "Could not detect ngrok tunnel URL. Check $LogPath."
                if ($TunnelProc) { Stop-Process -Id $TunnelProc.Id -Force -ErrorAction SilentlyContinue }
                exit 1
            }
            Write-Ok "ngrok tunnel up: $publicUrl"
        }
    }

    # Persist tunnel URL to .env so a manual re-read can pick it up.
    $envMap['APP_BASE_URL'] = $publicUrl
    Write-DotEnv $EnvPath $envMap
    $env:APP_BASE_URL = $publicUrl
}

if (-not $env:APP_BASE_URL) {
    Write-Warn "APP_BASE_URL is empty. Twilio webhooks will not work."
    Write-Warn "Either drop -NoTunnel or paste a public HTTPS URL into .env (APP_BASE_URL=...)."
}

# --- Smoke-test the IVR service through the tunnel ---------------------------
function Test-FaxIvrService($baseUrl, $apiKey) {
    try {
        $health = Invoke-RestMethod -Uri "$baseUrl/healthz" -TimeoutSec 8
        if (-not $health.ok) { throw "healthz returned non-ok body" }
        return $true
    } catch {
        Write-Warn "Smoke test failed: $($_.Exception.Message)"
        return $false
    }
}

# --- Print bridge configuration hint -----------------------------------------
Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host " Paste these into Bridge -> Settings -> Fax verification:" -ForegroundColor Green
Write-Host "   Fax IVR service URL : $($env:APP_BASE_URL)" -ForegroundColor Green
Write-Host "   Fax IVR service key : $($env:API_KEY)" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
Write-Host ""
Write-Info "Tunnel: $Tunnel   |   Local port: $Port"
if ($Tunnel -eq 'cloudflared') {
    Write-Info "NOTE: cloudflared quick-tunnel URLs rotate per restart."
    Write-Info "      After every restart, paste the new URL above into Bridge."
}
Write-Host ""

# --- Run Flask app (foreground; Ctrl-C to stop) -------------------------------
Write-Info "Starting Flask app on http://127.0.0.1:$Port"
$env:PORT = "$Port"

try {
    # Kick the smoke-test in a background job so it runs ~3s after Flask boots.
    if ($env:APP_BASE_URL) {
        Start-Job -Name FaxIvrSmoke -ScriptBlock {
            param($url)
            Start-Sleep -Seconds 4
            try {
                $r = Invoke-RestMethod -Uri "$url/healthz" -TimeoutSec 10
                if ($r.ok) {
                    Write-Host "[fax-ivr] tunnel smoke test: OK ($url/healthz)" -ForegroundColor Green
                } else {
                    Write-Host "[fax-ivr] tunnel smoke test: bad body $($r | ConvertTo-Json -Compress)" -ForegroundColor Yellow
                }
            } catch {
                Write-Host "[fax-ivr] tunnel smoke test FAILED: $($_.Exception.Message)" -ForegroundColor Red
            }
        } -ArgumentList $env:APP_BASE_URL | Out-Null
    }

    & $VenvPython app.py
} finally {
    if ($TunnelProc) {
        Write-Info "Stopping $Tunnel"
        Stop-Process -Id $TunnelProc.Id -Force -ErrorAction SilentlyContinue
    }
    Get-Job -Name FaxIvrSmoke -ErrorAction SilentlyContinue | Remove-Job -Force -ErrorAction SilentlyContinue
}
