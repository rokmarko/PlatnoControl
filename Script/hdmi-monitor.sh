#!/bin/bash
# Kiosk for the projector. Every 5 s it looks for a second display (the projector).
# Once there is one, it opens screen.php full screen on it in Firefox and serves a
# view-only copy of that display over VNC/noVNC. If the projector goes away or
# changes resolution/position, everything is stopped (and restarted if needed).
#
# Needs: xrandr, wmctrl, x11vnc, novnc. Runs in an X11 session (not Wayland).

export DISPLAY="${DISPLAY:-:0}"

SCAN_INTERVAL=5
RESTART_DELAY=30
URL="https://platno.hozana.si/screen.php"
NOVNC=/usr/share/novnc/utils/novnc_proxy
VNC_PORT=5901
# Own profile: with --no-remote Firefox won't start next to another instance that
# uses the default profile. Not a hidden dir, so snap Firefox can use it.
FF_PROFILE="$HOME/firefox-kiosk-profile"

if [ -z "${XAUTHORITY:-}" ]; then
    for f in "$HOME/.Xauthority" /run/user/"$(id -u)"/xauth_*; do
        [ -r "$f" ] && { export XAUTHORITY="$f"; break; }
    done
fi

log() { echo "$(date '+%F %T') $*" >&2; }   # stderr: keeps it out of $(find_projector)

# Prints "NAME WxH+X+Y" of the projector: the first connected output that is not
# the main screen (the primary output, or else the first connected one).
# A projector that is connected but switched off is turned on right of the main screen.
find_projector() {
    local xr main name geom
    xr=$(xrandr --query 2>/dev/null) || return 1
    main=$(awk '$2 == "connected" && $3 == "primary" {print $1; exit}' <<<"$xr")
    [ -n "$main" ] || main=$(awk '$2 == "connected" {print $1; exit}' <<<"$xr")
    read -r name geom < <(awk -v main="$main" '$2 == "connected" && $1 != main {
        for (i = 3; i <= NF; i++) if ($i ~ /^[0-9]+x[0-9]+\+[0-9]+\+[0-9]+$/) { print $1, $i; exit }
        print $1; exit }' <<<"$xr")
    [ -n "$name" ] || return 1
    if [ -z "$geom" ]; then
        log "$name is connected but off -> turning it on right of $main"
        xrandr --output "$name" --auto --right-of "$main"
        return 1   # picked up with its geometry on the next scan
    fi
    echo "$name $geom"
}

firefox_pids() { pgrep -f -- "--profile $FF_PROFILE"; }

# Moves the kiosk window to x,y ($1,$2) and makes it full screen there.
place_firefox() {
    local id i
    for i in $(seq 30); do
        id=$(wmctrl -lp | awk -v pids=" $(firefox_pids | tr '\n' ' ') " \
            'index(pids, " " $3 " ") {print $1; exit}')
        [ -n "$id" ] && break
        sleep 1
    done
    [ -n "$id" ] || { log "kiosk window not found, it stays where Firefox put it"; return 1; }
    wmctrl -ir "$id" -b remove,fullscreen
    wmctrl -ir "$id" -e "0,$1,$2,-1,-1"
    wmctrl -ir "$id" -b add,fullscreen
}

VNC_PID="" NOVNC_PID="" CURRENT=""

start_all() {   # $1 = output name, $2 = WxH+X+Y
    local x y
    IFS=+ read -r _ x y <<<"$2"
    log "projector $1 at $2 -> starting kiosk"
    mkdir -p "$FF_PROFILE"
    # setsid: own process group per service, so stop_all can kill it whole
    setsid firefox --kiosk --no-remote --profile "$FF_PROFILE" --new-window "$URL" &
    place_firefox "$x" "$y"
    setsid x11vnc -display "$DISPLAY" -clip "$2" -viewonly -forever -shared -scale 0.3 \
        -rfbport "$VNC_PORT" -nopw &
    VNC_PID=$!
    sleep 2   # let x11vnc open its port before the proxy connects
    setsid "$NOVNC" --vnc "localhost:$VNC_PORT" &
    NOVNC_PID=$!
    CURRENT="$1 $2"
}

stop_all() {
    log "stopping kiosk ($1)"
    local pid
    for pid in $VNC_PID $NOVNC_PID; do kill -TERM -- "-$pid" 2>/dev/null; done
    pkill -TERM -f -- "--profile $FF_PROFILE"
    sleep 1
    for pid in $VNC_PID $NOVNC_PID; do kill -KILL -- "-$pid" 2>/dev/null; done
    pkill -KILL -f -- "--profile $FF_PROFILE"
    VNC_PID="" NOVNC_PID="" CURRENT=""
}

all_alive() {
    firefox_pids >/dev/null       || { log "firefox is not running"; return 1; }
    kill -0 "$VNC_PID" 2>/dev/null   || { log "x11vnc is not running"; return 1; }
    kill -0 "$NOVNC_PID" 2>/dev/null || { log "novnc_proxy is not running"; return 1; }
}

trap '[ -n "$CURRENT" ] && stop_all "script exiting"; exit 0' INT TERM

[ "${XDG_SESSION_TYPE:-}" = wayland ] &&
    log "WARNING: Wayland session - x11vnc and window placement need an X11 session"

while true; do
    projector=$(find_projector)
    if [ -z "$projector" ]; then
        [ -n "$CURRENT" ] && stop_all "projector gone"
    elif [ "$projector" != "$CURRENT" ]; then
        [ -n "$CURRENT" ] && stop_all "projector changed to $projector"
        start_all $projector
    elif ! all_alive; then
        # wait before the restart, so a service that always fails doesn't spin
        stop_all "a service exited"
        sleep "$RESTART_DELAY"
    fi
    sleep "$SCAN_INTERVAL"
done
