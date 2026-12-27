#!/usr/bin/env python3
"""gmp spike test server: static files with Range support + request log.

Serves the repo root so /player/index.html and /media/test-*.webm resolve
the way the addon expects. Range matters: <video> seeking issues range
requests, and slice 0 is partly about whether that works end to end.
Spike only; the slice 1 backend is go with signed urls.
"""
import argparse
import mimetypes
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
mimetypes.add_type("video/webm", ".webm")
mimetypes.add_type("video/mp4", ".mp4")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print("[gmp-serve] %s %s" % (self.command, self.path), flush=True)

    def do_POST(self):
        # telemetry sink: append posted log lines to spike.log beside server/
        if self.path != "/log":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        from urllib.parse import parse_qs
        fields = parse_qs(body)
        line = (fields.get("line") or [""])[0]
        realm = (fields.get("realm") or ["?"])[0]
        log_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "spike.log")
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(f"{realm} {line}\n")
        self.send_response(204)
        self.end_headers()

    def do_HEAD(self):
        self._serve(head_only=True)

    def do_GET(self):
        self._serve(head_only=False)

    def _serve(self, head_only):
        path = os.path.normpath(os.path.join(ROOT, self.path.split("?")[0].lstrip("/")))
        if not path.startswith(ROOT) or not os.path.isfile(path):
            self.send_error(404)
            return
        size = os.path.getsize(path)
        ctype = mimetypes.guess_type(path)[0] or "application/octet-stream"
        start, end, status = 0, size - 1, 200
        rng = self.headers.get("Range")
        if rng:
            m = re.match(r"bytes=(\d*)-(\d*)", rng)
            if m:
                if m.group(1):
                    start = int(m.group(1))
                if m.group(2):
                    end = min(int(m.group(2)), size - 1)
                if start > end:
                    self.send_error(416)
                    return
                status = 206
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if status == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        if head_only:
            return
        with open(path, "rb") as f:
            f.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8931)
    ap.add_argument("--bind", default="127.0.0.1")
    args = ap.parse_args()
    print("[gmp-serve] root=%s http://%s:%d" % (ROOT, args.bind, args.port), flush=True)
    ThreadingHTTPServer((args.bind, args.port), Handler).serve_forever()
