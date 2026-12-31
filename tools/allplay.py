"""Makes a DLNA TV show up in Jellyfin's own cast menu, for as long as this runs. Needs tvtest.py next to it.

In a-Shell on an iPad or iPhone that is on the TV's network: python3 allplay.py
Then pick the TV in Jellyfin's cast menu, on this device or another one.
"""
import base64
import hashlib
import json
import os
import re
import select
import socket
import ssl
import struct
import time
import uuid
from urllib.parse import urlsplit

import tvtest

SETTINGS = "allplay.json"
VERSION = "0.2"
SECOND = 10_000_000  # Jellyfin counts in ticks.
# Above this, the original is converted, to what the design calls the default quality.
ORIGINAL_BITRATE, CONVERTED_BITRATE = 20_000_000, 8_000_000


class HTTPError(Exception):
    def __init__(self, status):
        super().__init__(f"the server answered HTTP {status}")
        self.status = status


def parse_server(typed):
    text = typed.strip()
    if text and "://" not in text:
        text = "https://" + text
    m = re.fullmatch(r"(https?://[^\s/?#]+(?:/[^\s?#]*?)?)/*(?:/web(?:/\S*)?)?", text)
    return m[1].rstrip("/") if m else None


class Jellyfin:
    def __init__(self, server, device, token=None, name="TV"):
        self.server, self.device, self.token, self.name = server, device, token, name

    def headers(self):
        parts = {"Client": "AllPlay", "Device": self.name, "DeviceId": self.device, "Version": VERSION, **({"Token": self.token} if self.token else {})}
        return {"Authorization": "MediaBrowser " + ", ".join(f'{k}="{v}"' for k, v in parts.items())}

    def call(self, method, path, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        headers = {**self.headers(), "Content-Length": str(len(data)), **({"Content-Type": "application/json"} if data else {})}
        status, answer = tvtest.request(method, self.server + path, headers, data, 20)
        if not 200 <= status < 300:
            raise HTTPError(status)
        return json.loads(answer) if answer.strip() else None

    def sign_in(self, say):
        """Quick Connect: a code is typed into Jellyfin where the user is signed in already, so no password is needed here."""
        begun = self.call("POST", "/QuickConnect/Initiate")
        say(f"\nIn Jellyfin, open your user menu, choose Quick Connect, and enter this code: {begun['Code']}\nWaiting...")
        while not self.call("GET", f"/QuickConnect/Connect?secret={begun['Secret']}")["Authenticated"]:
            time.sleep(3)
        self.token = self.call("POST", "/Users/AuthenticateWithQuickConnect", {"Secret": begun["Secret"]})["AccessToken"]


class WebSocket:
    """Just enough of one to talk to Jellyfin."""

    def __init__(self, url, headers):
        u = urlsplit(url)
        self.sock = socket.create_connection((u.hostname, u.port or (443 if u.scheme == "https" else 80)), 15)
        if u.scheme == "https":
            self.sock = ssl.create_default_context().wrap_socket(self.sock, server_hostname=u.hostname)
        key = base64.b64encode(os.urandom(16)).decode()
        lines = [f"GET {u.path or '/'}{'?' + u.query if u.query else ''} HTTP/1.1", f"Host: {u.netloc}", "Upgrade: websocket", "Connection: Upgrade",
                 f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13"] + [f"{k}: {v}" for k, v in headers.items()]
        self.sock.sendall("\r\n".join(lines + ["", ""]).encode())
        self.data, self.parts = b"", b""
        while b"\r\n\r\n" not in self.data:
            self.fill()
        head, self.data = self.data.split(b"\r\n\r\n", 1)
        expected = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        if head.split(None, 2)[1] != b"101" or expected not in head:
            self.sock.close()
            raise ConnectionError("the server refused the connection: " + head.split(b"\r\n")[0].decode("latin-1"))

    def fill(self):
        part = self.sock.recv(65536)
        if not part:
            raise ConnectionError("the server closed the connection")
        self.data += part

    def receive(self, seconds):
        """The next message, or None if there is none within that time."""
        end = time.time() + seconds
        while True:
            message = self.take()
            if message is not None:
                return message
            waiting = isinstance(self.sock, ssl.SSLSocket) and self.sock.pending()
            if not waiting and not select.select([self.sock], [], [], max(0, end - time.time()))[0]:
                return None
            self.fill()

    def take(self):
        while len(self.data) >= 2:
            first, size, at = self.data[0], self.data[1] & 127, 2
            if size > 125:
                more = 2 if size == 126 else 8
                if len(self.data) < 2 + more:
                    return None
                size, at = int.from_bytes(self.data[2:2 + more], "big"), 2 + more
            if len(self.data) < at + size:
                return None
            body, self.data = self.data[at:at + size], self.data[at + size:]
            kind = first & 15
            if kind == 8:
                raise ConnectionError("the server closed the connection")
            if kind == 9:
                self.frame(10, body)
            if kind in (0, 1, 2):
                self.parts += body
                if first & 128:
                    whole, self.parts = self.parts, b""
                    return whole.decode("utf-8", "replace")
        return None

    def frame(self, kind, body):
        size = bytes([128 | len(body)]) if len(body) < 126 else bytes([254]) + struct.pack(">H", len(body))
        mask = os.urandom(4)
        self.sock.sendall(bytes([128 | kind]) + size + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(body)))

    def send(self, text):
        self.frame(1, text.encode())

    def close(self):
        self.sock.close()


def condition(name, how, value):
    return {"Property": name, "Condition": how, "Value": value, "IsRequired": False}


# What nearly any TV of the last ten years plays. If the TV can't after all, the player asks for a converted video.
PROFILE = {
    "Name": "AllPlay DLNA TV",
    "DirectPlayProfiles": [{"Type": "Video", "Container": "mp4,m4v,mov,mkv,ts", "VideoCodec": "h264,hevc", "AudioCodec": "aac,mp3,ac3,eac3"}],
    "TranscodingProfiles": [{"Type": "Video", "Context": "Streaming", "Protocol": "hls", "Container": "ts", "VideoCodec": "h264", "AudioCodec": "aac",
                             "MaxAudioChannels": "2", "MinSegments": 2, "BreakOnNonKeyFrames": True}],
    "CodecProfiles": [
        {"Type": "Video", "Codec": "h264", "Conditions": [condition("VideoBitDepth", "LessThanEqual", "8"), condition("VideoLevel", "LessThanEqual", "51")]},
        {"Type": "Video", "Codec": "hevc", "Conditions": [condition("VideoBitDepth", "LessThanEqual", "10")]},
        # The TV would play the first audio track, whichever was chosen.
        {"Type": "VideoAudio", "Conditions": [condition("IsSecondaryAudio", "Equals", "false")]}],
    "ContainerProfiles": [],
    "SubtitleProfiles": [],  # So that they are drawn into the picture.
}
ERRORS = tvtest.ERRORS + (HTTPError, KeyError, TypeError)


class Now:
    """The video that is playing. Times are in seconds."""

    def __init__(self, item, source, session, converted, audio, subtitle, cast):
        self.item, self.source, self.session, self.converted = item, source["Id"], session, converted
        self.audio, self.subtitle, self.cast = audio, subtitle, cast
        self.length = (source.get("RunTimeTicks") or 0) / SECOND
        self.position, self.paused = 0.0, False
        # Until then the TV may still say what it did before.
        self.settled = self.answered = self.reported = time.time()


def kind_of(message):
    data = message.get("Data")
    if not isinstance(data, dict):
        return None
    kind, command = message.get("MessageType"), data.get("Command")
    if kind == "Play":
        return "add" if data.get("PlayCommand") in ("PlayNext", "PlayLast") else "play"
    if kind == "Playstate":
        return "stop" if command == "Stop" else "move" if command in ("NextTrack", "PreviousTrack") else None
    return "choice" if kind == "GeneralCommand" and data.get("Name") in ("SetAudioStreamIndex", "SetSubtitleStreamIndex") else None


class Player:
    """Does on the TV what Jellyfin asks for, and tells Jellyfin how it goes."""

    def __init__(self, jf, tv, say, wait=40):
        self.jf, self.tv, self.say, self.wait = jf, tv, say, wait
        self.queue, self.at, self.now = [], 0, None
        # Starting a video takes a while. These are for what Jellyfin asks meanwhile.
        self.inbox, self.poll = [], lambda: []
        self.asked = None  # The last request to play something.
        self.wanted = None  # How the current video was to be started: position, audio, subtitles, source.

    def take(self, messages):
        """Does what was asked, but not what a later request makes pointless: people press things again while they wait."""
        self.inbox += messages
        while self.inbox:
            replaced = [i for i, m in enumerate(self.inbox) if kind_of(m) in ("play", "stop")]
            if replaced:
                del self.inbox[:replaced[-1]]
            message = self.inbox.pop(0)
            if kind_of(message) == "choice" and any(kind_of(m) == "choice" and m["Data"].get("Name") == message["Data"].get("Name") for m in self.inbox):
                continue
            self.handle(message)

    def cancelled(self):
        """Whether something came in that ends the start of the current video."""
        self.inbox += [m for m in self.poll() if not (kind_of(m) == "play" and m["Data"] == self.asked)]
        return any(kind_of(m) in ("play", "stop", "choice", "move") for m in self.inbox)

    def handle(self, message):
        data = message.get("Data")
        if not isinstance(data, dict):
            return
        try:
            {"Play": self.on_play, "Playstate": self.on_state, "GeneralCommand": self.on_command}.get(message.get("MessageType"), lambda d: None)(data)
        except ERRORS as e:
            self.say(f"That didn't work: {explain(e)}")

    def on_play(self, d):
        ids = [i.replace("-", "") for i in d.get("ItemIds") or []]
        if not ids:
            return
        how = d.get("PlayCommand")
        if how == "PlayLast" and self.now:
            self.queue += ids
        elif how == "PlayNext" and self.now:
            self.queue[self.at + 1:self.at + 1] = ids
        elif d == self.asked and self.now and time.time() < self.now.settled:
            return  # Pressed again just as it began.
        else:
            self.finish()
            self.asked = d
            self.queue, self.at = ids, min(d.get("StartIndex") or 0, len(ids) - 1)
            self.play((d.get("StartPositionTicks") or 0) / SECOND, d.get("AudioStreamIndex"), d.get("SubtitleStreamIndex"), d.get("MediaSourceId"))

    def on_state(self, d):
        now, what = self.now, d.get("Command")
        if not now and not self.wanted:
            return
        if what == "Stop":
            self.finish()
            self.wanted = None
            return self.say("Stopped.")
        if what in ("NextTrack", "PreviousTrack"):
            return self.move(1 if what == "NextTrack" else -1)
        if not now:
            return
        if what == "Pause" or (what == "PlayPause" and not now.paused):
            self.tv.pause()
            now.paused = True
        elif what in ("Unpause", "PlayPause"):
            self.tv.resume()
            now.paused = False
        elif what == "Seek":
            self.seek((d.get("SeekPositionTicks") or 0) / SECOND)
        elif what in ("Rewind", "FastForward"):
            self.look()
            self.seek(now.position + (-10 if what == "Rewind" else 30))
        self.report("/Progress")

    def on_command(self, d):
        now = self.now
        index = (d.get("Arguments") or {}).get("Index")
        if index is None or d.get("Name") not in ("SetAudioStreamIndex", "SetSubtitleStreamIndex"):
            return
        if now:
            self.look()
            position, audio, subtitle, source = now.position, now.audio, now.subtitle, now.source
            self.finish()
        elif self.wanted:
            position, audio, subtitle, source = self.wanted
        else:
            return
        if d["Name"] == "SetAudioStreamIndex":
            audio = int(index)
        else:
            subtitle = int(index)
        self.play(position, audio, subtitle, source)

    def seek(self, to):
        to = max(0, min(to, self.now.length - 5) if self.now.length else to)
        self.tv.seek(to)
        self.now.position, self.now.settled = to, time.time() + 8

    def move(self, by):
        if 0 <= self.at + by < len(self.queue):
            self.finish()
            self.at += by
            self.play()

    def prepare(self, item, convert, audio, subtitle, source):
        """Asks the server how the TV can play it. Gives (link, what is known about it)."""
        limit = CONVERTED_BITRATE if convert else ORIGINAL_BITRATE

        def ask():
            body = {"DeviceProfile": {**PROFILE, "MaxStreamingBitrate": limit}, "MaxStreamingBitrate": limit, "EnableDirectPlay": not convert,
                    "EnableDirectStream": False, "EnableTranscoding": True, "AutoOpenLiveStream": True}
            body.update({k: v for k, v in {"AudioStreamIndex": audio, "SubtitleStreamIndex": subtitle, "MediaSourceId": source}.items() if v is not None})
            answer = self.jf.call("POST", f"/Items/{item}/PlaybackInfo", body)
            return answer, answer["MediaSources"][0]

        answer, found = ask()
        if subtitle is None:
            subtitle = found.get("DefaultSubtitleStreamIndex")
            source = found["Id"]
            if subtitle is not None and subtitle >= 0:
                answer, found = ask()
        audio = found.get("DefaultAudioStreamIndex") if audio is None else audio
        if found.get("SupportsDirectPlay"):
            link = f"/Videos/{item}/stream?static=true&mediaSourceId={found['Id']}"
            return self.jf.server + link, Now(item, found, answer["PlaySessionId"], False, audio, subtitle, None)
        if not convert:  # Again, with the lower limit that goes for converted ones.
            return self.prepare(item, True, audio, subtitle, source)
        try:
            cast = self.jf.call("POST", "/AllPlay/Casts", {"Url": found["TranscodingUrl"]})["Path"]
        except HTTPError as e:
            if e.status == 404:
                raise ValueError("this video has to be converted, which needs the AllPlay plugin on your server") from e
            raise
        return self.jf.server + cast, Now(item, found, answer["PlaySessionId"], True, audio, subtitle, cast.rsplit("/", 1)[0])

    def play(self, start=0.0, audio=None, subtitle=None, source=None):
        item = self.queue[self.at]
        self.wanted = start, audio, subtitle, source
        about = self.jf.call("GET", f"/Items/{item}") or {}
        title = " - ".join(filter(None, [about.get("SeriesName"), about.get("Name")])) or "Video"
        self.say(f"Starting {title}...")
        for convert in (False, True):
            link, now = self.prepare(item, convert, audio, subtitle, source)
            media = (link, "application/vnd.apple.mpegurl" if now.converted else "video/mp4", None, title)
            _, playing, detail = tvtest.start(self.tv, media, self.wait, self.cancelled)
            if playing:
                break
            tvtest.quietly(self.tv.stop)
            self.drop(now)
            if detail == "cancelled":
                return
            if now.converted:
                self.wanted = None
                return self.say(f"The TV couldn't play it: {detail}.")
            self.say("The TV couldn't play the original. Trying a converted one...")
        self.now = now
        self.say("Playing" + (", converted by the server." if now.converted else "."))
        now.settled = time.time() + 8
        if start > 1:
            try:
                self.seek(start)
            except ERRORS as e:
                self.say(f"The TV didn't go to where you left off: {explain(e)}")
        self.report("")

    def look(self):
        """What the TV is doing, or None if it doesn't answer."""
        state = tvtest.quietly(self.tv.state)
        # Around a jump it may still give the old position.
        if state and state[1] is not None and state[0] in ("playing", "paused") and time.time() >= self.now.settled:
            self.now.position = state[1]
        return state

    def tick(self, at=None):
        """To be called every second or so."""
        now, at = self.now, at or time.time()
        if not now:
            return
        state = self.look()
        if state:
            now.answered = at
        elif at - now.answered > 90:
            self.say("The TV has been gone for a while.")
            return self.finish()
        if state and at >= now.settled:
            if state[0] == "stopped":
                return self.ended()
            if state[0] in ("playing", "paused"):
                changed, now.paused = now.paused != (state[0] == "paused"), state[0] == "paused"
                if changed:
                    now.reported = 0
        if at - now.reported >= 10:
            now.reported = at
            self.report("/Progress")

    def ended(self):
        """The TV stopped by itself: at the end, or because someone used its own remote."""
        now = self.now
        over = now.length and now.position >= now.length - max(30, now.length * 0.03)
        if over:
            now.position = now.length
        self.finish()
        if over and self.at + 1 < len(self.queue):
            self.at += 1
            self.play()
        else:
            self.wanted = None
            self.say("Finished." if over else "Stopped on the TV.")

    def finish(self):
        if not self.now:
            return
        self.look()
        tvtest.quietly(self.tv.stop)
        self.report("/Stopped")
        self.drop(self.now)
        self.now = None

    def drop(self, now):
        if now.cast:
            self.tell("DELETE", now.cast)

    def report(self, kind):
        n = self.now
        self.tell("POST", "/Sessions/Playing" + kind, {
            "ItemId": n.item, "MediaSourceId": n.source, "PlaySessionId": n.session, "PositionTicks": int(n.position * SECOND), "IsPaused": n.paused,
            "CanSeek": True, "PlayMethod": "Transcode" if n.converted else "DirectPlay", "AudioStreamIndex": n.audio, "SubtitleStreamIndex": n.subtitle})

    def tell(self, method, path, body=None):
        """For what the film shouldn't stop for."""
        try:
            self.jf.call(method, path, body)
        except ERRORS:
            pass


def explain(error):
    return str(error) if isinstance(error, (HTTPError, ValueError)) else tvtest.describe(error)


def serve(jf, player, say):
    """Listens to the server until the connection breaks."""
    ws = WebSocket(f"{jf.server}/socket?deviceId={jf.device}", jf.headers())
    try:
        jf.call("POST", "/Sessions/Capabilities/Full", {
            "PlayableMediaTypes": ["Video"], "SupportsMediaControl": True, "SupportsPersistentIdentifier": True,
            "SupportedCommands": ["SetAudioStreamIndex", "SetSubtitleStreamIndex"]})
        say(f"Ready. In Jellyfin, pick \"{jf.name}\" in the cast menu, then play something. Keep this open.")
        alive = 0

        def receive(seconds):
            nonlocal alive
            if time.time() - alive > 20:
                ws.send('{"MessageType":"KeepAlive"}')
                alive = time.time()
            messages = []
            text = ws.receive(seconds)
            while text is not None:
                try:
                    messages.append(json.loads(text))
                except ValueError:
                    pass
                text = ws.receive(0)
            return messages

        # A connection that breaks while a video starts is noticed again below.
        player.poll = lambda: tvtest.quietly(lambda: receive(0)) or []
        while True:
            player.take(receive(1))
            player.tick()
    finally:
        player.poll = lambda: []
        ws.close()


def load():
    try:
        with open(SETTINGS, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(settings):
    with open(os.open(SETTINGS, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
        json.dump(settings, f)


def main(ask=input, say=lambda line: print(line, flush=True)):
    say(f"AllPlay {VERSION}")
    settings = load()

    def until_valid(question, parse, key, hint):
        known = settings.get(key)
        while True:
            value = parse(ask(f"{question}{f' (return for {known})' if known else ''}: ").strip() or known or "")
            if value:
                return value
            say(hint)

    host, port = until_valid("IP address on the TV's screen", tvtest.parse_tv, "tv", "That isn't an address like 192.168.1.20.")
    say("Looking for the TV...")
    tv = next((c for c in tvtest.find(host, port)[0] if c.proto == "DLNA"), None)
    if not tv:
        return say("The TV didn't answer. Scan its QR code again, turn any VPN off, and check the address.")
    server = settings.get("server") or until_valid("Address of your Jellyfin server", parse_server, "server", "That isn't an address.")
    settings.update({"tv": host, "device": settings.get("device") or uuid.uuid4().hex})
    jf = Jellyfin(server, settings["device"], settings.get("token"), "AllPlay TV")
    player = Player(jf, tv, say)
    try:
        while True:
            try:
                if not jf.token:
                    jf.sign_in(say)
                    settings.update({"server": server, "token": jf.token})
                    save(settings)
                jf.call("GET", "/Users/Me")
                save(settings)
                serve(jf, player, say)
            except HTTPError as e:
                if e.status != 401:
                    return say(f"Your server didn't accept this: {e}. If it is about Quick Connect, turn that on in Jellyfin's settings.")
                say("You need to sign in again.")
                jf.token = None
            except (OSError, tvtest.http.client.HTTPException) as e:
                say(f"Lost the server ({type(e).__name__}). Trying again. The TV goes on by itself.")
                time.sleep(5)
    finally:
        player.finish()


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print("\nEnded.")
