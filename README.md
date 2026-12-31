# AllPlay

Play your Jellyfin library on TVs that Jellyfin can't cast to by itself, such as hotel TVs, from an iPhone or iPad. The TV
gets the video straight from your server, so the server must be reachable from the internet.

It works with DLNA so far. LeBo's (乐播) own protocol is written but has not been tried on a real TV.

## Putting a TV in Jellyfin's cast menu

**On the server** (Jellyfin 12), once. This is needed for video that has to be converted, and for subtitles:

1. In the dashboard, add this plugin repository:
   `https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/manifest.json`
2. Install **AllPlay** from the catalogue and restart Jellyfin.

**On an iPad or iPhone** on the TV's network, in [a-Shell](https://apps.apple.com/app/a-shell/id1473805438) (free), once:

```
curl -LO https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/tools/tvtest.py
curl -LO https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/tools/allplay.py
```

Then, whenever you want to watch, run `python3 allplay.py` and keep it on the screen. Pick **AllPlay TV** in Jellyfin's cast
menu, on that device or another one, and play something.

If a-Shell is closed or the device locks, the TV goes on, but the controls and your place in the video wait until it is back.

## Finding out how another app casts

The plugin's settings page in the dashboard has a test that notes, for 15 minutes, how apps and TVs ask your server for
videos. It shows what an app such as SenPlayer gives a TV, and changes nothing about playback. The report leaves out logins,
addresses and the names of videos.

## Testing a TV

1. In AltStore, add the source `https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/apps.json` and
   install **AllPlay Test**. SideStore works too.
2. Join the same Wi-Fi as the TV, and pair with it if it shows a QR code. Turn any VPN off.
3. Open the app and allow it to use the local network. Pick the TV, or type the IP from its screen.
4. To check your server as well, open a video from your library in Safari and paste the page's address.
5. Tap **Run test** and watch the TV. Then run the lock test, and copy the report.

The report leaves out your server's address.

### Without installing the test app

The same test runs as a script in [a-Shell](https://apps.apple.com/app/a-shell/id1473805438), a free app from the App
Store. In a-Shell, run these one at a time:

```
curl -LO https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/tools/tvtest.py
python3 tvtest.py
```

Allow a-Shell to use the local network when iOS asks, and keep it open during the test.

## Playing a video from the script

Without signing in to Jellyfin, this plays a film or episode on a DLNA TV and works as a simple remote. It needs the `tvtest.py`
from above in the same folder.

```
curl -LO https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/tools/play.py
python3 play.py
```

It doesn't save your place in Jellyfin, and it can't choose subtitles or audio tracks.
