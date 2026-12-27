# gmp backend host start (windows).
# - generates secret.txt on first run and prints the secret once, locally.
#   the secret never leaves this machine except into your gmod console.
# - exposes the backend over https via tailscale serve on port 8443
#   (443 root is left alone; other services may own it).
# - runs gmpd.exe in the foreground. ctrl+c stops it.
param([switch]$ShowSecret, [int]$HttpsPort = 8443, [int]$BackendPort = 8932)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

foreach ($tool in 'tools\yt-dlp.exe', 'tools\ffmpeg.exe', 'tools\ffprobe.exe') {
    if (-not (Test-Path $tool)) {
        Write-Host "missing $tool - run .\install-deps.ps1 first" -ForegroundColor Yellow
        exit 1
    }
}

$secretFile = Join-Path $root 'secret.txt'
$generated = $false
if (-not (Test-Path $secretFile)) {
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $secret = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    Set-Content -Path $secretFile -Value $secret -NoNewline -Encoding ascii
    $generated = $true
} else {
    $secret = (Get-Content $secretFile -Raw).Trim()
}

# https route: tailscale serve, own port, magicdns name + real cert.
# gmod DHTML hangs on http://127.0.0.1 (measured), so even same-machine
# playback goes through this https name.
$dnsName = $null
$tailscale = Get-Command tailscale -ErrorAction SilentlyContinue
if (-not $tailscale -and (Test-Path "$env:ProgramFiles\Tailscale\tailscale.exe")) {
    $tailscale = Get-Item "$env:ProgramFiles\Tailscale\tailscale.exe"
}
if ($tailscale) {
    try {
        $status = & $tailscale.Source status --json | ConvertFrom-Json
        $dnsName = $status.Self.DNSName.TrimEnd('.')
        & $tailscale.Source serve --bg --https=$HttpsPort "http://127.0.0.1:$BackendPort" | Out-Host
    } catch {
        Write-Host "tailscale serve setup failed: $_" -ForegroundColor Yellow
    }
} else {
    Write-Host 'tailscale not found - backend will run, but gmod needs an https route to it' -ForegroundColor Yellow
}

$env:GMP_ADDR = "127.0.0.1:$BackendPort"
$env:GMP_SECRET = $secret
$env:GMP_CACHE_DIR = Join-Path $root 'cache'
$env:GMP_PLAYER_DIR = Join-Path $root 'player'
$env:GMP_YTDLP = Join-Path $root 'tools\yt-dlp.exe'
$env:GMP_FFMPEG = Join-Path $root 'tools\ffmpeg.exe'
if ($dnsName) { $env:GMP_PUBLIC_BASE = "https://${dnsName}:$HttpsPort" }

Write-Host ''
Write-Host 'gmod server console:'
if ($dnsName) { Write-Host "  gmp_backend ${dnsName}:$HttpsPort" }
if ($generated -or $ShowSecret) {
    Write-Host "  gmp_secret $secret"
    if ($generated) { Write-Host '  (secret generated just now, saved in secret.txt; shown this once - rerun with -ShowSecret to see it again)' }
} else {
    Write-Host '  gmp_secret <value in secret.txt; rerun start.ps1 -ShowSecret to print it>'
}
Write-Host ''
Write-Host "backend starting on 127.0.0.1:$BackendPort (ctrl+c to stop)"
& (Join-Path $root 'gmpd.exe')
