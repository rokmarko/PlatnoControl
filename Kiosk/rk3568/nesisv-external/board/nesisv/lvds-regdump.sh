#!/bin/sh
# RK3568 LVDS register dump - run on BOTH the working (vendor) board and Nesis V,
# then diff the two outputs.  Read-only: only uses devmem reads.
#
#   ./lvds-regdump.sh > /tmp/regs-<boardname>.txt
#
# The Innosilicon D-PHY register map is indirect:
#   byte_offset = ((part & 7) << 5 | (reg & 0x1f)) << 2
# part 0=ANALOG 1=DIGITAL 2=CLOCK_LANE 3..6=DATA0..3_LANE 7=LVDS
# The ANALOG and LVDS parts are the interesting ones.

d() { devmem "$1" 2>/dev/null || echo "ERR"; }

for base in 0xfe850000 0xfe860000; do
	echo "############ D-PHY @ $base ############"
	part=0
	while [ $part -lt 8 ]; do
		case $part in
			0) pn=ANALOG ;;  1) pn=DIGITAL ;; 2) pn=CLOCK_LANE ;;
			3) pn=DATA0 ;;   4) pn=DATA1 ;;   5) pn=DATA2 ;;
			6) pn=DATA3 ;;   7) pn=LVDS ;;
		esac
		reg=0
		while [ $reg -lt 32 ]; do
			off=$(( ((part * 32) + reg) * 4 ))
			addr=$(printf "0x%08x" $(( base + off )))
			printf "%-10s reg%02x  %s = %s\n" "$pn" "$reg" "$addr" "$(d $addr)"
			reg=$(( reg + 1 ))
		done
		part=$(( part + 1 ))
	done
done

echo "############ GRF VO_CON ############"
for a in 0xfdc60360 0xfdc60364 0xfdc60368 0xfdc6036c; do
	echo "$a = $(d $a)"
done

echo "############ VOP2 DSP_IF ############"
for a in 0xfe040028 0xfe04002c 0xfe040030 0xfe040034; do
	echo "$a = $(d $a)"
done

echo "############ clocks ############"
grep -E 'vpll|hpll|dclk_vop|mipidsiphy|lvds|dsi' /sys/kernel/debug/clk/clk_summary 2>/dev/null

echo "############ identity ############"
uname -a
cat /proc/device-tree/model 2>/dev/null; echo
