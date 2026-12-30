"""Runs the script against a fake TV on this machine. python3 -m unittest discover tools"""
import plistlib
import re
import socket
import struct
import threading
import time
import unittest
import unittest.mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import tvtest

PAGE = "https://jellyfin.example/web/#/details?id=0123456789abcdef0123456789abcdef&serverId=1"
DESCRIPTION = """<?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<friendlyName>Fake</friendlyName><serviceList><service>
<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/av</controlURL>
</service></serviceList></device></root>"""


class FakeTV:
    """Plays when told to. `dlna`, `lebo` say what it speaks; `stuck` means it accepts links but never plays them."""

    def __init__(self, dlna=True, lebo=True, stuck=False):
        self.uri = self.since = None
        self.plays = 0
        self.offset, self.paused, self.stuck, self.requests = 0.0, False, stuck, []
        tv = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def answer(self, status, body=b""):
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if dlna and self.path == "/description.xml":
                    self.answer(200, DESCRIPTION.encode())
                elif lebo and self.path == "/server-info":
                    self.answer(200, plistlib.dumps({"model": "Fake"}))
                elif lebo and self.path == "/playback-info":
                    info = {} if tv.uri is None or tv.stuck else {"rate": 0.0 if tv.paused else 1.0, "position": tv.position(), "duration": 1800.0}
                    self.answer(200, plistlib.dumps(info))
                else:
                    self.answer(404)

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
                tv.requests.append((self.path, dict(self.headers), body))
                if dlna and self.path == "/av":
                    return self.soap(body)
                if not lebo:
                    return self.answer(404)
                if self.path == "/play":
                    tv.start(re.search("Content-Location: (.*)", body).group(1))
                    mine = tv.plays
                    self.answer(200)
                    # Like the real ones, stop when this connection closes.
                    if self.rfile.read(1) == b"" and tv.plays == mine:
                        tv.uri = None
                    self.close_connection = True
                    return
                if self.path.startswith("/rate"):
                    tv.pause(self.path.endswith("=0"))
                if self.path.startswith("/scrub"):
                    tv.seek(float(self.path.split("=")[1]))
                self.answer(200)

            def soap(self, body):
                action = re.search(r"<u:(\w+)", body).group(1)
                out = ""
                if action == "SetAVTransportURI":
                    tv.next = re.search("<CurrentURI>(.*?)</CurrentURI>", body).group(1)
                elif action == "Play":
                    tv.pause(False) if tv.paused else tv.start(tv.next)
                elif action == "Pause":
                    tv.pause(True)
                elif action == "Stop":
                    tv.uri = None
                elif action == "Seek":
                    h, m, s = re.search("<Target>(.*?)</Target>", body).group(1).split(":")
                    tv.seek(int(h) * 3600 + int(m) * 60 + int(s))
                elif action == "GetTransportInfo":
                    state = "STOPPED" if tv.uri is None else "TRANSITIONING" if tv.stuck else "PAUSED_PLAYBACK" if tv.paused else "PLAYING"
                    out = f"<CurrentTransportState>{state}</CurrentTransportState>"
                elif action == "GetPositionInfo":
                    p = tv.position()
                    out = f"<RelTime>0:{int(p // 60):02}:{p % 60:06.3f}</RelTime><TrackDuration>NOT_IMPLEMENTED</TrackDuration>"
                self.answer(200, f'<s:Envelope xmlns:s="x"><s:Body><u:{action}Response xmlns:u="y">{out}</u:{action}Response></s:Body></s:Envelope>'.encode())

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_port
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def start(self, uri):
        self.uri, self.offset, self.since, self.paused = uri, 0.0, time.time(), False
        self.plays += 1

    def position(self):
        if self.uri is None or self.stuck:
            return 0.0
        return self.offset + (0 if self.paused else time.time() - self.since)

    def pause(self, on):
        self.offset, self.since, self.paused = self.position(), time.time(), on

    def seek(self, to):
        self.offset, self.since = to, time.time()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class Base(unittest.TestCase):
    def setUp(self):
        # Nothing here may leave this machine.
        patch = unittest.mock.patch.object(tvtest, "link_problem", lambda url: None)
        patch.start()
        self.addCleanup(patch.stop)

    def tv(self, **kind):
        tv = FakeTV(**kind)
        self.addCleanup(tv.close)
        return tv

    def controller(self, tv, proto):
        found, _ = tvtest.find("127.0.0.1", tv.port, ssdp_port=1, mdns_port=1)
        return next(c for c in found if c.proto == proto)


class Parsing(Base):
    def test_tv_address(self):
        self.assertEqual(tvtest.parse_tv(" 192.0.2.7 "), ("192.0.2.7", None))
        self.assertEqual(tvtest.parse_tv("http://192.0.2.7：52266/"), ("192.0.2.7", 52266))
        for bad in ["", "tv", "192.0.2.7:0", "192.0.2.7:x", "a b.c"]:
            self.assertIsNone(tvtest.parse_tv(bad), bad)

    def test_video_page(self):
        self.assertEqual(tvtest.parse_page(PAGE), ("https://jellyfin.example", "0123456789abcdef0123456789abcdef"))
        self.assertEqual(tvtest.parse_page(PAGE.replace("example/web", "example/sub/web"))[0], "https://jellyfin.example/sub")
        self.assertIsNone(tvtest.parse_page("https://jellyfin.example/web/#/home"))

    def test_report_hides_the_server(self):
        text = tvtest.report(["x"], [("LeBo", [("a", "passed", "HTTPS://JELLYFIN.example/Videos/0123456789ABCDEF0123456789abcdef")])], tvtest.parse_page(PAGE))
        self.assertNotIn("jellyfin.example", text.lower())
        self.assertNotIn("0123456789abcdef", text.lower())
        self.assertIn("[passed] a", text)


class Finding(Base):
    def test_finds_both_kinds_dlna_first(self):
        found, log = tvtest.find("127.0.0.1", self.tv().port, ssdp_port=1, mdns_port=1)
        self.assertEqual([c.proto for c in found], ["DLNA", "LeBo"])

    def test_a_plain_web_server_is_not_dlna(self):
        found, _ = tvtest.find("127.0.0.1", self.tv(dlna=False, lebo=False).port, ssdp_port=1, mdns_port=1)
        self.assertNotIn("DLNA", [c.proto for c in found])

    def test_follows_the_ssdp_answer(self):
        tv = self.tv(lebo=False)
        udp = self.udp(lambda q: f"HTTP/1.1 200 OK\r\nLocation: http://127.0.0.1:{tv.port}/description.xml\r\n\r\n".encode())
        found, _ = tvtest.find("127.0.0.1", None, ssdp_port=udp, mdns_port=1)
        self.assertEqual([c.proto for c in found], ["DLNA"])

    def test_follows_the_port_announced_over_mdns(self):
        tv = self.tv(dlna=False)

        def name(n):
            return b"".join(bytes([len(p)]) + p.encode() for p in n.split(".")) + b"\0"

        def reply(q):
            service = name("_leboremote._tcp.local")
            srv = struct.pack(">HHH", 0, 0, tv.port) + name("tv.local")
            # The second name points back at the first one, as real answers do.
            return (q[:2] + struct.pack(">HHHHH", 0x8400, 0, 2, 0, 0)
                    + service + struct.pack(">HHIH", 12, 1, 60, 5) + b"\x02TV\xc0\x0c"
                    + b"\x02TV\xc0\x0c" + struct.pack(">HHIH", 33, 1, 60, len(srv)) + srv)

        found, _ = tvtest.find("127.0.0.1", None, ssdp_port=1, mdns_port=self.udp(reply))
        self.assertEqual([c.proto for c in found], ["LeBo"])

    def test_garbage_over_mdns_is_ignored(self):
        self.assertEqual(tvtest.mdns_ports("127.0.0.1", self.udp(lambda q: q[:2] + b"\x84\0\0\0\xff\xff\0\0\0\0\xc0\x0c"), 0.3), [])

    def udp(self, reply):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", 0))
        self.addCleanup(s.close)

        def serve():
            try:
                while True:
                    q, who = s.recvfrom(4096)
                    s.sendto(reply(q), who)
            except OSError:
                pass

        threading.Thread(target=serve, daemon=True).start()
        return s.getsockname()[1]


class Playing(Base):
    def run_steps(self, tv, proto, seen=True):
        return {n: (o, d) for n, o, d in tvtest.basics(self.controller(tv, proto), lambda q: seen, lambda *a: None, wait=3)}

    def test_everything_works_over_both(self):
        for proto in ["DLNA", "LeBo"]:
            with self.subTest(proto):
                steps = self.run_steps(self.tv(), proto)
                self.assertEqual({n: o for n, (o, _) in steps.items()},
                                 dict.fromkeys(["play mp4", "play hls", "pause", "seek", "stop"], "passed"), steps)

    def test_a_tv_that_accepts_but_never_plays_fails(self):
        for proto in ["DLNA", "LeBo"]:
            with self.subTest(proto):
                steps = self.run_steps(self.tv(stuck=True), proto, seen=None)
                self.assertEqual(steps["play mp4"][0], "failed")
                self.assertEqual(steps["seek"][0], "skipped")

    def test_what_was_seen_decides(self):
        self.assertEqual(self.run_steps(self.tv(), "LeBo", seen=False)["play mp4"][0], "failed")
        self.assertEqual(self.run_steps(self.tv(stuck=True), "LeBo", seen=True)["play mp4"][0], "passed")

    def test_lebo_holds_the_connection_that_plays(self):
        tv = self.tv()
        c = self.controller(tv, "LeBo")
        c.play(tvtest.MP4)
        time.sleep(0.5)
        self.assertEqual(tv.uri, tvtest.MP4[0])
        self.assertEqual(c.state()[0], "playing")
        c.stop()
        time.sleep(0.3)
        self.assertIsNone(tv.uri)

    def test_dlna_escapes_the_link(self):
        tv = self.tv()
        self.controller(tv, "DLNA").play(("https://jellyfin.example/a?b=1&c=2", "video/mp4", None))
        body = next(b for _, _, b in tv.requests if "SetAVTransportURI" in b)
        self.assertIn("<CurrentURI>https://jellyfin.example/a?b=1&amp;c=2</CurrentURI>", body)

    def test_server_formats(self):
        tv = self.tv()
        steps = tvtest.server(self.controller(tv, "LeBo"), tvtest.parse_page(PAGE), lambda q: True, lambda *a: None, wait=3)
        self.assertEqual([s[0] for s in steps], ["server original", "server mp4", "server ts"])
        links = [re.search("Content-Location: (.*)", b).group(1) for p, _, b in tv.requests if p == "/play"]
        base = "https://jellyfin.example/Videos/0123456789abcdef0123456789abcdef/stream"
        self.assertEqual(links[0], base + "?static=true")
        self.assertTrue(links[1].startswith(base + ".mp4?videoCodec=h264&audioCodec=aac"))
        self.assertTrue(links[2].startswith(base + ".ts?"))


class WholeRun(Base):
    def test_from_questions_to_report(self):
        tv, asked, shown = self.tv(), [], []

        def ask(q):
            asked.append(q)
            return f"127.0.0.1:{tv.port}" if len(asked) == 1 else "" if len(asked) == 2 else "n" if "lock test" in q else "y"

        text = tvtest.run(ask, shown.append, wait=3, ssdp_port=1, mdns_port=1)
        self.assertEqual(text.count("[passed] play hls"), 2, text)
        self.assertIsNone(tv.uri)

    def test_the_server_is_tried_even_when_the_samples_fail(self):
        tv = self.tv(dlna=False)

        def ask(q):
            if q.startswith("IP"):
                return f"127.0.0.1:{tv.port}"
            return PAGE if q.startswith("Address") else "n" if "play " in q else "y"

        text = tvtest.run(ask, lambda line: None, wait=2, ssdp_port=1, mdns_port=1)
        self.assertIn("[failed] play hls", text)
        self.assertIn("[passed] server mp4", text)
        self.assertNotIn("jellyfin.example", text)

    def test_nothing_found_says_what_to_check(self):
        shown = []
        answers = iter(["127.0.0.1", ""])
        tvtest.run(lambda q: next(answers), shown.append, wait=1, ssdp_port=1, mdns_port=1)
        self.assertIn("Local Network", "\n".join(shown))


if __name__ == "__main__":
    unittest.main()
