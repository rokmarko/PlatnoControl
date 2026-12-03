# Platno screen userscript

`platno-screen-lan.user.js` is a Tampermonkey script for `https://platno.hozana.si/screen.php`,
running in Firefox on the kiosk PC. It:

- runs remote commands sent by the Platno Control app directly over the local network (through
  the relay in [`relay/`](relay/)), so the screen reacts at once and works without internet;
- sends a live copy of the screen to the app's preview (no VNC needed);
- keeps polling the server as a fallback, and skips commands it already got over the LAN;
- always starts with an empty screen (the last song is not restored after a reload).

## Install

1. In Firefox, install [Tampermonkey](https://www.tampermonkey.net/).
2. Open this link and click **Install**:

   https://raw.githubusercontent.com/rokmarko/PlatnoControl/main/ScreenJs/platno-screen-lan.user.js

3. Disable or remove the old **Platno - always-on remote poller** script if it is installed.
4. Set up the relay on the kiosk once: see [`relay/README.md`](relay/README.md).

## Updates

Tampermonkey checks the link above and updates the script on its own, but only when the
`@version` in the script header goes up. **Raise `@version` with every change you push to `main`.**

Tampermonkey checks once a day by default. To update right away, open the Tampermonkey dashboard
and use **Check for userscript updates**. You can make it check more often in Settings (*Script
Update*, *Check interval*).

## Settings

The constants at the top of the script, for example `LAN_URL`, `LAN_TOKEN` and the poll intervals.
Edits made in Tampermonkey are overwritten by the next update, so change them here in the repo
and raise `@version`. `screen.php?lan=0` turns the LAN part off for debugging.
