# host install (windows)

the host runs the backend; joining players install nothing by hand —
gmod sends the addon lua to clients on join, media streams from this
backend to every client. the backend lives on the host's machine
because it holds the cache, the secret, and the egress (youtube
bot-checks hosted-box ips; a residential host ip is the point).

## steps

1. extract the zip anywhere, e.g. `Downloads\gmp-backend\`.
2. powershell in that folder:
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install-deps.ps1
   powershell -ExecutionPolicy Bypass -File .\start.ps1
   ```
   `install-deps.ps1` fetches yt-dlp + ffmpeg/ffprobe into `tools\`
   (no PATH changes). `start.ps1` generates `secret.txt` on first run
   and prints the secret once, sets up the https route, and runs the
   backend in the foreground.
3. https route: `start.ps1` runs
   `tailscale serve --bg --https=8443 http://127.0.0.1:8932`, giving
   `https://<machine>.<tailnet>.ts.net:8443` with a real certificate.
   port 8443 because 443 root may already belong to another service.
   this is required even when gmod runs on the same machine: gmod's
   `DHTML` hangs forever loading `http://127.0.0.1` (measured).
   tailscale must be installed and logged in; serve must be enabled
   for the tailnet (the command prints a link if it is not).
4. gmod, server console (singleplayer counts):
   ```
   gmp_reload
   gmp_backend <machine>.<tailnet>.ts.net:8443
   gmp_secret <secret printed by start.ps1>
   ```
   change map after `gmp_reload` so the new lua loads. bare host:port
   is enough — the addon adds `https://` (the source console eats
   `//` as a comment).
5. spawn menu → entities → gmp → gmp screen, and a gmp request
   computer. use the computer, type a search or paste a youtube url,
   pick a result. expected: queue notice in chat, buffering overlay
   with title/thumbnail on the screen, then playback; console lines
   `[gmp] ...` including the per-client cef probe (`stock cef` /
   `patched cef`). chat fast path: `!play <url>`, `!pause`,
   `!resume`, `!skip`.

## updates

automatic. `start.ps1` checks the github release manifest on every
start; when a newer backend exists it downloads the zip, verifies its
sha256, and swaps the binary + player page in place, preserving
`secret.txt`, `cache\`, and `tools\`. any failure keeps the current
version and startup continues. `start.ps1 -NoUpdate` skips the check.
the addon lua updates itself separately (dev-fetch from github on
`gmp_reload`). rollback: `gmpd.exe.old` holds the previous binary;
rename it back and run `start.ps1 -NoUpdate`.

## notes

- secret: generated locally into `secret.txt`, never sent anywhere.
  `start.ps1 -ShowSecret` prints it again. delete `secret.txt` to
  rotate (then update `gmp_secret`).
- cache lives in `cache\`, lru by bytes, 20gb ceiling default.
- stop: ctrl+c in the start window. the tailscale serve route
  persists (`--bg`); remove with `tailscale serve --https=8443 off`.
- clients not on the tailnet cannot reach this https route. public
  release needs a public https story (hosted relay / funnel / real
  domain + cert) — named, not solved here.
- no logged-in youtube session: age-gated/members-only videos fail
  with a typed error in the queue.

## jellyfin library (slice 2)

1. in jellyfin: dashboard -> api keys -> create a key for gmp.
2. copy `jellyfin.example.json` to `jellyfin.json` in this folder,
   set `url` (same machine: `http://127.0.0.1:8096`) and paste the
   key as `api_key`. the key stays on this machine; gmod clients
   never see it.
3. restart `start.ps1` — it prints whether jellyfin.json was found.
4. in gmod: entities -> gmp -> gmp library shelf (fills itself from
   your first library; use it to cycle libraries), or gmp library
   room for shelves + screen + computer together. use a case once
   to inspect it on the tv, again to insert/play, again while it
   plays to return it to the shelf (stops).
