# gmod media player — slice 0 proof spike

spec: `~/workspace/specs/gmod-media-player.md` (ratified 2026-12-26,
slice 0 authorized; slice 1 not yet).

this directory is the spike, not the addon. it answers, on a real gmod
install:

1. does stock cef play webm vp9/opus (and vp8/vorbis) in a `DHTML` panel,
   and does h.264/aac fail as predicted?
2. does seeking work over https range requests, and how accurate is it?
3. how far does `currentTime` drift from the server clock over minutes?
4. what does a 720p screen texture cost in fps?
5. (separate) will jellyfin emit a stock-cef-safe stream? needs a real
   jellyfin server; not answered by this spike code.

## pieces

- `addon/gmp_spike/` — throwaway addon: `gmp_screen` entity, concommands
  `gmp_probe`, `gmp_play vp9|vp8|h264`, `gmp_pause`, `gmp_resume`,
  `gmp_seek <seconds>`, `gmp_report`, `gmp_drift <seconds>`. every
  measurement prints `[gmp-spike] …` to console.
- `player/index.html` — the bare `<video>` player page with the lua bridge.
- `media/test-{vp9,vp8}.webm`, `media/test-h264.mp4` — 180s 720p testsrc2
  renditions (generated, not committed).
- `server/serve.py` — static server with range support for local testing.

## run it

1. serve this directory over https (or `python3 server/serve.py` locally
   and point at `http://127.0.0.1:8931` for a first pass).
2. copy `addon/gmp_spike/` into `garrysmod/addons/`.
3. in gmod console: `gmp_spike_base <base-url>` (no trailing slash).
4. spawn entities → gmp spike → gmp spike screen.
5. `gmp_probe`, then `gmp_play vp9`, watch it, `gmp_seek 120`,
   `gmp_report`, `gmp_drift 60`. repeat with `vp8` and `h264`.
6. paste the `[gmp-spike]` console lines back; they are the result.
