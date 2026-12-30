import re
import time
import unittest

import play
import tvtest
from test_tvtest import PAGE, Base, FakeTV

ITEM = tvtest.parse_page(PAGE)


class Commands(unittest.TestCase):
    def test_reads_what_is_typed(self):
        for typed, meant in [("p", ("pause", None)), ("", ("status", None)), ("s", ("stop", None)), ("q", ("quit", None)),
                             ("+30", ("by", 30)), ("-10", ("by", -10)), ("1:02:03", ("to", 3723)), ("12:30", ("to", 750)),
                             (" 12：30 ", ("to", 750)), ("what", None), ("12", None), ("1:75", None)]:
            self.assertEqual(play.parse(typed), meant, typed)

    def test_shows_times(self):
        self.assertEqual([play.clock(s) for s in (5, 750, 3723.9)], ["0:05", "12:30", "1:02:03"])


class Remote(Base):
    def remote(self, **kind):
        tv = self.tv(lebo=False, **kind)
        return tv, play.Remote(self.controller(tv, "DLNA"), ITEM)

    def sent(self, tv):
        return [re.search("<CurrentURI>(.*?)</CurrentURI>", b).group(1) for _, _, b in tv.requests if "SetAVTransportURI" in b]

    def test_plays_the_original_and_controls_it(self):
        tv, r = self.remote()
        self.assertTrue(r.start(lambda q: self.fail("no need to ask"), wait=4))
        self.assertTrue(self.sent(tv)[0].endswith("stream?static=true"))
        r.do(("to", 750))
        self.assertAlmostEqual(tv.position(), 750, delta=2)
        r.do(("by", -100))
        self.assertAlmostEqual(tv.position(), 650, delta=3)
        r.do(("by", -5000))
        self.assertLess(tv.position(), 3)
        r.do(("pause", None))
        self.assertTrue(tv.paused)
        r.do(("pause", None))
        self.assertFalse(tv.paused)
        r.do(("stop", None))
        self.assertIsNone(tv.uri)

    def test_falls_back_to_the_converted_video(self):
        tv, r = self.remote(stuck=True)
        answers = iter([False, True])
        self.assertTrue(r.start(lambda q: next(answers), wait=1))
        self.assertIn("/stream.ts?", self.sent(tv)[-1])

    def test_a_converted_video_jumps_by_starting_again_there(self):
        tv, r = self.remote(stuck=True)
        answers = iter([False, True])
        r.start(lambda q: next(answers), wait=1)
        r.do(("to", 60))
        self.assertIn("startTimeTicks=600000000", self.sent(tv)[-1])
        self.assertIn("exact time", r.do(("by", 30)))

    def test_gives_up_when_neither_plays(self):
        _, r = self.remote(stuck=True)
        self.assertFalse(r.start(lambda q: False, wait=1))

    def test_a_tv_that_went_away_is_reported_not_fatal(self):
        tv, r = self.remote()
        r.start(lambda q: True, wait=4)
        tv.close()
        r.tv.url = "http://127.0.0.1:1/av"
        self.assertIn("didn't work", r.do(("pause", None)))


if __name__ == "__main__":
    unittest.main()
