# Nesis V Buildroot External Tree

Buildroot external tree for **Nesis V**, a Kanardia aviation device based on the **MYIR MYD-LR3568** System-on-Module (RK3568).

## Overview

- **Device**: Nesis V (aviation computer)
- **SOM**: MYIR MYD-LR3568 (based on Rockchip RK3568)
- **Kernel**: Mainline Linux (6.12.19 from Buildroot 2025.02)
- **Bootloader**: Mainline U-Boot (2025.01 from Buildroot 2025.02)
- **Architecture**: ARM64 (Cortex-A55)

## Features

### Hardware Support
- ✅ Dual Gigabit Ethernet (GMAC0, GMAC1)
- ✅ eMMC storage
- ✅ USB 2.0 (4x ports)
- ✅ Dual CAN bus interfaces
- ✅ Multiple UARTs (6x serial ports)
- ✅ SATA (3x ports)
- ✅ PCIe 2.0 x1
- ✅ I2C buses
- ✅ SD card slot
- ✅ RTC (PCF8563)
- ✅ EEPROM (24C32)
- ✅ Status LEDs
- ✅ User button

### Software Stack
- Buildroot 2025.02
- Linux 6.12.19 (mainline)
- U-Boot 2025.01 (mainline)
- ARM Trusted Firmware (ATF)
- BusyBox userspace
- Dropbear SSH server
- Network tools (ethtool, iperf3, iproute2)
- CAN utilities
- Development tools (bash, nano, htop, screen)

## Device Tree Structure

The device tree is organized in a hierarchy:

```
rk3568.dtsi (mainline Rockchip SoC)
  └── my3568.dtsi (SOM module definition)
       └── nesis-v.dts (device-specific)
```

### my3568.dtsi
Defines common features of the MY3568 SOM module:
- Power regulators
- eMMC controller
- Dual Ethernet PHYs
- USB interfaces
- Debug UART

### nesis-v.dts
Nesis V specific features:
- CAN bus interfaces
- Additional serial ports
- SATA controllers
- PCIe
- LEDs and buttons
- I2C peripherals (RTC, EEPROM)

## Quick Start

### 1. Prepare Environment

```bash
cd /home/rok/src/Kanardia/Code/Head/Builder/rk3568
./prepare_buildroot_nesisv.sh
```

This script will:
- Download and extract Buildroot 2025.02
- Clone Rockchip binary blobs (rkbin)
- Verify external tree structure
- Configure Buildroot with nesisv_defconfig

### 2. Build

```bash
cd output-nesisv
make -j$(nproc)
```

Build time: ~1-2 hours on first build (depends on CPU)

### 3. Flash to SD Card

```bash
sudo bmaptool copy output-nesisv/images/sdcard.img.zst /dev/sdX
```

⚠️ Replace `/dev/sdX` with your actual SD card device!

`sdcard.img` spans 13.9 GiB (it shares the eMMC partition table, so the card
must be 16 GB or larger) but is written sparsely — only the loaders, `boot-0`
and the 512 MiB ext4 rootfs hold anything. Sizes in the table below predate
that layout. Each image ships in
two compressed forms plus its block map:

| File                | Size     | Notes                                      |
|---------------------|----------|--------------------------------------------|
| `sdcard.img.zst`    | ~83 MiB  | Smaller and quicker to write. Needs `zstd` on the flashing machine. |
| `sdcard.img.gz`     | ~118 MiB | Universal — `gzip` is on every machine.    |
| `sdcard.img.bmap`   | ~4 KiB   | Which blocks are real, plus SHA-256 per range. |
| `sdcard.img`        | 1.2 GiB apparent, ~321 MiB on disk | For local `dd` or QEMU. |

`bmaptool copy` decompresses on the fly, writes only the mapped ~321 MiB, and
verifies each range's checksum as it goes. It finds the map by stripping
extensions off the image name, so both `sdcard.img.zst` and `sdcard.img.gz`
resolve to `sdcard.img.bmap` on their own — keep the filenames in step if you
rename any.

Prefer the `.zst`: gzip is not seekable, so bmaptool has to stream the whole
compressed image even though it writes almost none of it. On `emmc.img` that is
the difference between 35 s and 10 s.

Without bmaptool installed:

```bash
sudo dd if=output-nesisv/images/sdcard.img of=/dev/sdX bs=4M conv=fsync status=progress
```

## Directory Structure

```
nesisv-external/
├── external.desc                    # External tree description
├── Config.in                        # Buildroot menu integration
├── external.mk                      # External packages (empty)
├── busybox.config                   # BusyBox configuration
├── linux.config                     # Linux kernel configuration
├── configs/
│   └── nesisv_defconfig            # Board defconfig
└── board/nesisv/
    ├── dts/
    │   ├── my3568.dtsi             # SOM module device tree
    │   └── nesis-v.dts             # Device-specific device tree
    ├── uboot.config                 # U-Boot config (redundant env, SquashFS)
    ├── u-boot-default.env           # U-Boot built-in default environment
    ├── image.its                    # FIT description (Image + nesis-v.dtb)
    ├── genimage.cfg                 # SD card / eMMC partition layout
    ├── post-build.sh                # Post-build hook (rootfs fixups)
    ├── post-image.sh                # Post-image hook (FIT, SquashFS, genimage)
    └── rootfs-overlay/              # Root filesystem overlay
        └── etc/
            ├── hostname
            ├── fw_env.config        -> /tmp/fw_env.config (written by S01fwenv)
            ├── init.d/S01fwenv      # generates the libubootenv YAML config
            ├── init.d/S99banner
            └── network/interfaces
```

## Partition Layout (SD card and eMMC)

`sdcard.img` and `emmc.img` carry the same GPT, so the partition numbers the
environment computes mean the same thing whichever card U-Boot came off.

```
Offset      | Size    | Content
------------|---------|----------------------------------
0x0000      | 32 KiB  | MBR / GPT header
0x8000      | 4 MiB   | idbloader.img (SPL + DDR init)
0x800000    | 4 MiB   | u-boot.itb (U-Boot + ATF BL31)
0xc00000    | 64 KiB  | U-Boot environment, primary
0xe00000    | 64 KiB  | U-Boot environment, redundant (2 MiB clear of the primary)
0x1000000   |         | GPT partitions below
```

| Part | Name        | Size     | Type | Content                                         |
|------|-------------|----------|------|-------------------------------------------------|
| p1   | `boot-0`    | 32 MiB   | 8300 | backup kernel: `boot.image`, booted with p3 as root |
| p2   | `boot-1`    | 32 MiB   | 8300 | retired, empty                                  |
| p3   | `rootfs`    | 512 MiB  | 8300 | ext4 backup root — Buildroot's `rootfs.ext4` as is |
| p4   | `root-0`    | 512 MiB  | 8305 | slot A: SquashFS root from BuildSys.rk/GlobalBuild.rk |
| p5   | `root-1`    | 512 MiB  | 8305 | slot B: SquashFS root from BuildSys.rk/GlobalBuild.rk |
| p6   | `root-data` | 192 MiB  | 8300 | empty btrfs, label `root-data`                  |
| p7   | `db`        | 4 GiB    | 8300 | empty btrfs, label `db`                         |
| p8   | `logger`    | 384 MiB  | 8300 | raw, set up on the device                       |
| p9   | `swap`      | 2 GiB    | 8300 | raw, set up on the device                       |
| p10  | `map`       | 5912 MiB | 8300 | empty ext4, label `map`                         |

The environment lives in the raw gap between `u-boot.itb` and `boot-0`, outside
every GPT partition, so it survives rewriting any partition. Two copies are
kept (`CONFIG_ENV_REDUNDANT`): an interrupted `saveenv` can never leave the
board without a readable environment.

`root-0` and `root-1` must stay at partitions 4 and 5 — U-Boot picks a slot
with `setexpr bp ${boot-active} + 4`, which is positional, not by name or UUID.
They are not filled by this build: their SquashFS comes from
BuildSys.rk/GlobalBuild.rk and is written separately.

If the active slot's `boot/image.itb` cannot be loaded, or `bootm` rejects it
(bad hash, no matching configuration), what happens depends on `boot-state`:

- **`normal`** — fall through to `boot-backup`: `image.itb` from `boot-0` (p1)
  with `root=` the ext4 backup on p3, read-write, Buildroot's own init.
  `boot-active`/`boot-state` are left untouched. A freshly flashed card, with
  both slots still empty, comes up this way.
- **`trying`** (the trial boot of a freshly written slot) — `reset`. The next
  boot finds `trying` still set, `boot-revert` flips back to the previous slot,
  and that one boots normally. A bad update never ends up on the backup root. `boot-0` and `rootfs` must therefore stay at partitions 1 and 3.

Run it by hand from the U-Boot prompt with `run boot-backup`.

`root-0`/`root-1` are type 8305 (ARM64 root), not Copy2eMMC's 8307 (ARM32
root, right on the sunxi product and wrong here). Nothing reads the type today.

`map` cannot be "rest of device" in a fixed-size image, so the total is
14248 MiB (13.9 GiB), under the ~14.56 GiB user area of the smallest parts sold
as "16 GB". The SD card therefore has to be 16 GB or larger. On a larger part,
`sgdisk -e` moves the backup GPT to the true end of the device and p10 can then
be grown in place, followed by `resize2fs` on its ext4.

```bash
sudo bmaptool copy output-nesisv/images/emmc.img.zst /dev/mmcblkX
```

Only the loaders, `boot-0` and the ext4 rootfs are mapped, so this writes a
few hundred MiB rather than 13.9 GiB.

## Boot Process

1. **BootROM** → Loads SPL from idbloader.img (at 32 KiB)
2. **SPL** → Initializes DDR and loads U-Boot
3. **U-Boot** → Runs `bootcmd` from its built-in environment
   (`board/nesisv/u-boot-default.env`): `boot-dev-detect` works out which card
   we came off, `boot-decide` resolves the A/B state machine, then
   `boot-normal` does
   `sqfsload mmc ${boot-dev}:${bp} ${loadaddr} boot/image.itb` out of the
   active SquashFS root (`bp` = 4 + `boot-active`) and
   `bootm ${loadaddr}#${model}-${size}-${hwver}`. If either step fails it
   falls back to `boot-backup` (p1 kernel, p3 ext4 root) in state `normal`, or
   resets so `boot-revert` runs in state `trying`
4. **Linux** → Kernel and nesis-v.dtb come from the FIT; the command line is
   built by `build_bootargs` (`root=/dev/mmcblk${boot-dev}p${bp} ro`), so
   Linux mounts the same SquashFS U-Boot loaded the FIT from
5. **Init** → `init=/boot/LinBoot` from the root slot

There is no extlinux.conf and nothing under `/boot` is read at boot time.

### Which MMC did we boot from?

The Rockchip SPL records the of-path of the device it loaded `u-boot.itb` from
in `/chosen/u-boot,spl-boot-device` of the control FDT it hands to U-Boot proper
(`spl_perform_arch_fixups()`, `arch/arm/mach-rockchip/spl-boot-order.c`). It also
records where the BootROM found the *first* stage, in `/chosen/bootsource`. Both
are readable from the U-Boot prompt:

```
=> fdt addr $fdtcontroladdr
=> fdt print /chosen
bootsource = "/mmc@fe2b0000"
u-boot,spl-boot-device = "/mmc@fe2b0000"
```

| of-path          | controller | medium | U-Boot   | Linux           |
|------------------|------------|--------|----------|-----------------|
| `/mmc@fe310000`  | sdhci      | eMMC   | `mmc 0`  | `/dev/mmcblk0`  |
| `/mmc@fe2b0000`  | sdmmc0     | SD     | `mmc 1`  | `/dev/mmcblk1`  |

The two numberings agree because U-Boot takes them from the `mmc0`/`mmc1`
aliases in `arch/arm/dts/rk356x-u-boot.dtsi` and Linux takes them from the
identical aliases in `board/nesisv/dts/rockchip/{my3568.dtsi,nesis-v.dts}`
(`drivers/mmc/core/block.c` names the disk after `host->index`, which
`of_alias_get_id()` fills in from the alias). That is a coincidence worth
preserving — if the two alias lists ever diverge, `boot-dev` will select the
right card for `sqfsload` and the wrong one for `root=`.

Note that SPL's own `Trying to boot from MMC2` message is off by one against
this table: `BOOT_DEVICE_MMC1` maps to block device 0 (eMMC) and
`BOOT_DEVICE_MMC2` to block device 1 (SD).

### Environment follows the boot device

`saveenv` writes back to the card U-Boot was loaded from, with no config change
between an SD and an eMMC boot. `env/mmc.c` calls `mmc_get_env_dev()` on both
the load and the save path, and Rockchip's implementation
(`arch/arm/mach-rockchip/board.c`) resolves that same
`/chosen/u-boot,spl-boot-device` property to an MMC device number.
`CONFIG_ENV_MMC_DEVICE_INDEX=1` is only the fallback for when the property is
missing.

The environment *script* has to be told separately, because the resolved device
number is not exported as a variable. `boot-dev-detect` reads the property back
out of the control FDT so that `boot-dev` — and therefore the `sqfsload` slot
and the `root=` node — track the same card:

```
boot-dev-detect=if fdt addr -q ${fdtcontroladdr}; then if fdt get value bootdevpath /chosen u-boot,spl-boot-device; then if test "${bootdevpath}" = "${boot-dev-emmc}"; then setenv boot-dev 0; else setenv boot-dev 1; fi; fi; fi
```

It runs first in `bootcmd` and does **not** `saveenv`, so the value is
recomputed on every boot and a stored `boot-dev` never pins the board to the
wrong card.

Userspace follows too, through libubootenv's YAML config and the
`/chosen/u-boot,env-config` property — see below.

### Telling userspace where the environment is

`fw_printenv`/`fw_setenv` cannot call `mmc_get_env_dev()`, so U-Boot hands the
answer over in the device tree. libubootenv's YAML config format defines several
named sets ("namespaces"), and the tools read
`/proc/device-tree/chosen/u-boot,env-config` and use that string to pick one —
no `-m` argument anywhere, no guessing at boot.

U-Boot stamps the property with `CONFIG_OF_ENV_SETUP`, which runs the `fdt_fixup`
variable against the kernel FDT just before boot with the blob already selected
as the working FDT:

```
fdt_fixup=fdt set /chosen u-boot,env-config ${env-config}
```

`env-config` is set to `emmc` or `sd` by `boot-dev-detect`, next to `boot-dev`,
so one device-tree lookup drives the boot slot, `root=` and the environment
namespace together. The fixup runs before `fdt_chosen()`, which only adds to
`/chosen`, so the property survives into Linux.

`/etc/fw_env.config` is a **symlink to `/tmp/fw_env.config`**, generated on every
boot by [`/etc/init.d/S01fwenv`](board/nesisv/rootfs-overlay/etc/init.d/S01fwenv):

```yaml
emmc:
  size: 0x10000
  devices:
    - path: /dev/mmcblk0
      offset: 0xc00000
    - path: /dev/mmcblk0
      offset: 0xe00000

sd:
  size: 0x10000
  devices:
    - path: /dev/mmcblk1
      ...
```

Two device entries per namespace is what makes libubootenv treat the set as
redundant, matching `CONFIG_ENV_REDUNDANT`. Keep `size` **above** `devices`: the
parser copies the namespace size into each device as it reads `path`, so a
`size` that comes later silently yields a zero-length environment.

It is generated rather than shipped static for one reason. libubootenv validates
*every* device in the file at parse time — `check_env_device()` `stat()`s and
`open()`s each path — and one failure aborts the whole parse, not just the
offending namespace. A static file naming both cards would therefore break
`fw_printenv` **entirely** on a production unit booted from eMMC with no SD card
inserted, taking the A/B updater down with it. `S01fwenv` emits only the
namespaces whose device is actually present, and puts the one named by the
device tree first, since libubootenv falls back to the first set in the file when
the property is missing. The symlink into `/tmp` also keeps this working on a
read-only SquashFS root.

## A/B Updates

The update protocol is inherited from the sunxi products:

| `boot-state` | U-Boot does                                                  |
|--------------|--------------------------------------------------------------|
| `normal`     | Boot the slot named by `boot-active`.                         |
| `once`       | Promote to `trying`, `saveenv`, then boot. Set by the updater after it has written the inactive slot and flipped `boot-active`. |
| `trying`     | The new slot already had its one chance and did not confirm — flip `boot-active` back and return to `normal`. |

Userspace confirms a good boot by setting `boot-state=normal` itself, with
`fw_setenv`, which addresses the same redundant pair on the same card U-Boot
booted from (see *Telling userspace where the environment is* above).

```sh
fw_printenv boot-active boot-state    # inspect
fw_setenv boot-state normal           # confirm a new slot is good
```

## Serial Console

- **UART**: UART2 (ttyS2)
- **Baud rate**: 1500000
- **Settings**: 8N1

```bash
screen /dev/ttyUSB0 1500000
# or
minicom -D /dev/ttyUSB0 -b 1500000
```

## Network Configuration

Default configuration (DHCP):
- **eth0**: GMAC0 (Ethernet 0)
- **eth1**: GMAC1 (Ethernet 1)

Edit `/etc/network/interfaces` in rootfs overlay for static IP.

## Customization

### Modify Device Tree

Edit the DTS files:
```bash
vim nesisv-external/board/nesisv/dts/nesis-v.dts
vim nesisv-external/board/nesisv/dts/my3568.dtsi
```

Rebuild:
```bash
cd output-nesisv
make linux-rebuild
make
```

### Add Packages

```bash
cd output-nesisv
make menuconfig
# Navigate to Target packages
# Select additional packages
make
```

### Modify Kernel Config

```bash
cd output-nesisv
make linux-menuconfig
make linux-rebuild
make
```

## Credentials

- **Default user**: root
- **Default password**: nesis
- **SSH**: Enabled via Dropbear

## Technical Notes

### Mainline vs Vendor Kernel

This configuration uses **mainline Linux and U-Boot** instead of Rockchip vendor kernel:

| Feature | Vendor Kernel | Mainline Kernel |
|---------|---------------|-----------------|
| Version | 6.1 (Rockchip) | 6.12.19 (mainline) |
| Multimedia | Full (MPP, camera) | Limited |
| GPU | Mali support | Basic support |
| Stability | Board-tested | Generic RK3568 |
| Updates | Slow | Regular |

**Advantages of mainline**:
- Latest kernel features and security patches
- Better long-term support
- Cleaner, standard device tree
- Easier to upstream changes

**Disadvantages**:
- Limited multimedia support
- May require custom drivers for proprietary features

### /etc/ld.so.cache

Buildroot ships no dynamic-linker cache and forbids `/etc/ld.so.conf`, so the
loader would otherwise search the default directories for each of the ~590
shared objects here — Qt5, Mesa and LLVM make that measurable at startup.
`board/nesisv/post-build.sh` generates the cache (444 libraries) at build time.

It has to be the **target's** ldconfig, run under `qemu-aarch64`. The build
host's x86-64 ldconfig cannot do it: its `readelflib` only knows x86 machine
types and rejects every library with `is for unknown machine 183`
(`EM_AARCH64`), leaving a valid-looking but empty 139-byte cache. Using
`${STAGING_DIR}/sbin/ldconfig` — a static-pie aarch64 binary from the same
glibc 2.41 the target runs — also guarantees the cache format matches the
loader that reads it. Hence `BR2_PACKAGE_HOST_QEMU` and
`BR2_PACKAGE_HOST_QEMU_LINUX_USER_MODE` in the defconfig.

post-build fails the build if the resulting cache has under 100 entries, since
that is exactly what the broken host-ldconfig path produces.

### Known Limitations

- ⚠️ GPU acceleration may be limited (Mali driver not in mainline)
- ⚠️ Video decoding hardware (MPP) not available
- ⚠️ Camera interfaces may require additional work
- ⚠️ Display output (HDMI/LVDS/eDP) may need tuning

For full multimedia support, consider using the vendor kernel from MYD-LR3568 SDK.

## Troubleshooting

### Build fails with "DDR blob not found"

Ensure rkbin is properly cloned:
```bash
rm -rf rkbin
./prepare_buildroot_nesisv.sh
```

### Boot hangs at "Starting kernel..."

Check:
1. Console UART is connected to UART2
2. Baud rate is set to 1500000
3. `model`/`size`/`hwver` name a configuration that exists in image.itb —
   `bootm` fails if `${model}-${size}-${hwver}` does not match one. List them
   with `mkimage -l output-nesisv/images/image.itb`.

Note that `bootdelay=0`: there is no prompt and no extlinux fallback, so the
serial console is the only way in if a slot is bad.

### No network after boot

Check kernel messages:
```bash
dmesg | grep gmac
dmesg | grep eth
```

Ensure PHY reset GPIOs are correct in device tree.

## Support

For issues specific to this buildroot configuration, contact Kanardia development team.

For general RK3568/Buildroot questions:
- [Buildroot mailing list](https://buildroot.org/lists.html)
- [Rockchip Linux community](https://opensource.rock-chips.com/)

## License

This external tree is provided under the same license as Buildroot (GPL-2.0+).

Device tree files are dual-licensed: GPL-2.0+ OR MIT.

---

**Created**: April 2026  
**Device**: Nesis V  
**Maintainer**: Kanardia
