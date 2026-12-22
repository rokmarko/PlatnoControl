---
name: run-koki
description: Build, flash and drive the KoKi (Koseze Kiosk) RK3568 firmware on the MYIR MYD-LR3568 dev board - compile the device tree, run the Buildroot build, write the image to the board's eMMC, push files to the board, run shell commands on the real hardware over its serial console, screenshot the HDMI output, or boot the image in QEMU when no board is attached. Use for "build koki", "rebuild the kernel", "recompile the DTS", "flash the eMMC", "deploy to the board", "does it boot", "what does dmesg say on the device".
---

# Run KoKi

KoKi (Koseze Kiosk) runs on a **MYIR MYD-LR3568** dev board: a MYC-LR3568 SOM
(Rockchip RK3568, 2 GB RAM, 14.6 GiB eMMC) on MYIR's carrier. This project is
a **Buildroot BSP**. It produces `images/emmc.img` / `sdcard.img`: U-Boot + ATF,
a mainline Linux 7.3.6 kernel with a small patch series, `rk3568-koki.dtb` and a
Buildroot rootfs.

Everything goes through [`driver.sh`](driver.sh), which resolves paths from the
project root (the directory holding `koki-external/`), so it works from any cwd.

```bash
D=./.claude/skills/run-koki/driver.sh
$D            # subcommand list
$D status     # what is built, and how stale
```

## Layout

| Path | What |
|---|---|
| `koki-external/` | BR2_EXTERNAL tree (name `KOKI`), `configs/koki_defconfig` |
| `koki-external/board/koki/dts/rockchip/my3568.dtsi` | SOM only: PMIC, CPU buck, eMMC, debug UART |
| `koki-external/board/koki/dts/rockchip/rk3568-koki.dts` | carrier board: HDMI, 2x GbE, SD, USB, AP6256, LEDs |
| `koki-external/board/koki/uboot-dts/` | U-Boot control DT (boot-only subset) |
| `koki-external/board/koki/u-boot-default.env` | A/B slot boot logic |
| `output-nesisv/` | **current build dir** (pre-rename name, kept for now). `driver.sh` uses `output-koki/` once that exists, else this one. `OUTPUT_DIR=` overrides. |

## Board facts (verified on the hardware)

| | |
|---|---|
| Console | UART2 through the on-board CH342 USB serial, host side **`/dev/ttyACM0`**. KoKi runs the whole chain (stock DDR blob, SPL, U-Boot, kernel) at **1500000** 8N1. MYIR's vendor image uses 115200. A 115200 DDR blob made with ddrbin_tool was tried on 2026-12-18: the board still printed the DDR/SPL output at 1500000 and then stopped in SPL, so it was dropped. `KOKI_PORT` overrides the port. |
| Ethernet | gmac0 (fe2a0000) and gmac1 (fe010000), both RGMII to a **Motorcomm YT8531S** (id 0x4f51e91a) at MDIO address 0. Delays come from the MAC (tx/rx_delay), as in MYIR's DT. Needs `CONFIG_MOTORCOMM_PHY`. Both ports run DHCP. |
| WiFi/BT | **AP6256** module = Broadcom **BCM43456** rev C5 (SDIO 02d0:a9bf, "chip 0x4345 rev 9"). WiFi on sdmmc2, BT on uart8 (`brcm,bcm4345c5`). Firmware is not in linux-firmware. WiFi firmware 7.45.96.201 and NVRAM V1.4 come from Rockchip's rkwifibt (Radxa mirror, develop branch), the BT patch from MYIR's image; see `rootfs-overlay/lib/firmware/brcm/AP6256.PROVENANCE.txt`. Verified 2026-12-22 on 2.4 GHz, WiFi only: 63-92 Mbit/s down, 56-61 Mbit/s up. |
| Display | HDMI only (vp0, DCLK_VOP0 from HPLL). |
| CPU | capped at 1416 MHz: industrial RK3568 grade, MYIR's OPP table agrees. |
| eMMC | 14.6 GiB (`mmcblk0`). SD is `mmcblk1`, WiFi SDIO is mmc2. |

## Build

```bash
$D dtb              # cpp + dtc straight from the external tree, ~1 s. Writes /tmp/koki-driver/rk3568-koki.dtb
CTX=4 $D fdt hdmi   # grep the compiled DTB
$D kernel           # linux-rebuild + plain make (repacks images)
$D image            # plain full make
$D kernel-repatch   # after editing koki-external/patches/linux/*
```

After changing `koki-external/linux.config` or anything U-Boot related, Buildroot
does not notice on its own:

```bash
make -C output-nesisv linux-reconfigure uboot-reconfigure && make -C output-nesisv -j$(nproc)
```

Defconfig changes go the other way round: edit `koki_defconfig`, then
`make -C buildroot-2026.11 BR2_EXTERNAL=$PWD/koki-external O=$PWD/output-nesisv koki_defconfig`.
Do not use `make savedefconfig` (it drops `BR2_GLOBAL_PATCH_DIR`). `$D config-check`
reports drift.

From a clean checkout: `./prepare_buildroot_koki.sh` fetches Buildroot and rkbin
and configures `output-koki/`.

## Boot flow and partitions

`genimage.cfg` describes one GPT for both SD and eMMC: p1/p2 raw FIT (A/B kernel),
p3 ext4 backup root with its own `/boot/image.itb`, p4/p5 SquashFS A/B roots
(written by BuildSys/GlobalBuild, **empty** in a fresh image), p6..p10 data.

U-Boot (`u-boot-default.env`) boots slot `boot-active` only if its root
partition starts with the SquashFS magic (`boot-root-ok`) and its FIT loads.
Otherwise it falls back to `boot-backup`: the FIT from p3's `/boot` with
`root=/dev/mmcblk0p3 rw`. **A freshly flashed board therefore runs from p3.**

## Flash the eMMC

**Never write the eMMC from a Linux that has it mounted**, not even read-only.
On 2026-12-18 the first attempt wrote it from MYIR's vendor image after
`sysrq u`: the vendor kernel still flushed its rootfs superblock buffer over the
new image (one 4 KiB block, at the old p6 start), and it did so again after
every fsync. Write the eMMC from KoKi booted off the SD card.

Boot order: the RK3568 bootrom tries the **eMMC before the SD card**. A board
whose eMMC loader is broken has to be forced to boot from SD by hand.

**First flash, or the eMMC holds something else**: write the whole image, so
the gaps (U-Boot env at 0xc00000/0xe00000, the empty partitions) hold zeroes.
Run on KoKi booted from SD, with `python3 -m http.server` serving `images/`:

```sh
wget -q -O - http://<host>:<port>/emmc.img.gz | gunzip -c | dd of=/dev/mmcblk0 bs=4M
sync; echo 3 > /proc/sys/vm/drop_caches
head -c $(stat -c %s emmc.img) /dev/mmcblk0 | sha256sum   # compare with the host's sha256 of emmc.img
sgdisk -e /dev/mmcblk0      # backup GPT to the real end (image 14248 MiB, eMMC 14930 MiB)
```

About 6 minutes for the write at ~35 MiB/s, plus 5 for the read-back.

**Re-flash over an existing KoKi layout**: use the block map, which writes only
the ~560 MiB that hold data: `bmap-writer` is in the image, and
`images/emmc.img.bmap` is produced by `post-image.sh`.

The vendor eMMC's first 16 MiB (loader area) and partition table were saved
before the first flash; there is no vendor image backup beyond that.

**Update a running board without reflashing**: `$D sync` (below) is the normal
way to get a new rootfs onto the board. A full write is only needed for the
loader, the partition table or a board that does not boot.

**Replace the root partition itself** (e.g. it is too broken to sync): the
running root cannot be overwritten. Write `rootfs.ext2` to the empty p4 slot,
interrupt U-Boot on the console (spam space/^C after `reboot`), then
`setenv boot-dev 0; ext4load mmc 0:4 ${loadaddr} /boot/image.itb;
setenv bootargs "root=/dev/mmcblk0p4 rootwait rw console=ttyS2,1500000 cma=256M";
bootm ${loadaddr}#KoKi-1.0`, write p3 from there, reboot (U-Boot falls back to
p3 because p4 holds no SquashFS), and zero the first MiBs of p4 again.

There is no `rkdeveloptool` on this host. A board with a broken eMMC loader can
also be recovered by booting from SD and rewriting the eMMC as above.

## Talking to the board

```bash
$D dev 'uname -a' 'ip -br addr'     # run commands over the console
$D watch 20                          # tail the console for N seconds
$D reboot                            # reboot, wait for "koki login: "
$D push LOCAL REMOTE                 # copy one file, sha256-checked
$D sync -n                           # what a sync would change (dry run)
$D sync                              # make the live root match images/rootfs.ext2
$D dev koki-display                  # HDMI state, monitor size, mode in use (-a: all modes)
```

**`sync`** unpacks `images/rootfs.ext2` with `debugfs rdump` (not `target/`:
owners, modes, setuid bits and the generated passwd/shadow/group exist only in
the image), serves it from a temporary read-only rsync daemon on port 18873, and
has the board pull it with `rsync --delete --checksum -x`. Only files whose
content changed are written; `/boot/image.itb` always differs (the FIT carries a
build timestamp). Never touched: `/dev /proc /sys /tmp /run /var/lib`, root's
dotfiles, `/crond.reboot`, `/etc/wpa_supplicant.conf` and the
`/etc/default/{koki-kiosk,ntp}` overrides (`SYNC_KEEP` in driver.sh). Files are
replaced by rename, so running programs keep the old copy: restart what changed
(`/etc/init.d/S95kiosk restart` for the browser) or reboot (needed for a new
kernel/DTB in `/boot/image.itb` and for modules).

`screenshot [out.png]` captures what the HDMI output shows right now, the
kiosk page included: it runs `koki-grab` on the board (package/koki-grab), which
reads the framebuffer the display controller scans out on the primary plane,
and pulls the PPM over SSH (board address found over the console). On the
board itself, `koki-grab [FILE|-]` writes `/tmp/screen.ppm` by default; about
0.9 s at 1080p, cog keeps running. It needs a linear buffer (cog's `gles`
renderer gives one) and says so if the buffer is tiled. `screenshot-fb0` reads
`/dev/fb0` instead, which only holds the fbdev console and the boot logo.

`dev` prints one block per command:

```
### CMD: uname -v
#1 SMP PREEMPT ...
### RC: 0
```

**SSH**: `ssh root@<board-ip>` with a key from
`koki-external/board/koki/authorized_keys` (local to the build host, git-ignored;
post-build installs it, and `sync` leaves `/root/.ssh` alone, so push a changed
file with `$D push`). Password/empty-password logins are refused. Host keys are
made on first boot in `/etc/ssh` and kept (also by `sync`).

**Platno LAN relay**: `/opt/platno-relay` (copied from `Relay/` at build time),
run as `nobody` by `S60relay` on TCP 8765; `curl http://<board-ip>:8765/health`.
Phone token: `PLATNO_RELAY_TOKEN=...` in `/etc/default/platno-relay`. Its screen
side is the userscript `Script/platno-screen-lan.user.js`, injected by cog (see
Userscripts); the relay reports `screen=1` once screen.php is up.

**Kiosk display settings** (`/etc/default/koki-kiosk`, then
`/etc/init.d/S95kiosk restart`): `MODE_MAX=WxH@Hz` caps the HDMI mode (default
1920x1200@60; cog takes the largest mode within it), `RENDERER=gles|modeset`
picks cog's DRM renderer. Keep `gles`: `modeset` scans the GPU buffers out
directly and shows the page as garbled vertical columns on this board.

**Run JavaScript in the kiosk page**: put `INSPECTOR=0.0.0.0:9222` in the
board's `/etc/default/koki-kiosk` and restart the kiosk
(`/etc/init.d/S95kiosk restart`). cog then serves WebKit's remote inspector,
and `python3 -I $HERE/wk_eval.py <board-ip>:9222 'document.title'` evaluates an
expression in the page and prints the result as JSON (promises are awaited).
Anyone who can reach that port can run any script in the page, so remove the
line again when done. cog's own log is `/tmp/cog.log`.

**Userscripts**: cog is patched (`patches/cog`) with `--user-script=PATH`,
which honours Greasemonkey `@match`/`@include` and `@run-at` headers. The kiosk
passes every `/usr/share/koki-kiosk/userscripts/*.user.js`; post-build installs
`Script/platno-screen-lan.user.js` there.

**Persistent data**: `S05data` mounts p6 (`root-data`, btrfs) of the boot disk
at `/data` (formatting it only if it was never written). The kiosk keeps all
browser state in `/data/kiosk`: WebKit storage (`data/`), HTTP and shader cache
(`cache/`), `cookies.sqlite`. `sync` never touches `/data`.

**Platno login**: `/data/kiosk/login` (root only) with `EMAIL=...` and
`PASSWORD=...` lines. At each cog start `koki-autologin` turns it into a
userscript in `/run/kiosk` that fills in and submits the form on `auth.php`
(at most once per 5 minutes, so a wrong password does not hammer the server).
The session cookie itself is not kept on disk, so this is what logs the screen
back in after a restart. Without a password there is no autologin.

Root has an empty password, so console login is automatic. One reader per tty: close
minicom/picocom first.

`push`, `screenshot` and `deploy-modules` have the board pull from an HTTP
server or push into a socket this script opens on an ephemeral port; the
board's address is its first global IPv4 address. `deploy` is disabled (it
predates the p4/p5 SquashFS slots).

## QEMU (no board)

```bash
$D boot                       # boot Image + rootfs.ext4 under qemu -M virt to a login
$D sh 'uname -r' 'zcat /proc/config.gz | grep MOTORCOMM'
```

QEMU has no RK3568 model, so the DTB is not used. It proves the kernel boots
and the rootfs runs. Runs in Docker (`koki-qemu:latest`, built on first use).

## Gotchas

- **LDO4 (`vccio_acodec`) must stay on.** It also powers the VCCIO1 domain,
  where GPIO1_A4 is the gmac1 PHY reset. Switched off, gmac1 reports
  "MDIO device at address 0 is missing". It is always-on in `my3568.dtsi`.
- **Interface names are eth0/eth1/wlan0** because
  `rootfs-overlay/etc/udev/rules.d/80-net-name-slot.rules -> /dev/null` masks
  eudev's predictable names (`enx<mac>`), which `/etc/network/interfaces` would
  not match. eth0 = gmac1 (fe010000), eth1 = gmac0 (fe2a0000).
- **WiFi SDIO (sdmmc2) is capped at 50 MHz.** In SDR104 at 150 MHz (MYIR's
  setting) mainline brcmfmac failed when wpa_supplicant woke the chip:
  `brcmf_sdio_bus_sleep ... -84`, then -110 and "halting operation". At
  50 MHz high-speed, scans work with no errors.
- **No ARMv8 Crypto Extension SHA in U-Boot.** With `CONFIG_ARMV8_CE_SHA256`
  (inherited from the Nesis config) SPL stopped silently on this board right
  after `## Checking hash(es) for Image atf-1 ... sha256`. It is off in
  `board/koki/uboot.config`, so U-Boot uses its generic C SHA. Keep it off.
- **Orphan kernel modules.** `modules_install` only adds files. After flipping
  an option from `=m` to `=y`, run `$D modcheck`.
- **Overlay files never go away by themselves.** Removing a file from
  `rootfs-overlay/` leaves the copy in `output-*/target/`; delete it there too.
- **`images/rootfs.ext4` is a symlink to `rootfs.ext2`.**
- **No `timeout(1)` on the board** (busybox built without it).
- **debugfs is not mounted**: `mount -t debugfs none /sys/kernel/debug`.
- **fw_printenv on the backup root**: `/etc/fw_env.config` links to
  `/tmp/fw_env.config`, which the application layer generates; on p3 it does
  not exist unless written by hand.
- `koki-external/README.md` still describes the Nesis V product this tree came
  from. Trust the defconfig and this file.
- The kernel patch series still carries Nesis-specific patches (TP9950, LVDS,
  rkcif, PCF2131). They are inert on this board because nothing in the DT uses
  them.
