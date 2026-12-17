"""
Shared expect-style console protocol for the Nesis V shell, used by both
qemu-console.py (emulated) and board-console.py (real hardware over UART2).

The board and the QEMU image run the same Buildroot userspace, so the login
dance and the command/marker protocol are identical; only the transport
differs.  A transport is any object with .read_some() -> bytes and
.write(bytes).
"""
import re, sys, time

# Split so the marker inside the echoed command line does NOT match the pattern
# we wait for - otherwise every expect() matches the shell's echo of the command
# instead of its output, and every result comes back one command late.
BEGIN_SEND = '__NESIS""V_BEGIN__'
BEGIN_RX = r"__NESISV_BEGIN__\r?\n"
MARK_SEND = '__NESIS""V_DONE__'
MARK_RX = r"__NESISV_DONE__ rc=(\d+)"
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def log(msg):
    print(f"[console] {msg}", file=sys.stderr, flush=True)


class Console:
    def __init__(self, transport, logfile, timeout):
        self.t = transport
        self.buf = ""
        self.log = logfile
        self.timeout = timeout

    def expect(self, pattern, timeout=None):
        """Consume up to and including the first match; return (text, match)."""
        deadline = time.time() + (timeout or self.timeout)
        rx = re.compile(pattern)
        while True:
            m = rx.search(self.buf)
            if m:
                out, self.buf = self.buf[:m.start()], self.buf[m.end():]
                return out, m
            if time.time() > deadline:
                raise RuntimeError(f"timeout waiting for {pattern!r}; "
                                   f"last 400 chars:\n{self.buf[-400:]}")
            chunk = self.t.read_some()
            if not chunk:
                continue
            text = chunk.decode("utf-8", "replace")
            if self.log:
                self.log.write(text)
                self.log.flush()
            self.buf += text

    def send(self, line):
        self.t.write((line + "\n").encode())


def login(c):
    """Get to a root shell prompt from wherever the console currently is."""
    c.send("")
    out, m = c.expect(r"nesis-v login: |\n# |\r# |\[bluetooth\]# ", timeout=30)
    if "bluetooth" in m.group(0):
        # Someone left bluetoothctl running on the console; leave it.
        c.send("quit")
        out, m = c.expect(r"\n# |\r# ", timeout=30)
    if "login:" in m.group(0):
        # Root has an empty password (BR2_TARGET_GENERIC_ROOT_PASSWD=""), so
        # login lets us straight in with no password prompt.
        c.send("root")
        c.expect(r"\n# |\r# ", timeout=30)


def run_commands(c, cmds, timeout=None):
    """Run each command, print '### CMD/### RC' blocks, return worst rc."""
    rc = 0
    for cmd in cmds:
        print(f"### CMD: {cmd}", flush=True)
        # BEGIN marker swallows the console's echo of the command (which wraps
        # at the tty width, so it is not reliably one line)
        c.send(f'echo "{BEGIN_SEND}"; {cmd}; echo "{MARK_SEND} rc=$?"')
        c.expect(BEGIN_RX, timeout=timeout)
        out, m = c.expect(MARK_RX, timeout=timeout)
        body = ANSI.sub("", out).replace("\r", "")
        print(body.strip("\n"), flush=True)
        print(f"### RC: {m.group(1)}", flush=True)
        rc = rc or int(m.group(1))
    return rc
