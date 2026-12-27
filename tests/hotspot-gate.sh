#!/usr/bin/env bash
# hotspot-gate.sh -- prove the firewall, the hotspot authorizer and the Wi-Fi
# hotspot flow work together without granting forwarding to an arbitrary
# wireless-looking interface.
#
# Rootless and buildless: the nftables file is checked structurally, nft -c is
# used only when nft is installed, and the helper/Wi-Fi flows run against stubs
# in a private user namespace when the host is not root. No host firewall or
# NetworkManager profile is touched.
# Run: bash tests/hotspot-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
FW="$REPO/iso/rootfs-overlay/etc/copper/firewall.nft"
HELPER="$REPO/iso/systemd/copper-hotspot-auth"
WIFI="$REPO/iso/network/copper-wifi"
BUILD="$REPO/iso/build.sh"

pass=0; fail=0; skip=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail + 1)); }
skipped() { printf '  skip  %s\n' "$1"; skip=$((skip + 1)); }

for f in "$FW" "$HELPER" "$WIFI" "$BUILD"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

TMP=$(mktemp -d) || { echo "FAIL cannot create temp dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
# The non-root refusal probe executes the helper fixture as nobody (setpriv),
# so the scratch directory must be traversable by that uid.
chmod 0755 "$TMP"

# Strip comments so a prose mention of "wl*" cannot satisfy a rule check.
rules() { sed 's/#.*//' "$FW" | sed '/^[[:space:]]*$/d'; }

# ---- firewall structure ---------------------------------------------------
if grep -qE '^[[:space:]]*flush[[:space:]]+ruleset([[:space:]]|$)' "$FW"; then
    bad "firewall never flushes the global ruleset"
else
    ok "firewall never flushes the global ruleset"
fi
if rules | grep -qE '^[[:space:]]*flush[[:space:]]+(table|chain|set)([[:space:]]|$)'; then
    bad "firewall owns only its own table (no flush table/chain/set)"
else
    ok "firewall owns only its own table (no flush table/chain/set)"
fi
ntables=$(rules | grep -cE '^[[:space:]]*table[[:space:]]' || true)
if [ "$ntables" -eq 1 ] && rules | grep -qx 'table inet copper {'; then
    ok "firewall defines exactly the Copper table"
else
    bad "firewall defines exactly the Copper table" "found $ntables table declarations"
fi

# The add/delete/table batch is what makes a restart atomic and idempotent.
seq=$(rules | grep -nE '^(add table inet copper|delete table inet copper|table inet copper \{)' \
      | sed 's/^[0-9]*://')
if [ "$seq" = "add table inet copper
delete table inet copper
table inet copper {" ]; then
    ok "firewall replaces its table atomically with add/delete/table"
else
    bad "firewall replaces its table atomically with add/delete/table" "got: $(printf '%s' "$seq" | tr '\n' ';')"
fi

if rules | grep -qF 'set hotspot_ifaces {' \
   && rules | grep -qF 'type ifname' \
   && rules | grep -qF 'size 8'; then
    ok "hotspot_ifaces is a bounded ifname set"
else
    bad "hotspot_ifaces is a bounded ifname set"
fi

if rules | grep -qF 'type filter hook input priority 0; policy drop;' \
   && rules | grep -qF 'type filter hook forward priority 0; policy drop;' \
   && rules | grep -qF 'type filter hook output priority 0; policy accept;'; then
    ok "input and forward default to drop; output is allowed"
else
    bad "input and forward default to drop; output is allowed"
fi

# Every DHCP-server and DNS input rule must be scoped to the authorized set.
unscoped=0
for pat in 'udp sport 68 udp dport 67 accept' \
           'udp sport 546 udp dport 547 accept' \
           'udp dport 53 accept' \
           'tcp dport 53 accept'; do
    if ! rules | grep -F "$pat" | grep -q .; then
        bad "input rule exists: $pat"
        unscoped=1
    elif rules | grep -F "$pat" | grep -vE '^[[:space:]]*iifname @hotspot_ifaces[[:space:]]' | grep -q .; then
        bad "input rule is scoped to @hotspot_ifaces: $pat"
        unscoped=1
    fi
done
[ "$unscoped" -eq 0 ] && ok "DHCP-server and DNS input rules are scoped to @hotspot_ifaces"

if rules | grep -qF 'udp sport 67 udp dport 68 accept' \
   && rules | grep -qF 'udp sport 547 udp dport 546 accept'; then
    ok "DHCP client replies remain allowed"
else
    bad "DHCP client replies remain allowed"
fi

if rules | grep -qF 'ip6 saddr fe80::/10 ip6 daddr ff02::/16 meta l4proto icmpv6 icmpv6 type mld-listener-query accept'; then
    ok "MLD listener queries remain allowed"
else
    bad "MLD listener queries remain allowed"
fi

fwd=$(awk '
    /^[[:space:]]*chain forward[[:space:]]*\{/ { in_chain=1; next }
    in_chain && /^[[:space:]]*\}/ { exit }
    in_chain { print }
' "$FW" | sed 's/#.*//' | sed '/^[[:space:]]*$/d')
fwd_accept=$(printf '%s\n' "$fwd" | grep -c 'accept' || true)
if printf '%s\n' "$fwd" | grep -qxF '        iifname @hotspot_ifaces accept' \
   && [ "$fwd_accept" -eq 2 ] \
   && printf '%s\n' "$fwd" | grep -qF 'ct state established,related accept' \
   && ! printf '%s\n' "$fwd" | grep -qE 'iifname[[:space:]]+"?wl|iifname[[:space:]]+wlan|iifname[[:space:]]+wlp|iifname[[:space:]]+\*'; then
    ok "forwarding is granted only by the authorized interface set"
else
    bad "forwarding is granted only by the authorized interface set"
fi

# ---- nft syntax, when the host has nft -----------------------------------
if command -v nft >/dev/null 2>&1; then
    if nft -c -f "$FW" >"$TMP/nft.out" 2>"$TMP/nft.err"; then
        ok "nft accepts the shipped ruleset (nft -c)"
    else
        bad "nft accepts the shipped ruleset (nft -c)" "$(cat "$TMP/nft.err")"
    fi
else
    skipped "nft is not installed; live nft syntax validation was not run"
fi

# ---- helper static contract ---------------------------------------------
if sh -n "$HELPER" 2>"$TMP/helper.syntax"; then
    ok "copper-hotspot-auth parses as POSIX shell"
else
    bad "copper-hotspot-auth parses as POSIX shell" "$(cat "$TMP/helper.syntax")"
fi
if grep -qF 'PATH=/sbin:/usr/sbin:/bin:/usr/bin' "$HELPER" \
   && grep -qF 'for p in /usr/sbin/nft /sbin/nft /usr/bin/nft; do' "$HELPER"; then
    ok "helper uses fixed system search paths for nft"
else
    bad "helper uses fixed system search paths for nft"
fi
if grep -qF '[ "$(id -u)" -eq 0 ]' "$HELPER" \
   && grep -qF 'copper-hotspot-auth: run as root' "$HELPER"; then
    ok "helper refuses to run as an unprivileged user"
else
    bad "helper refuses to run as an unprivileged user"
fi
if grep -qF 'list table inet copper' "$HELPER" \
   && grep -qF 'add element inet copper hotspot_ifaces' "$HELPER" \
   && grep -qF 'delete element inet copper hotspot_ifaces' "$HELPER" \
   && grep -qF 'flush set inet copper hotspot_ifaces' "$HELPER"; then
    ok "helper only names the Copper table and its hotspot set"
else
    bad "helper only names the Copper table and its hotspot set"
fi
if grep -qF 'refusing to authorize' "$HELPER" \
   && awk '/^[[:space:]]*allow\)/,/^[[:space:]]*;;/' "$HELPER" | grep -B2 -A2 'table_loaded' | grep -q 'refusing to authorize'; then
    ok "allow fails closed when the Copper table is not loaded"
else
    bad "allow fails closed when the Copper table is not loaded"
fi

# ---- runtime helper and Wi-Fi fixtures ----------------------------------
ROOT_WRAP=
if [ "$(id -u)" -ne 0 ]; then
    if unshare -Ur true >/dev/null 2>&1; then
        ROOT_WRAP="unshare -Ur"
    fi
fi
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif [ -n "$ROOT_WRAP" ]; then
        # shellcheck disable=SC2086
        $ROOT_WRAP "$@"
    else
        return 125
    fi
}

STUB="$TMP/bin"
mkdir -p "$STUB" || exit 1
NFT_LOG="$TMP/nft.log"; AUTH_LOG="$TMP/auth.log"; STTY_LOG="$TMP/stty.log"
export NFT_LOG AUTH_LOG STTY_LOG
cat > "$STUB/nft" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$NFT_LOG"
case "$*" in
    'list table inet copper')
        [ "${TABLE_PRESENT:-1}" = 1 ] && exit 0 || exit 1 ;;
    'add element inet copper hotspot_ifaces '*)
        exit "${ADD_RC:-0}" ;;
    'delete element inet copper hotspot_ifaces '*)
        exit "${DEL_RC:-0}" ;;
    'flush set inet copper hotspot_ifaces')
        exit "${FLUSH_RC:-0}" ;;
    *) exit 9 ;;
esac
EOF
cat > "$STUB/stty" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$STTY_LOG"
case "${1:-}" in
    -g) echo SAVEDSTATE ;;
esac
exit 0
EOF
chmod +x "$STUB/nft" "$STUB/stty" || exit 1

# A copy of the helper with only the fixture search path changed. The original
# fixed paths are asserted above, so this tests the real decisions.
HELPER_TEST="$TMP/copper-hotspot-auth"
sed -e "s#^PATH=/sbin:/usr/sbin:/bin:/usr/bin#PATH=$STUB:/usr/bin:/bin#" \
    -e "s#for p in /usr/sbin/nft /sbin/nft /usr/bin/nft; do#for p in $STUB/nft; do#" \
    "$HELPER" > "$HELPER_TEST" || exit 1
chmod +x "$HELPER_TEST"
if sh -n "$HELPER_TEST"; then
    ok "helper fixture parses"
else
    bad "helper fixture parses"
fi

run_helper() {
    : > "$NFT_LOG"
    as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" "$@" \
        sh "$HELPER_TEST" 2>"$TMP/helper.err"
}

if as_root true >/dev/null 2>&1; then
    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
            sh "$HELPER_TEST" allow wlan0 >"$TMP/out" 2>"$TMP/err" \
       && grep -qF 'list table inet copper' "$NFT_LOG" \
       && grep -qF 'add element inet copper hotspot_ifaces { wlan0 }' "$NFT_LOG"; then
        ok "allow checks the table and adds only the named interface"
    else
        bad "allow checks the table and adds only the named interface" "$(cat "$TMP/err")"
    fi

    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
            sh "$HELPER_TEST" allow wlan0+ >"$TMP/out" 2>"$TMP/err" \
       && grep -qF 'add element inet copper hotspot_ifaces { wlan0+ }' "$NFT_LOG"; then
        ok "helper accepts valid Linux interface names containing plus"
    else
        bad "helper accepts valid Linux interface names containing plus" "$(cat "$TMP/err")"
    fi

    : > "$NFT_LOG"
    if ! as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" TABLE_PRESENT=0 \
            sh "$HELPER_TEST" allow wlan0 >"$TMP/out" 2>"$TMP/err" \
       && grep -q 'refusing to authorize wlan0' "$TMP/err" \
       && ! grep -q '^add element' "$NFT_LOG"; then
        ok "allow refuses when the Copper table is absent"
    else
        bad "allow refuses when the Copper table is absent" "$(cat "$TMP/err")"
    fi

    : > "$NFT_LOG"
    if ! as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" ADD_RC=1 \
            sh "$HELPER_TEST" allow wlan0 >"$TMP/out" 2>"$TMP/err" \
       && grep -q 'could not authorize wlan0' "$TMP/err"; then
        ok "allow reports an nft add failure"
    else
        bad "allow reports an nft add failure" "$(cat "$TMP/err")"
    fi

    invalid_ok=1
    for iface in '' 'bad iface' 'bad;iface' 'bad{iface' 'bad/iface' '0123456789abcdef'; do
        : > "$NFT_LOG"
        if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
                sh "$HELPER_TEST" allow "$iface" >"$TMP/out" 2>"$TMP/err"; then
            invalid_ok=0; break
        fi
        if grep -q '^list table' "$NFT_LOG" || grep -q '^add element' "$NFT_LOG"; then
            invalid_ok=0; break
        fi
    done
    if [ "$invalid_ok" -eq 1 ]; then
        ok "helper rejects empty, syntactically unsafe and overlong interfaces before nft"
    else
        bad "helper rejects empty, syntactically unsafe and overlong interfaces before nft"
    fi

    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
            sh "$HELPER_TEST" deny wlan0 >"$TMP/out" 2>"$TMP/err" \
       && grep -qF 'delete element inet copper hotspot_ifaces { wlan0 }' "$NFT_LOG"; then
        ok "deny removes the named interface"
    else
        bad "deny removes the named interface" "$(cat "$TMP/err")"
    fi
    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" TABLE_PRESENT=0 \
            sh "$HELPER_TEST" deny wlan0 >"$TMP/out" 2>"$TMP/err" \
       && ! grep -q '^delete element' "$NFT_LOG"; then
        ok "deny is harmless when the table is already gone"
    else
        bad "deny is harmless when the table is already gone"
    fi
    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
            sh "$HELPER_TEST" clear >"$TMP/out" 2>"$TMP/err" \
       && grep -qF 'flush set inet copper hotspot_ifaces' "$NFT_LOG"; then
        ok "clear flushes only the hotspot set"
    else
        bad "clear flushes only the hotspot set" "$(cat "$TMP/err")"
    fi
    : > "$NFT_LOG"
    if as_root env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" TABLE_PRESENT=0 \
            sh "$HELPER_TEST" clear >"$TMP/out" 2>"$TMP/err" \
       && ! grep -q '^flush set' "$NFT_LOG"; then
        ok "clear is harmless when the table is already gone"
    else
        bad "clear is harmless when the table is already gone"
    fi

    # A non-root caller must fail before nft is searched or run. When the host
    # is root, setpriv gives us an unprivileged uid for this one probe.
    NONROOT=
    if [ "$(id -u)" -ne 0 ]; then
        NONROOT=direct
    elif command -v setpriv >/dev/null 2>&1; then
        NONROOT=setpriv
    fi
    if [ "$NONROOT" = direct ]; then
        : > "$NFT_LOG"
        if ! env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
                sh "$HELPER_TEST" allow wlan0 >"$TMP/out" 2>"$TMP/err" \
           && grep -q 'run as root' "$TMP/err" && [ ! -s "$NFT_LOG" ]; then
            ok "non-root callers are refused before nft"
        else
            bad "non-root callers are refused before nft"
        fi
    elif [ "$NONROOT" = setpriv ]; then
        : > "$NFT_LOG"
        if ! setpriv --reuid=65534 --regid=65534 --clear-groups \
                env PATH="$STUB:/usr/bin:/bin" NFT_LOG="$NFT_LOG" \
                sh "$HELPER_TEST" allow wlan0 >"$TMP/out" 2>"$TMP/err" \
           && grep -q 'run as root' "$TMP/err" && [ ! -s "$NFT_LOG" ]; then
            ok "non-root callers are refused before nft"
        else
            bad "non-root callers are refused before nft"
        fi
    else
        skipped "no unprivileged uid available to test the helper's root gate"
    fi
else
    skipped "no root or user namespace; helper runtime checks not run"
fi

# ---- copper-wifi option 2: candidate profile, UUID, stdin password -------
NM_STATE="$TMP/nm-state"; NM_LOG="$TMP/nm.log"; AUTH_LOG="$TMP/auth.log"
export NM_STATE NM_LOG AUTH_LOG
cat > "$STUB/nmcli" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$NM_LOG"
state=${NM_STATE:-/nonexistent}
names() { [ -f "$state/names" ] && cat "$state/names" || :; }
active() { [ -f "$state/active" ] && cat "$state/active" || :; }
cand_uuid() { [ -f "$state/cand_uuid" ] && cat "$state/cand_uuid" || :; }
cand_name() { [ -f "$state/cand_name" ] && cat "$state/cand_name" || :; }
case "$*" in
    'radio wifi on') exit 0 ;;
    '-t -f DEVICE,TYPE device status')
        if [ -n "${NM_STATUS_FILE:-}" ] && [ -f "$NM_STATUS_FILE" ]; then
            cat "$NM_STATUS_FILE"
        else
            echo 'wlan0:wifi'
        fi
        exit 0 ;;
    '-t -f NAME connection show') names; exit 0 ;;
    '-t -f UUID,NAME connection show')
        if [ -f "$state/old_uuid" ]; then
            printf '%s:Copper-Hotspot\n' "$(cat "$state/old_uuid")"
        fi
        exit 0 ;;
    '-t -f UUID connection show --active') active; exit 0 ;;
    '-t -f UUID connection show '*)
        # The final argument is the candidate profile name.
        printf '%s\n' "$(cand_uuid)"; exit 0 ;;
    'connection add '*)
        prev=
        for a in "$@"; do
            if [ "$prev" = con-name ]; then
                printf '%s\n' "$a" > "$state/cand_name"
            fi
            prev=$a
        done
        printf 'cand-uuid\n' > "$state/cand_uuid"
        exit 0 ;;
    'connection modify uuid '*)
        case "$*" in
            'connection modify uuid cand-uuid connection.id Copper-Hotspot')
                exit "${NM_RENAME_CAND_RC:-0}" ;;
            'connection modify uuid old-uuid connection.id Copper-Hotspot')
                exit "${NM_RESTORE_OLD_RC:-0}" ;;
            'connection modify uuid old-uuid connection.id Copper-Hotspot-old-'*)
                exit "${NM_RENAME_OLD_RC:-0}" ;;
            *) exit 0 ;;
        esac ;;
    'connection delete uuid '*)
        exit "${NM_DELETE_RC:-0}" ;;
    'connection down uuid '*)
        exit 0 ;;
    'connection delete id '*)
        exit 0 ;;
    'connection up uuid '*|'--ask connection up uuid '*)
        cat > "$state/password"
        if [ "${NM_UP_RC:-0}" -ne 0 ]; then exit "$NM_UP_RC"; fi
        printf 'cand-uuid\n' > "$state/active"
        exit 0 ;;
    *) exit 8 ;;
esac
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$STUB/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$STUB/copper-hotspot-auth" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$AUTH_LOG"
case "${1:-}" in
    clear) exit "${AUTH_CLEAR_RC:-0}" ;;
    allow) exit "${AUTH_ALLOW_RC:-0}" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$STUB/nmcli" "$STUB/systemctl" "$STUB/sleep" "$STUB/copper-hotspot-auth" || exit 1

run_wifi() {
    input=$1; shift
    : > "$NM_LOG"; : > "$AUTH_LOG"; : > "$STTY_LOG"
    rm -rf "$NM_STATE"; mkdir -p "$NM_STATE"
    [ -n "${OLD_UUID:-}" ] && printf '%s\n' "$OLD_UUID" > "$NM_STATE/old_uuid"
    [ -n "${OLD_NAME:-}" ] && printf '%s\n' "$OLD_NAME" > "$NM_STATE/names"
    printf '%s' "$input" | as_root env PATH="$STUB:/usr/bin:/bin" \
        NM_STATE="$NM_STATE" NM_LOG="$NM_LOG" AUTH_LOG="$AUTH_LOG" STTY_LOG="$STTY_LOG" \
        NM_UP_RC="${NM_UP_RC:-0}" NM_RENAME_CAND_RC="${NM_RENAME_CAND_RC:-0}" \
        NM_RENAME_OLD_RC="${NM_RENAME_OLD_RC:-0}" NM_RESTORE_OLD_RC="${NM_RESTORE_OLD_RC:-0}" \
        NM_DELETE_RC="${NM_DELETE_RC:-0}" AUTH_CLEAR_RC="${AUTH_CLEAR_RC:-0}" \
        AUTH_ALLOW_RC="${AUTH_ALLOW_RC:-0}" \
        COPPER_SYSFS_NET="${COPPER_SYSFS_NET:-}" \
        NM_STATUS_FILE="${NM_STATUS_FILE:-}" \
        timeout 20 sh "$WIFI" >"$TMP/wifi.out" 2>"$TMP/wifi.err"
}

# Fixture sysfs for real-vs-simulated adapter selection in the live script.
HSYS="$TMP/hotspot-sysfs"
mkdir -p "$HSYS/class/net/wlan0" "$HSYS/class/net/wlan1" \
    "$HSYS/devices/pci0000:00/0000:00:14.3/net/wlan0" \
    "$HSYS/devices/virtual/net/wlan1"
ln -s "$HSYS/devices/pci0000:00/0000:00:14.3/net/wlan0" "$HSYS/class/net/wlan0/device"
ln -s "$HSYS/devices/virtual/net/wlan1" "$HSYS/class/net/wlan1/device"
printf 'wlan1:wifi\nwlan0:wifi\n' > "$TMP/nm-virtual-first"
printf 'wlan1:wifi\n' > "$TMP/nm-virtual-only"

wifi_runtime=0
if as_root true >/dev/null 2>&1; then wifi_runtime=1; fi
if [ "$wifi_runtime" -eq 1 ]; then
    if run_wifi '2
CopperTest
password123
5
'; then
        if grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'ssid CopperTest' "$NM_LOG" \
           && grep -q '^--ask connection up uuid cand-uuid$' "$NM_LOG" \
           && [ "$(cat "$NM_STATE/password" 2>/dev/null)" = 'password123' ] \
           && grep -q '^allow wlan0$' "$AUTH_LOG" \
           && grep -q 'connection.id Copper-Hotspot' "$NM_LOG" \
           && grep -q "Hotspot 'CopperTest' is running" "$TMP/wifi.out"; then
            ok "option 2 activates a candidate by UUID and keeps the password off argv"
        else
            bad "option 2 activates a candidate by UUID and keeps the password off argv" \
                "nm=$(cat "$NM_LOG") auth=$(cat "$AUTH_LOG") out=$(cat "$TMP/wifi.out")"
        fi
        if grep -q 'password123' "$NM_LOG"; then
            bad "hotspot password never appears in nmcli arguments"
        else
            ok "hotspot password never appears in nmcli arguments"
        fi
    else
        bad "option 2 activates a candidate by UUID and keeps the password off argv" \
            "rc=$? err=$(cat "$TMP/wifi.err") out=$(cat "$TMP/wifi.out")"
    fi

    if OLD_UUID=old-uuid OLD_NAME=Copper-Hotspot run_wifi '2
CopperTest
password123
5
'; then
        if grep -q 'connection modify uuid old-uuid connection.id Copper-Hotspot-old-' "$NM_LOG" \
           && grep -q 'connection modify uuid cand-uuid connection.id Copper-Hotspot' "$NM_LOG" \
           && grep -q 'connection delete uuid old-uuid' "$NM_LOG"; then
            ok "option 2 preserves and then replaces an existing hotspot profile"
        else
            bad "option 2 preserves and then replaces an existing hotspot profile" \
                "$(cat "$NM_LOG")"
        fi
    else
        bad "option 2 preserves and then replaces an existing hotspot profile"
    fi

    if NM_UP_RC=1 run_wifi '2
CopperTest
password123
5
'; then
        if ! grep -q '^allow ' "$AUTH_LOG" \
           && grep -q 'connection down uuid cand-uuid' "$NM_LOG" \
           && grep -q 'connection delete uuid cand-uuid' "$NM_LOG" \
           && grep -q '^clear$' "$AUTH_LOG" \
           && grep -q 'Could not start the hotspot' "$TMP/wifi.out"; then
            ok "a failed candidate activation removes it and clears authorization"
        else
            bad "a failed candidate activation removes it and clears authorization" \
                "nm=$(cat "$NM_LOG") auth=$(cat "$AUTH_LOG") out=$(cat "$TMP/wifi.out")"
        fi
    else
        bad "a failed candidate activation removes it and clears authorization"
    fi

    if AUTH_ALLOW_RC=1 run_wifi '2
CopperTest
password123
5
'; then
        if ! grep -q 'connection.id Copper-Hotspot' "$NM_LOG" \
           && grep -q 'connection down uuid cand-uuid' "$NM_LOG" \
           && grep -q '^clear$' "$AUTH_LOG" \
           && grep -q 'Could not start the hotspot' "$TMP/wifi.out"; then
            ok "an authorization failure tears the candidate down and clears state"
        else
            bad "an authorization failure tears the candidate down and clears state" \
                "nm=$(cat "$NM_LOG") auth=$(cat "$AUTH_LOG") out=$(cat "$TMP/wifi.out")"
        fi
    else
        bad "an authorization failure tears the candidate down and clears state"
    fi

    if AUTH_CLEAR_RC=1 run_wifi '2
CopperTest
password123
5
'; then
        if ! grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'refusing to start an unfiltered hotspot' "$TMP/wifi.out"; then
            ok "option 2 refuses to start when the firewall is not ready"
        else
            bad "option 2 refuses to start when the firewall is not ready" \
                "nm=$(cat "$NM_LOG") out=$(cat "$TMP/wifi.out")"
        fi
    else
        bad "option 2 refuses to start when the firewall is not ready"
    fi

    if OLD_UUID=old-uuid OLD_NAME=Copper-Hotspot NM_RENAME_CAND_RC=1 run_wifi '2
CopperTest
password123
5
'; then
        if grep -q 'connection modify uuid old-uuid connection.id Copper-Hotspot-old-' "$NM_LOG" \
           && grep -q 'connection modify uuid old-uuid connection.id Copper-Hotspot$' "$NM_LOG" \
           && grep -q 'connection down uuid cand-uuid' "$NM_LOG" \
           && grep -q '^clear$' "$AUTH_LOG"; then
            ok "a failed replacement restores the old hotspot name"
        else
            bad "a failed replacement restores the old hotspot name" "$(cat "$NM_LOG")"
        fi
    else
        bad "a failed replacement restores the old hotspot name"
    fi

    if COPPER_SYSFS_NET="$HSYS/class/net" NM_STATUS_FILE="$TMP/nm-virtual-first" \
        run_wifi '2
CopperTest
password123
5
'; then
        if grep -q '^Copper Wi-Fi on wlan0$' "$TMP/wifi.out" \
           && grep -q 'ifname wlan0' "$NM_LOG" \
           && grep -q '^allow wlan0$' "$AUTH_LOG" \
           && ! grep -q 'wlan1' "$AUTH_LOG"; then
            ok "copper-wifi picks the physical radio when a virtual WLAN is listed first"
        else
            bad "copper-wifi picks the physical radio when a virtual WLAN is listed first" \
                "out=$(tr '\n' '|' < "$TMP/wifi.out") nm=$(cat "$NM_LOG") auth=$(cat "$AUTH_LOG")"
        fi
    else
        bad "copper-wifi picks the physical radio when a virtual WLAN is listed first" \
            "rc=$? err=$(cat "$TMP/wifi.err") out=$(tr '\n' '|' < "$TMP/wifi.out")"
    fi

    if COPPER_SYSFS_NET="$HSYS/class/net" NM_STATUS_FILE="$TMP/nm-virtual-only" \
        run_wifi '5
'; then
        bad "copper-wifi refuses a virtual-only WLAN list" \
            "script succeeded: $(tr '\n' '|' < "$TMP/wifi.out")"
    elif grep -q 'No Wi-Fi adapter is available' "$TMP/wifi.out"; then
        ok "copper-wifi refuses a virtual-only WLAN list"
    else
        bad "copper-wifi refuses a virtual-only WLAN list" \
            "out=$(tr '\n' '|' < "$TMP/wifi.out") err=$(cat "$TMP/wifi.err")"
    fi

    if run_wifi '2
012345678901234567890123456789012
5
'; then
        if ! grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'longer than 32 bytes' "$TMP/wifi.out"; then
            ok "an overlong hotspot SSID is rejected before any profile change"
        else
            bad "an overlong hotspot SSID is rejected before any profile change"
        fi
    else
        bad "an overlong hotspot SSID is rejected before any profile change"
    fi

    if run_wifi '2
CopperTest
short
5
'; then
        if ! grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'Password must contain 8 to 63 bytes' "$TMP/wifi.out"; then
            ok "a short hotspot password is rejected before any profile change"
        else
            bad "a short hotspot password is rejected before any profile change"
        fi
    else
        bad "a short hotspot password is rejected before any profile change"
    fi

    long_utf8=$(printf '\303\251%.0s' {1..32})
    if run_wifi "$(printf '2\nCopperTest\n%s\n5\n' "$long_utf8")"; then
        if ! grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'Password must contain 8 to 63 bytes' "$TMP/wifi.out"; then
            ok "a multibyte hotspot password over 63 bytes is rejected"
        else
            bad "a multibyte hotspot password over 63 bytes is rejected"
        fi
    else
        bad "a multibyte hotspot password over 63 bytes is rejected"
    fi

    if run_wifi "$(printf '2\nCopperTest\npass\tword\n5\n')"; then
        if ! grep -q '^connection add ' "$NM_LOG" \
           && grep -q 'Password must not contain control characters' "$TMP/wifi.out"; then
            ok "a hotspot password containing control characters is rejected"
        else
            bad "a hotspot password containing control characters is rejected"
        fi
    else
        bad "a hotspot password containing control characters is rejected"
    fi

    if [ ! -s "$STTY_LOG" ]; then
        ok "piped input never changes terminal settings"
    else
        bad "piped input never changes terminal settings" "$(cat "$STTY_LOG")"
    fi
else
    skipped "no root or user namespace; copper-wifi option 2 runtime checks not run"
fi

# A real pty proves save_tty/restore_tty capture and restore the exact state.
if [ "$wifi_runtime" -eq 1 ] && command -v python3 >/dev/null 2>&1; then
    : > "$STTY_LOG"; : > "$NM_LOG"; : > "$AUTH_LOG"
    rm -rf "$NM_STATE"; mkdir -p "$NM_STATE"
    cat > "$TMP/pty-drive.py" <<'PY'
import os, pty, sys, time, select
wifi, stub, state, log, auth, sttylog = sys.argv[1:7]
env = os.environ.copy()
env.update(PATH=stub + ':/usr/bin:/bin', NM_STATE=state, NM_LOG=log,
           AUTH_LOG=auth, STTY_LOG=sttylog, NM_UP_RC='0', AUTH_ALLOW_RC='0',
           AUTH_CLEAR_RC='0', NM_RENAME_CAND_RC='0', NM_RENAME_OLD_RC='0',
           NM_RESTORE_OLD_RC='0', NM_DELETE_RC='0')
pid, fd = pty.fork()
if pid == 0:
    os.execvpe('sh', ['sh', wifi], env)
buf = b''
def read_until(needle, limit=10):
    global buf
    end = time.time() + limit
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if not r:
            continue
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if needle in buf:
            return True
    return False
read_until(b'Choice:')
os.write(fd, b'2\n')
read_until(b'Hotspot name')
os.write(fd, b'CopperPty\n')
read_until(b'Hotspot password')
os.write(fd, b'password123\n')
read_until(b'Hotspot \'CopperPty\' is running')
os.write(fd, b'5\n')
try:
    os.close(fd)
except OSError:
    pass
os.waitpid(pid, 0)
PY
    if as_root env PATH="$STUB:/usr/bin:/bin" python3 "$TMP/pty-drive.py" \
            "$WIFI" "$STUB" "$NM_STATE" "$NM_LOG" "$AUTH_LOG" "$STTY_LOG"; then
        if grep -qx -- '-g' "$STTY_LOG" \
           && grep -qx -- '-echo' "$STTY_LOG" \
           && grep -qx -- 'SAVEDSTATE' "$STTY_LOG"; then
            ok "the password prompt restores the saved terminal state"
        else
            bad "the password prompt restores the saved terminal state" "$(cat "$STTY_LOG")"
        fi
    else
        bad "the password prompt restores the saved terminal state" "pty driver failed"
    fi
else
    skipped "python3 or a root/user namespace is unavailable; pty terminal-state check not run"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "hotspot gate: $pass passed, $skip skipped, 0 failed"
    exit 0
fi
echo "hotspot gate: $pass passed, $skip skipped, $fail failed"
exit 1
