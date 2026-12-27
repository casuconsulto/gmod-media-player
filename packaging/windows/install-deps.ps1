# fetch yt-dlp + ffmpeg/ffprobe into .\tools (no PATH changes, no winget).
# backend shells out to exactly these three binaries.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$tools = Join-Path $root 'tools'
New-Item -ItemType Directory -Force -Path $tools | Out-Null
$ProgressPreference = 'SilentlyContinue'

if (-not (Test-Path "$tools\yt-dlp.exe")) {
    Write-Host 'downloading yt-dlp...'
    Invoke-WebRequest 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' -OutFile "$tools\yt-dlp.exe"
}
if (-not (Test-Path "$tools\ffmpeg.exe") -or -not (Test-Path "$tools\ffprobe.exe")) {
    Write-Host 'downloading ffmpeg essentials (gyan.dev, ~110mb)...'
    $zip = Join-Path $env:TEMP 'ffmpeg-release-essentials.zip'
    $extract = Join-Path $env:TEMP 'ffmpeg-release-essentials'
    Invoke-WebRequest 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' -OutFile $zip
    if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $extract
    $bin = Get-ChildItem $extract -Directory | Select-Object -First 1 |
        ForEach-Object { Join-Path $_.FullName 'bin' }
    Copy-Item "$bin\ffmpeg.exe" "$tools\ffmpeg.exe" -Force
    Copy-Item "$bin\ffprobe.exe" "$tools\ffprobe.exe" -Force
    Remove-Item $zip -Force
    Remove-Item $extract -Recurse -Force
}

& "$tools\yt-dlp.exe" --version
& "$tools\ffmpeg.exe" -version | Select-Object -First 1
& "$tools\ffprobe.exe" -version | Select-Object -First 1
Write-Host 'deps ready in .\tools - now run .\start.ps1'
