# Platno LAN link

Lets the Android app (Platno Control) control `screen.php` on the kiosk directly over the local
network and show a live copy of the screen, without VNC and without waiting for the server.

```
 phone (app)                                 kiosk PC (Linux, Firefox kiosk)
 ┌───────────────────────┐                   ┌─────────────────────────────────────────┐
 │ remote.php WebView    │── HTTPS ─────────►│ platno.hozana.si  (unchanged, fallback) │
 │   lan_bridge.js ──┐   │                   │        ▲ poll_remote_command            │
 │                   ▼   │   ws://ip:8765    │        │                                │
 │ preview WebView       │◄─────────────────►│ platno_relay.py ◄──ws://127.0.0.1──► screen.php
 │   mirror.html         │  commands ►       │   (systemd user service)   + platno-screen-lan.user.js
 └───────────────────────┘  ◄ DOM/css/state  └─────────────────────────────────────────┘
```

* A page in Firefox (even with a userscript) **cannot accept incoming connections**, so a tiny relay
  (`platno_relay.py`, Python 3 standard library only) runs on the kiosk. Both sides connect *out* to it.
* Every command is still also sent through remote.php → server. The screen runs the LAN copy at once and
  skips the server's echo of it (matched by command + payload, within 30 s). If the relay or the Wi-Fi is
  down the server path still works; if the internet is down the LAN path still works.
* The phone's preview is a **DOM mirror**: the userscript sends a cleaned copy of the visible page
  (no scripts, hidden parts removed, images inlined as data URLs) plus the page's CSS; `mirror.html`
  renders it at the kiosk's resolution and scales it to fit. Crisp text, a few KB per change.

## One-time kiosk setup

1. Install the relay as a user service, as the kiosk user (not with sudo). It runs straight from
   this folder, so keep the folder where it is; after a `git pull`, run the script again (or
   `systemctl --user restart platno-relay`).

   ```sh
   ./install.sh                  # install or update, keeps the current token
   ./install.sh --token SECRET   # optional: phone token, same as "LAN token" in the app
   ./install.sh --uninstall      # remove
   ```

   It writes `~/.config/systemd/user/platno-relay.service` from the template in this folder,
   enables and starts it, turns on linger (start at boot, before login) and checks
   `http://127.0.0.1:8765/health` (`ok screen=0 phones=0`). If you move the folder, run it again.

2. Firewall (if enabled): allow TCP 8765 from the LAN, e.g. `sudo ufw allow from 192.168.0.0/16 to any port 8765 proto tcp`.

3. Tampermonkey: install `Script/platno-screen-lan.user.js` and **remove/disable** the old
   `platno-remote.user.js` (both would poll the server). Reload `screen.php`;
   `curl http://127.0.0.1:8765/health` should now show `screen=1`.
   If it stays `screen=0`, open the browser console on screen.php: a Content-Security-Policy
   error about `connect-src` means Tampermonkey must be allowed to relax the page's CSP
   (Tampermonkey → Settings → Config mode *Advanced* → *Modify existing CSP headers* → *Remove entirely*).

4. App: Settings → Kiosk IP, Preview **LAN mirror**. Done: the green dot in the preview's corner
   means phone, relay and screen are all connected (orange = relay ok, screen.php not connected;
   red = relay unreachable).

Optional token: `./install.sh --token ...` and "LAN token" in the app, set to the same value. Only phones need it; the userscript needs no change (the screen is accepted only from the kiosk
itself with platno's Origin).

Nothing needs a human after this: systemd restarts the relay, the userscript and the mirror reconnect
forever with back-off (max 15 s), and a reloaded screen re-sends its CSS and DOM.

## Security

* Only a client on the kiosk itself (127.0.0.1) whose Origin is `https://platno.hozana.si` may be the
  *screen* (`--screen-origin` to change).
* A browser *phone* is only accepted from the relay's own `mirror.html` (same Origin), so other web pages
  a phone visits cannot send commands. Non-browser clients have no Origin; use the token if the LAN is
  not trusted.

## Protocol (JSON text frames on `ws://<kiosk>:8765/ws`)

| direction | message |
|---|---|
| any → relay | `{"type":"hello","role":"screen"\|"phone","token":"…"}` (first frame; token checked for phones only) |
| phone → screen | `{"type":"command","id":"…","command":"song\|toggle\|page_down\|page_up\|special","payload":"…"}`; same `command`/`payload` as the server's `poll_remote_command` |
| phone → screen | `{"type":"command","id":"…","command":"settings","payload":"{\"fontSize\":80,…}"}`: LAN only. Payload is a JSON object with any of `fontSize fontFamily textColor bgColor paddingLeft paddingRight paddingBottom caps showChords blankBlack autoFontSize bgMode scrollMs`; the userscript sets them through screen.php's settings form (same events as a person), so the page saves them in `platno_settings` and re-flows the text. `scrollMs` (0–2000, duration of one lyrics scroll step) is the userscript's own: it goes to the screen's localStorage `platno_scroll_ms` |
| screen → phones | `{"type":"ack"\|"nack","id":"…"}` |
| screen → phones | `{"type":"css","url":…,"text":…,"links":[…]}` / `{"type":"dom","html":…,"root":{class,style},"body":{class,style},"w":…,"h":…}` / `{"type":"state","song":…,"title":…,…}` |
| screen → phones | `{"type":"settings","values":{…},"limits":{"fontSize":[20,200],…},"fonts":[[value,label],…],"bgModes":[[value,label],…],"userBg":bool,"sysBg":bool}`: the editable settings, sent on connect and after every change (also ones made on the screen itself) |
| screen → phones | `{"type":"scroll","y":…,"x":…,"els":{"<msid>":[top,left]}}`: scroll positions, sent separately (≤ every 50 ms) because scrolling changes no DOM; `msid` is the `data-msid` the snapshot puts on every scrollable element |
| relay → phone | `{"type":"status","screen":true\|false}`; on connect the last css/state/settings/dom/scroll are replayed. Any other screen message is forwarded to the phones as is |
| relay → screen | `{"type":"replaced"}` (another screen.php took over; the old one waits 60 s) |
| any ↔ relay | `{"type":"ping"}` → `{"type":"pong"}` (app-level keepalive; the relay also sends WS pings) |

HTTP: `GET /mirror.html` (phone page), `GET /health`.

Debug: `screen.php?lan=0` disables the LAN part of the userscript; `platno_relay.py -v` logs dropped connections.

## Why not WebRTC?

* **Video** (WebRTC screen capture) needs `getDisplayMedia`, which in Firefox always shows a
  screen-share picker. It cannot be accepted reliably without a person, which breaks unattended kiosk
  operation. A video stream would also be heavier and blurrier than mirrored text.
* **DataChannel** would work peer-to-peer, but every (re)connect needs a signaling channel. That means
  this relay or the platno server anyway, plus Firefox tweaks for mDNS ICE candidates. On a LAN a plain
  WebSocket to the relay does the same job with fewer moving parts.
