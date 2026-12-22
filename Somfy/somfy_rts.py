#!/usr/bin/env python3
"""
Somfy RTS (e.g. Situo RTS Pure II) receive + transmit with a CC1101.

    somfy_rts.py rx [--pair]            decode frames, capture PROG (pairing)
    somfy_rts.py tx up|down|my|prog     send a command
    somfy_rts.py selftest               decoder/encoder test, no hardware

Wiring (CC1101 module is 3.3 V only), separate wires for RX and TX:
    CC1101 GDO2 -> SoC GPIO  (RX data, async serial out)
    CC1101 GDO0 <- SoC GPIO  (TX data, async serial in)
    SPI: MOSI/MISO/SCLK/CSN to a spidev bus

RX backends (--backend):
    gpiod   kernel-timestamped GPIO edges (libgpiod v2 python)   [default]
    pigpio  Raspberry Pi only (needs pigpiod)
    lirc    kernel pulse/space timings from /dev/lircN. Device tree:
                gpio-ir-receiver {
                    compatible = "gpio-ir-receiver";
                    gpios = <&gpio3 RK_PC2 GPIO_ACTIVE_HIGH>;
                    linux,rc-map-name = "rc-empty";
                };
            then: ir-keytable -s rc0 -p lirc     (use --invert if your
            polarity is the other way round)

TX is done from userspace: busy-wait timing on a gpiod output line,
SCHED_FIFO if run as root. Frames are repeated, so a rare glitch is harmless.

IMPORTANT: Somfy uses a rolling code. If you reuse the address of your
physical remote (captured with `rx --pair`), the motor's counter jumps ahead
and the real remote may stop working. Prefer `tx --new-remote prog` to create
a new virtual remote and pair that one to the motor.
"""
import argparse
import gc
import json
import os
import random
import struct
import time

T = 604                           # half-symbol, microseconds
SYNC_MIN, SYNC_MAX = 4000, 5300   # software-sync high pulse (nominal 4550)
NHALF = 112                       # 56 bits * 2
CTRL = {0x1: "MY", 0x2: "UP", 0x3: "MY+UP", 0x4: "DOWN", 0x5: "MY+DOWN",
        0x6: "UP+DOWN", 0x8: "PROG", 0x9: "SUN/FLAG", 0xA: "FLAG"}
COMMANDS = {"up": 0x2, "down": 0x4, "my": 0x1, "stop": 0x1, "prog": 0x8}


# ----------------------------------------------------------------- decode --
def parse_frame(raw):
    """raw: 7 on-air bytes -> dict, or None if the checksum fails."""
    dec = [raw[0]] + [raw[i] ^ raw[i - 1] for i in range(1, 7)]
    chk = 0
    for b in dec:
        chk ^= b ^ (b >> 4)
    if chk & 0xF:
        return None
    return {
        "key": dec[0],
        "ctrl": dec[1] >> 4,
        "rolling": (dec[2] << 8) | dec[3],
        # same numeric convention as the Pushstack Arduino sketch
        "address": (dec[4] << 16) | (dec[5] << 8) | dec[6],
    }


def halves_to_frame(hs):
    for invert in (False, True):
        bits = []
        for i in range(0, NHALF, 2):
            a, b = hs[i], hs[i + 1]
            if a == b:
                return None
            bits.append(1 if (a < b) != invert else 0)
        raw = bytes(int("".join(map(str, bits[i:i + 8])), 2)
                    for i in range(0, 56, 8))
        fr = parse_frame(raw)
        if fr:
            return fr
    return None


class RtsDecoder:
    """Feed (level, duration_us) of each completed pulse."""

    def __init__(self):
        self.state, self.hs = 0, []

    def _reset(self):
        self.state, self.hs = 0, []

    def feed(self, level, dur):
        if level == 1 and SYNC_MIN <= dur <= SYNC_MAX:
            self.state, self.hs = 1, []
            return None
        if self.state == 0:
            return None
        n = int(dur / T + 0.5)
        need = NHALF + 1 - len(self.hs)      # +1: low padding after sync
        if n < 1 or (n > 2 and need != 1):
            self._reset()
            return None
        self.hs += [level] * min(n, need)
        if len(self.hs) == NHALF + 1:
            hs = self.hs[1:]
            self._reset()
            return halves_to_frame(hs)
        return None


# ----------------------------------------------------------------- encode --
def build_frame(key, ctrl, rolling, addr):
    f = [key, ctrl << 4, rolling >> 8 & 0xFF, rolling & 0xFF,
         addr >> 16 & 0xFF, addr >> 8 & 0xFF, addr & 0xFF]
    c = 0
    for b in f:
        c ^= b ^ (b >> 4)
    f[1] |= c & 0xF
    for i in range(1, 7):
        f[i] ^= f[i - 1]
    return f


def frame_pulses(f, hw_sync, wakeup):
    """(level, us) list for one frame. level 1 = carrier on."""
    p = []
    if wakeup:
        p += [(1, 9415), (0, 89565)]
    for _ in range(hw_sync):
        p += [(1, 2416), (0, 2416)]
    p.append((1, 4550))
    seq = [0]                                  # low padding after sync
    for byte in f:
        for k in range(7, -1, -1):
            seq += [0, 1] if (byte >> k) & 1 else [1, 0]
    runs = []
    for lv in seq:
        if runs and runs[-1][0] == lv:
            runs[-1][1] += T
        else:
            runs.append([lv, T])
    p += [tuple(r) for r in runs]
    if p[-1][0] == 0:
        p[-1] = (0, p[-1][1] + 30415)
    else:
        p.append((0, 30415))
    return p


def transmission(f, repeats=2):
    p = frame_pulses(f, 2, True)
    for _ in range(repeats):
        p += frame_pulses(f, 7, False)
    return p


# ----------------------------------------------------------------- CC1101 --
SRES, SIDLE, SRX, STX, SFRX = 0x30, 0x36, 0x34, 0x35, 0x3A
VERSION, RSSI, MARCSTATE = 0x31, 0x34, 0x35
HIZ, SERIAL_OUT = 0x2E, 0x0D


class CC1101:
    def __init__(self, bus=0, dev=0, speed=1_000_000):
        import spidev
        self.spi = spidev.SpiDev()
        self.spi.open(bus, dev)
        self.spi.max_speed_hz = speed
        self.spi.mode = 0

    def strobe(self, cmd):
        return self.spi.xfer2([cmd])[0]

    def write(self, addr, val):
        self.spi.xfer2([addr & 0x3F, val & 0xFF])

    def status(self, addr):
        return self.spi.xfer2([addr | 0xC0, 0])[1]

    def rssi_dbm(self):
        r = self.status(RSSI)
        return (r - 256) / 2 - 74 if r >= 128 else r / 2 - 74

    def setup(self, freq_hz, gdo0, gdo2):
        """Configure OOK async serial. gdo0/gdo2: IOCFG values."""
        self.strobe(SRES)
        time.sleep(0.02)
        ver = self.status(VERSION)
        if ver in (0x00, 0xFF):
            raise RuntimeError("CC1101 not responding (VERSION=0x%02X); "
                               "check wiring / SPI" % ver)
        f = int(round(freq_hz * 65536 / 26e6))
        regs = {
            0x00: gdo2, 0x02: gdo0,   # IOCFG2 / IOCFG0
            0x07: 0x00,               # PKTCTRL1
            0x08: 0x32,               # PKTCTRL0 async serial mode
            0x0B: 0x06,               # FSCTRL1
            0x0D: (f >> 16) & 0xFF, 0x0E: (f >> 8) & 0xFF, 0x0F: f & 0xFF,
            0x10: 0xF6,               # MDMCFG4  ~58 kHz BW
            0x11: 0x0B,               # MDMCFG3  ~1.65 kBaud
            0x12: 0x30,               # MDMCFG2  OOK, no sync
            0x13: 0x00, 0x14: 0x00,   # MDMCFG1/0
            0x17: 0x00,               # MCSM1
            0x18: 0x18,               # MCSM0 auto-cal idle->rx/tx
            0x19: 0x14,               # FOCCFG
            0x1B: 0x07, 0x1C: 0x00, 0x1D: 0x91,   # AGCCTRL2/1/0
            0x21: 0xB6,               # FREND1
            0x22: 0x11,               # FREND0 (PA_POWER=1 for OOK)
            0x2C: 0x81, 0x2D: 0x35, 0x2E: 0x09,   # TEST2/1/0
        }
        for a, v in regs.items():
            self.write(a, v)
        self.strobe(SIDLE)
        return ver

    def start_rx(self):
        self.strobe(SIDLE)
        self.strobe(SFRX)
        self.strobe(SRX)

    def start_tx(self):
        self.strobe(SIDLE)
        # OOK: PATABLE[0] = off, PATABLE[1] = on level
        self.spi.xfer2([0x7E, 0x00, 0xC0, 0, 0, 0, 0, 0, 0])
        self.strobe(STX)
        time.sleep(0.01)
        st = self.status(MARCSTATE) & 0x1F
        if st != 0x13:
            raise RuntimeError("CC1101 not in TX (MARCSTATE=0x%02X)" % st)

    def idle(self):
        self.strobe(SIDLE)


# ------------------------------------------------------------ RX sources ---
def edges_pigpio(gpio):
    import queue
    import pigpio
    pi = pigpio.pi()
    if not pi.connected:
        raise RuntimeError("pigpiod not running (sudo pigpiod)")
    pi.set_mode(gpio, pigpio.INPUT)
    pi.set_glitch_filter(gpio, 100)
    q = queue.Queue()
    cb = pi.callback(gpio, pigpio.EITHER_EDGE,
                     lambda g, lvl, tick: q.put((lvl, tick)) if lvl != 2 else None)
    prev = None
    try:
        while True:
            lvl, tick = q.get()
            if prev is not None:
                yield (1 - lvl, pigpio.tickDiff(prev, tick))
            prev = tick
    finally:
        cb.cancel()
        pi.stop()


def edges_gpiod(chip, line):
    import gpiod
    from gpiod.line import Edge
    rising = gpiod.EdgeEvent.Type.RISING_EDGE
    prev = None
    with gpiod.request_lines(
            chip, consumer="somfy-rts",
            config={line: gpiod.LineSettings(edge_detection=Edge.BOTH)}) as req:
        while True:
            if not req.wait_edge_events(1.0):
                continue
            for ev in req.read_edge_events():
                lvl = 1 if ev.event_type == rising else 0
                ts = ev.timestamp_ns // 1000
                if prev is not None:
                    yield (1 - lvl, ts - prev)
                prev = ts


def edges_lirc(path):
    """Kernel pulse/space timings (LIRC_MODE_MODE2) from /dev/lircN."""
    fd = os.open(path, os.O_RDONLY)
    try:
        while True:
            buf = os.read(fd, 4096)
            for (v,) in struct.iter_unpack("=I", buf[:len(buf) // 4 * 4]):
                kind, dur = v & 0xFF000000, v & 0x00FFFFFF
                if kind == 0x01000000:                    # PULSE
                    yield (1, dur)
                elif kind in (0x00000000, 0x03000000, 0x04000000):
                    yield (0, dur)                        # SPACE/TIMEOUT/OVERFLOW
    finally:
        os.close(fd)


# ---------------------------------------------------------------- TX out ---
def _wait_until(t_ns):
    while True:
        rem = t_ns - time.monotonic_ns()
        if rem <= 0:
            return
        if rem > 3_000_000:
            time.sleep((rem - 2_000_000) / 1e9)


def tx_gpiod(chip, line, pulses):
    import gpiod
    from gpiod.line import Direction, Value
    try:
        os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(60))
    except OSError:
        print("note: no SCHED_FIFO (run as root for best timing)")
    sched, t = [], time.monotonic_ns() + 5_000_000
    for lv, d in pulses:
        sched.append((t, lv))
        t += d * 1000
    sched.append((t, 0))
    with gpiod.request_lines(
            chip, consumer="somfy-rts-tx",
            config={line: gpiod.LineSettings(
                direction=Direction.OUTPUT,
                output_value=Value.INACTIVE)}) as req:
        gc.disable()
        try:
            for ts, lv in sched:
                _wait_until(ts)
                req.set_value(line, Value.ACTIVE if lv else Value.INACTIVE)
        finally:
            gc.enable()


# ------------------------------------------------------------------ state --
def load_state(path):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return None


def save_state(path, address, rolling, **extra):
    d = {"address": address, "rolling_code": rolling}
    d.update(extra)
    with open(path, "w") as f:
        json.dump(d, f, indent=2)


# --------------------------------------------------------------- selftest --
def selftest():
    random.seed(1)

    def jitter(p, j):
        return [(lv, int(d * (1 + random.uniform(-j, j)))) for lv, d in p]

    dec = RtsDecoder()
    n = 0
    for i in range(300):
        ctrl = random.choice(list(CTRL))
        key, roll = 0xA0 | random.randrange(16), random.randrange(65536)
        addr = random.randrange(1 << 24)
        want = {"key": key, "ctrl": ctrl, "rolling": roll, "address": addr}
        got = []
        for lv, d in jitter(transmission(build_frame(key, ctrl, roll, addr)),
                            0.08):
            fr = dec.feed(lv, d)
            if fr:
                got.append(fr)
        assert got == [want] * 3, (i, got)       # first frame + 2 repeats
        n += 1
    total = sum(d for _, d in transmission(build_frame(0xA7, 2, 1, 0x123456)))
    print("selftest OK: %d transmissions (3 frames each, 8%% jitter); "
          "one TX takes %.0f ms" % (n, total / 1000))


# ------------------------------------------------------------------- main --
def cmd_rx(a):
    radio = CC1101(a.spi_bus, a.spi_dev)
    ver = radio.setup(int(a.freq * 1e6),
                      SERIAL_OUT if a.gdo == 0 else HIZ,
                      SERIAL_OUT if a.gdo == 2 else HIZ)
    radio.start_rx()
    print("CC1101 version 0x%02X, RX %.3f MHz, RSSI %.0f dBm"
          % (ver, a.freq, radio.rssi_dbm()))

    src = None
    if a.backend == "lirc":
        src = edges_lirc(a.lirc)
    elif a.backend in ("auto", "pigpio"):
        try:
            import pigpio  # noqa: F401
            src = edges_pigpio(a.pin)
        except Exception as e:
            if a.backend == "pigpio":
                raise
            print("pigpio unavailable (%s), using gpiod" % e)
    if src is None:
        src = edges_gpiod(a.chip, a.pin)

    print("Listening... press a button%s on the remote."
          % (" (hold PROG on the back for ~2 s)" if a.pair else ""))
    dec = RtsDecoder()
    last, last_t = None, 0.0
    try:
        for level, dur in src:
            fr = dec.feed(level ^ a.invert, dur)
            if not fr:
                continue
            sig = (fr["address"], fr["rolling"], fr["ctrl"])
            now = time.monotonic()
            dup = sig == last and now - last_t < 3.0
            last, last_t = sig, now
            if dup:
                continue
            ad = fr["address"]
            print("%s  addr=0x%06X (on-air %02X %02X %02X)  ctrl=%s(0x%X)  "
                  "rolling=0x%04X (%d)  key=0x%02X  RSSI=%.0f dBm" % (
                      time.strftime("%H:%M:%S"), ad, ad >> 16, ad >> 8 & 0xFF,
                      ad & 0xFF, CTRL.get(fr["ctrl"], "?"), fr["ctrl"],
                      fr["rolling"], fr["rolling"], fr["key"],
                      radio.rssi_dbm()))
            if fr["ctrl"] == 0x8:
                save_state(a.state, ad, fr["rolling"],
                           captured=time.strftime("%Y-%m-%dT%H:%M:%S"))
                print("PROG frame captured -> %s" % a.state)
                if a.pair:
                    break
    except KeyboardInterrupt:
        pass
    finally:
        radio.idle()


def cmd_tx(a):
    st = load_state(a.state)
    if a.new_remote:
        addr = random.SystemRandom().randrange(1, 1 << 24)
        rolling = 0
        print("new virtual remote, address 0x%06X" % addr)
    elif st:
        addr, rolling = st["address"], st["rolling_code"]
    else:
        raise SystemExit("no state file %s: run `rx --pair` first or use "
                         "--new-remote" % a.state)
    rolling = (rolling + 1) & 0xFFFF
    save_state(a.state, addr, rolling)          # save first: never reuse a code
    ctrl = COMMANDS[a.command]
    pulses = transmission(build_frame(0xA7, ctrl, rolling, addr), a.repeat)
    print("TX %s  addr=0x%06X rolling=%d  (%.0f ms)" % (
        a.command.upper(), addr, rolling, sum(d for _, d in pulses) / 1000))
    if a.dry_run:
        return
    radio = CC1101(a.spi_bus, a.spi_dev)
    radio.setup(int(a.freq * 1e6), HIZ, HIZ)    # GDO0 = input for TX data
    radio.start_tx()
    try:
        tx_gpiod(a.chip, a.pin, pulses)
    finally:
        radio.idle()


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawTextHelpFormatter)
    sub = ap.add_subparsers(dest="mode", required=True)

    def common(p, pin_default, pin_help):
        p.add_argument("--spi-bus", type=int, default=0)
        p.add_argument("--spi-dev", type=int, default=0)
        p.add_argument("--freq", type=float, default=433.42, help="MHz")
        p.add_argument("--chip", default="/dev/gpiochip0", help="gpiod chip")
        p.add_argument("--pin", type=int, default=pin_default, help=pin_help)
        p.add_argument("--state", default="somfy_remote.json")

    rx = sub.add_parser("rx", help="receive / capture pairing frame")
    common(rx, 24, "RX GPIO (line offset; BCM no. for pigpio)")
    rx.add_argument("--backend", choices=["auto", "gpiod", "pigpio", "lirc"],
                    default="gpiod")
    rx.add_argument("--lirc", default="/dev/lirc0")
    rx.add_argument("--gdo", type=int, choices=[0, 2], default=2,
                    help="CC1101 pin that carries RX data (default GDO2)")
    rx.add_argument("--invert", type=int, choices=[0, 1], default=0,
                    help="flip polarity (lirc/DT active-low)")
    rx.add_argument("--pair", action="store_true",
                    help="exit after first PROG frame")
    rx.set_defaults(fn=cmd_rx)

    tx = sub.add_parser("tx", help="send a command")
    common(tx, 23, "TX GPIO wired to CC1101 GDO0 (line offset)")
    tx.add_argument("command", choices=sorted(COMMANDS))
    tx.add_argument("--new-remote", action="store_true",
                    help="create a new random virtual remote (overwrites state)")
    tx.add_argument("--repeat", type=int, default=2, help="repeat frames")
    tx.add_argument("--dry-run", action="store_true",
                    help="build frame, no hardware")
    tx.set_defaults(fn=cmd_tx)

    st = sub.add_parser("selftest")
    st.set_defaults(fn=lambda a: selftest())

    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
