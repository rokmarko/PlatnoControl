#!/bin/sh
# Compare VOP2 video-port register state: VP0 (HDMI, known working) vs VP2 (LVDS, dark).
# Read-only.  VOP2 base 0xfe040000; VP0 ctrl @ +0x0C00, VP1 @ +0x0D00, VP2 @ +0x0E00.
#
#   ./vop2-vp-dump.sh > /tmp/vp.txt

d() { devmem "$1" 2>/dev/null || echo "ERR"; }

# offset:name  (from rockchip_drm_vop2.h)
REGS="00:DSP_CTRL 04:MIPI_CTRL 08:COLOR_BAR_CTRL 2c:DSP_BG 30:PRE_SCAN_HTIMING
34:POST_DSP_HACT_INFO 38:POST_DSP_VACT_INFO 3c:POST_SCL_FACTOR 40:POST_SCL_CTRL
48:DSP_HTOTAL_HS_END 4c:DSP_HACT_ST_END 50:DSP_VTOTAL_VS_END 54:DSP_VACT_ST_END"

for vp in 0 1 2; do
	case $vp in
		0) base=0xfe040c00 ;; 1) base=0xfe040d00 ;; 2) base=0xfe040e00 ;;
	esac
	echo "############ VP$vp ctrl @ $base ############"
	for r in $REGS; do
		off=${r%%:*}; nm=${r##*:}
		addr=$(printf "0x%08x" $(( base + 0x$off )))
		echo "  VP$vp $nm ($addr) = $(d $addr)"
	done
done

echo "############ VOP2 system / overlay ############"
for a in 0xfe040008 0xfe040028 0xfe04002c 0xfe040030 0xfe040600 0xfe040604 0xfe040608; do
	echo "  $a = $(d $a)"
done

echo "############ decode hint ############"
echo "  VP_DSP_CTRL bit31 = STANDBY  (1 = port parked, no scanout, no dclk to the interface)"
echo "  VP_DSP_CTRL bits[3:0] = OUT_MODE, per rockchip_drm_drv.h:"
echo "      0 = P888  <- what LVDS uses (rockchip_lvds.c sets ROCKCHIP_OUT_MODE_P888)"
echo "      1 = P666   2 = P565   15 = AAAA  <- what HDMI/vp0 uses"
echo "    So vp2 OUT_MODE=0 is CORRECT; the vendor BSP's vp2 reads 0 as well."
echo "  VP_DSP_CTRL bit28 = DSP_LUT_EN (gamma); bit16 = PRE_DITHER_DOWN_EN"
echo "  OVL_PORT_SEL / OVL_LAYER_SEL = which windows feed which VP"
