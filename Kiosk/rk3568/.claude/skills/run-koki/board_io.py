"""
Serial transport and command capture for the real KoKi console, shared by
board-console.py and board-deploy.py.
"""
import contextlib, io, time

from console import run_commands

try:
    import serial
except ImportError:
    raise SystemExit("pyserial missing: pip install pyserial (it is present on this host)")


class SerialTransport:
    def __init__(self, port, baud):
        self.s = serial.Serial(port, baud, timeout=0.2)
        time.sleep(0.2)
        self.s.reset_input_buffer()

    def read_some(self):
        return self.s.read(4096)

    def write(self, data):
        self.s.write(data)
        self.s.flush()

    def close(self):
        self.s.close()


def capture(c, cmd, timeout=None):
    """Run one command and return its stdout, raising on a non-zero rc."""
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = run_commands(c, [cmd], timeout=timeout)
    body = buf.getvalue().split("\n", 1)[1]
    body = body[:body.rindex("### RC:")].rstrip("\n")
    if rc:
        raise RuntimeError(f"{cmd!r} failed (rc={rc}): {body}")
    return body


def board_ip(c):
    """The board's first global IPv4 address (eth0 or eth1, whichever has one)."""
    ip = capture(c, "ip -4 -o addr show scope global | "
                    "sed -n '1s/.* inet \\([0-9.]*\\).*/\\1/p'").strip()
    if not ip:
        raise RuntimeError("board has no global IPv4 address")
    return ip


def host_ip_for(c):
    """This host's address on the route to the board."""
    import re, subprocess
    r = subprocess.run(["ip", "-4", "route", "get", board_ip(c)],
                       capture_output=True, text=True, check=True).stdout
    return re.search(r"\bsrc (\S+)", r).group(1)
