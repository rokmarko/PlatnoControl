# Shared KeePassXC settings for keystore-import.sh and publish-release.sh (sourced, not run).
# Override with environment variables: KEEPASS_DB, KEEPASS_ENTRY, KEEPASS_KEYFILE,
# KEEPASS_KWALLET_FOLDER, KEEPASS_KWALLET_ENTRY (where KWallet keeps the database password).

KEEPASS_DB="${KEEPASS_DB:-$HOME/Nextcloud/Shared/Secret/Passwords.kdbx}"
KEEPASS_ENTRY="${KEEPASS_ENTRY:-PlatnoControl Android signing key}"
KEEPASS_ATTACHMENT="debug.keystore"
KEEPASS_KWALLET_FOLDER="${KEEPASS_KWALLET_FOLDER:-Secret Service}"
KEEPASS_KWALLET_ENTRY="${KEEPASS_KWALLET_ENTRY:-KeePassXC Master Password}"

kp_args=(-q)
[[ -n "${KEEPASS_KEYFILE:-}" ]] && kp_args+=(-k "$KEEPASS_KEYFILE")

# Gets the database password once and keeps it in KP_PASS for the kp calls below: from KWallet
# (kdewallet, entry above), or else asks for it.
kp_unlock() {
    command -v keepassxc-cli >/dev/null || { echo "keepassxc-cli is not installed" >&2; return 1; }
    [[ -f "$KEEPASS_DB" ]] || { echo "KeePassXC database not found: $KEEPASS_DB" >&2; return 1; }
    KP_PASS=""
    if command -v kwallet-query >/dev/null; then
        KP_PASS="$(kwallet-query -f "$KEEPASS_KWALLET_FOLDER" -r "$KEEPASS_KWALLET_ENTRY" kdewallet 2>/dev/null)" \
            || KP_PASS=""
    fi
    if [[ -n "$KP_PASS" ]] && printf '%s\n' "$KP_PASS" | keepassxc-cli ls "${kp_args[@]}" "$KEEPASS_DB" >/dev/null 2>&1; then
        echo "KeePassXC unlocked with the password from KWallet."
        return 0
    fi
    [[ -n "$KP_PASS" ]] && echo "The KWallet password does not open $(basename "$KEEPASS_DB")." >&2
    printf 'KeePassXC password for %s: ' "$(basename "$KEEPASS_DB")" >&2
    stty -echo 2>/dev/null; IFS= read -r KP_PASS; stty echo 2>/dev/null; echo >&2
}

# kp <command> [args...]  – runs keepassxc-cli <command> on the database, extra stdin lines after
# the database password come from KP_EXTRA (one per line).
kp() {
    local cmd="$1"; shift
    printf '%s\n%s' "$KP_PASS" "${KP_EXTRA:-}" | keepassxc-cli "$cmd" "${kp_args[@]}" "$KEEPASS_DB" "$@"
}
