"""Plays a video from a Jellyfin server on a DLNA TV and works as its remote. Needs tvtest.py next to it.

In a-Shell: python3 play.py
"""
import os
import re

import tvtest

HELP = "p = pause or continue, +30 / -10 = skip seconds, 12:30 = go to a time, s = stop, q = leave it playing, return = where it is"
REMEMBERED = "allplay-tv.txt"


def parse(typed):
    """(command, seconds), or None if it isn't one."""
    text = typed.strip().lower().replace("：", ":")
    simple = {"": "status", "p": "pause", "s": "stop", "q": "quit"}
    if text in simple:
        return simple[text], None
    if re.fullmatch(r"[+-]\d+", text):
        return "by", int(text)
    m = re.fullmatch(r"(?:(\d+):)?(\d{1,2}):([0-5]\d)", text)
    if m and (not m[1] or int(m[2]) < 60):
        return "to", int(m[1] or 0) * 3600 + int(m[2]) * 60 + int(m[3])
    return None


def clock(seconds):
    s = int(seconds)
    return f"{s // 3600}:{s // 60 % 60:02}:{s % 60:02}" if s >= 3600 else f"{s // 60}:{s % 60:02}"


class Remote:
    def __init__(self, tv, item):
        self.tv, self.item, self.converted, self.paused = tv, item, False, False

    def start(self, confirm, wait=45):
        """Plays the file as it is, or converted by the server if the TV can't. The TV doesn't always say that it plays."""
        for kind in ["original", "ts"]:
            accepted, playing, _ = tvtest.start(self.tv, tvtest.server_media(self.item, kind), wait)
            if playing or (accepted and confirm("Is it playing on the TV?")):
                self.converted = kind == "ts"
                return True
            tvtest.quietly(self.tv.stop)
        return False

    def do(self, command):
        """Does it and says how it went."""
        try:
            return self.carry_out(*command)
        except tvtest.ERRORS as e:
            return f"That didn't work: {tvtest.describe(e)}"

    def carry_out(self, name, seconds):
        if name == "pause":
            (self.tv.resume if self.paused else self.tv.pause)()
            self.paused = not self.paused
            return "Paused" if self.paused else "Playing"
        if name == "stop":
            self.tv.stop()
            return "Stopped"
        if name == "to":
            return self.go_to(seconds)
        # A converted video counts from wherever it was started, if the TV says anything at all.
        if self.converted:
            return "This video is being converted, so its position isn't known. Type an exact time instead, such as 12:30."
        doing, position = self.tv.state()
        if name == "status":
            return f"{doing.capitalize()}, {clock(position)}" if position is not None else doing.capitalize()
        if position is None:
            return "The TV doesn't say where it is. Type an exact time instead, such as 12:30."
        return self.go_to(max(0, position + seconds))

    def go_to(self, seconds):
        if self.converted:
            link, kind, length = tvtest.server_media(self.item, "ts")
            self.tv.play((f"{link}&startTimeTicks={int(seconds) * 10_000_000}", kind, length))
        else:
            self.tv.seek(seconds)
        self.paused = False
        return f"Going to {clock(seconds)}"


def ask_until(question, parse_answer, hint):
    while True:
        value = parse_answer(input(question))
        if value:
            return value
        print(hint)


def main():
    last = ""
    if os.path.exists(REMEMBERED):
        with open(REMEMBERED, encoding="utf-8") as f:
            last = f.read().strip()
    host, port = ask_until(f"IP address on the TV's screen{f' (return for {last})' if last else ''}: ",
                           lambda typed: tvtest.parse_tv(typed.strip() or last), "That isn't an address like 192.168.1.20.")
    print("Looking for the TV...", flush=True)
    tv = next((c for c in tvtest.find(host, port)[0] if c.proto == "DLNA"), None)
    if not tv:
        return print("The TV didn't answer. Scan its QR code again, turn any VPN off, and check the address.")
    with open(REMEMBERED, "w", encoding="utf-8") as f:
        f.write(host)
    item = ask_until("Address of the video's page in Jellyfin: ", tvtest.parse_page,
                     "That isn't a Jellyfin video page. Open a film or episode in Safari and copy the whole address.")
    remote = Remote(tv, item)
    print("Starting. This can take up to a minute...", flush=True)
    if not remote.start(lambda q: input(f"{q} [y/n] ").strip().lower().startswith("y")):
        problem = tvtest.link_problem(tvtest.server_media(item, "original")[0])
        return print("The TV couldn't play it" + (f": {problem}." if problem else "."))
    print("Playing. " + HELP)
    while True:
        command = parse(input("> "))
        if command and command[0] == "quit":
            return print("Left playing. Run this again to start something else.")
        print(remote.do(command) if command else HELP, flush=True)
        if command and command[0] == "stop":
            return


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print()
