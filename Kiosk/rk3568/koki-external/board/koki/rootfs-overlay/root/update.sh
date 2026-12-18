#!/bin/sh
# update.sh - write a new firmware into the INACTIVE A/B slot and arm a trial boot.
#
# A slot is a pair (see board/koki/u-boot-default.env):
#   slot 0: boot-0 = p1 (raw FIT, boot.bin)   root-0 = p4 (root.squashfs)
#   slot 1: boot-1 = p2 (raw FIT, boot.bin)   root-1 = p5 (root.squashfs)
#
# The running slot is taken from /proc/cmdline (root=/dev/mmcblkXpN), so the
# slot being written is never the one in use. Both images are streamed
# wget | dd (no copy in RAM), hashed on the fly, read back from the partition
# and compared. Only when both match is boot-active flipped and boot-state set
# to "once": U-Boot then boots the new slot one time, and the application
# (UBoot::ConfirmUpdate) sets boot-state=normal. If it never confirms, the next
# reset reverts to the old slot.
#
# Usage: update.sh [-s SLOT] [-n] [-r] [BASE_URL]
#   -s SLOT   write this slot (0/1) instead of the inactive one; needed when
#             running from the backup root (p3)
#   -n        write and verify only, do not touch the U-Boot environment
#   -r        reboot when done
#   BASE_URL  serves boot.bin and root.squashfs
#             (default http://192.168.113.43:18765)

set -u

BASE_URL=http://192.168.113.43:18765
SLOT=
SWITCH=1
REBOOT=0

die() { echo "update: ERROR: $*" >&2; exit 1; }
log() { echo "update: $*"; }

while getopts "s:nrh" opt; do
	case $opt in
	s) SLOT=$OPTARG ;;
	n) SWITCH=0 ;;
	r) REBOOT=1 ;;
	*) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
[ $# -gt 0 ] && BASE_URL=${1%/}

# --- where are we running from -------------------------------------------
ROOT=$(sed -n 's/.*root=\([^ ]*\).*/\1/p' /proc/cmdline)
case $ROOT in
/dev/mmcblk[0-9]p[0-9]*) ;;
*) die "cannot parse root= from /proc/cmdline ('$ROOT')" ;;
esac
DISK=${ROOT%p*}                 # /dev/mmcblk0
RPART=${ROOT##*p}               # 3, 4 or 5

ENV_ACTIVE=$(fw_printenv -n boot-active 2>/dev/null) || die "fw_printenv failed"
ENV_STATE=$(fw_printenv -n boot-state 2>/dev/null)

case $RPART in
4|5) RUNNING=$((RPART - 4)) ;;
3)   RUNNING=backup ;;
*)   die "running from unexpected root $ROOT" ;;
esac
log "disk $DISK, running root p$RPART (slot $RUNNING), env boot-active=$ENV_ACTIVE boot-state=$ENV_STATE"

if [ -z "$SLOT" ]; then
	[ "$RUNNING" = backup ] && die "running from backup root p3 - pick the slot with -s 0|1"
	SLOT=$((RUNNING ^ 1))
fi
case $SLOT in 0|1) ;; *) die "slot must be 0 or 1" ;; esac
[ "$SLOT" = "$RUNNING" ] && die "slot $SLOT is the running slot"
[ "$ENV_STATE" = normal ] || log "warning: boot-state is '$ENV_STATE', not 'normal'"

KPART=${DISK}p$((SLOT + 1))
BPART=${DISK}p$((SLOT + 4))

# Partition sanity: positional numbering must match the names in the GPT.
check_part() { # dev expected-name
	name=$(sed -n 's/^PARTNAME=//p' "/sys/class/block/${1#/dev/}/uevent" 2>/dev/null)
	[ "$name" = "$2" ] || die "$1 is '$name', expected '$2'"
	grep -q "^$1 " /proc/mounts && die "$1 is mounted"
}
check_part "$KPART" "boot-$SLOT"
check_part "$BPART" "root-$SLOT"
log "target slot $SLOT: boot.bin -> $KPART, root.squashfs -> $BPART"

# --- download + write + verify -------------------------------------------
TMP=$(mktemp -d /tmp/update.XXXXXX) || die "mktemp failed"
trap 'rm -rf "$TMP"' EXIT

flash() { # file dev
	url=$BASE_URL/$1
	dev=$2
	psize=$(( $(cat "/sys/class/block/${dev#/dev/}/size") * 512 ))

	rm -f "$TMP/h" "$TMP/c"
	mkfifo "$TMP/h" "$TMP/c" || die "mkfifo failed"
	sha256sum < "$TMP/h" > "$TMP/sha" &
	hpid=$!
	wc -c < "$TMP/c" > "$TMP/len" &
	cpid=$!

	log "$url -> $dev"
	# pipefail is not in every ash, so check wget via a status file
	{ wget -q -O - "$url" || echo fail > "$TMP/wget"; } \
		| tee "$TMP/h" "$TMP/c" \
		| dd of="$dev" bs=1M conv=fsync 2>/dev/null
	wait $hpid $cpid

	[ -e "$TMP/wget" ] && die "download of $url failed (partition $dev now holds garbage)"
	len=$(tr -d ' ' < "$TMP/len")
	want=$(cut -d' ' -f1 < "$TMP/sha")
	[ "$len" -gt 0 ] || die "$url is empty"
	[ "$len" -le "$psize" ] || die "$1 is $len bytes, $dev only $psize - image truncated"

	sync
	echo 3 > /proc/sys/vm/drop_caches    # read back from the flash, not the page cache
	got=$(head -c "$len" "$dev" | sha256sum | cut -d' ' -f1)
	[ "$got" = "$want" ] || die "read-back mismatch on $dev: wrote $want, read $got"
	log "  $len bytes, sha256 $want OK"
}

flash boot.bin      "$KPART"
flash root.squashfs "$BPART"

# --- arm trial boot ------------------------------------------------------
if [ $SWITCH = 0 ]; then
	log "slot $SLOT written and verified; environment left alone (-n)"
	log "to try it: fw_setenv boot-active $SLOT && fw_setenv boot-state once"
	exit 0
fi

# Same keys as UBoot::BumpActive, in one fw_setenv write. libubootenv's -s
# wants name=value; lines without '=' are skipped silently (exit status 0).
printf 'boot-active=%s\nboot-state=once\nboot-file=skip\n' "$SLOT" > "$TMP/env"
fw_setenv -s "$TMP/env" || die "fw_setenv failed"
[ "$(fw_printenv -n boot-active)" = "$SLOT" ] &&
	[ "$(fw_printenv -n boot-state)" = once ] || die "environment did not stick"
log "boot-active=$SLOT boot-state=once - next boot tries slot $SLOT, reverts unless the application confirms"

if [ $REBOOT = 1 ]; then
	log "rebooting"
	sync
	reboot
fi
