"""Finds out what a TV accepts, from an iPhone or iPad without installing the test app.

Needs only Python: in a-Shell (free, App Store), run `python3 tvtest.py`. It does what app/TVTest does, apart from
listing the TVs nearby and keeping LeBo playing while the phone is locked.
"""
import http.client
import plistlib
import re
import select
import socket
import struct
import time
import uuid
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlencode, urljoin, urlsplit
from xml.sax.saxutils import escape

# Link, type, length in seconds, and perhaps a title.
MP4 = ("https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/1080/Big_Buck_Bunny_1080_10s_5MB.mp4", "video/mp4", 10)
HLS = ("https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8",
       "application/vnd.apple.mpegurl", 1800)
AGENT = {"User-Agent": "MediaControl/1.0"}
# Some TVs open the video before they answer a play command, which takes a while when it is far away.
PLAY_TIMEOUT = 20


class Refused(Exception):
    pass


class ConnectionLost(Exception):
    def __str__(self):
        return "the TV closed the connection"


# What was typed

def parse_tv(typed):
    """(host, port or None), or None if it isn't an address. A Chinese keyboard types a wide colon."""
    text = typed.strip().replace("：", ":").split("://")[-1].split("/")[0]
    m = re.fullmatch(r"([A-Za-z0-9.-]*\.[A-Za-z0-9.-]*)(?::([0-9]{1,5}))?", text)
    if not m or (m[2] and not 1 <= int(m[2]) <= 65535):
        return None
    return m[1], int(m[2]) if m[2] else None


def parse_page(pasted):
    """(server, video ID) from the address of a video's page in Jellyfin, or None."""
    text = pasted.strip()
    m = re.match(r"(https?://[^/]+.*?)/web/.*[?&]id=([0-9a-fA-F]{32})(?![0-9a-fA-F])", text)
    return (m[1], m[2]) if m else None


# Talking to the TV

def request(method, url, headers={}, body=b"", timeout=5):
    """(status, body)"""
    u = urlsplit(url)
    kind = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
    c = kind(u.hostname, u.port, timeout=timeout)
    try:
        c.request(method, (u.path or "/") + ("?" + u.query if u.query else ""), body or None, headers)
        r = c.getresponse()
        return r.status, r.read()
    finally:
        c.close()


class Held:
    """One connection that stays open after its answer, which http.client doesn't promise."""

    def __init__(self, host, port):
        self.name = f"{host}:{port}"
        self.sock = socket.create_connection((host, port), 5)

    def send(self, method, path, headers, body, timeout):
        lines = [f"{method} {path} HTTP/1.1", f"Host: {self.name}", f"Content-Length: {len(body)}"]
        lines += [f"{k}: {v}" for k, v in headers.items()]
        self.sock.settimeout(timeout)
        self.sock.sendall("\r\n".join(lines + ["", ""]).encode() + body)
        data = b""
        while b"\r\n\r\n" not in data:
            part = self.sock.recv(4096)
            if not part:
                raise ConnectionLost()
            data += part
        return int(data.split(None, 2)[1])

    def is_open(self):
        try:
            while select.select([self.sock], [], [], 0)[0]:
                if not self.sock.recv(4096):
                    return False
            return True
        except (OSError, ValueError):
            return False

    def close(self):
        self.sock.close()


def check(status, what):
    if not 200 <= status < 300:
        raise Refused(f"the TV refused (HTTP {status}, {what})")


class Lebo:
    """The first version of AirPlay's video protocol. It stops when the connection that sent /play closes."""
    proto = "LeBo"

    def __init__(self, host, port):
        self.host, self.port, self.held = host, port, None

    def play(self, media):
        self.drop()
        self.held = Held(self.host, self.port)
        body = f"Content-Location: {media[0]}\nStart-Position: 0.0\n".encode()
        check(self.held.send("POST", "/play", {"Content-Type": "text/parameters", **AGENT}, body, PLAY_TIMEOUT), "play")

    def control(self, path):
        check(request("POST", f"http://{self.host}:{self.port}{path}", {"Content-Length": "0", **AGENT})[0], path)

    def pause(self):
        self.control("/rate?value=0")

    def resume(self):
        self.control("/rate?value=1")

    def seek(self, to):
        self.control(f"/scrub?position={float(to)}")

    def stop(self):
        try:
            self.control("/stop")
        finally:
            self.drop()

    def drop(self):
        if self.held:
            self.held.close()
        self.held = None

    def state(self):
        """(what it's doing, position or None)"""
        if self.held and not self.held.is_open():
            raise ConnectionLost()
        status, body = request("GET", f"http://{self.host}:{self.port}/playback-info", AGENT)
        check(status, "playback-info")
        info = read_plist(body) or {}
        rate, position = info.get("rate"), info.get("position")
        return "loading" if rate is None else "playing" if rate > 0 else "paused", position


class DLNA:
    proto = "DLNA"
    SERVICE = "urn:schemas-upnp-org:service:AVTransport:1"

    def __init__(self, control_url):
        self.url = control_url

    def play(self, media):
        url = escape(media[0])
        didl = ('<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" '
                'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1">'
                f'<dc:title>{escape(media[3]) if len(media) > 3 else "AllPlay test"}</dc:title><upnp:class>object.item.videoItem</upnp:class>'
                f'<res protocolInfo="http-get:*:{media[1]}:*">{url}</res></item></DIDL-Lite>')
        try:
            self.call("SetAVTransportURI", f"<CurrentURI>{url}</CurrentURI><CurrentURIMetaData>{escape(didl)}</CurrentURIMetaData>", PLAY_TIMEOUT)
        except socket.timeout:
            pass  # It may still be opening the video.
        self.call("Play", "<Speed>1</Speed>", PLAY_TIMEOUT)

    def pause(self):
        self.call("Pause")

    def resume(self):
        self.call("Play", "<Speed>1</Speed>")

    def stop(self):
        self.call("Stop")

    def seek(self, to):
        s = int(to)
        self.call("Seek", f"<Unit>REL_TIME</Unit><Target>{s // 3600:02}:{s // 60 % 60:02}:{s % 60:02}</Target>")

    def state(self):
        doing = text_of(self.call("GetTransportInfo"), "CurrentTransportState")
        place = (text_of(self.call("GetPositionInfo"), "RelTime") or "").split(":")
        try:
            h, m, s = (float(p) for p in place)
            position = h * 3600 + m * 60 + s
        except ValueError:
            position = None
        names = {"PLAYING": "playing", "PAUSED_PLAYBACK": "paused", "TRANSITIONING": "loading", "STOPPED": "stopped", "NO_MEDIA_PRESENT": "stopped"}
        return names.get(doing, "unknown"), position

    def call(self, action, arguments="", timeout=5):
        body = ('<?xml version="1.0" encoding="utf-8"?>\n<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
                's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
                f'<u:{action} xmlns:u="{self.SERVICE}"><InstanceID>0</InstanceID>{arguments}</u:{action}></s:Body></s:Envelope>')
        status, answer = request("POST", self.url, {"Content-Type": 'text/xml; charset="utf-8"', "SOAPACTION": f'"{self.SERVICE}#{action}"'},
                                 body.encode(), timeout)
        tree = read_xml(answer)
        check(status, " ".join(filter(None, [action, text_of(tree, "errorCode"), text_of(tree, "errorDescription")])))
        return tree


def read_plist(data):
    try:
        found = plistlib.loads(data)
        return found if isinstance(found, dict) else None
    except Exception:  # plistlib raises many kinds
        return None


def read_xml(data):
    try:
        root = ET.fromstring(data)
    except (ET.ParseError, ValueError, LookupError):
        return None
    for e in root.iter():
        e.tag = e.tag.split("}")[-1]
    return root


def text_of(tree, name):
    e = tree.find(f".//{name}") if tree is not None else None
    return e.text.strip() if e is not None and e.text else None


# Finding out how the TV can be controlled

def ask_udp(host, port, question, seconds):
    """Every answer to one packet. Sent to the TV only: iOS doesn't let apps ask a whole network without permission."""
    answers = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.sendto(question, (host, port))
        except OSError:
            return answers
        end = time.time() + seconds
        while time.time() < end:
            s.settimeout(max(0.01, end - time.time()))
            try:
                answers.append(s.recv(9000))
            except socket.timeout:
                break
            except OSError:
                continue
    return answers


def ssdp_locations(host, port=1900, seconds=2):
    question = ('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 1\r\n'
                'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n').encode()
    found = []
    for answer in ask_udp(host, port, question, seconds):
        m = re.search(r"^location:\s*(\S+)", answer.decode("utf-8", "replace"), re.I | re.M)
        if m and m[1] not in found:
            found.append(m[1])
    return found


def mdns_ports(host, port=5353, seconds=2):
    """The ports the TV announces for LeBo and AirPlay. LeBo doesn't always use the same one."""
    names = b""
    for service in ["_leboremote", "_airplay"]:
        for part in [service, "_tcp", "local"]:
            names += bytes([len(part)]) + part.encode()
        names += b"\0\0\x0c\0\x01"
    found = []
    for data in ask_udp(host, port, struct.pack(">HHHHHH", 1, 0, 2, 0, 0, 0) + names, seconds):
        try:
            found += read_mdns(data)
        except (IndexError, struct.error):
            pass
    return list(dict.fromkeys(p for p in found if p))


def read_mdns(data):
    def skip_name(at):
        while data[at] and data[at] < 0xC0:
            at += data[at] + 1
        return at + (2 if data[at] else 1)

    _, _, questions, a, b, c = struct.unpack_from(">HHHHHH", data)
    at, ports = 12, []
    for _ in range(questions):
        at = skip_name(at) + 4
    for _ in range(a + b + c):
        at = skip_name(at)
        kind, _, _, size = struct.unpack_from(">HHIH", data, at)
        at += 10
        if kind == 33:
            ports.append(struct.unpack_from(">H", data, at + 4)[0])
        if kind == 16:
            ports += [int(p) for p in re.findall(rb"(?:airplay|lelinkport|remote)=(\d{1,5})", data[at:at + size])]
        at += size
    return ports


def find(host, typed=None, ssdp_port=1900, mdns_port=5353):
    """(everything the TV can be controlled with, likeliest first; what was tried)"""
    with ThreadPoolExecutor(20) as pool:
        ssdp, mdns = pool.submit(ssdp_locations, host, ssdp_port), pool.submit(mdns_ports, host, mdns_port)
        announced, ports = ssdp.result(), mdns.result()
        log = [f"DLNA search: {', '.join(announced) or 'no answer'}", f"Announced ports: {', '.join(map(str, ports)) or 'none'}"]
        guesses = [f"http://{host}:{p}{path}" for p in [typed, 49152, 49153, 49154] if p for path in ["/description.xml", "/rootDesc.xml", "/"]]
        ports = list(dict.fromkeys(p for p in [typed, *ports, 52266, 7000] if p))

        def get(url):
            try:
                return request("GET", url, AGENT)
            except (OSError, http.client.HTTPException, ValueError):
                return None

        dlna = list(dict.fromkeys(announced + guesses))
        dlna = list(zip(dlna, pool.map(get, dlna)))
        lebo = list(zip(ports, pool.map(get, [f"http://{host}:{p}/server-info" for p in ports])))

    found = []
    for url, answer in dlna:
        control = renderer(read_xml(answer[1]), url) if answer and answer[0] == 200 else None
        log.append(f"DLNA {url}: {'no answer' if not answer else 'found a TV' if control else f'HTTP {answer[0]}, not a renderer'}")
        if control:
            found.append(DLNA(control))
            break
    # Any web server answers something, so what it says decides the order.
    ranked = []
    for port, answer in lebo:
        log.append(f"LeBo port {port}: {f'HTTP {answer[0]}' if answer else 'no answer'}")
        if answer:
            ranked.append((0 if answer[0] == 200 and read_plist(answer[1]) else 1 if answer[0] == 200 else 2, port))
    return found + [Lebo(host, port) for _, port in sorted(ranked, key=lambda r: r[0])], log


def renderer(tree, location):
    """The link that takes play commands, or None."""
    if tree is None:
        return None
    for service in tree.iter("service"):
        control = text_of(service, "controlURL")
        if control and ":service:AVTransport:" in (text_of(service, "serviceType") or ""):
            return urljoin(text_of(tree, "URLBase") or location, control)
    return None


# The tests. Each gives (name, passed/failed/skipped, detail).

def describe(error):
    if isinstance(error, (Refused, ConnectionLost)):
        return str(error)
    return "no answer in time" if isinstance(error, socket.timeout) else f"{type(error).__name__}: {error}"


ERRORS = (OSError, http.client.HTTPException, Refused, ConnectionLost, ValueError)


def quietly(work):
    try:
        return work()
    except ERRORS:
        return None


def link_problem(url):
    """Why this device can't open a link, or None. Tells a wrong link from a TV that can't reach it."""
    try:
        status = request("HEAD", url, timeout=10)[0]
        return None if 200 <= status < 400 else f"this device got HTTP {status}"
    except ERRORS as e:
        return f"this device couldn't open it either ({type(e).__name__})"


def start(c, media, wait, cancelled=lambda: False):
    """(accepted, playing, detail). Waits until the position moves: TVs accept links they turn out not to be able to open."""
    problem = "accepted, but playback didn't start"
    try:
        c.play(media)
    except socket.timeout:
        problem = "no answer in time, and playback didn't seem to start"
    except ERRORS as e:
        return False, False, describe(e)
    begun, first, without = time.time(), None, 0
    while time.time() - begun < wait:
        time.sleep(1)
        if cancelled():
            return True, False, "cancelled"
        try:
            doing, position = c.state()
            if position is not None:
                if first is not None and position > first:
                    return True, True, f"started within {int(time.time() - begun) + 1} s"
                first = position if first is None else min(first, position)
            elif doing == "playing":
                without += 1
                if without >= 5:
                    return True, True, "playing, position unknown"
        except ConnectionLost as e:
            return True, False, f"accepted, then {e}"
        except ERRORS as e:
            problem = f"accepted, but no status: {describe(e)}"
    return True, False, problem


def play_step(c, name, media, confirm, wait):
    """What someone saw on the screen decides when there is an answer: the TV's own account can be wrong either way."""
    accepted, playing, detail = start(c, media, wait)
    seen = confirm(f"Did you see the video on the TV? ({name})") if accepted else None
    if accepted:
        detail += "; nobody confirmed it" if seen is None else "; seen on the TV" if seen else "; not seen on the TV"
    worked = playing if seen is None else seen
    if not worked:
        problem = link_problem(media[0])
        detail += f"; {problem}" if problem else ""
    return name, "passed" if worked else "failed", detail


def attempt(name, work):
    try:
        worked, detail = work()
        return name, "passed" if worked else "failed", detail
    except ERRORS as e:
        return name, "failed", describe(e)


def basics(c, confirm, show, wait=20):
    """Plays both samples, then tries the controls on one that worked."""
    results = []

    def add(step):
        results.append(step)
        show(step)

    add(play_step(c, "play mp4", MP4, confirm, wait))
    quietly(c.stop)
    add(play_step(c, "play hls", HLS, confirm, wait))
    if results[1][1] == "passed":
        playing = HLS
    elif results[0][1] == "passed" and start(c, MP4, wait)[0]:
        playing = MP4
    else:
        quietly(c.stop)
        for name in ["pause", "seek", "stop"]:
            add((name, "skipped", "nothing was playing"))
        return results

    def pause():
        c.pause()
        time.sleep(2)
        before = quietly(c.state)
        time.sleep(3)
        after = quietly(c.state)
        quietly(c.resume)
        if before and before[0] == "paused":
            return True, "paused"
        if not before or not after or before[1] is None or after[1] is None:
            return True, "accepted, but the TV doesn't say whether it paused"
        return (True, "paused") if before[1] == after[1] else (False, "accepted, but it kept playing")

    def seek():
        c.seek(300)
        last = None
        for _ in range(10):
            time.sleep(1)
            state = quietly(c.state)
            last = state[1] if state and state[1] is not None else last
            if last is not None and abs(last - 300) <= 10:
                return True, f"landed at {int(last)} s"
        return (True, "accepted, position unknown") if last is None else (False, f"at {int(last)} s instead of 300 s")

    add(attempt("pause", pause))
    add(attempt("seek", seek) if playing == HLS else ("seek", "skipped", "only the 10 second clip played, which is too short"))
    add(attempt("stop", lambda: (c.stop(), (True, "accepted"))[1]))
    return results


def server_media(item, kind):
    """The video as it is ("original"), or converted by the server ("mp4", "ts")."""
    link = f"{item[0]}/Videos/{item[1]}/stream"
    if kind == "original":
        return link + "?static=true", "video/mp4", None
    query = {"videoCodec": "h264", "audioCodec": "aac", "maxAudioChannels": 2, "maxHeight": 1080, "videoBitRate": 8000000,
             "deviceId": "allplay-test", "playSessionId": str(uuid.uuid4())}
    return f"{link}.{kind}?{urlencode(query)}", "video/mpeg" if kind == "ts" else "video/mp4", None


def server(c, item, confirm, show, wait=45):
    """Plays a video from the server in each format. A converted one takes the server a while to start."""
    results = []
    for kind in ["original", "mp4", "ts"]:
        results.append(play_step(c, f"server {kind}", server_media(item, kind), confirm, wait))
        quietly(c.stop)
        show(results[-1])
    return results


def lock_test(c, media, ask, confirm, wait):
    """DLNA only: the TV should go on by itself. iOS pauses this script while the phone is locked."""
    accepted, playing, detail = start(c, media, wait)
    if not accepted:
        return "lock test", "failed", detail
    begun = time.time()
    ask("Lock your phone now and leave it for 10 minutes. Then unlock it, look at the TV, come back here and press return. ")
    minutes = int((time.time() - begun) / 60)
    seen = confirm("Is it still playing?")
    quietly(c.stop)
    detail = f"{detail}; {minutes} min later: " + {True: "still seen playing", False: "not seen playing", None: "nobody looked"}[seen]
    return "lock test", "passed" if seen else "skipped" if seen is None or (not seen and minutes < 1) else "failed", detail


def report(log, results, item):
    """The results as text to send on, without anything that leads to the server."""
    lines = ["AllPlay TV test (script)", "", "Finding the TV"] + ["  " + line for line in log]
    for title, steps in results:
        lines += ["", title] + [f"  [{outcome}] {name}: {detail}" for name, outcome, detail in steps]
    text = "\n".join(lines)
    for secret, instead in [(item[1], "<video>"), (urlsplit(item[0]).hostname, "<server>")] if item else []:
        text = re.sub(re.escape(secret), instead, text, flags=re.I)
    return text


def run(ask, show, wait=None, ssdp_port=1900, mdns_port=5353):
    """Asks what it needs, tests, and gives back the report."""
    def until_valid(question, parse, hint, optional=False):
        while True:
            typed = ask(question)
            if optional and not typed.strip():
                return None
            value = parse(typed)
            if value:
                return value
            show(hint)

    def confirm(question):
        while True:
            answer = ask(f"{question} [y/n, or return if you didn't look] ").strip().lower()
            if answer[:1] in ("y", "n", ""):
                return {"y": True, "n": False}.get(answer[:1])

    def show_step(step):
        show("  [%s] %s: %s" % (step[1], step[0], step[2]))

    host, port = until_valid("IP address on the TV's screen: ", parse_tv, "That isn't an address like 192.168.1.20.")
    item = until_valid("Address of a video's page on your Jellyfin server (return to skip): ", parse_page,
                       "That isn't a Jellyfin video page. Open a video in Safari and copy the whole address.", optional=True)
    show("Looking for the TV...")
    found, log = find(host, port, ssdp_port, mdns_port)
    results = []
    if not found:
        show("The TV didn't answer. Scan its QR code, turn any VPN off, check that Local Network is on for a-Shell in "
             "Settings > Privacy & Security, and try again.")
    try:
        lebo_done = False
        for c in found:
            if c.proto == "LeBo" and lebo_done:
                continue
            title = c.proto if c.proto == "DLNA" else f"LeBo (port {c.port})"
            show(f"\n{title}: watch the TV")
            steps = []
            results.append((title, steps))

            def keep(step):
                steps.append(step)
                show_step(step)

            try:
                basics(c, confirm, keep, wait or 20)
                if item:  # Even if no sample played: this network may block those.
                    server(c, item, confirm, keep, wait or 45)
                passed = [s[0] for s in steps if s[1] == "passed"]
                lebo_done = lebo_done or (c.proto == "LeBo" and any(p.startswith(("play", "server")) for p in passed))
                long = next((server_media(item, k) for k in ["mp4", "ts", "original"] if f"server {k}" in passed),
                            HLS if "play hls" in passed else None)
                if c.proto == "DLNA" and long and confirm("Do the 10-minute lock test now?"):
                    keep(lock_test(c, long, ask, confirm, wait or 45))
            finally:
                quietly(c.stop)
    except (KeyboardInterrupt, EOFError):
        show("\nStopped early.")
    return report(log, results, item)


if __name__ == "__main__":
    text = run(input, lambda line: print(line, flush=True))
    with open("allplay-report.txt", "w", encoding="utf-8") as f:
        f.write(text + "\n")
    print("\n" + "-" * 30 + "\n" + text + "\n" + "-" * 30)
    print("Saved. To copy it, run: cat allplay-report.txt | pbcopy")
