#!/usr/bin/env bash
# build the windows host zip: gmpd.exe + player + start/deps scripts + readme.
# output: dist/gmp-backend-windows.zip (dist/ is gitignored).
set -euo pipefail
cd "$(dirname "$0")/.."
GO="${GO:-go}"
command -v "$GO" >/dev/null || GO="$HOME/workspace/tools/go/bin/go"

version="${GMP_VERSION:-$(date +%Y.%m.%d)-$(git rev-parse --short HEAD)}"
stage="dist/gmp-backend-windows"
rm -rf "$stage" dist/gmp-backend-windows.zip
mkdir -p "$stage/player"

(cd backend && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 "$GO" build -trimpath -ldflags="-s -w -X main.version=$version" -o "../$stage/gmpd.exe" .)
cp backend/player/index.html "$stage/player/"
cp packaging/windows/start.ps1 packaging/windows/install-deps.ps1 "$stage/"
cp packaging/windows/HOST-INSTALL.md "$stage/README.md"
cp packaging/windows/jellyfin.example.json "$stage/"
printf '%s' "$version" > "$stage/version.txt"

python3 - <<'PYEOF'
import zipfile, pathlib
stage = pathlib.Path("dist/gmp-backend-windows")
with zipfile.ZipFile("dist/gmp-backend-windows.zip", "w", zipfile.ZIP_DEFLATED) as z:
    for p in sorted(stage.rglob("*")):
        if p.is_file():
            z.write(p, p.relative_to("dist"))
print("dist/gmp-backend-windows.zip")
PYEOF
ls -lh dist/gmp-backend-windows.zip

# update manifest for the github release (sha256 of the zip)
python3 - "$version" <<'PYEOF2'
import hashlib, json, pathlib, sys
version = sys.argv[1]
data = pathlib.Path("dist/gmp-backend-windows.zip").read_bytes()
manifest = {
    "version": version,
    "zip_url": f"https://github.com/casuconsulto/gmod-media-player/releases/download/v{version}/gmp-backend-windows.zip",
    "sha256": hashlib.sha256(data).hexdigest(),
}
pathlib.Path("dist/update.json").write_text(json.dumps(manifest, indent=2) + "\n")
print("dist/update.json", version, manifest["sha256"][:12])
PYEOF2
