# Somfy RTS remote (projection screen)

`somfy_rts.py` acts as a Somfy RTS remote (like the Situo RTS Pure II) through a CC1101 radio
on 433.42 MHz, so the kiosk can move the projection screen up and down. It can also receive
and decode frames from a real remote. It needs Python 3 and nothing else apart from the
hardware modules below.

```
somfy_rts.py tx up|down|my|prog     send a command (my = stop / favourite position)
somfy_rts.py rx [--pair]            decode frames from a real remote
somfy_rts.py selftest               encoder/decoder test, no hardware needed
```

## Wiring

The CC1101 module runs on 3.3 V only. RX and TX use separate wires:

| CC1101 | SoC |
|---|---|
| GDO0 | TX data GPIO (`tx --pin`, default line 23) |
| GDO2 | RX data GPIO (`rx --pin`, default line 24) |
| MOSI/MISO/SCLK/CSN | spidev bus (`--spi-bus`, `--spi-dev`, default 0/0) |

GPIO numbers are line offsets on `--chip` (default `/dev/gpiochip0`).

Python modules: `spidev`, `gpiod` (libgpiod v2 bindings). `pigpio` is only for RX on a Raspberry Pi.

## On KoKi (the RK3568 kiosk)

The KoKi image ships the script as `/opt/somfy/somfy_rts.py` and the wrapper `/usr/bin/somfy`, which
fills in the board's wiring and keeps the state file in `/data/somfy/` (it survives updates):

| CC1101 | KoKi (MYD-LR3568) |
|---|---|
| SCLK / MOSI / MISO / CSN | SPI2 M1: GPIO3_A0 / GPIO2_D6 / GPIO2_D7 / GPIO2_D5 (SPI2_CS0_M1), `/dev/spidev2.0` |
| GDO0 (TX data) | GPIO4_D2 (gpio4 line 26) |
| GDO2 (RX data) | GPIO0_C6, the PWM7_IR pin (gpio0 line 22) |

```sh
somfy prog --new-remote     # pair, once (see below)
somfy down                  # lower the screen
somfy up                    # raise it
somfy my                    # stop
somfy rx                    # watch a real remote
```

Device tree: `Kiosk/rk3568/koki-external/board/koki/dts/rockchip/rk3568-koki.dts`. spidev is bound to the
`ti,cc1101` node by the udev rule `/etc/udev/rules.d/70-cc1101.rules`.

## Pairing a new virtual remote (recommended)

Somfy uses a rolling code. If you copy the address of the physical remote, the motor's counter
jumps ahead and the physical remote may stop working. Create a separate virtual remote instead:

1. On the physical remote that already controls the screen, hold **PROG** (on the back) for about
   2 s until the screen jogs up and down briefly.
2. Within about 2 minutes, run:

   ```sh
   sudo ./somfy_rts.py tx --new-remote prog     # on KoKi: somfy prog --new-remote
   ```

   The screen jogs again: the virtual remote is now paired.
3. From then on:

   ```sh
   sudo ./somfy_rts.py tx down
   sudo ./somfy_rts.py tx up
   sudo ./somfy_rts.py tx my
   ```

Run `--new-remote` only once. It writes a new address to the state file and overwrites the old one.

## State file

`somfy_remote.json` (set with `--state`; it is in the current folder by default) holds the
virtual remote's address and its last rolling code. The code is saved *before* each send, so a
code is never used twice. Keep this file: if you lose it, the motor no longer recognises the
remote and you have to pair again. It is per-device and is not tracked in git.

## Timing

TX timing comes from user space: busy-waiting on a gpiod output, with SCHED_FIFO when run as root.
Each command is sent as one frame plus 2 repeats (`--repeat`), about 0.5 s, so one late edge
is harmless. Run as root (or give the process `CAP_SYS_NICE`) for reliable timing.

RX backends (`--backend`): `gpiod` (default, kernel-timestamped edges), `pigpio` (Raspberry Pi),
`lirc` (kernel pulse/space timings from `/dev/lircN` through a `gpio-ir-receiver` device-tree
node; see the script's header).
