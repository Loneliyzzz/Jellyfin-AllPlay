# AllPlay

Play your Jellyfin library on TVs that Jellyfin can't cast to by itself, starting with the Chinese TVs and hotel
screens that use LeBo (乐播), from an iPhone or iPad.

**In development.** So far there is only a test app that finds out what a TV accepts.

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

Until the app exists, this plays a film or episode on a DLNA TV and works as a simple remote. It needs the `tvtest.py`
from above in the same folder.

```
curl -LO https://raw.githubusercontent.com/Loneliyzzz/Jellyfin-AllPlay/main/tools/play.py
python3 play.py
```

It doesn't save your place in Jellyfin, and it can't choose subtitles or audio tracks.
