import unittest
from datetime import datetime, timedelta
from pathlib import Path
import takes as T

BASE = datetime(2005, 8, 13, 12, 0, 0)
at = lambda s: (BASE + timedelta(seconds=s)).strftime("%Y-%m-%d %H:%M:%S") if s is not None else None


class Clock:                      # one byte per millisecond
    end = 100.0
    def at(self, o): return o / 1000


def seg(runs, scenes=()):
    """runs: (offset, clock at start, clock at end); scenes: (offset, before, after)"""
    return dict(runs=[dict(startOffset=o, startRecDate=at(a), endRecDate=at(b)) for o, a, b in runs],
                scenes=[dict(offset=o, recDateBefore=at(a), recDate=at(b)) for o, a, b in scenes])


def spans(s): return [(t["start"], t["end"]) for t in T.takes_of(s, Clock())]


class Takes(unittest.TestCase):
    def test_clock_jump_is_a_take(self):
        self.assertEqual(spans(seg([(0, 0, 500)], [(40000, 40, 440)])), [(0, 40), (40, 100)])

    def test_timecode_break_with_running_clock_is_not(self):
        self.assertEqual(spans(seg([(0, 0, 40), (40000, 41, 100)])), [(0, 100)])

    def test_timecode_break_with_clock_jump_is(self):
        self.assertEqual(len(spans(seg([(0, 0, 40), (40000, 500, 560)]))), 2)

    def test_misread_date(self):
        s = seg([(0, 0, 100)], [(40000, 40, -8000), (40033, -8000, 40)])
        self.assertEqual(spans(s), [(0, 100)])

    def test_short_real_take_is_kept(self):
        s = seg([(0, 0, 900)], [(40000, 40, 400), (40400, 400, 800)])
        self.assertEqual(len(spans(s)), 3)

    def test_time_lapse_is_one_take(self):
        cuts = [(40000 + 500 * i, 40 + 30 * i, 70 + 30 * i) for i in range(10)]
        s = seg([(0, 0, 9000)], cuts + [(45000, 340, 8000)])
        got = T.takes_of(s, Clock())
        self.assertEqual([(t["start"], t["end"], t["interval"]) for t in got],
                         [(0, 40, False), (40, 45, True), (45, 100, False)])

    def test_nothing_is_lost_or_overlaps(self):
        s = seg([(700, None, None), (5000, 10, 40), (40000, 41, 90)], [(20000, 25, 9)])
        got = spans(s)
        self.assertEqual((got[0][0], got[-1][1]), (0, 100))
        self.assertTrue(all(a[1] == b[0] for a, b in zip(got, got[1:])))

    def test_frame_reordering_is_not_a_backward_step(self):
        s = seg([(0, 0, 900)], [(40000, 40, 400), (40400, 400, 800)])
        class C(Clock):
            def at(self, o): return 39.933 if o == 40400 else o / 1000
        self.assertEqual(sum(t["end"] - t["start"] for t in T.takes_of(s, C())), 100)
        class Bad(Clock):
            def at(self, o): return 20 if o == 40400 else o / 1000
        with self.assertRaises(ValueError): T.takes_of(s, Bad())


class Events(unittest.TestCase):
    def events(self, *starts):
        ts = [dict(date=T.parse_date(at(s)), date_end=T.parse_date(at(s))) for s in starts]
        T.assign_events(ts)
        return [t["event"] for t in ts]

    def test_gap(self): self.assertEqual(self.events(0, 3600, 7201), [1, 1, 2])
    def test_older_footage_showing_through(self): self.assertEqual(self.events(90000, 0, 90060), [1, 2, 1])
    def test_undated(self): self.assertEqual(self.events(None, 0, None, 9000), [1, 2, 2, 3])


class Playlist(unittest.TestCase):
    def test_no_percent_quoting(self):
        self.assertEqual(T.edl_url(Path("/V/a b.dv"), 1, 2), "edl:///V/a b.dv,1.000,2.000")

    def test_entries_use_the_streams_own_timestamps(self):
        t = dict(id="T099-001", event="T099-E01", date=None, interval=False, file="x.m2t", start=5.0, end=7.0, zero=842.5)
        self.assertIn("edl:///V/x.m2t,847.150,2.350", T.playlist([t], Path("/V")))
        self.assertIn("edl:///V/x.m2t,842.500,7.000", T.playlist([{**t, "start": 0.0}], Path("/V")))
        self.assertIn("edl:///V/x.dv,5.000,2.000", T.playlist([{**t, "file": "x.dv", "zero": 0.0}], Path("/V")))

    def test_unsafe_path(self):
        for bad in ("/a,b", "/a;b", "/a%b"):
            with self.assertRaises(ValueError): T.edl_url(Path(bad), 0, 1)


if __name__ == "__main__":
    unittest.main()
