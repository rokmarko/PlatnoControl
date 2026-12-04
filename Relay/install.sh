#!/bin/bash
# Installs the Platno LAN relay as a systemd user service that runs straight from
# this folder (no copy), so a `git pull` here updates it after a restart.
#
#   ./install.sh               install or update; keeps the token already installed
#   ./install.sh --token SECRET  set the phone token ("LAN token" in the app)
#   ./install.sh --uninstall   stop and remove the service
#
# Run it as the kiosk user, not with sudo.
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
NAME=platno-relay
UNIT="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$NAME.service"
PORT=8765

[ "$(id -u)" -ne 0 ] || { echo "Run as the kiosk user, not root." >&2; exit 1; }

if [ "${1:-}" = --uninstall ]; then
    systemctl --user disable --now "$NAME" 2>/dev/null || true
    rm -f "$UNIT"
    systemctl --user daemon-reload
    echo "Removed $NAME."
    exit 0
fi

# Token: from --token, else the one in the installed unit, else empty.
TOKEN=""
if [ "${1:-}" = --token ]; then
    TOKEN="${2?--token needs a value}"
elif [ -f "$UNIT" ]; then
    TOKEN=$(sed -n 's/^Environment=PLATNO_RELAY_TOKEN=//p' "$UNIT" | sed 's/%%/%/g')
fi

command -v python3 >/dev/null || { echo "python3 is missing." >&2; exit 1; }

# Fill in the template. systemd treats % as a specifier, so escape it; and stop
# bash 5.2+ from turning & in the replacement into the matched text.
shopt -u patsub_replacement 2>/dev/null || true
unit=$(<"$DIR/$NAME.service")
unit=${unit//@RELAY_DIR@/${DIR//%/%%}}
unit=${unit//@TOKEN@/${TOKEN//%/%%}}
mkdir -p "$(dirname "$UNIT")"
printf '%s\n' "$unit" >"$UNIT"
echo "Wrote $UNIT (runs $DIR/platno_relay.py)"

systemctl --user daemon-reload
systemctl --user enable "$NAME"
systemctl --user restart "$NAME"

# Start at boot, before anyone logs in. Often allowed without sudo.
if [ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" != yes ]; then
    loginctl enable-linger "$USER" 2>/dev/null || sudo loginctl enable-linger "$USER" ||
        echo "Could not enable linger: the relay starts only after login." >&2
fi

# Wait for the relay to answer.
for _ in $(seq 10); do
    if health=$(python3 -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:$PORT/health', timeout=1).read().decode())" 2>/dev/null); then
        echo "Relay is up: $health"
        [ -n "$TOKEN" ] && echo "Phone token is set: enter it as \"LAN token\" in the app." || true
        exit 0
    fi
    sleep 1
done
echo "Relay did not answer on port $PORT. Look at: journalctl --user -u $NAME -e" >&2
exit 1
