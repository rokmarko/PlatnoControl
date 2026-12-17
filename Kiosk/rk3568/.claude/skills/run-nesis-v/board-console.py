#!/usr/bin/env python3
"""
Drive the REAL Nesis V over its UART2 debug console (default /dev/ttyUSB2 at
1500000 8N1 - the same port you would open with
`minicom -D /dev/ttyUSB2 -b 1500000`).

    board-console.py [--port DEV] [--baud N] [--timeout N] '<cmd>' ...
    board-console.py --watch [--timeout N]        # just tail the console
    board-console.py --screenshot panel.png       # grab /dev/fb0 off the panel

Prints one block per command:
    ### CMD: <cmd>
    <output>
    ### RC: <n>

Note: minicom (or any other reader) must be closed first - two processes on the
same tty steal each other's bytes.
"""
import argparse, os, socket, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from console import Console, login, run_commands, log  # noqa: E402
from board_io import SerialTransport, capture, host_ip_for  # noqa: E402


def screenshot(c, out):
    """Grab the panel's framebuffer.

    /dev/fb0 is DRM's fbdev emulation over the rockchip display pipeline, so
    this really is what the LVDS panel is showing - as long as nothing else
    holds DRM master.  An EGL/GBM app (kmscube, maplibre-egl-demo) takes
    master and scans out its own buffers; fb0 then still holds the *previous*
    contents, so a screenshot taken while such an app runs shows stale pixels.
    """
    from PIL import Image

    geom = capture(c, "cat /sys/class/graphics/fb0/virtual_size "
                      "/sys/class/graphics/fb0/bits_per_pixel").split()
    w, h = (int(x) for x in geom[0].split(","))
    bpp = int(geom[1])
    if bpp != 32:
        raise RuntimeError(f"only 32bpp framebuffers handled, got {bpp}")

    # The board streams fb0 into a TCP socket this host listens on, via
    # busybox nc. Exactly n bytes are read and then the socket is closed, which
    # is what ends nc on the board (it does not exit on stdin EOF by itself).
    n = w * h * 4
    lsock = socket.socket()
    lsock.bind(("0.0.0.0", 0))
    lsock.listen(1)
    lsock.settimeout(30)
    port = lsock.getsockname()[1]
    got = bytearray()

    def receive():
        conn, _ = lsock.accept()
        with conn:
            while len(got) < n:
                b = conn.recv(min(1 << 20, n - len(got)))
                if not b:
                    break
                got.extend(b)

    rx = threading.Thread(target=receive, daemon=True)
    rx.start()
    host = host_ip_for(c)
    log(f"capturing {w}x{h}x{bpp} from /dev/fb0 -> {host}:{port}")
    try:
        capture(c, f"head -c {n} /dev/fb0 | nc {host} {port}", timeout=60)
    except RuntimeError:
        pass                # nc exits non-zero when we close first; n decides
    rx.join(30)
    lsock.close()
    if len(got) != n:
        raise RuntimeError(f"framebuffer transfer short: {len(got)} of {n} bytes")
    data = bytes(got)

    out = os.path.abspath(out)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    img = Image.frombytes("RGBA", (w, h), data[:w * h * 4])
    b, g, r, _ = img.split()          # fb0 is BGRA (DRM XRGB8888, LE)
    Image.merge("RGB", (r, g, b)).save(out)
    print(out, flush=True)
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default=os.environ.get("NESISV_PORT", "/dev/ttyUSB2"))
    ap.add_argument("--baud", type=int, default=1500000)
    ap.add_argument("--timeout", type=int, default=60)
    ap.add_argument("--watch", action="store_true",
                    help="tail the console instead of running commands")
    ap.add_argument("--screenshot", metavar="PNG",
                    help="capture /dev/fb0 (the LVDS panel) to this PNG")
    ap.add_argument("--reboot", action="store_true",
                    help="reboot the board and wait for the login prompt")
    ap.add_argument("--log", default=None, help="also append the raw console to this file")
    ap.add_argument("cmds", nargs="*")
    a = ap.parse_args()

    t = SerialTransport(a.port, a.baud)
    logf = open(a.log, "a") if a.log else None
    try:
        if a.watch:
            log(f"tailing {a.port} for {a.timeout}s - ^C to stop")
            end = time.time() + a.timeout
            while time.time() < end:
                b = t.read_some()
                if b:
                    sys.stdout.write(b.decode("utf-8", "replace"))
                    sys.stdout.flush()
            return 0
        c = Console(t, logf, a.timeout)
        login(c)
        if a.screenshot:
            return screenshot(c, a.screenshot)
        if a.reboot:
            t0 = time.time()
            c.send("reboot")
            # U-Boot's own banner comes first; wait for userspace.
            c.expect(r"nesis-v login: ", timeout=max(a.timeout, 180))
            log(f"board back at the login prompt in {time.time()-t0:.0f}s")
            return 0
        if not a.cmds:
            log(f"root shell reachable on {a.port}")
            return 0
        return run_commands(c, a.cmds)
    finally:
        if logf:
            logf.close()
        t.close()


if __name__ == "__main__":
    sys.exit(main())
