import base64
import hashlib
import json
import re
import socket
import struct
import threading
import time
import unittest

import allplay
import tvtest
from test_tvtest import Base


def frame(data, first=0x81):
    size = bytes([len(data)]) if len(data) < 126 else bytes([126]) + struct.pack(">H", len(data))
    return bytes([first]) + size + data


class SocketServer:
    """Accepts one WebSocket, sends `out`, and keeps what it gets."""

    def __init__(self, out=b"", status="101 Switching Protocols"):
        self.got, self.request = b"", b""
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.url = f"http://127.0.0.1:{self.sock.getsockname()[1]}/sub"

        def serve():
            c, _ = self.sock.accept()
            while b"\r\n\r\n" not in self.request:
                self.request += c.recv(4096)
            key = re.search(rb"Sec-WebSocket-Key: (\S+)", self.request)[1]
            accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()).decode()
            c.sendall(f"HTTP/1.1 {status}\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode() + out)
            c.settimeout(1)
            try:
                while part := c.recv(4096):
                    self.got += part
            except OSError:
                pass
            c.close()

        self.thread = threading.Thread(target=serve, daemon=True)
        self.thread.start()


class Sockets(unittest.TestCase):
    def test_reads_messages_whole_split_and_long(self):
        long = b"x" * 5000
        s = SocketServer(frame(b"one") + frame(b"tw", 0x01) + frame(b"ping", 0x89) + frame(b"o", 0x80) + frame(long))
        ws = allplay.WebSocket(s.url + "/socket", {"X": "y"})
        self.assertEqual([ws.receive(1) for _ in range(3)], ["one", "two", long.decode()])
        self.assertIsNone(ws.receive(0.05))
        ws.send("hello")
        ws.close()
        s.thread.join(3)
        self.assertIn(b"GET /sub/socket HTTP/1.1", s.request)
        self.assertIn(b"X: y", s.request)
        # Pong first, then the message, each masked.
        self.assertEqual(s.got[0:2], bytes([0x8A, 0x84]))
        mask, body = s.got[12:16], s.got[16:21]
        self.assertEqual(bytes(b ^ mask[i % 4] for i, b in enumerate(body)), b"hello")

    def test_a_closed_connection_is_an_error(self):
        ws = allplay.WebSocket(SocketServer(frame(b"", 0x88)).url, {})
        with self.assertRaises(ConnectionError):
            ws.receive(1)

    def test_a_refusal_is_an_error(self):
        with self.assertRaises(ConnectionError):
            allplay.WebSocket(SocketServer(status="401 Unauthorized").url, {})


class FakeJellyfin:
    """Answers what the player asks, and keeps the reports. `needs_converting` holds item IDs."""
    server = "https://jellyfin.example/sub"

    def __init__(self, plugin=True, needs_converting=(), subtitle=-1):
        self.calls, self.plugin, self.needs, self.subtitle = [], plugin, needs_converting, subtitle

    def call(self, method, path, body=None):
        self.calls.append((method, path, body))
        item = re.match(r"/Items/([^/?]+)/PlaybackInfo", path)
        if item:
            sub = body.get("SubtitleStreamIndex")
            convert = item[1] in self.needs or not body["EnableDirectPlay"] or (sub is not None and sub >= 0)
            return {"PlaySessionId": f"s{len(self.calls)}", "MediaSources": [{
                "Id": "src-" + item[1], "SupportsDirectPlay": not convert, "RunTimeTicks": 1000 * 10_000_000,
                "DefaultAudioStreamIndex": 1, "DefaultSubtitleStreamIndex": self.subtitle,
                "TranscodingUrl": "/videos/x/master.m3u8?ApiKey=SECRET" if convert else None}]}
        if path == "/AllPlay/Casts":
            if not self.plugin:
                raise allplay.HTTPError(404)
            return {"Path": "/AllPlay/Casts/abc/master.m3u8"}
        if path.startswith("/Items/"):
            return {"Name": "Film & Co", "Type": "Movie"}
        return None

    def reports(self, kind):
        return [b for _, p, b in self.calls if p == kind]


class Player(Base):
    def player(self, jf=None, **kind):
        tv = self.tv(lebo=False, **kind)
        self.said = []
        p = allplay.Player(jf or FakeJellyfin(), self.controller(tv, "DLNA"), self.said.append, wait=3)
        return tv, p

    def play(self, p, ids, **more):
        p.handle({"MessageType": "Play", "Data": {"ItemIds": ids, "PlayCommand": "PlayNow", **more}})

    def state(self, p, command, **more):
        p.handle({"MessageType": "Playstate", "Data": {"Command": command, **more}})

    def sent(self, tv):
        return [re.search("<CurrentURI>(.*?)</CurrentURI>", b)[1] for _, _, b in tv.requests if "SetAVTransportURI" in b]

    def test_plays_the_original_from_where_it_was_left(self):
        tv, p = self.player()
        self.play(p, ["a"], StartPositionTicks=300 * 10_000_000)
        self.assertEqual(self.sent(tv), ["https://jellyfin.example/sub/Videos/a/stream?static=true&amp;mediaSourceId=src-a"])
        self.assertAlmostEqual(tv.position(), 300, delta=3)
        begun = p.jf.reports("/Sessions/Playing")[0]
        self.assertEqual((begun["ItemId"], begun["PlayMethod"], begun["CanSeek"]), ("a", "DirectPlay", True))
        self.assertIn("Film &amp;amp; Co", next(b for _, _, b in tv.requests if "SetAVTransportURI" in b))

    def test_converts_through_the_plugin_without_the_key(self):
        tv, p = self.player(FakeJellyfin(needs_converting=["a"]))
        self.play(p, ["a"])
        self.assertEqual(self.sent(tv), ["https://jellyfin.example/sub/AllPlay/Casts/abc/master.m3u8"])
        self.assertEqual(p.jf.reports("/Sessions/Playing")[0]["PlayMethod"], "Transcode")
        self.state(p, "Stop")
        self.assertIn(("DELETE", "/AllPlay/Casts/abc", None), p.jf.calls)

    def test_says_when_the_plugin_is_missing(self):
        tv, p = self.player(FakeJellyfin(needs_converting=["a"], plugin=False))
        self.play(p, ["a"])
        self.assertEqual(self.sent(tv), [])
        self.assertIn("plugin", "\n".join(self.said))

    def test_uses_the_default_subtitles(self):
        tv, p = self.player(FakeJellyfin(subtitle=4))
        self.play(p, ["a"])
        self.assertIn("/AllPlay/Casts/", self.sent(tv)[0])
        self.assertEqual(p.jf.reports("/Sessions/Playing")[0]["SubtitleStreamIndex"], 4)

    def test_subtitles_can_be_switched_and_keep_the_place(self):
        tv, p = self.player()
        self.play(p, ["a"], StartPositionTicks=100 * 10_000_000)
        p.handle({"MessageType": "GeneralCommand", "Data": {"Name": "SetSubtitleStreamIndex", "Arguments": {"Index": "3"}}})
        self.assertIn("/AllPlay/Casts/", self.sent(tv)[-1])
        self.assertAlmostEqual(tv.position(), 100, delta=6)

    def test_an_original_the_tv_cannot_play_is_converted(self):
        tv, p = self.player(stuck=True)
        self.play(p, ["a"])
        self.assertEqual(["Videos/a" in self.sent(tv)[0], "/AllPlay/Casts/" in self.sent(tv)[1]], [True, True])
        self.assertIn("couldn't", "\n".join(self.said))

    def test_controls(self):
        tv, p = self.player()
        self.play(p, ["a"])
        self.state(p, "Pause")
        self.assertTrue(tv.paused)
        self.assertTrue(p.jf.reports("/Sessions/Playing/Progress")[-1]["IsPaused"])
        self.state(p, "PlayPause")
        self.assertFalse(tv.paused)
        self.state(p, "Seek", SeekPositionTicks=500 * 10_000_000)
        self.assertAlmostEqual(tv.position(), 500, delta=2)
        self.assertAlmostEqual(p.jf.reports("/Sessions/Playing/Progress")[-1]["PositionTicks"] / 1e7, 500, delta=2)
        self.state(p, "Rewind")
        self.assertLess(tv.position(), 495)
        self.state(p, "Stop")
        self.assertIsNone(tv.uri)
        self.assertGreater(p.jf.reports("/Sessions/Playing/Stopped")[-1]["PositionTicks"], 450 * 10_000_000)

    def test_the_next_episode_follows(self):
        tv, p = self.player()
        self.play(p, ["a", "b"], StartPositionTicks=990 * 10_000_000)
        p.tick(time.time() + 20)
        tv.uri = None  # The end.
        p.tick(time.time() + 40)
        self.assertEqual(p.jf.reports("/Sessions/Playing/Stopped")[0]["PositionTicks"], 1000 * 10_000_000)
        self.assertIn("/Videos/b/", self.sent(tv)[-1])

    def test_stopping_with_the_tvs_own_remote_ends_it(self):
        tv, p = self.player()
        self.play(p, ["a", "b"], StartPositionTicks=300 * 10_000_000)
        p.tick(time.time() + 20)
        tv.uri = None
        p.tick(time.time() + 40)
        self.assertEqual(len(self.sent(tv)), 1)
        self.assertAlmostEqual(p.jf.reports("/Sessions/Playing/Stopped")[0]["PositionTicks"] / 1e7, 300, delta=6)
        self.assertIsNone(p.now)

    def test_next_previous_and_queue(self):
        tv, p = self.player()
        self.play(p, ["a"])
        p.handle({"MessageType": "Play", "Data": {"ItemIds": ["c"], "PlayCommand": "PlayLast"}})
        p.handle({"MessageType": "Play", "Data": {"ItemIds": ["b"], "PlayCommand": "PlayNext"}})
        self.assertEqual(p.queue, ["a", "b", "c"])
        self.state(p, "NextTrack")
        self.state(p, "NextTrack")
        self.state(p, "PreviousTrack")
        self.assertEqual([re.search("/Videos/(.)/", u)[1] for u in self.sent(tv)], ["a", "b", "c", "b"])

    def test_a_tv_that_is_gone_for_a_while_is_not_given_up_on(self):
        tv, p = self.player()
        self.play(p, ["a"])
        address, p.tv.url = p.tv.url, "http://127.0.0.1:1/av"
        p.tick(time.time() + 20)
        self.assertIsNotNone(p.now)
        self.state(p, "Pause")  # Must not raise.
        p.tv.url = address
        p.tick(time.time() + 40)
        self.assertIsNotNone(p.now)
        p.tv.url = "http://127.0.0.1:1/av"
        p.tick(time.time() + 60)
        p.tick(time.time() + 200)
        self.assertIsNone(p.now)

    def arriving(self, p, *messages):
        """Makes these arrive while the next video is starting."""
        waiting = [list(messages)]
        p.poll = lambda: waiting.pop() if waiting else []

    def message(self, item, start=0):
        return {"MessageType": "Play", "Data": {"ItemIds": [item], "PlayCommand": "PlayNow", "StartPositionTicks": start * 10_000_000}}

    def subtitles(self, index):
        return {"MessageType": "GeneralCommand", "Data": {"Name": "SetSubtitleStreamIndex", "Arguments": {"Index": str(index)}}}

    def test_pressing_play_again_while_it_starts_changes_nothing(self):
        tv, p = self.player()
        self.arriving(p, self.message("a"), self.message("a"))
        p.take([self.message("a")])
        p.take([self.message("a")])  # Just as it began.
        self.assertEqual(len(self.sent(tv)), 1)
        self.assertEqual(p.now.item, "a")

    def test_another_video_chosen_while_one_starts_replaces_it(self):
        tv, p = self.player()
        self.arriving(p, self.message("b"), self.message("c"))
        p.take([self.message("a")])
        self.assertEqual([re.search("/Videos/(.)/", u)[1] for u in self.sent(tv)], ["a", "c"])
        self.assertEqual([r["ItemId"] for r in p.jf.reports("/Sessions/Playing")], ["c"])

    def test_stop_while_it_starts(self):
        tv, p = self.player()
        self.arriving(p, {"MessageType": "Playstate", "Data": {"Command": "Stop"}})
        p.take([self.message("a")])
        self.assertIsNone(p.now)
        self.assertIsNone(tv.uri)
        self.assertEqual(len(self.sent(tv)), 1)

    def test_only_the_last_choice_of_subtitles_counts(self):
        tv, p = self.player()
        p.take([self.message("a", 300)])
        p.take([self.subtitles(i) for i in (3, -1, 3, -1, 4)])
        self.assertEqual(len(self.sent(tv)), 2)
        self.assertEqual(p.now.subtitle, 4)
        self.assertAlmostEqual(tv.position(), 300, delta=8)

    def test_changing_subtitles_again_while_it_restarts_keeps_the_place(self):
        tv, p = self.player()
        p.take([self.message("a", 300)])
        self.arriving(p, self.subtitles(-1))
        p.take([self.subtitles(3)])
        self.assertEqual(p.now.subtitle, -1)
        self.assertEqual(len(self.sent(tv)), 3)
        self.assertAlmostEqual(tv.position(), 300, delta=10)

    def test_next_twice_while_it_starts(self):
        tv, p = self.player()
        self.play(p, ["a", "b", "c"])
        following = {"MessageType": "Playstate", "Data": {"Command": "NextTrack"}}
        self.arriving(p, following)
        p.take([following])
        self.assertEqual(p.now.item, "c")

    def test_pause_while_it_starts_happens_once_it_plays(self):
        tv, p = self.player()
        self.arriving(p, {"MessageType": "Playstate", "Data": {"Command": "Pause"}})
        p.take([self.message("a")])
        self.assertTrue(tv.paused)

    def test_junk_is_ignored(self):
        _, p = self.player()
        for m in [{}, {"MessageType": "Play"}, {"MessageType": "Play", "Data": {}}, {"MessageType": "Playstate", "Data": {"Command": "Stop"}},
                  {"MessageType": "GeneralCommand", "Data": {"Name": "SetSubtitleStreamIndex", "Arguments": {}}}]:
            p.handle(m)


class Server(unittest.TestCase):
    def test_address(self):
        for typed, meant in [("https://jellyfin.example/web/#/home", "https://jellyfin.example"), ("jellyfin.example", "https://jellyfin.example"),
                             (" http://192.0.2.1:8096/ ", "http://192.0.2.1:8096"), ("https://a.example/sub/web/", "https://a.example/sub"), ("x y", None), ("", None)]:
            self.assertEqual(allplay.parse_server(typed), meant, typed)


if __name__ == "__main__":
    unittest.main()
