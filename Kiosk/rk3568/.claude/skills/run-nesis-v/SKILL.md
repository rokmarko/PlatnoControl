---
name: run-nesis-v
description: Build, deploy and drive the Nesis V RK3568 firmware - compile the device tree, run the Buildroot build, push kernel/dtb/modules to the board over its serial console, run shell commands on the real hardware, screenshot the LVDS panel, or boot the image in QEMU when no board is attached. Use for "build nesis", "rebuild the kernel", "recompile the DTS", "flash/deploy to the board", "does it boot", "screenshot the panel", "what does dmesg say on the device".
---

# Run Nesis V

Nesis V is an aviation computer built on a MYIR MY3568 SOM (Rockchip RK3568).
This project is not an app - it is a **Buildroot BSP** that produces
`output-nesisv/images/sdcard.img`: U-Boot + ATF, a Linux 7.1.3 kernel with an
out-of-tree patch series, `nesis-v.dtb`, and a Buildroot rootfs.

Everything is driven by [`.claude/skills/run-nesis-v/driver.sh`](driver.sh),
which resolves paths from the project root (the directory holding
`nesisv-external/` and `output-nesisv/`) and so works from any cwd.

There are **two ways to run the firmware**, and the driver does both:

| | |
|---|---|
| **The real board** (preferred) | Attached over its UART2 debug console on `/dev/ttyUSB2`. `driver.sh dev/deploy/reboot/screenshot`. Exercises the actual RK3568 - LVDS panel, i2c, CAN, PHY. |
| **QEMU** (no board) | `driver.sh boot/sh` boots the built `Image` + `rootfs.ext4` under `qemu-system-aarch64 -M virt`. Proves the kernel boots, the rootfs mounts, and target binaries execute. QEMU has no RK3568 model, so `nesis-v.dtb` is *not* used and no Rockchip peripheral is touched. |

```bash
./.claude/skills/run-nesis-v/driver.sh          # subcommand list
./.claude/skills/run-nesis-v/driver.sh status   # what is built, and how stale
```

## Prerequisites

Present on this machine: `dtc`, `cpp`, `make`, `gcc`, `python3` + `pyserial` +
`Pillow`, Docker (user in the `docker` group), and membership of `dialout` for
the serial port. Nothing needed to be installed.

The QEMU container image is built automatically on first `boot`/`sh`
(`alpine:3.21` + `qemu-system-aarch64`, tagged `nesisv-qemu:latest`, needs
network once) - there is no passwordless sudo here, so `apt-get install
qemu-system-arm` is not an option.

The tree is under **Subversion**, not git (`svn info` in `nesisv-external`,
working copy root `/home/rok/src/Kanardia`). `/home/rok/Head` is a symlink to
`src/Kanardia/Code/Head`, which is why `output-nesisv/.config` records paths
under `/home/rok/Head/...` while the checkout answers to the long path - the
same tree, not drift.

## Setup from a clean machine

```bash
# what was actually run here - a scratch output dir, so the live one is untouched
OUTPUT_DIR=/tmp/out-test ./prepare_buildroot_nesisv.sh
```

Drop `OUTPUT_DIR` to configure the real `output-nesisv/`. The script's default
Buildroot, `buildroot-2026.02.1`, is the tree checked out and used here, so no
`BUILDROOT_DIR` override is needed. It clones `rkbin`, verifies the external tree, and runs
`make BR2_EXTERNAL=... nesisv_defconfig O=$OUTPUT_DIR`. Idempotent - existing
`buildroot-*/` and `rkbin/` are left alone.

The resulting `.config` was diffed against the live `output-nesisv/.config`:
identical apart from the `BR2_DEFCONFIG` / `BR2_EXTERNAL_NESISV_PATH` /
`BR2_EXTERNAL_NESISV_VERSION` lines. (The summary the script prints at the end
shows literal `\033[0;32m` escapes instead of colour - cosmetic bug in its
quoted heredoc, ignore it.)

## Run (agent path)

### The full loop, on real hardware

```bash
D=./.claude/skills/run-nesis-v/driver.sh
$D dtb                 # 1. check the DTS compiles                     (~1s)
$D kernel              # 2. rebuild kernel + dtb + repack images       (47s)
$D deploy              # 3. board pulls Image/dtb/modules from this host
$D reboot              # 4. reboot, wait for the login prompt          (19s)
$D dev 'uname -v' 'dmesg | grep -i lvds'
$D screenshot /tmp/panel.png
```

That is the loop as run here end to end: a DTS change went from edit to
`vcc5v0_usb_ext state=enabled` in `/sys/class/regulator` on the board, with
`uname -v` confirming the new build (`#1 SMP PREEMPT Fri Aug 28 09:03:53`).

### Talking to the board

```bash
$D dev 'uname -a' 'fw_printenv boot-active'     # run commands over UART2
$D watch 5                                       # tail the console for N seconds
$D screenshot /tmp/panel.png                     # 1280x800 PNG of the LVDS panel
```

`dev` prints one block per command with the exit code:

```
### CMD: uname -v
#1 SMP PREEMPT Fri Aug 28 09:03:53 CEST 2026
### RC: 0
```

The transport is `/dev/ttyUSB2` at **1500000** 8N1 - the port you would
otherwise open with `minicom -D /dev/ttyUSB2 -b 1500000`. Override with
`NESISV_PORT=/dev/ttyUSBn`. Root has an empty password, so login is automatic.

`screenshot` reads `/dev/fb0` (DRM fbdev emulation over the rockchip pipeline,
1280x800x32), has the board pipe the 4 MB raw frame through busybox `nc` into a
TCP socket this host opens on an ephemeral port, and converts BGRA -> PNG. No
ssh involved. Verified with a known pattern (top half 0xff -> white, rest black).
A fresh boot with `quiet` leaves fb0 all black - that is real, not a bug.

### Deploying

```bash
$D deploy --reboot        # DISABLED - slots are now BuildSys SquashFS roots (p4/p5)
$D deploy-modules         # replace /lib/modules/<ver> wholesale (then reboot)
$D push LOCAL REMOTE      # any single file, sha256-checked
$D slot [0|1]             # show boot-active, or set it (rollback)
```

Implemented in [`board-deploy.py`](board-deploy.py). The board **pulls over
HTTP** from a server the script starts on an ephemeral port for the duration of
the call (host address picked via `ip route get <board ip>`), and is driven over
the console. No ssh keys, no hardcoded host IP.

**`deploy` is currently disabled.** A slot is now a pair: a raw FIT on `p1`/`p2`
plus a SquashFS root on `p4`/`p5`, with kernel partition = `boot-active + 1` and
root = `boot-active + 4`. U-Boot reads the FIT raw (`boot-fit-read`), and Linux
mounts the root `ro` with `init=/boot/LinBoot`. GlobalBuild.rk produces both, as
`HW_RK_/IMAGE_/boot.bin` and `root.squashfs`; flash them to the same slot. `p3` is
the ext4 backup root with its own `/boot/image.itb`, which `boot-backup` loads.
`deploy` refuses until it is taught this layout. `slot` still works for rollback,
as long as both partitions of the target slot hold matching images. What follows
describes the old (p1/p2) behaviour, which the new one should keep: `deploy` always writes the slot that is **not** active,
streams `wget | dd` (never via tmpfs - see the bench board RAM fault), reads the
partition back and compares sha256, and only then `fw_setenv boot-active`. A bad
kernel is undone with `$D slot <old>` - from U-Boot, `setenv boot-active 0;
saveenv` if Linux no longer boots. Run as `kernel` -> `deploy --reboot`: a
DTS-only change takes ~15 s on the board. `uname -v` does not change for a
DTS-only rebuild (vmlinux is not relinked) - check `/proc/device-tree` instead.

`deploy-modules` extracts beside and swaps, so orphan `.ko` files never survive
on the board (see `modcheck`).

### Editing the device tree - use the fast loop

`nesis-v.dts` / `my3568.dtsi` live in `nesisv-external/board/nesisv/dts/rockchip/`.
Do **not** run Buildroot to check a DTS edit:

```bash
$D dtb                                   # cpp + dtc from the external tree, ~1s
CTX=4 $D fdt usb-ext-en-pin              # grep the compiled DTB (CTX = context lines)
$D dtb-stale                             # does images/nesis-v.dtb match the DTS?
```

`dtb` reproduces Buildroot's output **byte for byte** (verified with `cmp`
against `output-nesisv/images/nesis-v.dtb`), so it is a real check, not an
approximation. It writes `/tmp/nesisv-driver/nesis-v.dtb`.

### Building

```bash
$D kernel           # linux-rebuild + repack images   (47s here, DTS-only change)
$D image            # plain full `make`
$D kernel-repatch   # after editing nesisv-external/patches/linux/*   (6m40s here)
```

`kernel` is `make -C output-nesisv linux-rebuild` followed by a plain `make`.
The second half is not optional: `linux-rebuild` stops at `images/Image` +
`images/nesis-v.dtb`; the plain `make` regenerates `boot.vfat` and `sdcard.img`.

`kernel-repatch` re-extracts the kernel and reapplies all ten patches
(`0001..0006` for TP9950/CSI-2/PCF2131/rkcif plus the four `v2-*` RK3568 LVDS
patches) - they all still apply cleanly to 7.1.3.

### Without a board: QEMU

```bash
$D boot                                  # boot to the login prompt and exit (~10s)
$D sh 'uname -r' 'dmesg | tail -20'
$D sh 'zcat /proc/config.gz | grep -E "^CONFIG_(DRM_ROCKCHIP|ROCKCHIP_LVDS)="'
```

Same `### CMD/### RC` output as `dev`. The whole console transcript lands in
`/tmp/nesisv-driver/qemu/boot.log`. Each run copies the 1 GB rootfs to scratch
first, so the built image is never mounted rw. `/proc/config.gz` is enabled in
this kernel, which makes a booted VM the authoritative answer to "is this
symbol actually on".

### Health checks

```bash
$D modcheck       # orphan .ko in target/lib/modules (has panicked this board)
$D config-check   # live .config vs nesisv_defconfig
```

## Run (human path)

```bash
cd output-nesisv && make -j$(nproc)
minicom -D /dev/ttyUSB2 -b 1500000
```

Full SD-card reflash (**not run here** - no card in this machine):
`sudo dd if=output-nesisv/images/sdcard.img of=/dev/sdX bs=4M conv=fsync status=progress`.
Only needed for U-Boot/partition changes; day to day, `deploy` is enough.

## Gotchas

- **The debug console is `/dev/ttyUSB2`, not ttyUSB0.** `ttyUSB0`/`ttyUSB1`
  belong to a different adapter and are `plugdev`-owned; `ttyUSB2` is the
  `dialout` one. It only appears when the board is plugged in.
- **One reader per tty.** Close `minicom` before using `dev`/`deploy`/
  `screenshot`, or the two processes steal each other's bytes.
- **`deploy`, `push` and `screenshot` open ports on this host** (ephemeral,
  only for the call) that the board connects to. A host firewall blocking
  inbound from the board's subnet breaks all three.
- **`deploy` never touches U-Boot or the rootfs**, only the inactive boot slot
  and `boot-active`. Without `--reboot` nothing takes effect until `$D reboot`.
- **No `timeout(1)` on the board.** Busybox is built without it, so
  `timeout 15 ssh ...` fails with `-sh: timeout: not found`. Use
  `ssh -o ConnectTimeout=...` instead.
- **debugfs is not mounted on the board.** `/sys/kernel/debug/gpio` and the
  vop2 `summary` are empty until `mount -t debugfs none /sys/kernel/debug`.
- **`screenshot` shows stale pixels while an EGL/GBM app runs.** `/dev/fb0` is
  fbdev emulation; an app that takes DRM master (`kmscube`,
  `/root/maplibre-egl-demo`) scans out its own buffers and fb0 keeps the
  previous contents.
- **QEMU: `-cpu cortex-a72` breaks target userspace.** The toolchain targets
  cortex-a55 (ARMv8.2, LSE atomics); on an ARMv8.0 core `dbus-daemon` dies at
  `Illegal instruction` during rcS and the boot limps on with services missing.
  `qemu-console.py` uses `-cpu max`.
- **The DTB is right but the DTS "does nothing".** `LINUX_COPY_CUSTOM_DTS_FILES`
  runs inside `LINUX_BUILD_CMDS` (buildroot `linux/linux.mk`), so `linux-rebuild`
  *does* pick up DTS edits - but `BR2_GLOBAL_PATCH_DIR` patches are applied in the
  *patch* step, which a stale `.stamp_patched` makes Buildroot skip. Edit a patch
  under `nesisv-external/patches/linux/` and you need `kernel-repatch`.
- **`make savedefconfig` silently drops `BR2_GLOBAL_PATCH_DIR`** if `.config`
  has it empty, which un-applies the whole kernel patch series. Push changes the
  other way: edit `nesisv-external/configs/nesisv_defconfig`, then
  `make -C output-nesisv nesisv_defconfig`. `config-check` detects the drift.
- **`nesisv_defconfig:91: override: reassigning to symbol BR2_PACKAGE_I2C_TOOLS`**
  - listed twice in the defconfig. Harmless, printed on every reconfigure.
- **Orphan kernel modules panic the board.** `modules_install` only ever adds
  files; a `.ko` the current config no longer builds stays in
  `output-nesisv/target/lib/modules/<ver>/` and, with `CONFIG_MODVERSIONS` off,
  loads against wrong struct offsets. Run `modcheck` after any `=m` -> `=y`
  flip. Note `deploy`'s `rsync` is not `--delete`, so orphans survive on the
  board too.
- **`images/rootfs.ext4` is a symlink to `rootfs.ext2`.**
- **Don't edit `driver.sh` while it is running** - bash re-reads the script from
  the current file offset mid-execution and dies with a syntax error partway
  through the build.
- **Root has an empty password**, not `nesis` as `nesisv-external/README.md`
  claims (`BR2_TARGET_GENERIC_ROOT_PASSWD=""`). Both consoles rely on this.
- `nesisv-external/README.md` is stale in general: it describes Buildroot
  2025.02 / Linux 6.12.19 / a PCF8563 RTC. The build is Buildroot **2026.02**,
  Linux **7.1.3**, PCF2131. Trust the defconfig, not the README.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `timeout waiting for 'nesis-v login: '` on `dev` | Board is off, or minicom holds the port, or it is mid-boot - `$D watch 20` to look. |
| `[Errno 2] No such file or directory: '/dev/ttyUSB2'` | Board unplugged, or the adapter enumerated elsewhere - `ls -l /dev/ttyUSB*` and set `NESISV_PORT`. |
| `deploy` hangs in `wget` | Host firewall blocks the ephemeral HTTP port, or the board has no route to this host - `$D dev 'ip -4 addr; ip route'`. |
| `qemu exited (rc=...) waiting for 'nesis-v login: '` | Read `/tmp/nesisv-driver/qemu/boot.log`; a kernel that panics or can't mount `/dev/vda` shows up there. |
| `missing .../Image - run driver.sh image first` | Nothing built yet, or `images/` was cleaned. |
| dtc prints `also defined at ...my3568.dtsi:163` | Pre-existing duplicate label definitions (`&gmac0`, `&pinctrl` overridden in both files). Expected, not an error. |
| `Cannot find device "eth1"` at boot | Only under QEMU - one virtio NIC there. On hardware gmac1 is disabled anyway. |
