#!/bin/sh
# /usr/local/bin/usb_modeswitch_0bda_1a2b.sh
#
# Triggered by mdev on USB hotplug events.
# Switches Realtek 0bda:1a2b from mass-storage (DISK) mode to its
# working mode (e.g. network adapter / modem) using usb_modeswitch -K.
#
# mdev sets these env vars on every hotplug event:
#   ACTION  = add | remove
#   PRODUCT = vid/pid/version  (hex, no leading zeros, no 0x prefix)
#             e.g. "bda/1a2b/0"
#   DEVPATH = sysfs path of the device

TARGET_VID="bda"       # 0x0bda without leading zero / 0x prefix
TARGET_PID="1a2b"      # 0x1a2b

# Only act on "add" events
[ "$ACTION" = "add" ] || exit 0

# PRODUCT is set by the kernel for USB devices: "vid/pid/bcdDevice"
# Extract vid and pid
PROD_VID=$(echo "$PRODUCT" | cut -d'/' -f1)
PROD_PID=$(echo "$PRODUCT" | cut -d'/' -f2)

if [ "$PROD_VID" != "$TARGET_VID" ] || [ "$PROD_PID" != "$TARGET_PID" ]; then
    exit 0   # Not our device, bail silently
fi

LOG="/var/log/usb_modeswitch.log"
echo "$(date '+%Y-%m-%d %H:%M:%S') ACTION=$ACTION PRODUCT=$PRODUCT DEVPATH=$DEVPATH" >> "$LOG"

USB_MODESWITCH=$(command -v usb_modeswitch)
if [ -z "$USB_MODESWITCH" ]; then
    echo "ERROR: usb_modeswitch not found in PATH" >> "$LOG"
    exit 1
fi

echo "Switching 0x${TARGET_VID}:0x${TARGET_PID} ..." >> "$LOG"

# -K  detach the usb-storage driver and trigger re-enumeration
"$USB_MODESWITCH" -v "0x${TARGET_VID}" -p "0x${TARGET_PID}" -K >> "$LOG" 2>&1
STATUS=$?

if [ "$STATUS" -eq 0 ]; then
    echo "OK: switch succeeded" >> "$LOG"
else
    echo "ERROR: switch failed (exit ${STATUS})" >> "$LOG"
fi

exit "$STATUS"
