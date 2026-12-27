# gmp backend host start (windows).
# - generates secret.txt on first run and prints the secret once, locally.
#   the secret never leaves this machine except into your gmod console.
# - exposes the backend over https via tailscale serve on port 8443
#   (443 root is left alone; other services may own it).
# - runs gmpd.exe in the foreground. ctrl+c stops it.
param([switch]$ShowSecret, [switch]$NoUpdate, [int]$HttpsPort = 8443, [int]$BackendPort = 8932)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

# self-update: check the github release manifest, install every zip
# file in place, preserving secret.txt / jellyfin.json / cache / tools.
# any failure keeps the current binary and startup continues. -NoUpdate skips the check.
# a staged start.ps1.new from a previous update is swapped in first and
# the script re-invokes itself once.
$newStart = Join-Path $root 'start.ps1.new'
if (Test-Path $newStart) {
    Move-Item $newStart (Join-Path $root 'start.ps1') -Force
    & (Join-Path $root 'start.ps1') @PSBoundParameters
    exit $LASTEXITCODE
}
if (-not $NoUpdate) {
    try {
        $versionFile = Join-Path $root 'version.txt'
        $localVersion = if (Test-Path $versionFile) { (Get-Content $versionFile -Raw).Trim() } else { 'unknown' }
        $manifestUrl = 'https://github.com/casuconsulto/gmod-media-player/releases/latest/download/update.json'
        $manifest = Invoke-RestMethod -Uri $manifestUrl -TimeoutSec 15
        # also reinstall when jellyfin.example.json is missing: copies
        # updated by the old fixed swap list never received new files.
        $missingExample = -not (Test-Path (Join-Path $root 'jellyfin.example.json'))
        if ($manifest.version -and ($manifest.version -ne $localVersion -or $missingExample)) {
            Write-Host "update available: $localVersion -> $($manifest.version), downloading..."
            $tmpZip = Join-Path $env:TEMP 'gmp-backend-windows.zip'
            Invoke-WebRequest -Uri $manifest.zip_url -OutFile $tmpZip -TimeoutSec 300
            $hash = (Get-FileHash $tmpZip -Algorithm SHA256).Hash.ToLower()
            if ($hash -ne $manifest.sha256.ToLower()) { throw "sha256 mismatch, keeping current version" }
            $stage = Join-Path $env:TEMP 'gmp-update-stage'
            if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
            Expand-Archive $tmpZip -DestinationPath $stage -Force
            $inner = Join-Path $stage 'gmp-backend-windows'
            $oldExe = Join-Path $root 'gmpd.exe.old'
            if (Test-Path $oldExe) { Remove-Item $oldExe -Force }
            if (Test-Path (Join-Path $root 'gmpd.exe')) { Move-Item (Join-Path $root 'gmpd.exe') $oldExe -Force }
            # install every file in the zip, including files added in
            # newer releases, except local state that must survive:
            # secret.txt, jellyfin.json, cache\, tools\. start.ps1 is
            # staged as start.ps1.new and swapped on next run.
            $preserve = @('secret.txt', 'jellyfin.json')
            Get-ChildItem $inner -Recurse -File | ForEach-Object {
                $rel = $_.FullName.Substring($inner.Length).TrimStart('\')
                if ($preserve -contains $rel) { return }
                if ($rel -like 'cache\*' -or $rel -like 'tools\*') { return }
                if ($rel -eq 'start.ps1') {
                    Copy-Item $_.FullName $newStart -Force
                    return
                }
                $dest = Join-Path $root $rel
                $destDir = Split-Path -Parent $dest
                if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
                Copy-Item $_.FullName $dest -Force
            }
            Write-Host "updated to $($manifest.version); start.ps1 refreshes on next run"
        } else {
            Write-Host "backend version $localVersion (current)"
        }
    } catch {
        Write-Host "update check failed ($($_.Exception.Message)); continuing with current version" -ForegroundColor Yellow
    }
}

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
if (Test-Path (Join-Path $root 'jellyfin.json')) {
    Write-Host 'jellyfin: jellyfin.json found, library shelves enabled'
} else {
    Write-Host 'jellyfin: copy jellyfin.example.json to jellyfin.json and paste your api key to enable library shelves'
}
Write-Host "backend starting on 127.0.0.1:$BackendPort (ctrl+c to stop)"
& (Join-Path $root 'gmpd.exe')
