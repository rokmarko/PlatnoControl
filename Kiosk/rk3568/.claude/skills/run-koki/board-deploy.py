#!/usr/bin/env python3
"""
Push build output onto the REAL KoKi. The board pulls over HTTP from a
server this script runs for the duration of the call, and is driven over the
UART2 debug console (same transport as board-console.py).

    board-deploy.py boot [--reboot]       DISABLED - see below
    board-deploy.py modules               /lib/modules/<ver> replaced wholesale
    board-deploy.py push LOCAL REMOTE     any single file
    board-deploy.py slot [0|1]            show, or set, boot-active (rollback)

Boot layout (board/koki/genimage.cfg, u-boot-default.env): slot A is
mmcblk<boot-dev>p4 (root-0), slot B p5 (root-1), each a whole SquashFS root
built by BuildSys.rk/GlobalBuild.rk with the FIT at /boot/image.itb. U-Boot
boots p(boot-active + 4) and Linux mounts the same partition as root.

'boot' used to dd boot.image (a SquashFS holding only image.itb) into the
inactive slot. Under the new layout that would replace a root filesystem with
a kernel-only image, so it refuses until it is taught to deploy a BuildSys
root image. 'slot 0' (or 1) still flips boot-active for rollback.

The image is streamed straight from wget into dd and never lands in tmpfs -
the bench board has a RAM fault that corrupts large buffers after GPU loads.
"""
import argparse, functools, hashlib, http.server, os, socketserver
import sys, tarfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from console import Console, login, log  # noqa: E402
from board_io import SerialTransport, capture, host_ip_for  # noqa: E402

ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUT = os.environ.get("OUTPUT_DIR") or next(
    (d for d in (os.path.join(ROOT, "output-koki"), os.path.join(ROOT, "output-nesisv"))
     if os.path.isdir(d)), os.path.join(ROOT, "output-koki"))
IMAGES = os.path.join(OUT, "images")
WORK = os.environ.get("KOKI_WORK",
                      os.path.join(os.environ.get("TMPDIR", "/tmp"), "koki-driver"))


# ------------------------------------------------------------- http ----------
class _Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


class Server:
    """Serves one staging directory on an ephemeral port, in a thread."""

    def __init__(self, directory):
        h = functools.partial(_Quiet, directory=directory)
        socketserver.TCPServer.allow_reuse_address = True
        self.httpd = socketserver.ThreadingTCPServer(("0.0.0.0", 0), h)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


def stage(files):
    """Symlink {name: path} into a fresh staging dir; return the dir."""
    d = os.path.join(WORK, "serve")
    os.makedirs(d, exist_ok=True)
    for f in os.listdir(d):
        os.unlink(os.path.join(d, f))
    for name, path in files.items():
        os.symlink(os.path.abspath(path), os.path.join(d, name))
    return d


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


# ------------------------------------------------------------ board ----------
def sh(c, cmd, timeout=None):
    out = capture(c, cmd, timeout=timeout)
    return out.strip()


def board_url(c, srv):
    return f"http://{host_ip_for(c)}:{srv.port}"


def env(c, name, default=None):
    v = sh(c, f"fw_printenv -n {name} 2>/dev/null || true")
    return v if v else default


def cmd_slot(c, a):
    dev = env(c, "boot-dev", "1")
    act = env(c, "boot-active", "0")
    if a.slot is not None:
        sh(c, f"fw_setenv boot-active {a.slot}")
        act = env(c, "boot-active")
    print(f"boot-dev={dev} boot-active={act} -> next boot from "
          f"/dev/mmcblk{dev}p{int(act) + 4} (slot {'AB'[int(act)]})")
    return 0


def cmd_boot(c, a):
    raise RuntimeError(
        "deploy is disabled: the A/B slots are now SquashFS roots (p4/p5) "
        "from BuildSys.rk/GlobalBuild.rk, and boot.image is kernel-only - "
        "writing it there would leave the slot without a root filesystem")
    img = os.path.join(IMAGES, "boot.image")
    size = os.path.getsize(img)
    digest = sha256(img)
    log(f"boot.image {size} bytes, sha256 {digest[:16]}..., "
        f"built {time.ctime(os.path.getmtime(img))}")

    dev = env(c, "boot-dev", "1")
    act = int(env(c, "boot-active", "0"))
    tgt = 1 - act
    part = f"/dev/mmcblk{dev}p{tgt + 1}"
    pname = os.path.basename(part)

    # Refuse anything that is not a sane, unmounted boot slot.
    psize = int(sh(c, f"cat /sys/class/block/{pname}/size")) * 512
    if psize < size:
        raise RuntimeError(f"{part} is {psize} bytes, boot.image needs {size}")
    if sh(c, f"grep -c '^{part} ' /proc/mounts || true") != "0":
        raise RuntimeError(f"{part} is mounted - not a boot slot?")
    if part in sh(c, "cat /proc/cmdline"):
        raise RuntimeError(f"{part} is the running root= - refusing")

    srv = Server(stage({"boot.image": img}))
    try:
        url = board_url(c, srv)
        log(f"slot {'AB'[act]} active -> writing slot {'AB'[tgt]} ({part}) from {url}")
        t0 = time.time()
        sh(c, f"wget -q -O - {url}/boot.image | dd of={part} bs=1M 2>/dev/null && sync",
           timeout=600)
        log(f"written in {time.time() - t0:.0f}s, verifying")
    finally:
        srv.close()

    got = sh(c, f"head -c {size} {part} | sha256sum | cut -d' ' -f1", timeout=300)
    if got != digest:
        raise RuntimeError(f"read-back mismatch on {part}: {got} != {digest}; "
                           f"boot-active left at {act}")
    sh(c, f"fw_setenv boot-active {tgt}")
    if env(c, "boot-active") != str(tgt):
        raise RuntimeError("fw_setenv did not stick")
    log(f"verified; boot-active={tgt}. Roll back with: board-deploy.py slot {act}")

    if a.reboot:
        t0 = time.time()
        c.send("reboot")
        c.expect(r"koki login: ", timeout=240)
        log(f"back at login in {time.time() - t0:.0f}s")
        login(c)
        print(sh(c, "uname -v; cat /proc/cmdline"))
    else:
        log("not rebooted - run 'driver.sh reboot'")
    return 0


def cmd_modules(c, a):
    base = os.path.join(OUT, "target", "lib", "modules")
    vers = sorted(os.listdir(base))
    if len(vers) != 1:
        raise RuntimeError(f"expected one kernel version in {base}, got {vers}")
    ver = vers[0]
    tgz = os.path.join(WORK, "modules.tar.gz")
    os.makedirs(WORK, exist_ok=True)
    with tarfile.open(tgz, "w:gz") as t:
        t.add(os.path.join(base, ver), arcname=ver)
    log(f"modules {ver}: {os.path.getsize(tgz)} bytes packed")

    running = sh(c, "uname -r")
    if running != ver:
        log(f"WARNING: board runs {running}, deploying modules for {ver}")

    srv = Server(stage({"modules.tar.gz": tgz}))
    try:
        url = board_url(c, srv)
        # Extract beside, then swap: the old tree is replaced, not overlaid, so
        # no orphan .ko survives (they have panicked this board - see modcheck).
        sh(c, "rm -rf /lib/modules/.new && mkdir -p /lib/modules/.new && "
              # busybox tar here has no -z
              f"wget -q -O - {url}/modules.tar.gz | gunzip | tar -xf - -C /lib/modules/.new && "
              f"rm -rf /lib/modules/{ver} && mv /lib/modules/.new/{ver} /lib/modules/ && "
              "rmdir /lib/modules/.new && sync", timeout=300)
    finally:
        srv.close()
    n = sh(c, f"find /lib/modules/{ver} -name '*.ko*' | wc -l")
    log(f"/lib/modules/{ver} replaced, {n} modules; reboot to load them")
    return 0


def cmd_push(c, a):
    if not os.path.isfile(a.local):
        raise RuntimeError(f"no such file: {a.local}")
    name = os.path.basename(a.local)
    srv = Server(stage({name: a.local}))
    try:
        url = board_url(c, srv)
        dst = a.remote.rstrip("/") + "/" + name if a.remote.endswith("/") else a.remote
        sh(c, f"wget -q -O {dst}.part {url}/{name} && mv {dst}.part {dst} && sync",
           timeout=600)
    finally:
        srv.close()
    got = sh(c, f"sha256sum {dst} | cut -d' ' -f1")
    if got != sha256(a.local):
        raise RuntimeError(f"{dst}: sha256 mismatch after copy")
    log(f"{a.local} -> {dst} ok")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", default=os.environ.get("KOKI_PORT", "/dev/ttyACM0"))
    ap.add_argument("--baud", type=int, default=1500000)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("boot"); p.add_argument("--reboot", action="store_true")
    sub.add_parser("modules")
    p = sub.add_parser("push"); p.add_argument("local"); p.add_argument("remote")
    p = sub.add_parser("slot"); p.add_argument("slot", nargs="?", choices=["0", "1"])
    a = ap.parse_args()

    t = SerialTransport(a.port, a.baud)
    try:
        c = Console(t, None, 60)
        login(c)
        return {"boot": cmd_boot, "modules": cmd_modules,
                "push": cmd_push, "slot": cmd_slot}[a.cmd](c, a)
    except RuntimeError as e:
        log(f"ERROR: {e}")
        return 1
    finally:
        t.close()


if __name__ == "__main__":
    sys.exit(main())
