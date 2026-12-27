#!/usr/bin/env bash
# build the windows host zip: gmpd.exe + player + start/deps scripts + readme.
# output: dist/gmp-backend-windows.zip (dist/ is gitignored).
set -euo pipefail
cd "$(dirname "$0")/.."
GO="${GO:-go}"
command -v "$GO" >/dev/null || GO="$HOME/workspace/tools/go/bin/go"

stage="dist/gmp-backend-windows"
rm -rf "$stage" dist/gmp-backend-windows.zip
mkdir -p "$stage/player"

(cd backend && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 "$GO" build -trimpath -ldflags='-s -w' -o "../$stage/gmpd.exe" .)
cp player/index.html "$stage/player/"
cp packaging/windows/start.ps1 packaging/windows/install-deps.ps1 "$stage/"
cp packaging/windows/HOST-INSTALL.md "$stage/README.md"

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
