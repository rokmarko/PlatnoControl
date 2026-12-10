# Shared KeePassXC settings for keystore-import.sh and publish-release.sh (sourced, not run).
# Override with environment variables: KEEPASS_DB, KEEPASS_ENTRY, KEEPASS_KEYFILE.

KEEPASS_DB="${KEEPASS_DB:-$HOME/Nextcloud/Shared/Secret/Passwords.kdbx}"
KEEPASS_ENTRY="${KEEPASS_ENTRY:-PlatnoControl Android signing key}"
KEEPASS_ATTACHMENT="release.keystore"

kp_args=(-q)
[[ -n "${KEEPASS_KEYFILE:-}" ]] && kp_args+=(-k "$KEEPASS_KEYFILE")

# Asks for the database password once and keeps it in KP_PASS for the kp calls below.
kp_unlock() {
    command -v keepassxc-cli >/dev/null || { echo "keepassxc-cli is not installed" >&2; return 1; }
    [[ -f "$KEEPASS_DB" ]] || { echo "KeePassXC database not found: $KEEPASS_DB" >&2; return 1; }
    read -rsp "KeePassXC password for $(basename "$KEEPASS_DB"): " KP_PASS; echo
}

# kp <command> [args...]  – runs keepassxc-cli <command> on the database, extra stdin lines after
# the database password come from KP_EXTRA (one per line).
kp() {
    local cmd="$1"; shift
    printf '%s\n%s' "$KP_PASS" "${KP_EXTRA:-}" | keepassxc-cli "$cmd" "${kp_args[@]}" "$KEEPASS_DB" "$@"
}
