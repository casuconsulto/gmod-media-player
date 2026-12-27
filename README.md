# gmod media player

a garry's mod addon that plays youtube on an in-world screen without
embedding youtube's player. a small go backend downloads the video,
remuxes it to webm (vp9/opus — the pair stock gmod's chromium can
actually decode; h.264/aac cannot play on a stock install), caches it,
and serves it over https with range requests and short-lived signed
urls. the addon loads one bare `<video>` page in a `DHTML` panel; the
gmod server owns the queue and the playback clock, so everyone watching
stays in sync and late joiners land at the live offset.

queueing happens in the room: walk up to the request computer, type
what you want to watch, pick a result. chat (`!play <url>`, `!skip`,
`!pause`, `!resume`) and console commands are the fast path.

the design spec lives with the project's other specs. slice 1 (youtube
rip-and-play) and slice 2 (jellyfin library shelves/cases/room kit)
are built; the dedicated library map (.bsp) is a later slice.

## pieces

- `backend/` — go service. `POST /resolve`, `POST /search`,
  `GET /jobs/{id}`, `GET /media/{id}?sig&exp`, `GET /health`,
  `POST /renditions/{id}/pin`, player page at `/player/`,
  jellyfin browse/poster/stream proxy under `/jellyfin/` (api key in
  local `jellyfin.json`, never sent to clients).
  yt-dlp + ffmpeg subprocesses, argv only. cache is lru by bytes;
  pinned (playing) renditions are never evicted.
- `addon/gmp_spike/` — the addon lua (screen entity, request computer,
  queue/clock). directory name is a dev-loop artifact; see below.
- `addon/gmp_dev/` — dev-fetch bootstrap: pulls the addon lua from
  github raw on load / `gmp_reload`. development only, never ship it.
- `backend/player/index.html` (embedded in gmpd) — the bare `<video>` page with the lua bridge.
- `server/serve.py` — static range server from the slice 0 spike.

## host install (windows)

the host runs the backend on their own machine — residential egress is
the point (youtube bot-checks hosted-box ips), and joining players
install nothing by hand. `scripts/package-windows.sh` builds
`dist/gmp-backend-windows.zip`: `gmpd.exe`, player page,
`install-deps.ps1` (fetches yt-dlp + ffmpeg/ffprobe into `tools\`),
`start.ps1` (generates the shared secret locally, exposes the backend
via `tailscale serve --bg --https=8443`, runs it). full steps in
`packaging/windows/HOST-INSTALL.md`, shipped as the zip's readme.

## run the backend (from source)

needs go, yt-dlp, ffmpeg/ffprobe.

```sh
cd backend
GMP_SECRET=<shared secret> \
GMP_CACHE_DIR=./cache \
GMP_PUBLIC_BASE=https://your-host.example \
GMP_PLAYER_DIR=../player \
go run .
```

config is env: `GMP_ADDR` (or `HOST`/`PORT`), `GMP_CACHE_MAX_BYTES`
(20gb), `GMP_MAX_DURATION_SECONDS` (3h), `GMP_MAX_FILE_BYTES` (2gb),
`GMP_MAX_JOBS` (2), `GMP_COOLDOWN_SECONDS` (10), `GMP_QUALITY` (720),
`GMP_SIGN_TTL_SECONDS` (6h), `GMP_YTDLP`, `GMP_FFMPEG`,
`GMP_IDLE_EXIT_SECONDS` (0 = never; socket-activated deployments set
600). media and player page must be https on a real host — gmod's
`DHTML` hangs forever loading `http://127.0.0.1` (measured, slice 0).

tests: `cd backend && go test ./...`

## use it in gmod

1. install the addon (copy `addon/gmp_spike/` into `garrysmod/addons/`,
   or use the dev bootstrap during development).
2. server console: `gmp_backend <backend host>` and
   `gmp_secret <shared secret>`.
3. spawn entities → gmp → gmp screen, and a gmp request computer.
4. use the computer, type a search or paste a youtube url, pick a
   result. or chat `!play <url>`.

convars: `gmp_admin_only` (queue/skip/seek permissions), client
`gmp_volume`, `gmp_mute_unfocused`. console: `gmp_play_url`,
`gmp_skip`, `gmp_pause`, `gmp_resume`, `gmp_seek <s>`, `gmp_clear`.

## notes

- stock cef is the target. patched cef (gmodpatchtool) works too; the
  probe result is logged per client (`stock cef` / `patched cef`).
- client `currentTime` lies after seek (measured); sync anchors on
  server state events, never on reported position.
- the backend is private infrastructure for one group's screens, not a
  public download service. no logged-in youtube session: age-gated and
  members-only videos fail with a typed error in the queue.

## updates

addon lua: dev-fetch bootstrap pulls from github raw on `gmp_reload`.
windows backend: `start.ps1` self-updates from github releases
(hash-verified swap, secret/cache/tools preserved). publish a release
with `scripts/publish-release.sh`.
