#!/usr/bin/env python3
"""
Boot the built Nesis V kernel + rootfs under qemu-system-aarch64 -M virt and
drive the serial console programmatically.  Use this when the board is not
attached; for the real thing see board-console.py.

There is no RK3568 machine model in QEMU, so this is NOT a board simulation:
peripherals are virtio/PL011, and nesis-v.dtb is not used (QEMU generates its
own DT for -M virt).  What it does prove, without hardware:
  * the kernel built by buildroot boots to userspace,
  * the rootfs.ext4 mounts and init/rcS runs to a login prompt,
  * target binaries actually execute (aarch64 userspace is sane),
  * anything you can check from a shell: /proc, /sys, kernel config, modules.

Usage (normally via driver.sh):
    qemu-console.py --images DIR --work DIR [--timeout N] [cmd ...]
"""
import argparse, os, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from console import Console, login, run_commands, log  # noqa: E402

DOCKER_IMAGE = "nesisv-qemu:latest"


def build_docker_image():
    have = subprocess.run(["docker", "image", "inspect", DOCKER_IMAGE],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if have.returncode == 0:
        return
    log(f"building {DOCKER_IMAGE} (one-off, needs network)")
    df = "FROM alpine:3.21\nRUN apk add --no-cache qemu-system-aarch64\n"
    p = subprocess.run(["docker", "build", "-t", DOCKER_IMAGE, "-"],
                       input=df.encode(), stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT)
    if p.returncode != 0:
        sys.exit(p.stdout.decode())


def qemu_argv(work):
    return [
        "docker", "run", "--rm", "-i", "-v", f"{work}:/work", "-w", "/work",
        DOCKER_IMAGE,
        "qemu-system-aarch64",
        "-M", "virt",
        # NOT cortex-a72: the toolchain targets cortex-a55 (ARMv8.2 + LSE
        # atomics), and ARMv8.0 cores SIGILL in target userspace (dbus-daemon
        # dies with "Illegal instruction").  "max" has everything.
        "-cpu", "max",
        "-smp", "4", "-m", "2048",
        "-nographic", "-no-reboot",
        "-kernel", "Image",
        "-drive", "file=rootfs-qemu.ext4,format=raw,if=none,id=hd0",
        "-device", "virtio-blk-pci,drive=hd0",
        "-append", "root=/dev/vda rootwait rw console=ttyAMA0 loglevel=4",
    ]


class PipeTransport:
    def __init__(self, proc):
        self.p = proc

    def read_some(self):
        if self.p.poll() is not None:
            raise RuntimeError(f"qemu exited (rc={self.p.returncode})")
        chunk = os.read(self.p.stdout.fileno(), 65536)
        if not chunk:
            time.sleep(0.05)
        return chunk

    def write(self, data):
        self.p.stdin.write(data)
        self.p.stdin.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--images", required=True, help="buildroot images/ dir")
    ap.add_argument("--work", required=True, help="scratch dir for the VM copy")
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("cmds", nargs="*")
    a = ap.parse_args()

    build_docker_image()
    os.makedirs(a.work, exist_ok=True)

    # Fresh copy every run: the VM mounts it rw, and we never want to touch the
    # image buildroot just produced.
    for src, dst in (("Image", "Image"), ("rootfs.ext4", "rootfs-qemu.ext4")):
        s = os.path.join(a.images, src)
        if not os.path.exists(s):
            sys.exit(f"missing {s} - run 'driver.sh image' first")
        shutil.copyfile(s, os.path.join(a.work, dst))

    logpath = os.path.join(a.work, "boot.log")
    rc = 0
    with open(logpath, "w") as logf:
        p = subprocess.Popen(qemu_argv(a.work), stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        c = Console(PipeTransport(p), logf, a.timeout)
        try:
            t0 = time.time()
            c.expect(r"nesis-v login: ")
            log(f"reached login prompt in {time.time()-t0:.0f}s")
            if a.cmds:
                login(c)
                rc = run_commands(c, a.cmds)
                c.send("poweroff")
                try:
                    c.expect(r"reboot: Power down|System halted", timeout=60)
                except RuntimeError:
                    pass
        finally:
            p.terminate()
            try:
                p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                p.kill()
    log(f"console log: {logpath}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
