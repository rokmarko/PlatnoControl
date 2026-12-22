#!/usr/bin/env bash
# KoKi - Koseze Kiosk (RK3568 / MYIR MYD-LR3568) build + run driver.
#
# All paths are resolved relative to the project root (the directory holding
# koki-external/ and output-koki/ - or output-nesisv/ until that is retired),
# so this works from any cwd.
#
#   ./driver.sh dtb                  fast DTS -> DTB compile, no buildroot (~1s)
#   ./driver.sh fdt <regex>          grep the compiled DTB (decompiled source)
#   ./driver.sh dtb-stale            is images/rk3568-koki.dtb behind the DTS?
#   ./driver.sh kernel               buildroot linux-rebuild + repack images
#   ./driver.sh image                full buildroot build
#   ./driver.sh kernel-repatch       dirclean + rebuild, after editing patches/
#   ./driver.sh boot                 boot the built image under QEMU to a login
#   ./driver.sh sh '<cmd>' ...       ... and run shell commands on it
#
# ...and against the REAL board on /dev/ttyACM0 (UART2 via the on-board CH342, 1500000 8N1):
#   ./driver.sh dev '<cmd>' ...      run shell commands over the debug console
#   ./driver.sh watch [secs]         tail the board console
#   ./driver.sh screenshot [out.png] what HDMI shows now (koki-grab over SSH),
#                                    cog's page included; PNG if Pillow is there
#   ./driver.sh screenshot-fb0 [out.png] grab /dev/fb0 (fbdev console only)
#   ./driver.sh deploy [--reboot]    DISABLED: slots are now BuildSys roots (p4/p5)
#   ./driver.sh deploy-modules       replace /lib/modules/<ver> on the board
#   ./driver.sh push LOCAL REMOTE    copy one file onto the board
#   ./driver.sh sync [-n]            rsync the built rootfs onto the LIVE root
#                                    (-n dry run: list what would change)
#   ./driver.sh slot [0|1]           show / set boot-active (rollback)
#   ./driver.sh reboot               reboot and wait for the login prompt
#   ./driver.sh config-check         defconfig vs live .config drift
#   ./driver.sh modcheck             orphan .ko files left in target/ (panics)
#   ./driver.sh status               what is built, and how stale
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
EXT="$ROOT/koki-external"
if [ -z "${OUTPUT_DIR:-}" ] && [ ! -d "$ROOT/output-koki" ] && [ -d "$ROOT/output-nesisv" ]; then
    OUTPUT_DIR="$ROOT/output-nesisv"     # pre-rename build dir, kept for now
fi
OUT="${OUTPUT_DIR:-$ROOT/output-koki}"
DTSDIR="$EXT/board/koki/dts/rockchip"
WORK="${KOKI_WORK:-${TMPDIR:-/tmp}/koki-driver}"
JOBS="${JOBS:-$(nproc)}"

mkdir -p "$WORK"

kernel_dir() {
    local d v
    # The configured version, not the first linux-* dir: a kernel bump leaves
    # the old build tree behind, and picking it checks against stale sources.
    v=$(sed -n 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="\(.*\)"$/\1/p' "$OUT/.config" 2>/dev/null)
    if [ -n "$v" ] && [ -d "$OUT/build/linux-$v" ]; then
        d="$OUT/build/linux-$v"
    else
        d=$(ls -d "$OUT"/build/linux-[0-9]* 2>/dev/null | sort -V | tail -1) || true
    fi
    [ -n "${d:-}" ] || { echo "no kernel source in $OUT/build - run '$0 image'" >&2; exit 1; }
    echo "$d"
}

# ---------------------------------------------------------------- dtb --------
# Compiles the board DTS exactly the way the kernel would, but straight out of
# the external tree with cpp+dtc.  ~1s vs ~2min for 'kernel'.  This is the loop
# to use while editing rk3568-koki.dts / my3568.dtsi.
cmd_dtb() {
    local K KD
    K="$(kernel_dir)"; KD="$K/arch/arm64/boot/dts"
    rm -f "$WORK/rk3568-koki.dtb"
    # $DTSDIR first so the external my3568.dtsi wins over the stale copy
    # buildroot leaves in the kernel tree.
    cpp -nostdinc -undef -x assembler-with-cpp \
        -I "$DTSDIR" -I "$K/include" -I "$KD" -I "$KD/rockchip" \
        "$DTSDIR/rk3568-koki.dts" -o "$WORK/rk3568-koki.pp.dts"
    if ! dtc -I dts -O dtb -o "$WORK/rk3568-koki.dtb" "$WORK/rk3568-koki.pp.dts" \
            2>"$WORK/dtc.err"; then
        cat "$WORK/dtc.err" >&2
        return 1
    fi
    # dtc's remaining warnings on this DT are all pre-existing and benign.
    grep -vE "unit_address|simple_bus|graph_child|avoid_default_addr|interrupt_provider" \
        "$WORK/dtc.err" >&2 || true
    echo "OK: $WORK/rk3568-koki.dtb ($(stat -c %s "$WORK/rk3568-koki.dtb") bytes)"
}

cmd_fdt() {
    [ -f "$WORK/rk3568-koki.dtb" ] || cmd_dtb >/dev/null 2>&1
    dtc -I dtb -O dts "$WORK/rk3568-koki.dtb" 2>/dev/null |
        grep -n -A"${CTX:-10}" -E "${1:?usage: $0 fdt <regex>}"
}

cmd_dtb_stale() {
    cmd_dtb >/dev/null 2>&1
    local built="$OUT/images/rk3568-koki.dtb"
    [ -f "$built" ] || { echo "no $built yet"; return 0; }
    if cmp -s "$WORK/rk3568-koki.dtb" "$built"; then
        echo "images/rk3568-koki.dtb is UP TO DATE with the DTS"
    else
        echo "images/rk3568-koki.dtb is STALE - run '$0 kernel'"
        diff <(dtc -I dtb -O dts "$built" 2>/dev/null) \
             <(dtc -I dtb -O dts "$WORK/rk3568-koki.dtb" 2>/dev/null) | head -60 || true
    fi
}

# ------------------------------------------------------------- build ---------
# linux-rebuild re-runs LINUX_BUILD_CMDS, which re-copies the external DTS into
# the kernel tree (LINUX_COPY_CUSTOM_DTS_FILES lives in the *build* step, not
# post-patch), so a DTS edit does propagate.  A *patch* edit does not - see
# 'kernel-repatch'.  The trailing plain make regenerates boot.vfat/sdcard.img.
cmd_kernel() {
    make -C "$OUT" linux-rebuild
    make -C "$OUT" -j"$JOBS"
}

cmd_kernel_repatch() {
    make -C "$OUT" linux-dirclean
    make -C "$OUT" -j"$JOBS" linux-rebuild
    make -C "$OUT" -j"$JOBS"
}

cmd_image() { make -C "$OUT" -j"$JOBS"; }

# -------------------------------------------------------------- run ----------
cmd_boot() {
    python3 "$HERE/qemu-console.py" --images "$OUT/images" --work "$WORK/qemu"
}

cmd_sh() {
    python3 "$HERE/qemu-console.py" --images "$OUT/images" --work "$WORK/qemu" "$@"
}

# ----------------------------------------------------- real hardware ---------
# UART2 debug console, /dev/ttyACM0 at 1500000 8N1 (KOKI_PORT overrides).
# Close minicom first - two readers on one tty steal each other's bytes.
BOARD=(python3 "$HERE/board-console.py")

cmd_dev()        { "${BOARD[@]}" "$@"; }
cmd_watch()      { "${BOARD[@]}" --watch --timeout "${1:-20}"; }
cmd_screenshot_fb0() { "${BOARD[@]}" --screenshot "${1:-$WORK/panel.png}"; }

# The board's global IPv4 addresses, asked over the console (DHCP, the cable
# may move between eth0 and eth1, and WiFi may be up too). board_ip: the first.
board_ips() {
    "${BOARD[@]}" 'ip -4 -o addr show scope global | sed -n "s|.* inet \([0-9.]*\)/.*|\1|p"' \
        | grep -E '^[0-9]+(\.[0-9]+){3}$'
}
board_ip() { board_ips | head -1; }

# koki-grab reads the framebuffer the display controller scans out (cog's
# buffer while the kiosk runs) and writes PPM to stdout; 6 MB at 1080p, so it
# comes over SSH, not the console.
cmd_screenshot() {
    local out="${1:-$WORK/screen.png}" bip ppm
    bip=$(board_ip)
    [ -n "$bip" ] || { echo "screenshot: board has no IPv4 address" >&2; return 1; }
    ppm="${out%.*}.ppm"
    ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$bip" koki-grab - > "$ppm" || return 1
    if [ "${out##*.}" = ppm ]; then
        echo "[screenshot] $ppm"
    elif python3 -I -c 'import sys; from PIL import Image; Image.open(sys.argv[1]).save(sys.argv[2])' "$ppm" "$out" 2>/dev/null; then
        rm -f "$ppm"; echo "[screenshot] $out"
    else
        echo "[screenshot] $ppm (no Pillow for PNG)"
    fi
}
cmd_reboot()     { "${BOARD[@]}" --reboot; }

# The board pulls over HTTP from a server board-deploy.py runs for the call;
# commands go over the console. 'deploy' writes boot.image (FIT: Image + dtb in
# SquashFS) to the slot that is NOT active, reads it back, and only then flips
# boot-active - the running slot stays the fallback ('slot 0'/'slot 1').
DEPLOY=(python3 "$HERE/board-deploy.py")

cmd_deploy()         { "${DEPLOY[@]}" boot "$@"; }
cmd_deploy_modules() { "${DEPLOY[@]}" modules; }
cmd_push()           { "${DEPLOY[@]}" push "$@"; }
cmd_slot()           { "${DEPLOY[@]}" slot "$@"; }

# 'sync': make the board's running root match images/rootfs.ext2 without a
# reflash. The source is the built ext4 image, not target/: Buildroot applies
# owners, modes, setuid bits and the generated /etc/passwd|shadow|group only
# while making the image. debugfs rdump unpacks it (modes and mtimes kept); a
# read-only rsync daemon serves it for the call and the board pulls (there is
# no SSH server on the board). rsync writes each file under a temp name and
# renames it, so running programs keep their old copy until restarted.
# Runtime and local state below is never touched; neither is the kernel in
# use: /boot/image.itb is replaced and takes effect at the next reboot.
SYNC_PORT=18873
SYNC_KEEP=(/dev/ /proc/ /sys/ /tmp/ /run/ /data/ /var/lib/ /lost+found/ '/root/.*'
           /crond.reboot /etc/wpa_supplicant.conf /etc/default/koki-kiosk
           /etc/default/ntp /etc/default/platno-relay '/etc/ssh/ssh_host_*')
cmd_sync() {
    # --checksum: every rebuild re-stamps files with unchanged content; compare
    # content so only real changes are written (eMMC wear, running binaries)
    local opts="--checksum" o img="$OUT/images/rootfs.ext2" stage="$WORK/rootfs-sync"
    for o in "$@"; do
        case $o in
            -n) opts="$opts --dry-run" ;;
            *) echo "sync: unknown option $o" >&2; return 2 ;;
        esac
    done
    [ -f "$img" ] || { echo "sync: $img missing - build first" >&2; return 1; }

    local bip hip bips
    bips=$(board_ips | tr '\n' ' ')
    bip=${bips%% *}
    [ -n "$bip" ] || { echo "sync: board has no IPv4 address" >&2; return 1; }
    hip=$(ip -4 route get "$bip" | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    echo "[sync] board $bip, host $hip"

    rm -rf "$stage"; mkdir -p "$stage"
    # rdump complains it cannot chown as a normal user; modes are what matter
    debugfs -R "rdump / $stage" "$img" >/dev/null 2>&1 || true
    [ -x "$stage/bin/busybox" ] || { echo "sync: unpacking $img failed" >&2; return 1; }
    echo "[sync] unpacked $(du -sh "$stage" | cut -f1) from $(basename "$img")"

    cat > "$WORK/rsyncd.conf" <<CONF
pid file = $WORK/rsyncd.pid
use chroot = no
[koki]
    path = $stage
    read only = yes
    hosts allow = $bips
CONF
    rsync --daemon --no-detach --config="$WORK/rsyncd.conf" --address="$hip" \
          --port=$SYNC_PORT --log-file="$WORK/rsyncd.log" &
    local dpid=$!
    trap "kill $dpid 2>/dev/null" RETURN
    sleep 1

    local ex="" k
    for k in "${SYNC_KEEP[@]}"; do ex="$ex --exclude='$k'"; done
    # -x: never descend into (or delete inside) other mounts on the board
    "${BOARD[@]}" --timeout 900 \
        "rsync -rlptDHx --delete --numeric-ids --itemize-changes --stats $opts $ex rsync://$hip:$SYNC_PORT/koki/ / > /tmp/sync.log 2>&1; echo rsync-rc=\$?; sync" \
        'grep -E "^([<>ch][fdLDS]|\*deleting)" /tmp/sync.log | tail -40; grep -E "^(Number of (regular )?files transferred|Number of deleted files|Total transferred file size):" /tmp/sync.log'
}

# ------------------------------------------------------------ checks ---------
cmd_config_check() {
    local t="$WORK/config-check" br
    rm -rf "$t"; mkdir -p "$t"
    # Use the Buildroot tree that generated $OUT - mkmakefile records it in the
    # first line of $OUT/Makefile - so a version bump cannot leave this behind.
    br=$(sed -n '1s|.*generated by \(.*\)/support/scripts/mkmakefile.*|\1|p' "$OUT/Makefile")
    [ -d "${br:-}" ] || { echo "cannot find the Buildroot tree from $OUT/Makefile" >&2; return 1; }
    # kconfig's own host-tool build is noisy; keep only defconfig warnings
    make -C "$br" BR2_EXTERNAL="$EXT" O="$t" koki_defconfig \
        >"$t/log" 2>&1 || { cat "$t/log"; return 1; }
    grep -E "koki_defconfig:[0-9]+" "$t/log" || true
    if diff <(grep -v '^#' "$t/.config" | sort) <(grep -v '^#' "$OUT/.config" | sort) \
         | grep -vE "BR2_DEFCONFIG=|BR2_EXTERNAL_KOKI_PATH=|BR2_EXTERNAL_KOKI_VERSION=|^[0-9,]+c[0-9,]+$|^---$"; then
        echo "^^ live .config DIFFERS from koki_defconfig"
    else
        echo "live .config matches koki_defconfig (modulo path/svn-rev lines)"
    fi
}

# Orphan .ko detection.  'make modules_install' only ADDS files; it never
# deletes a .ko the current config no longer builds.  A stale module from an
# older build loads with no CRC check (CONFIG_MODVERSIONS is off, and vermagic
# does not include the build number) and links by name against wrong struct
# offsets - which has produced random kernel panics on this board after
# flipping the display stack from =m to =y.  Orphans that also appear in
# modules.builtin are the dangerous ones (duplicate symbols vs builtin code).
cmd_modcheck() {
    local K V MODDIR n
    K="$(kernel_dir)"
    V="$(ls "$OUT/target/lib/modules" 2>/dev/null | head -1)"
    [ -n "$V" ] || { echo "no modules installed - nothing to check"; return 0; }
    MODDIR="$OUT/target/lib/modules/$V"
    sed 's|\.o$||' "$K/modules.order" | sort > "$WORK/mod.expected"
    ( cd "$MODDIR/kernel" && find . -name '*.ko' -printf '%P\n' ) |
        sed 's|\.ko$||' | sort > "$WORK/mod.installed"
    comm -13 "$WORK/mod.expected" "$WORK/mod.installed" > "$WORK/mod.orphans"
    n=$(wc -l < "$WORK/mod.orphans")
    if [ "$n" -eq 0 ]; then
        echo "modules OK: $(wc -l < "$WORK/mod.installed") installed, none orphaned ($V)"
        return 0
    fi
    echo "$n ORPHAN modules in $MODDIR/kernel:"
    sed 's|^|  |' "$WORK/mod.orphans"
    echo "-- of those, also built into the kernel (these panic the board):"
    sed 's|^|kernel/|; s|$|.ko|' "$WORK/mod.orphans" |
        grep -Fx -f - "$K/modules.builtin" | sed 's|^|  |' || echo "  (none)"
    echo "fix: rm -rf $MODDIR && $0 kernel   # then reflash the rootfs"
    return 1
}

cmd_status() {
    echo "root:    $ROOT"
    echo "output:  $OUT"
    echo "kernel:  $(kernel_dir 2>/dev/null || echo '-')"
    for f in Image rk3568-koki.dtb rootfs.ext4 sdcard.img u-boot.itb idbloader.img; do
        if [ -e "$OUT/images/$f" ]; then
            printf "  %-14s %s\n" "$f" "$(date -r "$OUT/images/$f" '+%Y-%m-%d %H:%M')"
        else
            printf "  %-14s MISSING\n" "$f"
        fi
    done
    echo "newest DTS edit: $(date -r "$(ls -t "$DTSDIR"/* | head -1)" '+%Y-%m-%d %H:%M')"
}

case "${1:-}" in
    dtb)            shift; cmd_dtb "$@" ;;
    fdt)            shift; cmd_fdt "$@" ;;
    dtb-stale)      shift; cmd_dtb_stale "$@" ;;
    kernel)         shift; cmd_kernel "$@" ;;
    kernel-repatch) shift; cmd_kernel_repatch "$@" ;;
    image)          shift; cmd_image "$@" ;;
    boot)           shift; cmd_boot "$@" ;;
    sh)             shift; cmd_sh "$@" ;;
    config-check)   shift; cmd_config_check "$@" ;;
    modcheck)       shift; cmd_modcheck "$@" ;;
    status)         shift; cmd_status "$@" ;;
    dev)            shift; cmd_dev "$@" ;;
    watch)          shift; cmd_watch "$@" ;;
    screenshot)     shift; cmd_screenshot "$@" ;;
    screenshot-fb0) shift; cmd_screenshot_fb0 "$@" ;;
    deploy)         shift; cmd_deploy "$@" ;;
    deploy-modules) shift; cmd_deploy_modules "$@" ;;
    push)           shift; cmd_push "$@" ;;
    sync)           shift; cmd_sync "$@" ;;
    slot)           shift; cmd_slot "$@" ;;
    reboot)         shift; cmd_reboot "$@" ;;
    *) awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' \
           "${BASH_SOURCE[0]}"; exit 1 ;;
esac
