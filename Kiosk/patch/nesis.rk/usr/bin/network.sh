#!/bin/sh

LOG="/tmp/mdev.txt"

LAN="eth0"

log () {
   echo "$$ $(date) $*" >> $LOG
}

nat () {
	log "Setting up NAT from $LAN to $1..."

	# Enable routing
	echo 1 > /proc/sys/net/ipv4/ip_forward

	# 2. Enable IPv4 Forwarding in the kernel
	sysctl -w net.ipv4.ip_forward=1

	# 3. Flush current nftables to start clean (Optional - be careful if you have other rules)
	nft flush ruleset

	# 4. Create the NAT table if it doesn't exist
	nft add table ip nat

	# 5. Create the postrouting chain
	# 'type nat' tells nftables to use the NAT engine
	# 'hook postrouting' tells it to act just before the packet leaves the interface
	nft add chain ip nat postrouting { type nat hook postrouting priority srcnat \; }

	# 6. Add the Masquerade rule
	nft add rule ip nat postrouting oifname "$1" masquerade

	# 7. Ensure the filter table allows the forwarding
	nft add table ip filter
	nft add chain ip filter forward { type filter hook forward priority filter \; policy accept \; }
	nft add rule ip filter forward iifname "$LAN" oifname "$1" accept
	nft add rule ip filter forward iifname "$1" oifname "$LAN" ct state established,related accept
}

MM_PIDFILE="/var/run/mm-connect.pid"

log "network: '$MDEV' '$ACTION', '$DEVPATH', '$DEVTYPE', '$SUBSYSTEM', '$SEQNUM'"

if [ "$SUBSYSTEM" == "net" -o "$SUBSYSTEM" == "usbmisc" ]; then
	log "mmcli: $MDEV $ACTION"
	mmcli --report-kernel-event="action=$ACTION,subsystem=$SUBSYSTEM,name=$MDEV"
fi

if [ -n "$ACTION" -a "$ACTION" == "add" ]; then
	if [ "$DEVTYPE" == "wwan" ]; then
		start-stop-daemon -S -b -m -p $MM_PIDFILE -x /usr/bin/mm-auto-reconnect.sh
		nat $MDEV
		exit

	elif [ "$DEVTYPE" == "wlan" ]; then
		if ! [ -e /rw/wpa_supplicant.conf ]; then
			cp /etc/wpa_supplicant.default /rw/wpa_supplicant.conf
		fi

		#SUFFIX=$(hexdump -n3 -e '/1 "%02x:"' /dev/urandom | sed 's/:$//')
		#NEW_MAC="00:E0:4D:${SUFFIX}"
		#log "Setting new MAC ${NEW_MAC}, for device $MDEV."
		#ip link set dev $MDEV address "$NEW_MAC"
		ip link set dev $MDEV up
		wpa_supplicant -B -c /rw/wpa_supplicant.conf -i $MDEV
 	elif [ "$DEVTYPE" == "usbmisc" ]; then
 		exit
	else
 		ip link set dev $MDEV up
	fi

	# start DHCP
	if [ -e /var/run/udhcpc.$MDEV ]; then
		kill $(cat /var/run/udhcpc.$MDEV)
	fi
	log "Starting DHCP for $MDEV."
	udhcpc -b -R -i $MDEV -t 4 -T 3 -p /var/run/udhcpc.$MDEV
	nat $MDEV
fi

if [ -n "$ACTION" -a "$ACTION" == "remove" ]; then
	if [ -e /var/run/udhcpc.$MDEV ]; then
		kill $(cat /var/run/udhcpc.$MDEV)
	fi

	if [ "$DEVTYPE" == "wwan" ]; then
		start-stop-daemon -K -p $MM_PIDFILE
		#pkill qmi-proxy
	fi
fi
