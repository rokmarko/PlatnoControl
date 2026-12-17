#!/usr/bin/env bash
# post-image.sh – builds the FIT image, wraps it in SquashFS, and assembles a
# single flashable sdcard.img via genimage.
#
# Boot chain this produces:
#   BootROM -> SPL (idbloader.img) -> U-Boot (u-boot.itb)
#     -> raw FIT from the active kernel partition (p1/p2)
#     -> bootm  -> Linux, root= the paired SquashFS slot (p4/p5), init=/boot/LinBoot
#
# The root slots are built by BuildSys.rk/GlobalBuild.rk, not here. This
# script fills boot-0 and boot-1 with image.itb, built by post-build.sh, and p3
# with the ext4 backup root.
#
# See board/nesisv/u-boot-default.env for the slot selection logic and
# board/nesisv/genimage.cfg for where the slots live on the card.
set -euo pipefail

BOARD_DIR="$(dirname "$(realpath "$0")")"
GENIMAGE_TMP="${BUILD_DIR}/genimage.tmp"
rm -rf "${GENIMAGE_TMP}"

echo "[post-image] Running genimage..."
genimage \
    --rootpath  "${TARGET_DIR}" \
    --tmppath   "${GENIMAGE_TMP}" \
    --inputpath "${BINARIES_DIR}" \
    --outputpath "${BINARIES_DIR}" \
    --config    "${BOARD_DIR}/genimage.cfg"

# Both images are written sparsely by genimage - they share one 13.9 GiB
# table of which only the loaders, boot-0 and the 512 MiB ext4 rootfs hold
# anything. bmaptool records which blocks are actually mapped so
# flashing writes only those. Must run on the raw image, before compression:
# it is the sparse map on disk that it reads.
#
# Each image is written twice, because the two formats answer different needs
# and bmaptool takes whichever it is handed:
#
#   .gz   universal. bmaptool shells out to a command-line decompressor on
#         whatever machine writes the card, and gzip is the one that is always
#         installed. pigz is a drop-in emitting identical .gz much faster, so
#         use it when present - what a user ends up with is the same file.
#   .zst  smaller and quicker to write. Needs zstd on the flashing machine,
#         which is why it supplements .gz rather than replacing it.
#
# The gap is wide on emmc.img, which is almost entirely zeroes (figures below
# are from the old layout, before rootfs moved into emmc.img too):
#
#            sdcard.img            emmc.img
#   pigz -6  118 MiB /  7.4 s      25.0 MiB / 18.6 s
#   zstd -19  83 MiB / 41.0 s       8.0 MiB / 17.2 s
#   zstd -12  93 MiB /  7.1 s       8.9 MiB /  9.1 s
#
# -19 is the release-quality setting and costs about a minute per build across
# both images; drop to -12 if that becomes annoying while iterating, for ~10%
# more size. -T0 uses every core.
#
# bmaptool copy finds the map by stripping extensions, so both <img>.gz and
# <img>.zst resolve to <img>.bmap with no extra flag. Keep the names in step.
if command -v pigz >/dev/null 2>&1; then
    GZIP_CMD="pigz"
else
    GZIP_CMD="gzip"
fi

# for img in sdcard.img emmc.img; do
for img in sdcard.img; do
    echo "[post-image] Creating block map (${img}.bmap)..."
    "${HOST_DIR}/bin/bmaptool" create -o "${BINARIES_DIR}/${img}.bmap" \
        "${BINARIES_DIR}/${img}"

    echo "[post-image] Compressing ${img} with ${GZIP_CMD} and zstd..."
    rm -f "${BINARIES_DIR}/${img}.gz" "${BINARIES_DIR}/${img}.zst"
    "${GZIP_CMD}" -6 -c "${BINARIES_DIR}/${img}" > "${BINARIES_DIR}/${img}.gz"
#    "${HOST_DIR}/bin/zstd" -19 -T0 -q -c "${BINARIES_DIR}/${img}" > "${BINARIES_DIR}/${img}.zst"
done

echo ""
echo "[post-image] Root slots p4/p5 are empty - until a BuildSys SquashFS root is"
echo "[post-image] written, U-Boot falls back to boot-0 + the ext4 rootfs (p3)."
echo "[post-image]"
echo "[post-image] SD card (16 GB or larger):"
echo "[post-image]   ✓ ${BINARIES_DIR}/sdcard.img.{gz,zst}  ($(du -h "${BINARIES_DIR}/sdcard.img.gz" | cut -f1) / $(du -h "${BINARIES_DIR}/sdcard.img.zst" | cut -f1), writes $(du -h "${BINARIES_DIR}/sdcard.img" | cut -f1))"
echo "[post-image]     sudo bmaptool copy ${BINARIES_DIR}/sdcard.img.zst /dev/sdX"
echo "[post-image]"
echo "[post-image] eMMC (same table):"
echo "[post-image]   ✓ ${BINARIES_DIR}/emmc.img.{gz,zst}  ($(du -h "${BINARIES_DIR}/emmc.img.gz" | cut -f1) / $(du -h "${BINARIES_DIR}/emmc.img.zst" | cut -f1), writes $(du -h "${BINARIES_DIR}/emmc.img" | cut -f1))"
echo "[post-image]     sudo bmaptool copy ${BINARIES_DIR}/emmc.img.zst /dev/mmcblkX"
echo "[post-image]     sudo sgdisk -e /dev/mmcblkX  # move backup GPT to end of device"
