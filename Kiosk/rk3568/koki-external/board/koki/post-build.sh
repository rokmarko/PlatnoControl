#!/usr/bin/env bash
# post-build.sh – rootfs fixups for KoKi (Koseze Kiosk, MYD-LR3568).
#
# KoKi does not boot through extlinux: U-Boot's built-in environment
# (board/koki/u-boot-default.env) reads image.itb raw from the active kernel
# partition (or from /boot of the ext4 backup root) and boots it with bootm, so
# the kernel, the DTB and the kernel command line all come from the FIT and the
# environment.
#
# The FIT is built here, not in post-image.sh, because rootfs.ext4 needs a copy
# in /boot and is generated right after this script.
set -euo pipefail

TARGET_DIR="$1"
BOARD_DIR="$(dirname "$(realpath "$0")")"

# U-Boot's own mkimage, not host-uboot-tools'. Buildroot builds the latter with
# CONFIG_MKIMAGE_DTC_PATH empty, so MKIMAGE_DTC expands to "" and its internal
# dtc call comes out as "-I dts -O dtb ..." -> "sh: 1: -I: not found". This one
# is built with the right dtc path, and being the same U-Boot revision that
# parses the FIT at boot it is the more honest choice anyway.
MKIMAGE=$(echo "${BUILD_DIR}"/uboot-*/tools/mkimage)
if [ ! -x "${MKIMAGE}" ]; then
    echo "[post-build] ERROR: no mkimage at ${BUILD_DIR}/uboot-*/tools/mkimage" >&2
    exit 1
fi

# dtc resolves /incbin/ relative to the directory holding the .its, not the
# working directory, and image.its names ./Image and ./rk3568-koki.dtb. So the .its
# has to sit next to them in BINARIES_DIR. Copying it there also leaves a record
# of exactly what went into image.itb.
echo "[post-build] Building image.itb (FIT: Image + rk3568-koki.dtb)..."
cp -f "${BOARD_DIR}/image.its" "${BINARIES_DIR}/image.its"
(
    cd "${BINARIES_DIR}"
    "${MKIMAGE}" -f image.its image.itb
)

# The ext4 backup root carries its own kernel: boot-backup loads this copy, so it
# always matches the modules in that root, whatever the updater does to p1/p2.
install -D -m 0644 "${BINARIES_DIR}/image.itb" "${TARGET_DIR}/boot/image.itb"

# Drop the extlinux directory a previous build of this tree may have left in
# the target, so a stale extlinux.conf cannot be mistaken for the live config.
rm -rf "${TARGET_DIR}/boot/extlinux"

#
# Drop libclc's OpenCL C bitcode. Buildroot force-feeds it to the target
# through a select chain we cannot break from configs/koki_defconfig:
#
#   MESA3D_GALLIUM_DRIVER_PANFROST
#     -> MESA3D_NEEDS_PRECOMP_COMPILER
#       -> MESA3D_OPENCL
#         -> { CLANG, LIBCLC }
#
# Panfrost really does need the precompiled-shader compiler, but only on the
# host: package/mesa3d/mesa3d.mk builds it with "-Dmesa-clc=system
# -Dprecomp-compiler=system" against host-mesa3d and host-libclc, and
# host-libclc is restricted to the single target Mesa needs
# (LIBCLC_TARGETS_TO_BUILD=spirv64-mesa3d-). The *target* libclc has no such
# restriction, so it installs bitcode for every target LLVM knows: amdgcn, the
# whole gfx6xx-gfx12xx Radeon range, r600, nvptx, clspv and spirv. That is 68
# MiB of AMD and NVIDIA code on a board whose GPU is a Mali G52.
#
# Nothing can use it: RUSTICL is off, so mesa3d installs no OpenCL runtime at
# all - no libMesaOpenCL, no libRusticl, no libOpenCL - and nothing in the
# rootfs references share/clc. Since a "select" cannot be overridden from a
# defconfig, stripping it here is the only lever we have.
#
# The same select drags in target clang, which is dead for the same reason, so
# it goes too - see the clang block below.
#
clc_and_clang_cruft=(
    # libclc: the OpenCL C bitcode itself.
    usr/share/clc

    # clang. package/llvm-project/clang/clang.mk already strips the driver
    # binaries and headers from the target (CLANG_FILES_TO_REMOVE covers
    # /usr/bin/clang*, /usr/lib/clang, /usr/share/clang and the scan-build
    # front ends), which leaves just the libraries and one stray tool. They
    # form a closed loop: diagtool is the only thing in the whole rootfs that
    # links libclang-cpp, and libclang/libclang-cpp are only needed by each
    # other, so removing all of them together leaves no dangling NEEDED.
    usr/bin/diagtool
    usr/lib/libclang.so
    usr/lib/libclang.so.21.1
    usr/lib/libclang.so.21.1.8
    usr/lib/libclang-cpp.so
    usr/lib/libclang-cpp.so.21.1

    # scan-build's Python support. Buildroot removes the /usr/bin/scan-build
    # and /usr/share/scan-build halves but leaves these behind, so they are
    # orphaned even before we touch anything.
    usr/lib/libear
    usr/lib/libscanbuild

    # spirv-llvm-translator and spirv-tools, the other two packages
    # MESA3D_NEEDS_PRECOMP_COMPILER selects. Same story: the translation from
    # SPIR-V happens on the host at build time, so the command line tools and
    # every SPIRV-Tools library except the core one are dead on the target.
    #
    # Careful here - unlike clang this is NOT all removable. See the
    # libSPIRV-Tools.so note below.
    usr/bin/llvm-spirv
    usr/bin/spirv-as
    usr/bin/spirv-cfg
    usr/bin/spirv-diff
    usr/bin/spirv-dis
    usr/bin/spirv-lesspipe.sh
    usr/bin/spirv-link
    usr/bin/spirv-lint
    usr/bin/spirv-objdump
    usr/bin/spirv-opt
    usr/bin/spirv-reduce
    usr/bin/spirv-val
    usr/lib/libLLVMSPIRVLib.so
    usr/lib/libLLVMSPIRVLib.so.21.1
    usr/lib/libSPIRV-Tools-diff.so
    usr/lib/libSPIRV-Tools-link.so
    usr/lib/libSPIRV-Tools-lint.so
    usr/lib/libSPIRV-Tools-opt.so
    usr/lib/libSPIRV-Tools-reduce.so
    usr/lib/libSPIRV-Tools-shared.so
)

# Two libraries in this area are load-bearing and must NOT be added above:
#
#   usr/lib/libLLVM.so.21.1     )  both are NEEDED entries of
#   usr/lib/libSPIRV-Tools.so   )  usr/lib/libgallium-*.so
#
# libgallium is the Mesa megadriver - Mesa 26 dropped the per-driver
# /usr/lib/dri/*_dri.so layout - so it is where Panfrost actually lives.
# Dropping either of these takes the GPU down with it, and it would only show
# up as a loader failure on the board. libSPIRV-Tools.so is easy to mistake
# for more of the same dead SPIR-V tooling: it is not, it is the one piece of
# spirv-tools that ships for real.

for f in "${clc_and_clang_cruft[@]}"; do
    if [ -e "${TARGET_DIR}/${f}" ]; then
        rm -rf "${TARGET_DIR:?}/${f}"
    fi
done
echo "[post-build] Removed unused libclc bitcode, target clang and SPIR-V tooling."

# Nothing may be left pointing at what we just deleted. A dangling NEEDED
# would only show up as a runtime loader failure on the board, so fail the
# build here instead.
removed_libs='libclang|libLLVMSPIRVLib|libSPIRV-Tools-(diff|link|lint|opt|reduce|shared)'
dangling=$(find "${TARGET_DIR}" -type f \( -name '*.so*' -o -perm -u+x \) \
    -exec sh -c 'readelf -d "$1" 2>/dev/null | grep -qE "NEEDED.*($2)" && echo "$1"' _ {} "${removed_libs}" \; 2>/dev/null)
if [ -n "${dangling}" ]; then
    echo "[post-build] ERROR: these still link against a library we removed:" >&2
    echo "${dangling}" >&2
    exit 1
fi

#
# Generate /etc/ld.so.cache.
#
# Buildroot ships no cache at all (and actively forbids /etc/ld.so.conf), so
# without this the loader stats its way through the default directories for
# every one of the ~590 shared objects in this rootfs. Qt5, Mesa and LLVM make
# that a measurable chunk of startup.
#
# It has to be the TARGET's ldconfig, run under qemu-user. The build host's
# x86-64 ldconfig cannot do it: its readelflib only knows x86 machine types and
# rejects every library here with "is for unknown machine 183" (EM_AARCH64),
# leaving a valid-looking but empty 139-byte cache. Using the toolchain's own
# ldconfig also guarantees the cache format matches the glibc that will read it
# (both 2.41 here) rather than whatever the host happens to run.
#
# ${STAGING_DIR}/sbin/ldconfig is a static-pie aarch64 binary, so qemu-user
# needs no library path or sysroot setup, and "-r" turns out not to need root.
#
LDCONFIG="${STAGING_DIR}/sbin/ldconfig"
if [ -x "${LDCONFIG}" ] && command -v qemu-aarch64 >/dev/null 2>&1; then
    qemu-aarch64 "${LDCONFIG}" -r "${TARGET_DIR}"

    # An empty cache means ldconfig silently rejected everything - the exact
    # failure the host binary produces - so treat it as an error rather than
    # shipping a cache that does nothing.
    #
    # Capture first and parse the variable: piping ldconfig into "head -1"
    # under "set -o pipefail" makes the pipeline fail on the SIGPIPE that head
    # delivers, which is not an error worth reacting to here.
    cache_info=$(qemu-aarch64 "${LDCONFIG}" -C "${TARGET_DIR}/etc/ld.so.cache" -p 2>/dev/null || true)
    entries=$(printf '%s\n' "${cache_info}" | sed -n '1s/^\([0-9][0-9]*\).*/\1/p')
    if [ "${entries:-0}" -lt 100 ]; then
        echo "[post-build] ERROR: ld.so.cache has only ${entries} entries" >&2
        exit 1
    fi
    echo "[post-build] Generated /etc/ld.so.cache (${entries} libraries)."
else
    echo "[post-build] ERROR: need ${STAGING_DIR}/sbin/ldconfig and qemu-aarch64" >&2
    echo "[post-build]        (BR2_PACKAGE_HOST_QEMU + _LINUX_USER_MODE)" >&2
    exit 1
fi

#
# Platno LAN relay (phone <-> screen.php). Relay/ in the PlatnoControl repo is
# the only copy of the source: install it from there so the image always runs
# what is committed. /etc/init.d/S60relay starts it via /usr/sbin/platno-relay.
#
RELAY_SRC="$(realpath "${BOARD_DIR}/../../../../../Relay")"
for f in platno_relay.py mirror.html; do
    if [ ! -f "${RELAY_SRC}/${f}" ]; then
        echo "[post-build] ERROR: ${RELAY_SRC}/${f} missing (Platno LAN relay)" >&2
        exit 1
    fi
    install -D -m 0644 "${RELAY_SRC}/${f}" "${TARGET_DIR}/opt/platno-relay/${f}"
done
echo "[post-build] Installed the Platno LAN relay from ${RELAY_SRC}."

# Somfy RTS remote for the projection screen (CC1101 on SPI2, see
# rk3568-koki.dts). Same idea: Somfy/ in the repo is the only copy of the
# script; /usr/bin/somfy (overlay) runs it with KoKi's SPI bus and GPIOs.
SOMFY_SRC="$(realpath "${BOARD_DIR}/../../../../../Somfy")/somfy_rts.py"
if [ ! -f "${SOMFY_SRC}" ]; then
    echo "[post-build] ERROR: ${SOMFY_SRC} missing (Somfy RTS remote)" >&2
    exit 1
fi
install -D -m 0755 "${SOMFY_SRC}" "${TARGET_DIR}/opt/somfy/somfy_rts.py"

# Its screen side: the userscript that Tampermonkey runs on the PC kiosk. cog
# injects it (--user-script, patches/cog) from here; see koki-kiosk.
US_SRC="$(realpath "${BOARD_DIR}/../../../../../Script")/platno-screen-lan.user.js"
if [ ! -f "${US_SRC}" ]; then
    echo "[post-build] ERROR: ${US_SRC} missing (screen side of the LAN relay)" >&2
    exit 1
fi
install -D -m 0644 "${US_SRC}" "${TARGET_DIR}/usr/share/koki-kiosk/userscripts/platno-screen-lan.user.js"

# Boot splash (board/koki/splash, made by make-splash.py), unpacked for
# fbsplash (S00splash), which reads only raw PPM.
SPLASH_DIR="${BOARD_DIR}/splash"
for lines in 2160 1080; do
    gunzip -c "${SPLASH_DIR}/splash-${lines}.ppm.gz" > "${TARGET_DIR}/usr/share/koki-kiosk/splash-${lines}.ppm"
    chmod 0644 "${TARGET_DIR}/usr/share/koki-kiosk/splash-${lines}.ppm"
done

# Mount point of the persistent data partition (p6, see S05data). git keeps no
# empty directories, so it cannot live in the overlay.
install -d -m 0755 "${TARGET_DIR}/data"

#
# SSH: root has no password, so sshd (PermitRootLogin prohibit-password, the
# OpenSSH default) only lets in keys. They come from board/koki/authorized_keys,
# which is local to each build host and kept out of git.
#
if [ -f "${BOARD_DIR}/authorized_keys" ]; then
    install -d -m 0700 "${TARGET_DIR}/root/.ssh"
    install -m 0600 "${BOARD_DIR}/authorized_keys" "${TARGET_DIR}/root/.ssh/authorized_keys"
    echo "[post-build] Installed /root/.ssh/authorized_keys ($(grep -c . "${BOARD_DIR}/authorized_keys") keys)."
else
    echo "[post-build] WARNING: no ${BOARD_DIR}/authorized_keys - nobody can log in over SSH." >&2
fi

echo "[post-build] KoKi rootfs ready (boot via U-Boot A/B SquashFS slots)."
