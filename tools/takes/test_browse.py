import json
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock

import browse as B


def catalog(dir, library):
    take = dict(id="T001-001", tape="T001", event="T001-E01", file="T001/T001_s01.m2t", offset=564, start=0.0,
                streamStart=0.5, length=10.0, timecode=None, date="2005-08-13 12:00:00", dateEnd=None, interval=False)
    (dir / "catalog.json").write_text(json.dumps(dict(
        library=str(library), files=[dict(file=take["file"], tape="T001", format="hdv", length=20.0, streamStart=0.5)],
        takes=[take, {**take, "id": "T001-002", "offset": 9000, "start": 10.0}],
        events=[dict(id="T001-E01", tape="T001", takes=["T001-001", "T001-002"])])))
    (dir / "previews" / "T001").mkdir(parents=True)
    (dir / "previews" / "T001" / "T001_s01.mp4").write_bytes(bytes(range(256)) * 4)


class Notes(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())

    def test_save_log_and_backup(self):
        n = B.Notes(self.dir)
        n.update("events", "f@1", {"title": "Wedding"})
        self.assertFalse((self.dir / "notes-backups").exists())     # nothing to back up yet
        n.update("events", "f@1", {"text": "cake"})
        saved = json.loads((self.dir / "notes.json").read_text())["events"]["f@1"]
        self.assertEqual((saved["title"], saved["text"]), ("Wedding", "cake"))
        self.assertEqual(len((self.dir / "notes-log.jsonl").read_text().splitlines()), 2)
        self.assertEqual(len(list((self.dir / "notes-backups").iterdir())), 1)

    def test_clearing_every_field_removes_the_note(self):
        n = B.Notes(self.dir)
        n.update("takes", "f@1", {"star": True})
        self.assertIsNone(n.update("takes", "f@1", {"star": False}))
        self.assertEqual(B.Notes(self.dir).data["takes"], {})

    def test_rejects_unknown_fields_and_kinds(self):
        n = B.Notes(self.dir)
        for kind, fields in (("takes", {"title": "x"}), ("people", {"text": "x"}), ("takes", "x")):
            with self.assertRaises(ValueError):
                n.update(kind, "f@1", fields)


class Server(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir, cls.lib = Path(tempfile.mkdtemp()), Path(tempfile.mkdtemp())
        (cls.lib / "T001").mkdir()
        (cls.lib / "T001" / "T001_s01.m2t").write_bytes(b"")
        catalog(cls.dir, cls.lib)
        cls.app = B.App(cls.dir, None)
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), B.handler(cls.app))
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.srv.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def get(self, path, **headers):
        return urllib.request.urlopen(urllib.request.Request(self.url + path, headers=headers))

    def status(self, path):
        try:
            return self.get(path).status
        except urllib.error.HTTPError as e:
            return e.code

    def test_ranges(self):
        r = self.get("/c/previews/T001/T001_s01.mp4", Range="bytes=10-19")
        self.assertEqual((r.status, r.read()), (206, bytes(range(10, 20))))
        self.assertEqual(self.get("/c/previews/T001/T001_s01.mp4", Range="bytes=-4").read(), bytes(range(252, 256)))

    def test_only_previews_and_thumbs_are_served(self):
        for p in ("/c/catalog.json", "/c/previews/../catalog.json", "/c/previews/%2e%2e/catalog.json",
                  "/c/../../etc/passwd", "/../takes.py"):
            self.assertEqual(self.status(p), 404, p)
        self.assertEqual(self.status("/"), 200)

    def test_open_in_iina_plays_from_the_take(self):
        with mock.patch.object(B.subprocess, "run") as run:
            self.app.open_in_iina("T001-002")
        playlist = Path(run.call_args.args[0][-1]).read_text()
        self.assertNotIn("T001-001 ", playlist)
        self.assertIn(f"edl://{self.lib}/T001/T001_s01.m2t,10.150,10.350", playlist)


if __name__ == "__main__":
    unittest.main()
