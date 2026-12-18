#!/usr/bin/env bash
# =============================================================================
# prepare_buildroot_koki.sh
# Sets up Buildroot + the BR2_EXTERNAL tree for KoKi - Koseze Kiosk
# (MYIR MYD-LR3568 dev board, Rockchip RK3568).
#
# Mainline Linux kernel and U-Boot with a custom device tree.
#
# Directory layout produced:
#   .
#   ├── buildroot-<version>/
#   ├── rkbin/                          ← shallow clone of rockchip-linux/rkbin
#   ├── koki-external/
#   │   ├── external.desc, Config.in, external.mk
#   │   ├── busybox.config, linux.config
#   │   ├── configs/koki_defconfig
#   │   └── board/koki/
#   │       ├── dts/rockchip/my3568.dtsi       ← SOM (MYC-LR3568)
#   │       ├── dts/rockchip/rk3568-koki.dts   ← carrier (MYD-LR3568)
#   │       ├── uboot-dts/, uboot.config, u-boot-default.env
#   │       ├── post-build.sh, post-image.sh, genimage.cfg, image.its
#   │       └── rootfs-overlay/
#   └── output-koki/
# =============================================================================

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
BUILDROOT_VERSION="${BUILDROOT_VERSION:-2026.11}"
BUILDROOT_DIR="${BUILDROOT_DIR:-$(pwd)/buildroot-${BUILDROOT_VERSION}}"
BUILDROOT_TARBALL="buildroot-${BUILDROOT_VERSION}.tar.gz"
BUILDROOT_URL="https://buildroot.org/downloads/${BUILDROOT_TARBALL}"

EXTERNAL_DIR="${EXTERNAL_DIR:-$(pwd)/koki-external}"
OUTPUT_DIR="${OUTPUT_DIR:-$(pwd)/output-koki}"
RKBIN_DIR="${RKBIN_DIR:-$(pwd)/rkbin}"
JOBS="${JOBS:-$(nproc)}"

# RK3568 DDR blob (using 1560MHz for best performance)
RKBIN_DDR_BIN="bin/rk35/rk3568_ddr_1560MHz_v1.26.bin"
RKBIN_BL31_ELF="bin/rk35/rk3568_bl31_v1.46.elf"

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
header()  { echo -e "\n${BOLD}── $* ──${NC}"; }

# ── Host dependencies ─────────────────────────────────────────────────────────
check_dependencies() {
    header "Checking host dependencies"
    local missing=()
    for cmd in wget tar make gcc git; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required tools: ${missing[*]}"
    fi
    success "All required tools found"
}

# ── Download & extract Buildroot ──────────────────────────────────────────────
setup_buildroot() {
    header "Setting up Buildroot ${BUILDROOT_VERSION}"
    
    if [[ -d "$BUILDROOT_DIR" ]]; then
        warn "Buildroot directory already exists: $BUILDROOT_DIR"
        return 0
    fi

    if [[ ! -f "$BUILDROOT_TARBALL" ]]; then
        info "Downloading Buildroot ${BUILDROOT_VERSION}..."
        wget -q --show-progress "$BUILDROOT_URL" || error "Failed to download Buildroot"
    fi

    info "Extracting Buildroot..."
    tar -xf "$BUILDROOT_TARBALL" || error "Failed to extract Buildroot"
    success "Buildroot extracted to $BUILDROOT_DIR"
}

# ── Clone rkbin ───────────────────────────────────────────────────────────────
setup_rkbin() {
    header "Setting up rkbin (Rockchip binary blobs)"
    
    if [[ -d "$RKBIN_DIR" ]]; then
        warn "rkbin directory already exists: $RKBIN_DIR"
        return 0
    fi

    info "Cloning rockchip-linux/rkbin (shallow, latest commit)..."
    git clone --depth=1 https://github.com/rockchip-linux/rkbin.git "$RKBIN_DIR" \
        || error "Failed to clone rkbin"
    
    success "rkbin cloned to $RKBIN_DIR"
    
    # Verify required blobs exist
    if [[ ! -f "${RKBIN_DIR}/${RKBIN_DDR_BIN}" ]]; then
        error "DDR blob not found: ${RKBIN_DIR}/${RKBIN_DDR_BIN}"
    fi
    if [[ ! -f "${RKBIN_DIR}/${RKBIN_BL31_ELF}" ]]; then
        error "BL31 blob not found: ${RKBIN_DIR}/${RKBIN_BL31_ELF}"
    fi
    info "Required blobs verified: DDR init + BL31"
}


# ── Verify external tree ──────────────────────────────────────────────────────
verify_external() {
    header "Verifying BR2_EXTERNAL tree"
    
    if [[ ! -d "$EXTERNAL_DIR" ]]; then
        error "External tree not found: $EXTERNAL_DIR"
    fi
    
    local required_files=(
        "external.desc"
        "Config.in"
        "external.mk"
        "configs/koki_defconfig"
        "board/koki/post-build.sh"
        "board/koki/post-image.sh"
        "board/koki/genimage.cfg"
        "board/koki/dts/rockchip/my3568.dtsi"
        "board/koki/dts/rockchip/rk3568-koki.dts"
    )
    
    for file in "${required_files[@]}"; do
        if [[ ! -f "${EXTERNAL_DIR}/${file}" ]]; then
            error "Missing required file: ${EXTERNAL_DIR}/${file}"
        fi
    done
    
    success "External tree structure verified"
}

# ── Configure Buildroot ───────────────────────────────────────────────────────
configure_buildroot() {
    header "Configuring Buildroot"
    
    cd "$BUILDROOT_DIR" || error "Failed to cd into $BUILDROOT_DIR"
    
    info "Loading koki_defconfig..."
    make BR2_EXTERNAL="${EXTERNAL_DIR}" koki_defconfig O="${OUTPUT_DIR}" \
        || error "Failed to load defconfig"
    
    success "Buildroot configured. Output directory: $OUTPUT_DIR"
}

# ── Summary & next steps ──────────────────────────────────────────────────────
print_summary() {
    header "Setup Complete!"
    
    cat <<EOF

${GREEN}✓${NC} Buildroot:  ${BUILDROOT_DIR}
${GREEN}✓${NC} External:   ${EXTERNAL_DIR}
${GREEN}✓${NC} rkbin:      ${RKBIN_DIR}
${GREEN}✓${NC} Output:     ${OUTPUT_DIR}

${BOLD}Next steps:${NC}

  1. (Optional) Customize configuration:
     ${CYAN}cd ${OUTPUT_DIR} && make menuconfig${NC}

  2. Build the system:
     ${CYAN}cd ${OUTPUT_DIR} && make -j${JOBS}${NC}

  3. Flash to SD card (after build completes):
     ${CYAN}sudo dd if=${OUTPUT_DIR}/images/sdcard.img of=/dev/sdX bs=4M conv=fsync status=progress${NC}

${BOLD}Custom Device Tree:${NC}
  - SOM module:  ${EXTERNAL_DIR}/board/koki/dts/rockchip/my3568.dtsi
  - Board DTS:   ${EXTERNAL_DIR}/board/koki/dts/rockchip/rk3568-koki.dts

${BOLD}Configuration:${NC}
  - Mainline Linux kernel (latest from Buildroot)
  - Mainline U-Boot (latest from Buildroot)
  - Custom device tree for KoKi (MYD-LR3568)

EOF
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    check_dependencies
    setup_buildroot
    setup_rkbin
    verify_external
    configure_buildroot
    print_summary
}

main "$@"
