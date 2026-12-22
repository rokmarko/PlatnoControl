# koki-external

Buildroot BR2_EXTERNAL tree for **KoKi - Koseze Kiosk** on the MYIR
MYD-LR3568 development board (MYC-LR3568 SOM, Rockchip RK3568).

- Buildroot 2026.11, mainline Linux 7.3.6, mainline U-Boot 2026.10
- Defconfig: `configs/koki_defconfig`
- Device tree: `board/koki/dts/rockchip/my3568.dtsi` (SOM) and
  `board/koki/dts/rockchip/rk3568-koki.dts` (carrier)
- Console: UART2, 1500000 8N1 (on-board CH342, `/dev/ttyACM0` on the host)

## Hardware enabled

| Block | Details |
|---|---|
| Display | HDMI only |
| Ethernet | gmac0 + gmac1, RGMII, Motorcomm YT8531S PHYs at MDIO address 0 |
| WiFi / BT | AP6256 (Broadcom BCM43456 rev C5): WiFi on sdmmc2, BT on uart8 |
| Storage | eMMC (mmcblk0), SD card (mmcblk1) |
| USB | 2x USB 3.0 (OTG + host), USB 2.0 host ports behind the on-board hub |
| Radio | CC1101 433 MHz on SPI2 M1 (`/dev/spidev2.0`), GDO0 = GPIO4_D2 (TX), GDO2 = GPIO0_C6/PWM7_IR (RX): Somfy RTS remote for the projection screen, `somfy up/down/my` (see `../../../Somfy/`) |
| Other | GPU (Panfrost), run/user LEDs, thermal shutdown |

## Build

```bash
./prepare_buildroot_koki.sh          # once: Buildroot, rkbin, configure
make -C output-koki -j$(nproc)
```

Output in `output-koki/images/`: `emmc.img(.gz)`, `sdcard.img(.gz)`,
`image.itb`, `rk3568-koki.dtb`.

For partition layout, boot flow, flashing the eMMC and driving the board, see
`../.claude/skills/run-koki/SKILL.md`.
