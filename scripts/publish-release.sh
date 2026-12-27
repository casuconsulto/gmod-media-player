#!/usr/bin/env bash
# package the windows backend and publish it as a github release.
# installed copies self-update from releases/latest on start.ps1 run.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/package-windows.sh
version="$(cat dist/gmp-backend-windows/version.txt)"
gh release create "v$version" dist/gmp-backend-windows.zip dist/update.json \
  --repo casuconsulto/gmod-media-player \
  --title "gmp backend $version" \
  --notes "windows host backend $version. installed copies update themselves on start.ps1; first install: extract zip, install-deps.ps1, start.ps1."
echo "published v$version"
