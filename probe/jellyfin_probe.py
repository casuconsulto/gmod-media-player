#!/usr/bin/env python3
"""jellyfin device-profile probe — gmod media player slice 0, last question.

question: will jellyfin emit webm (vp9/vp8 + opus/vorbis) for a stock-cef
device profile, or only h264/aac hls that stock gmod cannot play?

usage:
  JELLYFIN_API_KEY=... python3 jellyfin_probe.py \
      --base http://flyusa-32.abyssinian-hops.ts.net:8096 \
      [--proxy http://host:3130] [--out results.json]

  or username/password: JELLYFIN_USERNAME / JELLYFIN_PASSWORD env.
  credential comes from env only (casu vault pull-to-env), never argv,
  never repo. results json is scrubbed of tokens/api keys before write.

probes three device profiles per movie/episode item:
  webm-only    direct play + transcode restricted to webm vp9/vp8/av1
  stock-cef    what stock gmod cef 86 actually reported (same codecs,
               browser-shaped profile, hls/mp4 containers excluded)
  h264         conventional browser profile, contrast baseline
"""

import argparse
import json
import os
import sys
import urllib.request
import urllib.error

AUTH_HEADER = (
    'MediaBrowser Client="gmp-probe", Device="gmod-stock-cef", '
    'DeviceId="gmp-probe-1", Version="0.1"'
)


def profile(name, direct_containers, direct_vcodecs, direct_acodecs,
            transcode_container, transcode_vcodec, transcode_acodec,
            protocol="http"):
    return {
        "Name": name,
        "MaxStreamingBitrate": 20000000,
        "MaxStaticBitrate": 20000000,
        "MusicStreamingTranscodingBitrate": 192000,
        "DirectPlayProfiles": [
            {
                "Container": ",".join(direct_containers),
                "Type": "Video",
                "VideoCodec": ",".join(direct_vcodecs),
                "AudioCodec": ",".join(direct_acodecs),
            },
            {"Container": "mp3,opus,ogg,flac", "Type": "Audio"},
        ],
        "TranscodingProfiles": [
            {
                "Container": transcode_container,
                "Type": "Video",
                "VideoCodec": transcode_vcodec,
                "AudioCodec": transcode_acodec,
                "Protocol": protocol,
                "MaxAudioChannels": "2",
                "MinSegments": 1,
                "BreakOnNonKeyFrames": True,
            }
        ],
        "ContainerProfiles": [],
        "CodecProfiles": [],
        "SubtitleProfiles": [
            {"Format": "vtt", "Method": "External"},
            {"Format": "srt", "Method": "External"},
        ],
    }


PROFILES = {
    "webm-only": profile(
        "gmp-webm-only",
        ["webm"], ["vp9", "vp8", "av1"], ["opus", "vorbis"],
        "webm", "vp9,vp8", "opus,vorbis",
    ),
    "stock-cef": profile(
        "gmp-stock-cef86",
        ["webm"], ["vp9", "vp8", "av1"], ["opus", "vorbis"],
        "webm", "vp9", "opus",
    ),
    "h264": profile(
        "gmp-h264-baseline",
        ["mp4,m4v,mkv"], ["h264"], ["aac,mp3"],
        "ts", "h264", "aac", protocol="hls",
    ),
}


class Client:
    def __init__(self, base, proxy=None):
        self.base = base.rstrip("/")
        self.token = None
        handlers = []
        if proxy:
            handlers.append(urllib.request.ProxyHandler(
                {"http": proxy, "https": proxy}))
        self.opener = urllib.request.build_opener(*handlers)

    def call(self, method, path, body=None):
        url = self.base + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        # jellyfin 12.4: api key rides in Authorization MediaBrowser Token;
        # X-Emby-Token / api_key query both 401 (measured 2026-12-26)
        if self.token:
            req.add_header("Authorization", AUTH_HEADER + f', Token="{self.token}"')
        else:
            req.add_header("Authorization", AUTH_HEADER)
        req.add_header("Content-Type", "application/json")
        try:
            with self.opener.open(req, timeout=30) as resp:
                raw = resp.read().decode("utf-8", "replace")
                return resp.status, json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            raw = e.read().decode("utf-8", "replace")
            try:
                return e.code, json.loads(raw)
            except ValueError:
                return e.code, {"raw": raw[:2000]}


def scrub(obj):
    """strip anything credential-shaped before results touch disk."""
    if isinstance(obj, dict):
        return {
            k: ("<scrubbed>" if any(s in k.lower() for s in
                 ("token", "apikey", "api_key", "password")) else scrub(v))
            for k, v in obj.items()
        }
    if isinstance(obj, list):
        return [scrub(v) for v in obj]
    if isinstance(obj, str) and "api_key=" in obj:
        return obj.split("api_key=")[0] + "api_key=<scrubbed>"
    return obj


def summarize(item_name, profile_name, info):
    lines = [f"  [{profile_name}] {item_name}"]
    if not isinstance(info, dict):
        lines.append(f"    playbackinfo: {info!r}")
        return lines
    for src in info.get("MediaSources") or []:
        lines.append(
            "    supports: directPlay={} directStream={} transcoding={}".format(
                src.get("SupportsDirectPlay"), src.get("SupportsDirectStream"),
                src.get("SupportsTranscoding")))
        lines.append(f"    container={src.get('Container')}")
        for stream in src.get("MediaStreams") or []:
            lines.append("    stream {} codec={} {}x{}".format(
                stream.get("Type"), stream.get("Codec"),
                stream.get("Width"), stream.get("Height")))
        url = src.get("TranscodingUrl")
        if url:
            shown = url.split("api_key=")[0] + (
                "api_key=<scrubbed>" if "api_key=" in url else "")
            lines.append(f"    transcodingUrl: {shown[:300]}")
            lines.append(f"    transcodingContainer={src.get('TranscodingContainer')}"
                         f" transcodingSubProtocol={src.get('TranscodingSubProtocol')}")
        if src.get("DirectStreamUrl"):
            lines.append("    directStreamUrl: present")
    if info.get("ErrorCode"):
        lines.append(f"    errorCode={info['ErrorCode']}")
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--proxy", default=os.environ.get("JELLYFIN_PROXY"))
    ap.add_argument("--out", default="jellyfin-probe-results.json")
    args = ap.parse_args()

    client = Client(args.base, args.proxy)
    results = {"base": args.base, "profiles": list(PROFILES)}

    status, public = client.call("GET", "/System/Info/Public")
    print(f"server: http {status} {public}")
    results["systemInfoPublic"] = public

    api_key = os.environ.get("JELLYFIN_API_KEY")
    username = os.environ.get("JELLYFIN_USERNAME")
    password = os.environ.get("JELLYFIN_PASSWORD")
    user_id = None
    if api_key:
        client.token = api_key
        status, users = client.call("GET", "/Users")
        print(f"users: http {status}, {len(users) if isinstance(users, list) else users}")
        if isinstance(users, list) and users:
            admin = next((u for u in users if u.get("Policy", {}).get("IsAdministrator")),
                         users[0])
            user_id = admin["Id"]
            results["user"] = {"name": admin.get("Name"), "id": user_id}
    elif username and password:
        status, auth = client.call("POST", "/Users/AuthenticateByName",
                                   {"Username": username, "Pw": password})
        print(f"authenticate: http {status}")
        if status != 200:
            print(json.dumps(scrub(auth), indent=2)[:2000])
            return 1
        client.token = auth["AccessToken"]
        user_id = auth["User"]["Id"]
        results["user"] = {"name": auth["User"].get("Name"), "id": user_id}
    else:
        print("no credential: set JELLYFIN_API_KEY or "
              "JELLYFIN_USERNAME+JELLYFIN_PASSWORD (vault pull-to-env)",
              file=sys.stderr)
        return 2

    status, views = client.call("GET", f"/Users/{user_id}/Views")
    print(f"views: http {status}")
    results["views"] = views

    status, items = client.call(
        "GET",
        f"/Users/{user_id}/Items?Recursive=true"
        "&IncludeItemTypes=Movie,Episode&Fields=MediaStreams,Path")
    print(f"items: http {status}")
    item_list = (items or {}).get("Items") or []
    results["items"] = items

    results["playbackInfo"] = {}
    for item in item_list:
        print(f"\n{item.get('Name')} ({item.get('Type')}) id={item['Id']}")
        for stream in item.get("MediaStreams") or []:
            print("  source stream {} codec={} {}x{}".format(
                stream.get("Type"), stream.get("Codec"),
                stream.get("Width"), stream.get("Height")))
        results["playbackInfo"][item["Id"]] = {}
        for pname, prof in PROFILES.items():
            status, info = client.call(
                "POST", f"/Items/{item['Id']}/PlaybackInfo",
                {"UserId": user_id, "DeviceProfile": prof,
                 "AutoOpenLiveStream": True})
            print(f"  playbackinfo[{pname}]: http {status}")
            for line in summarize(item.get("Name"), pname, info):
                print(line)
            results["playbackInfo"][item["Id"]][pname] = {
                "status": status, "response": info}

    with open(args.out, "w") as f:
        json.dump(scrub(results), f, indent=2)
    print(f"\nfull scrubbed results: {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
