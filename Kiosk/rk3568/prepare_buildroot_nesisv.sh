#!/usr/bin/env bash
# =============================================================================
# prepare_buildroot_nesisv.sh
# Sets up Buildroot 2025.02 + BR2_EXTERNAL tree for Nesis V (MYIR MYD-LR3568)
#
# Uses mainline Linux kernel and U-Boot with custom device tree
#
# Directory layout produced:
#   .
#   ├── buildroot-2025.02/
#   ├── rkbin/                          ← shallow clone of rockchip-linux/rkbin
#   ├── nesisv-external/
#   │   ├── external.desc
#   │   ├── Config.in
#   │   ├── external.mk
#   │   ├── busybox.config
#   │   ├── linux.config
#   │   ├── configs/
#   │   │   └── nesisv_defconfig
#   │   └── board/nesisv/
#   │       ├── dts/
#   │       │   ├── my3568.dtsi         ← SOM module definition
#   │       │   └── nesis-v.dts         ← Device-specific DTS
#   │       ├── post-build.sh
#   │       ├── post-image.sh
#   │       ├── genimage.cfg
#   │       └── rootfs-overlay/
#   │           ├── etc/network/interfaces
#   │           ├── etc/hostname
#   │           └── etc/init.d/S99banner
#   └── output-nesisv/
# =============================================================================

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
BUILDROOT_VERSION="${BUILDROOT_VERSION:-2026.11}"
BUILDROOT_DIR="${BUILDROOT_DIR:-$(pwd)/buildroot-${BUILDROOT_VERSION}}"
BUILDROOT_TARBALL="buildroot-${BUILDROOT_VERSION}.tar.gz"
BUILDROOT_URL="https://buildroot.org/downloads/${BUILDROOT_TARBALL}"

EXTERNAL_DIR="${EXTERNAL_DIR:-$(pwd)/nesisv-external}"
OUTPUT_DIR="${OUTPUT_DIR:-$(pwd)/output-nesisv}"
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
        "configs/nesisv_defconfig"
        "board/nesisv/post-build.sh"
        "board/nesisv/post-image.sh"
        "board/nesisv/genimage.cfg"
        "board/nesisv/dts/rockchip/my3568.dtsi"
        "board/nesisv/dts/rockchip/nesis-v.dts"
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
    
    info "Loading nesisv_defconfig..."
    make BR2_EXTERNAL="${EXTERNAL_DIR}" nesisv_defconfig O="${OUTPUT_DIR}" \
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
  - SOM module:  ${EXTERNAL_DIR}/board/nesisv/dts/my3568.dtsi
  - Device DTS:  ${EXTERNAL_DIR}/board/nesisv/dts/nesis-v.dts

${BOLD}Configuration:${NC}
  - Mainline Linux kernel (latest from Buildroot)
  - Mainline U-Boot (latest from Buildroot)
  - Custom device tree for Nesis V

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
