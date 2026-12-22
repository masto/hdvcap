#!/usr/bin/env python3
"""Browse a catalog in a web browser: watch the previews, take notes, search.

    python3 tools/takes/browse.py /path/to/catalog        then open http://127.0.0.1:8765/

Needs only the catalog folder. If the originals are reachable (the library path in
catalog.json, or --library), takes can also be opened in IINA at full quality.

Notes are saved to notes.json in the catalog, every change is appended to notes-log.jsonl,
and the first save of each day copies notes.json into notes-backups/ first.
"""
import argparse
import json
import mimetypes
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from datetime import date, datetime
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlparse

sys.path.insert(0, str(Path(__file__).parent))
import takes as T  # noqa: E402

STATIC = Path(__file__).parent / "browse"
SERVED = ("previews/", "thumbs/")
KINDS = {"takes": ("text", "star"), "events": ("title", "text", "done"), "tapes": ("text",)}


class Notes:
    def __init__(self, catalog):
        self.path, self.log = catalog / "notes.json", catalog / "notes-log.jsonl"
        self.backups = catalog / "notes-backups"
        self.lock = threading.Lock()
        self.data = json.loads(self.path.read_text()) if self.path.exists() else {"version": 1}
        for k in KINDS:
            self.data.setdefault(k, {})

    def update(self, kind, key, fields):
        if kind not in KINDS or not isinstance(key, str) or not key or not isinstance(fields, dict):
            raise ValueError("bad note")
        bad = set(fields) - set(KINDS[kind])
        if bad:
            raise ValueError(f"unknown fields {sorted(bad)}")
        with self.lock:
            backup = self.backups / f"notes-{date.today()}.json"
            if self.path.exists() and not backup.exists():
                self.backups.mkdir(exist_ok=True)
                shutil.copy2(self.path, backup)
            now = datetime.now().isoformat(timespec="seconds")
            rec = {**self.data[kind].get(key, {}), **fields, "updated": now}
            rec = {k: v for k, v in rec.items() if v not in ("", None, False)}
            if set(rec) == {"updated"}:
                self.data[kind].pop(key, None)
            else:
                self.data[kind][key] = rec
            with open(self.log, "a") as f:
                f.write(json.dumps({"time": now, "kind": kind, "key": key, "fields": fields}, ensure_ascii=False) + "\n")
            T.write(self.path, json.dumps(self.data, indent=1, ensure_ascii=False) + "\n")
            return self.data[kind].get(key)


class App:
    def __init__(self, catalog, library):
        self.catalog = catalog.resolve()
        self.cat = json.loads((catalog / "catalog.json").read_text())
        self.library = library or Path(self.cat["library"])
        tapes = catalog / "tapes.json"
        self.tapes = json.loads(tapes.read_text())["tapes"] if tapes.exists() else {}
        self.notes = Notes(catalog)

    def previews(self):
        out = {}
        for f in self.cat["files"]:
            meta = (self.catalog / "previews" / f["file"]).with_suffix(".json")
            if meta.exists():
                out[f["file"]] = json.loads(meta.read_text())
        return out

    def originals(self):
        return all((self.library / f["file"]).exists() for f in self.cat["files"][:1])

    def state(self):
        return dict(takes=self.cat["takes"], events=self.cat["events"], files=self.cat["files"],
                    previews=self.previews(), tapes=self.tapes, notes=self.notes.data,
                    originals=self.originals())

    def open_in_iina(self, take_id):
        """Open the tape in IINA at full quality, starting at the given take."""
        if not self.originals():
            raise FileNotFoundError(f"the originals aren't reachable at {self.library}")
        takes = self.cat["takes"]
        i = next(n for n, t in enumerate(takes) if t["id"] == take_id)
        rest = [t for t in takes[i:] if t["tape"] == takes[i]["tape"]]
        entries = [dict(id=t["id"], event=t["event"], file=t["file"], start=t["start"], end=t["start"] + t["length"],
                        zero=t["streamStart"], interval=t["interval"], date=T.parse_date(t["date"])) for t in rest]
        fd, path = tempfile.mkstemp(prefix=f"{take_id}-", suffix=".m3u8")
        with os.fdopen(fd, "w") as f:
            f.write(T.playlist(entries, self.library))
        subprocess.run(["open", "-a", "IINA", path], check=True)


def handler(app):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send_json(self, obj, status=200):
            body = json.dumps(obj, ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def send_file(self, path, cache=False):
            size = path.stat().st_size
            start, end = 0, size - 1
            rng = self.headers.get("Range", "")
            if rng.startswith("bytes="):
                a, _, b = rng[6:].split(",")[0].partition("-")
                if a:
                    start, end = int(a), min(int(b), size - 1) if b else size - 1
                else:
                    start = max(0, size - int(b))
                if start > end:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.end_headers()
                    return
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            else:
                self.send_response(200)
            self.send_header("Content-Type", mimetypes.guess_type(path.name)[0] or "application/octet-stream")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Cache-Control", "max-age=86400" if cache else "no-cache")
            self.end_headers()
            with open(path, "rb") as f:
                f.seek(start)
                left = end - start + 1
                try:
                    while left > 0 and (chunk := f.read(min(1 << 20, left))):
                        self.wfile.write(chunk)
                        left -= len(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def do_GET(self):
            path = unquote(urlparse(self.path).path)
            if path == "/api/state":
                return self.send_json(app.state())
            if path.startswith("/c/"):
                rel = path[3:]
                target = (app.catalog / rel).resolve()
                inside = app.catalog in target.parents and str(target.relative_to(app.catalog)).startswith(SERVED)
                if inside and target.is_file():
                    return self.send_file(target, cache=True)
                return self.send_error(404)
            name = "index.html" if path == "/" else path.lstrip("/")
            target = (STATIC / name).resolve()
            if target.parent == STATIC.resolve() and target.is_file():
                return self.send_file(target)
            self.send_error(404)

        def do_POST(self):
            path = urlparse(self.path).path
            try:
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
                if path == "/api/note":
                    return self.send_json({"note": app.notes.update(body.get("kind"), body.get("key"), body.get("fields"))})
                if path == "/api/open":
                    app.open_in_iina(body["take"])
                    return self.send_json({"ok": True})
            except (ValueError, KeyError, StopIteration, FileNotFoundError, subprocess.CalledProcessError) as e:
                return self.send_json({"error": str(e)}, 400)
            self.send_error(404)

    return H


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("catalog", type=Path)
    ap.add_argument("--library", type=Path, help="where the originals are, if not where catalog.json says")
    ap.add_argument("--port", type=int, default=8765)
    a = ap.parse_args()
    app = App(a.catalog.resolve(), a.library)
    server = ThreadingHTTPServer(("127.0.0.1", a.port), handler(app))
    print(f"http://127.0.0.1:{a.port}/  (originals {'found' if app.originals() else 'not found'})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
