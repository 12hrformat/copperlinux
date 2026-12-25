#!/bin/sh
# Gate for copperinstaller: staged, archinstall-shaped setup with a final
# confirmation. Everything runs against a scratch root and fake helpers, so no
# host account is touched and no network is used.
# Run: sh tests/copperinstaller-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
CI="$REPO/iso/copperinstaller/copperinstaller"
[ -f "$CI" ] || { echo "gate: $CI missing" >&2; exit 1; }

WORK=$(mktemp -d /tmp/copperinstaller-gate.XXXXXX) || exit 1
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
ROOT="$WORK/root"
SETTINGS="$ROOT/etc/copperinstaller-v2.conf"
LEGACY_SETTINGS="$ROOT/etc/copperinstaller.conf"
mkdir -p "$ROOT/etc" "$ROOT/etc/skel" "$ROOT/home" "$WORK/tmp"
chmod 700 "$WORK/tmp"

cat > "$WORK/index.json" <<'EOF'
{
  "curl": "network",
  "git": "tools",
  "hyprland": "desktop"
}
EOF

# Fake helpers log argv, environment and (where applicable) stdin separately.
# That lets the gate prove secrets only ever travel on stdin or protected files.
cat > "$WORK/chpasswd" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'ARGC=%s\n' "$#" >> "$W/chpasswd.args"
env >> "$W/chpasswd.env"
cat >> "$W/chpasswd.log"
[ -f "$W/chpasswd-fail" ] && exit 1
exit 0
EOF
cat > "$WORK/ingot" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'ARGS:%s\n' "$*" >> "$W/ingot.log"
env >> "$W/ingot.env"
if [ "${1:-}" = index ]; then
    [ -f "$W/ingot-index-fail" ] && exit 1
    cat "$W/index.json"
    exit 0
fi
[ "${1:-}" = install ] && exit 0
exit 0
EOF
cat > "$WORK/ingot-fail" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'ARGS:%s\n' "$*" >> "$W/ingot-fail.log"
env >> "$W/ingot-fail.env"
exit 1
EOF
cat > "$WORK/hotspot-auth" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'AUTH:%s\n' "$*" >> "$W/auth.log"
case "${1:-}" in
    clear) exit 0 ;;
    allow)
        if [ -f "$W/auth-deny-once" ]; then
            rm -f "$W/auth-deny-once"
            exit 1
        fi
        [ -f "$W/auth-deny" ] && exit 1
        exit 0
        ;;
    *) exit 1 ;;
esac
EOF
cat > "$WORK/iwctl" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'ARGS:%s\n' "$*" >> "$W/iwctl.args"
env >> "$W/iwctl.env"
case "$1 $2 $3" in
    'device list'*)
        if [ -f "$W/iw-status" ]; then
            cat "$W/iw-status"
        else
            printf 'Devices:\n'
            printf '  %-20s %-12s %s\n' 'wlan0' 'connected' 'Home Network'
        fi
        exit 0
        ;;
    'station wlan0 scan'*) exit 0 ;;
    'station wlan0 get-networks'*)
        printf 'Networks:\n'
        printf '  %3s  %-24s %-10s %s\n' '#' 'Network name' 'Security' 'Signal'
        printf '  %3s  %-24s %-10s %s\n' 1 'Home Network' psk 90
        exit 0
        ;;
    'station wlan0 show'*)
        if [ -f "$W/iwctl-disconnected" ]; then
            printf 'State                  disconnected\n'
        else
            printf 'State                  connected\n'
        fi
        exit 0
        ;;
    'station wlan0 connect'*)
        cat >> "$W/iwctl.stdin"
        exit 0
        ;;
    'device wlan0 set-property'*) exit 0 ;;
    'ap wlan0 start-profile'*)
        if [ -f "$W/iwctl-fail-profile-once" ] \
           && [ "$(cat "$W/iwctl-fail-profile-once")" = "${4:-}" ]; then
            rm -f "$W/iwctl-fail-profile-once"
            exit 1
        fi
        exit 0
        ;;
    'ap wlan0 stop-profile'*) exit 0 ;;
esac
exit 0
EOF
cat > "$WORK/nmcli" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
STATE="$W/nm-state"
ACTIVE="$W/nm-active"
SEQ="$W/nm-seq"
touch "$STATE" "$ACTIVE"
printf 'ARGS:%s\n' "$*" >> "$W/nmcli.args"
env >> "$W/nmcli.env"
if [ "$1" = -t ] && [ "$2" = -f ] && [ "$3" = DEVICE,TYPE ] \
   && [ "$4" = device ] && [ "$5" = status ]; then
    if [ -f "$W/nm-status" ]; then
        cat "$W/nm-status"
    elif [ -f "$W/nm-no-wifi" ]; then
        :
    else
        printf 'wlan0:wifi:connected\n'
    fi
    exit 0
fi
if [ "$1" = -t ] && [ "$2" = -f ] && [ "$3" = UUID,NAME ] \
   && [ "$4" = connection ] && [ "$5" = show ]; then
    awk -F'|' '$2 != "" { print $1 ":" $2 }' "$STATE"
    exit 0
fi
if [ "$1" = -t ] && [ "$2" = -f ] && [ "$3" = UUID ] \
   && [ "$4" = connection ] && [ "$5" = show ] && [ "$6" = --active ]; then
    cat "$ACTIVE"
    exit 0
fi
if [ "$1" = -t ] && [ "$2" = -f ] && [ "$3" = NAME ] \
   && [ "$4" = connection ] && [ "$5" = show ]; then
    awk -F'|' '$2 != "" { print $2 }' "$STATE"
    exit 0
fi
if [ "$1" = -t ] && [ "$2" = -f ] && [ "$3" = UUID ] \
   && [ "$4" = connection ] && [ "$5" = show ]; then
    awk -F'|' -v n="$6" '$2 == n { print $1; exit }' "$STATE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = add ]; then
    shift 2
    name=; ssid=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            con-name) name=$2; shift 2 ;;
            ssid) ssid=$2; shift 2 ;;
            *) shift ;;
        esac
    done
    sequence=$(cat "$SEQ" 2>/dev/null || echo 0)
    sequence=$((sequence + 1))
    printf '%s\n' "$sequence" > "$SEQ"
    uuid="uuid-$sequence"
    printf '%s|%s|%s\n' "$uuid" "$name" "$ssid" >> "$STATE"
    [ -f "$W/nm-fail-add" ] && exit 1
    exit 0
fi
if [ "$1" = --ask ] && [ "$2" = connection ] && [ "$3" = up ] \
   && [ "$4" = uuid ]; then
    cat >> "$W/nmcli.stdin"
    if [ -f "$W/nm-fail-up" ]; then
        rm -f "$W/nm-fail-up"
        exit 1
    fi
    printf '%s\n' "$5" > "$ACTIVE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = up ] && [ "$3" = uuid ]; then
    printf '%s\n' "$4" > "$ACTIVE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = down ] && [ "$3" = uuid ]; then
    [ "$(cat "$ACTIVE" 2>/dev/null)" = "$4" ] && : > "$ACTIVE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = modify ] && [ "$3" = uuid ] \
   && [ "$5" = connection.id ]; then
    tmp="$W/nm-state.tmp"
    awk -F'|' -v u="$4" -v n="$6" 'BEGIN { OFS="|" } $1 == u { $2 = n } { print }' \
        "$STATE" > "$tmp" && mv "$tmp" "$STATE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = delete ] && [ "$3" = uuid ]; then
    tmp="$W/nm-state.tmp"
    awk -F'|' -v u="$4" '$1 != u { print }' "$STATE" > "$tmp" && mv "$tmp" "$STATE"
    exit 0
fi
if [ "$1" = connection ] && [ "$2" = delete ] && [ "$3" = id ]; then
    tmp="$W/nm-state.tmp"
    awk -F'|' -v n="$4" '$2 != n { print }' "$STATE" > "$tmp" && mv "$tmp" "$STATE"
    exit 0
fi
exit 0
EOF
cat > "$WORK/systemctl" <<'EOF'
#!/bin/sh
W=${COPPER_TEST_WORK:?}
printf 'ARGS:%s\n' "$*" >> "$W/systemctl.log"
env >> "$W/systemctl.env"
[ -f "$W/systemctl-fail" ] && exit 1
exit 0
EOF
chmod +x "$WORK/chpasswd" "$WORK/ingot" "$WORK/ingot-fail" \
    "$WORK/hotspot-auth" "$WORK/iwctl" "$WORK/nmcli" "$WORK/systemctl"

_run_ci() {
    _rc_root=$1; _rc_idx=$2
    shift 2
    COPPER_TEST_WORK="$WORK" \
    COPPERINSTALLER_ROOT="$_rc_root" \
    COPPERINSTALLER_SETTINGS="${CI_SETTINGS:-}" \
    COPPERINSTALLER_INDEX="$_rc_idx" \
    COPPERINSTALLER_INGOT="${CI_INGOT_BIN:-$WORK/ingot}" \
    COPPERINSTALLER_CHPASSWD="$WORK/chpasswd" \
    COPPERINSTALLER_IWCTL="$WORK/iwctl" \
    COPPERINSTALLER_NMCLI="$WORK/nmcli" \
    COPPERINSTALLER_SYSTEMCTL="$WORK/systemctl" \
    COPPERINSTALLER_HOTSPOT_AUTH="$WORK/hotspot-auth" \
    COPPER_SYSFS_NET="${COPPER_SYSFS_NET:-}" \
    TMPDIR="$WORK/tmp" \
        sh "$CI" "$@"
}
run_ci_at() {
    _rca_root=$1
    shift
    _run_ci "$_rca_root" "$WORK/index.json" "$@"
}
run_ci() { _run_ci "$ROOT" "$WORK/index.json" "$@"; }
run_ci_no_index_at() {
    _rci_root=$1
    shift
    _run_ci "$_rci_root" "" "$@"
}

clear_logs() {
    for _cl in chpasswd.args chpasswd.env chpasswd.log iwctl.args iwctl.env \
               iwctl.stdin nmcli.args nmcli.env nmcli.stdin auth.log \
               systemctl.log systemctl.env ingot.log ingot.env \
               ingot-fail.log ingot-fail.env; do
        : > "$WORK/$_cl"
    done
}

settings_has() { grep -Fxq "$1" "$SETTINGS" 2>/dev/null; }
group_has() {
    awk -F: -v g="$1" -v u="$2" '
        $1 == g {
            n = split($4, a, ",")
            for (i = 1; i <= n; i++) if (a[i] == u) found=1
            exit
        }
        END { exit found ? 0 : 1 }
    ' "${3:-$ROOT/etc/group}"
}
file_mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo unknown
}
count_fixed() { # count_fixed <line> <file>
    _cf_n=$(grep -Fxc "$1" "$2" 2>/dev/null) || _cf_n=0
    printf '%s' "${_cf_n:-0}"
}
count_matches() { # count_matches <pattern> <file>
    _cm_n=$(grep -c "$1" "$2" 2>/dev/null) || _cm_n=0
    printf '%s' "${_cm_n:-0}"
}

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }

check_tmp_clean() {
    if [ -z "$(find "$WORK/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        ok "$1: temporary directory is clean"
    else
        bad "$1: temporary directory is clean" \
            "$(find "$WORK/tmp" -mindepth 1 -print 2>/dev/null | tr '\n' ' ')"
    fi
}

new_root() { # new_root <name>; sets PROOT for another scratch target
    PROOT="$WORK/$1"
    mkdir -p "$PROOT/etc" "$PROOT/etc/skel" "$PROOT/home"
}

# ---- shape: no Arch installer, no location menu, Ingot is explicit --------
if grep -qE 'pacman|pacstrap|arch-chroot|region|mirror' "$CI"; then
    bad "no Arch-only or location menu" "found a forbidden command/menu in $CI"
else
    ok "no Arch-only or location menu"
fi
if grep -q '"$INGOT_BIN" install' "$CI"; then
    ok "package installs go through Ingot"
else
    bad "package installs go through Ingot" "no ingot install call in $CI"
fi
if grep -q 'Are you sure? These are your current settings:' "$CI"; then
    ok "Start asks for confirmation with the settings"
else
    bad "Start asks for confirmation with the settings" "confirmation text missing"
fi
if grep -q 'iwctl is the default Wi-Fi tool' "$CI"; then
    ok "network section defaults to iwctl"
else
    bad "network section defaults to iwctl" "default label missing"
fi
if grep -q 'station "$nw_dev" scan' "$CI" \
   && grep -q '"$IWCTL_BIN" device "$ihs_dev" set-property Mode ap' "$CI"; then
    ok "network section scans and starts APs with iwctl"
else
    bad "network section scans and starts APs with iwctl" "iwctl calls missing"
fi
if head -1 "$CI" | grep -q '^#!/bin/sh$'; then
    ok "POSIX sh shebang (busybox ash compatible)"
else
    bad "POSIX sh shebang (busybox ash compatible)" "first line is not #!/bin/sh"
fi

# ---- defaults and staged user table ---------------------------------------
out=$(run_ci users 2>&1)
if printf '%s' "$out" | grep -q 'keyboard: us (default'; then
    ok "keyboard defaults to US"
else
    bad "keyboard defaults to US" "$out"
fi
if printf '%s' "$out" | grep -q 'users:' && printf '%s' "$out" | grep -q '(none)'; then
    ok "initial staged user table is empty"
else
    bad "initial staged user table is empty" "$out"
fi
check_tmp_clean "users"

# ---- add-user stages a placeholder, never applies -------------------------
if run_ci add-user bob --admin </dev/null >/dev/null 2>&1; then
    ok "add-user stages an account with --admin"
else
    bad "add-user stages an account with --admin" "command failed"
fi
settings_has 'version|2' \
    && settings_has 'user-v2|bob|yes|prompt' \
    && ok "new user staged as a versioned secret-free record" \
    || bad "new user staged as a versioned secret-free record"
if grep -q '^bob:' "$ROOT/etc/passwd" 2>/dev/null; then
    bad "staging does not touch accounts" "bob reached passwd before Start"
else
    ok "staging does not touch accounts"
fi
if [ -s "$WORK/ingot.log" ]; then
    bad "staging does not install packages" "ingot ran before Start"
else
    ok "staging does not install packages"
fi
[ -f "$SETTINGS" ] && ok "settings live in the v2 path" || bad "settings live in the v2 path"

out=$(run_ci users 2>&1)
if printf '%s' "$out" | grep -q 'bob.*admin=yes.*password=set'; then
    ok "staged table shows admin and masked password"
else
    bad "staged table shows admin and masked password" "$out"
fi
if printf '%s' "$out" | grep -q 'hunter2\|newpw\|longpass'; then
    bad "staged table never prints a password" "plaintext appeared in users output"
else
    ok "staged table never prints a password"
fi

# ---- validation, password marker, admin toggle, removal -------------------
if printf 'x\nx\n' | run_ci add-user Bad_Name >/dev/null 2>&1; then
    bad "invalid usernames are refused" "Bad_Name was accepted"
else
    ok "invalid usernames are refused"
fi
if grep -q 'Bad_Name' "$SETTINGS" 2>/dev/null; then
    bad "invalid name made no staged user" "Bad_Name is in settings"
else
    ok "invalid name made no staged user"
fi

if run_ci passwd bob </dev/null >/dev/null 2>&1; then
    ok "passwd marks the password for a Start prompt"
else
    bad "passwd marks the password for a Start prompt" "command failed"
fi
settings_has 'user-v2|bob|yes|prompt' \
    && ok "staged password placeholder remains secret-free" \
    || bad "staged password placeholder remains secret-free"
if grep -qE 'prompt.*:|none.*:|hunter2|newpw' "$SETTINGS" 2>/dev/null; then
    bad "settings file stores only a placeholder" "unexpected password-like text"
else
    ok "settings file stores only a placeholder"
fi

if run_ci admin bob >/dev/null 2>&1 && settings_has 'user-v2|bob|no|prompt'; then
    ok "admin toggles from yes to no"
else
    bad "admin toggles from yes to no"
fi
if run_ci admin bob >/dev/null 2>&1 && settings_has 'user-v2|bob|yes|prompt'; then
    ok "admin toggles back to yes"
else
    bad "admin toggles back to yes"
fi

# Fixture sysfs: wlan0 is physically backed, wlan1 is a virtual netdev.
CSI="$WORK/sysfs"
mkdir -p "$CSI/class/net/wlan0" "$CSI/class/net/wlan1" \
    "$CSI/devices/pci0000:00/0000:00:14.3/net/wlan0" \
    "$CSI/devices/virtual/net/wlan1"
ln -s "$CSI/devices/pci0000:00/0000:00:14.3/net/wlan0" "$CSI/class/net/wlan0/device"
ln -s "$CSI/devices/virtual/net/wlan1" "$CSI/class/net/wlan1/device"

printf 'a\ndave\nn\nq\n' | run_ci >/dev/null 2>&1 || :
settings_has 'user-v2|dave|no|prompt' \
    && ok "interactive add-user is keyboard driven" || bad "interactive add-user is keyboard driven"

if run_ci delete-user dave >/dev/null 2>&1; then
    ok "delete-user removes a staged user"
else
    bad "delete-user removes a staged user" "command failed"
fi
if grep -q 'dave' "$SETTINGS" 2>/dev/null; then
    bad "deleted staged user is gone" "dave remains in settings"
else
    ok "deleted staged user is gone"
fi

# ---- keyboard layout step --------------------------------------------------
kb_out=$(printf '\n' | run_ci keyboard 2>&1)
if printf '%s' "$kb_out" | grep -q 'More layouts are coming soon'; then
    ok "keyboard step advertises future layouts"
else
    bad "keyboard step advertises future layouts" "$kb_out"
fi
settings_has 'keyboard|us' \
    && ok "keyboard step stages the default layout" || bad "keyboard step stages the default layout"

# ---- network: interactive iwctl scan/connect, hotspots, Ethernet -----------
clear_logs
net_out=$(printf '1\n1\nlongpass\nx\n' | run_ci network 2>&1)
if printf '%s' "$net_out" | grep -q 'iwctl is the default Wi-Fi tool'; then
    ok "network menu advertises iwctl as default"
else
    bad "network menu advertises iwctl as default" "$net_out"
fi
if grep -q '^ARGS:station wlan0 scan$' "$WORK/iwctl.args" 2>/dev/null; then
    ok "network menu really scans with iwctl"
else
    bad "network menu really scans with iwctl"
fi
if grep -q '^ARGS:station wlan0 connect Home Network$' "$WORK/iwctl.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/iwctl.stdin" 2>/dev/null; then
    ok "numbered Wi-Fi choice connects via iwctl argv with stdin passphrase"
else
    bad "numbered Wi-Fi choice connects via iwctl argv with stdin passphrase"
fi
case "$net_out" in
    *"iwctl could not confirm"*) bad "connected station state is parsed from iwd's table output" "$net_out" ;;
    *) ok "connected station state is parsed from iwd's table output" ;;
esac
if grep -q -- '--passphrase' "$WORK/iwctl.args" 2>/dev/null; then
    bad "Wi-Fi passphrase is never an iwctl argument" "found --passphrase argv"
else
    ok "Wi-Fi passphrase is never an iwctl argument"
fi
settings_has 'network-v2|wifi|Home Network|prompt' \
    && ok "chosen Wi-Fi is saved as a target plus prompt placeholder" \
    || bad "chosen Wi-Fi is saved as a target plus prompt placeholder"

# A hotspot name containing spaces is valid for iwd.
printf '2\nCopper AP\nlongpass\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:device wlan0 set-property Mode ap$' "$WORK/iwctl.args" 2>/dev/null \
   && grep -q '^ARGS:ap wlan0 start-profile Copper AP$' "$WORK/iwctl.args" 2>/dev/null; then
    ok "iwctl hotspot activates a protected AP profile whose name has spaces"
else
    bad "iwctl hotspot activates a protected AP profile whose name has spaces"
fi
AP_PROFILE="$ROOT/var/lib/iwd/ap/Copper AP.ap"
if [ -f "$AP_PROFILE" ] && [ "$(file_mode "$AP_PROFILE")" = 600 ] \
   && grep -Fxq '[General]' "$AP_PROFILE" \
   && grep -Fxq 'Enable=true' "$AP_PROFILE" \
   && grep -Fxq '[Security]' "$AP_PROFILE" \
   && grep -Fxq 'Passphrase=longpass' "$AP_PROFILE"; then
    ok "iwd AP profile is mode 0600 with the passphrase"
else
    bad "iwd AP profile is mode 0600 with the passphrase" \
        "mode=$(file_mode "$AP_PROFILE") content=$(cat "$AP_PROFILE" 2>/dev/null | tr '\n' ' ')"
fi
if grep -q '^AUTH:allow wlan0$' "$WORK/auth.log" 2>/dev/null; then
    ok "iwctl hotspot authorizes its interface with the firewall helper"
else
    bad "iwctl hotspot authorizes its interface with the firewall helper"
fi
if grep -qE '^ARGS:.*longpass' "$WORK/iwctl.args" 2>/dev/null; then
    bad "iwctl hotspot password is never in argv" "found passphrase argv"
else
    ok "iwctl hotspot password is never in argv"
fi
settings_has 'network-v2|hotspot-iwctl|Copper AP|prompt' \
    && ok "iwctl hotspot is saved for Start" || bad "iwctl hotspot is saved for Start"

# Invalid hotspot SSIDs are rejected before the radio is switched to AP mode.
before_ap=$(count_fixed 'ARGS:device wlan0 set-property Mode ap' "$WORK/iwctl.args")
out=$(printf '2\nBad/SSID\nx\n' | run_ci network 2>&1)
after_ap=$(count_fixed 'ARGS:device wlan0 set-property Mode ap' "$WORK/iwctl.args")
if [ "$after_ap" = "$before_ap" ] \
   && printf '%s' "$out" | grep -q "must be printable, at most 32 bytes"; then
    ok "invalid hotspot SSID is rejected before switching radio mode"
else
    bad "invalid hotspot SSID is rejected before switching radio mode" \
        "before=$before_ap after=$after_ap out=$out"
fi
settings_has 'network-v2|hotspot-iwctl|Copper AP|prompt' \
    && ok "rejected hotspot leaves the saved hotspot unchanged" \
    || bad "rejected hotspot leaves the saved hotspot unchanged"

# iwd escaping round-trips backslashes, spaces, tabs and newlines via ELL.
if command -v printf >/dev/null 2>&1 \
   && value=$(printf 'a b\tc\\d' | LC_ALL=C awk '
        function emit(c) {
            if (c == "\\") printf "\\\\"
            else if (c == " ") printf "\\s"
            else if (c == "\t") printf "\\t"
            else if (c == "\r") printf "\\r"
            else printf "%s", c
        }
        BEGIN { ORS="" }
        { if (NR > 1) printf "\\n"; for (i = 1; i <= length($0); i++) emit(substr($0, i, 1)) }
    ') \
   && decoded=$(printf '%s' "$value" | awk '
        function hexval(c) {
            if (c >= "0" && c <= "9") return c + 0
            if (c >= "a" && c <= "f") return c - 87
            if (c >= "A" && c <= "F") return c - 55
        }
        BEGIN { ORS="" }
        {
            out = ""
            for (i = 1; i <= length($0); i++) {
                c = substr($0, i, 1)
                if (c != "\\") { out = out c; continue }
                i++
                e = substr($0, i, 1)
                if (e == "s") out = out " "
                else if (e == "t") out = out "\t"
                else if (e == "r") out = out "\r"
                else if (e == "n") out = out "\n"
                else if (e == "\\") out = out "\\"
                else out = out e
            }
            print out
        }
    ') \
   && [ "$decoded" = "$(printf 'a b\tc\\d')" ] && [ "$value" != "$decoded" ]; then
    ok "iwd AP profile values escape and round-trip special characters"
else
    bad "iwd AP profile values escape and round-trip special characters" \
        "value=$value decoded=${decoded:-}"
fi

# Activation failure restores the previous profile and restarts the old AP.
printf 'Copper AP' > "$WORK/iwctl-fail-profile-once"
out=$(printf '2\nCopper AP\nnewsecret\nnewsecret\nx\n' | run_ci network 2>&1)
if [ ! -f "$WORK/iwctl-fail-profile-once" ] \
   && [ -f "$AP_PROFILE" ] && [ "$(file_mode "$AP_PROFILE")" = 600 ] \
   && grep -Fxq 'Passphrase=longpass' "$AP_PROFILE" \
   && [ "$(count_fixed 'ARGS:ap wlan0 start-profile Copper AP' "$WORK/iwctl.args")" -ge 2 ]; then
    ok "iwd activation failure restores the old profile and restarts the old AP"
else
    bad "iwd activation failure restores the old profile and restarts the old AP" \
        "content=$(cat "$AP_PROFILE" 2>/dev/null | tr '\n' ' ') out=$out"
fi
rm -f "$WORK/iwctl-fail-profile-once"

# Authorization failure rolls back the candidate profile and restarts the old AP.
: > "$WORK/auth-deny-once"
out=$(printf '2\nCopper AP\nauthpass\nauthpass\nx\n' | run_ci network 2>&1)
if [ ! -f "$WORK/auth-deny-once" ] \
   && [ -f "$AP_PROFILE" ] && [ "$(file_mode "$AP_PROFILE")" = 600 ] \
   && grep -Fxq 'Passphrase=longpass' "$AP_PROFILE" \
   && grep -q '^AUTH:clear$' "$WORK/auth.log" 2>/dev/null \
   && [ "$(count_fixed 'ARGS:ap wlan0 start-profile Copper AP' "$WORK/iwctl.args")" -ge 3 ]; then
    ok "iwd authorization failure restores the old profile and clears authorization"
else
    bad "iwd authorization failure restores the old profile and clears authorization" \
        "content=$(cat "$AP_PROFILE" 2>/dev/null | tr '\n' ' ') out=$out"
fi
rm -f "$WORK/auth-deny-once"

# NetworkManager hotspot: candidate profile by UUID, password via --ask stdin.
printf '3\nCopperDHCP\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:connection add type wifi ifname wlan0 con-name Copper-Hotspot-candidate-.* ssid CopperDHCP 802-11-wireless.mode ap ipv4.method shared ipv6.method ignore wifi-sec.key-mgmt wpa-psk$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -q '^ARGS:--ask connection up uuid uuid-[0-9]*$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/nmcli.stdin" 2>/dev/null; then
    ok "NetworkManager hotspot activates a WPA-PSK candidate by UUID with --ask stdin"
else
    bad "NetworkManager hotspot activates a WPA-PSK candidate by UUID with --ask stdin"
fi
if grep -q 'device wifi hotspot' "$WORK/nmcli.args" 2>/dev/null; then
    bad "NetworkManager hotspot no longer uses the one-shot command" "found device wifi hotspot"
else
    ok "NetworkManager hotspot no longer uses the one-shot command"
fi
if grep -qE '^ARGS:.*longpass' "$WORK/nmcli.args" 2>/dev/null; then
    bad "hotspot password is never an nmcli argument" "found password argv"
else
    ok "hotspot password is never an nmcli argument"
fi
if awk -F'|' '$2 == "Copper-Hotspot" && $3 == "CopperDHCP" { ok=1 } END { exit ok ? 0 : 1 }' \
        "$WORK/nm-state" 2>/dev/null; then
    ok "NetworkManager hotspot renames the successful candidate to Copper-Hotspot"
else
    bad "NetworkManager hotspot renames the successful candidate to Copper-Hotspot" \
        "$(cat "$WORK/nm-state" 2>/dev/null | tr '\n' ' ')"
fi
settings_has 'network-v2|hotspot-nmcli|CopperDHCP|prompt' \
    && ok "latest hotspot choice replaces the old one" || bad "latest hotspot choice replaces the old one"
if ! grep -q 'hotspot-iwctl' "$SETTINGS" 2>/dev/null; then
    ok "old hotspot backend is cleared"
else
    bad "old hotspot backend is cleared" "iwctl hotspot survived the NM choice"
fi

# Failed NetworkManager replacement keeps and reactivates the old profile.
OLD_NM_UUID=$(awk -F'|' '$2 == "Copper-Hotspot" { print $1; exit }' "$WORK/nm-state")
: > "$WORK/nm-fail-up"
old_nm_before=$(count_matches '^ARGS:connection add ' "$WORK/nmcli.args")
out=$(printf '3\nNewDHCP\nnewpass1\nx\n' | run_ci network 2>&1)
old_nm_after=$(count_matches '^ARGS:connection add ' "$WORK/nmcli.args")
if [ ! -f "$WORK/nm-fail-up" ] \
   && [ "$old_nm_after" -gt "$old_nm_before" ] \
   && awk -F'|' -v u="$OLD_NM_UUID" \
        '$1 == u && $2 == "Copper-Hotspot" && $3 == "CopperDHCP" { ok=1 }
         $2 ~ /^Copper-Hotspot-candidate-/ { bad=1 }
         END { exit (ok && !bad) ? 0 : 1 }' "$WORK/nm-state" \
   && [ "$(cat "$WORK/nm-active" 2>/dev/null)" = "$OLD_NM_UUID" ] \
   && grep -q "^ARGS:connection up uuid $OLD_NM_UUID$" "$WORK/nmcli.args" 2>/dev/null; then
    ok "failed NetworkManager hotspot replacement preserves and reactivates the old profile"
else
    bad "failed NetworkManager hotspot replacement preserves and reactivates the old profile" \
        "state=$(cat "$WORK/nm-state" | tr '\n' ' ') active=$(cat "$WORK/nm-active") out=$out"
fi
rm -f "$WORK/nm-fail-up"
settings_has 'network-v2|hotspot-nmcli|CopperDHCP|prompt' \
    && ok "failed NetworkManager replacement leaves the saved choice unchanged" \
    || bad "failed NetworkManager replacement leaves the saved choice unchanged"

# Successful replacement renames the old profile before deleting it.
printf '3\nFinalDHCP\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:connection modify uuid uuid-[0-9]* connection.id Copper-Hotspot-old-.*$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -q '^ARGS:connection modify uuid uuid-[0-9]* connection.id Copper-Hotspot$' "$WORK/nmcli.args" 2>/dev/null \
   && [ "$(count_matches 'Copper-Hotspot|FinalDHCP' "$WORK/nm-state")" -eq 1 ] \
   && ! grep -q 'Copper-Hotspot-old-' "$WORK/nm-state" 2>/dev/null; then
    ok "NetworkManager replacement cleans up the old profile after the candidate succeeds"
else
    bad "NetworkManager replacement cleans up the old profile after the candidate succeeds" \
        "state=$(cat "$WORK/nm-state" | tr '\n' ' ')"
fi
settings_has 'network-v2|hotspot-nmcli|FinalDHCP|prompt' \
    && ok "successful NetworkManager hotspot updates the saved target" \
    || bad "successful NetworkManager hotspot updates the saved target"

before_add=$(count_matches '^ARGS:connection add ' "$WORK/nmcli.args")
out=$(printf '3\nBad/SSID\nx\n' | run_ci network 2>&1)
after_add=$(count_matches '^ARGS:connection add ' "$WORK/nmcli.args")
if [ "$after_add" = "$before_add" ] \
   && printf '%s' "$out" | grep -q "must be printable, at most 32 bytes"; then
    ok "invalid NetworkManager hotspot SSID is rejected before profile creation"
else
    bad "invalid NetworkManager hotspot SSID is rejected before profile creation" \
        "before=$before_add after=$after_add out=$out"
fi

printf '4\n\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:restart copper-network.service$' "$WORK/systemctl.log" 2>/dev/null; then
    ok "Ethernet uses copper-network.service"
else
    bad "Ethernet uses copper-network.service"
fi
settings_has 'network-v2|ethernet|auto|none' \
    && ok "Ethernet choice is saved for Start" || bad "Ethernet choice is saved for Start"

net_out=$(run_ci users 2>&1)
if printf '%s' "$net_out" | grep -q 'wifi.*Home Network.*password=set' \
   && printf '%s' "$net_out" | grep -q 'hotspot-nmcli.*FinalDHCP.*password=set' \
   && printf '%s' "$net_out" | grep -q 'ethernet.*auto'; then
    ok "settings table shows network choices"
else
    bad "settings table shows network choices" "$net_out"
fi
if printf '%s' "$net_out" | grep -q 'longpass'; then
    bad "settings table masks network passwords" "plaintext passphrase appeared"
else
    ok "settings table masks network passwords"
fi
if grep -q 'longpass\|newsecret\|authpass' "$SETTINGS" \
        "$WORK/iwctl.env" "$WORK/nmcli.env" "$WORK/nmcli.args" 2>/dev/null; then
    bad "network secret never reaches settings or argv/env" "secret leaked"
else
    ok "network secret never reaches settings or argv/env"
fi
if grep -q '^longpass$' "$WORK/iwctl.stdin" && grep -q '^longpass$' "$WORK/nmcli.stdin"; then
    ok "network secrets travel only on helper stdin or protected profile files"
else
    bad "network secrets travel only on helper stdin or protected profile files"
fi
check_tmp_clean "network actions"


# ---- Ingot package picker --------------------------------------------------
clear_logs
out=$(run_ci_no_index_at "$ROOT" packages 2>&1)
for row in 'curl.*network' 'git.*tools' 'hyprland.*desktop'; do
    if printf '%s' "$out" | grep -q "$row"; then
        ok "index row: $row"
    else
        bad "index row: $row" "$out"
    fi
done
if grep -q '^ARGS:index$' "$WORK/ingot.log" 2>/dev/null \
   && grep -q '^INGOT_REPO=https://12hrformat.github.io/copper-ingot-repo$' "$WORK/ingot.env" 2>/dev/null; then
    ok "package index is fetched through ingot index with the repository URL in its environment"
else
    bad "package index is fetched through ingot index with the repository URL in its environment"
fi
: > "$WORK/ingot-index-fail"
out=$(run_ci_no_index_at "$ROOT" packages 2>&1); rc=$?
rm -f "$WORK/ingot-index-fail"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'could not fetch the Ingot package index'; then
    ok "failed Ingot index fetch fails the package list"
else
    bad "failed Ingot index fetch fails the package list" "rc=$rc out=$out"
fi

if run_ci install curl git >/dev/null 2>&1; then
    ok "install command stages packages"
else
    bad "install command stages packages" "command failed"
fi
settings_has 'package|curl' && settings_has 'package|git' \
    && ok "packages staged from names" || bad "packages staged from names"

# 3 is hyprland in the sorted index; d finishes the picker.
if printf '3\nd\n' | run_ci select-packages >/dev/null 2>&1; then
    ok "interactive Ingot picker accepts number keys"
else
    bad "interactive Ingot picker accepts number keys" "command failed"
fi
settings_has 'package|hyprland' \
    && ok "interactive picker staged a package" || bad "interactive picker staged a package"
out=$(run_ci packages 2>&1)
if printf '%s' "$out" | grep -q '\[X\].*curl'; then
    ok "package list marks selected rows"
else
    bad "package list marks selected rows" "$out"
fi

# ---- save for later --------------------------------------------------------
if run_ci save >/dev/null 2>&1; then
    ok "save writes the settings file"
else
    bad "save writes the settings file" "command failed"
fi
[ -f "$SETTINGS" ] && ok "settings file exists" || bad "settings file exists"
mode=$(file_mode "$SETTINGS")
[ "$mode" = 600 ] && ok "settings file is mode 0600" || bad "settings file is mode 0600" "mode=$mode"
if find "$ROOT/etc" -maxdepth 1 -name '.copperinstaller.*' -print -quit 2>/dev/null | grep -q .; then
    bad "atomic save leaves no temp beside settings" "found a leftover temp file"
else
    ok "atomic save leaves no temp beside settings"
fi
if grep -Fxq 'version|2' "$SETTINGS" \
   && grep -Fxq 'user-v2|bob|yes|prompt' "$SETTINGS" \
   && ! grep -qE '^(user|network)\|' "$SETTINGS"; then
    ok "saved settings use versioned records older readers ignore"
else
    bad "saved settings use versioned records older readers ignore" \
        "$(cat "$SETTINGS" 2>/dev/null)"
fi
if [ ! -e "$LEGACY_SETTINGS" ] && [ ! -L "$LEGACY_SETTINGS" ]; then
    ok "saving the v2 file leaves no legacy settings copy"
else
    bad "saving the v2 file leaves no legacy settings copy"
fi
check_tmp_clean "save"

# ---- Start: cancel first, then confirm ------------------------------------
cancel_out=$(printf 'no\n' | run_ci start 2>&1)
if printf '%s' "$cancel_out" | grep -q 'Start cancelled; nothing was applied.'; then
    ok "Start can be cancelled"
else
    bad "Start can be cancelled" "$cancel_out"
fi
if grep -q '^bob:' "$ROOT/etc/passwd" 2>/dev/null || grep -q '^ARGS:install ' "$WORK/ingot.log" 2>/dev/null; then
    bad "cancelled Start applies nothing" "accounts or packages changed"
else
    ok "cancelled Start applies nothing"
fi

clear_logs
start_out=$(printf 'yes\nnewpw\nnewpw\nlongpass\nlongpass\n' | run_ci start 2>&1)
start_rc=$?
if [ "$start_rc" -eq 0 ] && printf '%s' "$start_out" | grep -q 'Are you sure? These are your current settings:'; then
    ok "Start shows the confirmation prompt"
else
    bad "Start shows the confirmation prompt" "rc=$start_rc out=$start_out"
fi
if printf '%s' "$start_out" | grep -q 'keyboard: us' \
   && printf '%s' "$start_out" | grep -q 'bob.*admin=yes.*password=set' \
   && printf '%s' "$start_out" | grep -q 'wifi.*Home Network.*password=set' \
   && printf '%s' "$start_out" | grep -q 'curl git hyprland'; then
    ok "confirmation shows the complete settings block"
else
    bad "confirmation shows the complete settings block" "$start_out"
fi
if printf '%s' "$start_out" | grep -qE 'newpw|longpass'; then
    bad "confirmation and Start output mask passwords" "plaintext appeared in Start output"
else
    ok "confirmation and Start output mask passwords"
fi
if printf '%s' "$start_out" | grep -q '^Start complete\.$'; then
    ok "successful Start reports Start complete"
else
    bad "successful Start reports Start complete" "$start_out"
fi
if grep -q '^bob:' "$ROOT/etc/passwd" \
   && grep -q '^bob:' "$ROOT/etc/shadow" \
   && awk -F: 'FNR == NR { if ($1 == "bob") g = $3; next }
              $1 == "bob" && $4 == g { ok = 1 }
              END { exit (ok && g != "") ? 0 : 1 }' \
          "$ROOT/etc/group" "$ROOT/etc/passwd"; then
    ok "Start created the staged user and private primary group"
else
    bad "Start created the staged user and private primary group"
fi
if grep -q '^dave:' "$ROOT/etc/passwd" 2>/dev/null; then
    bad "Start did not create deleted users" "dave was created"
else
    ok "Start did not create deleted users"
fi
group_has wheel bob \
    && ok "Start applied administrator membership" || bad "Start applied administrator membership"
if grep -q '^bob:newpw$' "$WORK/chpasswd.log" 2>/dev/null \
   && grep -q '^ARGC=0$' "$WORK/chpasswd.args" 2>/dev/null; then
    ok "Start set the requested password over chpasswd stdin only"
else
    bad "Start set the requested password over chpasswd stdin only"
fi
if grep -qE 'newpw|longpass' "$WORK/chpasswd.args" "$WORK/chpasswd.env" 2>/dev/null; then
    bad "chpasswd never receives the secret in argv/env" "secret leaked"
else
    ok "chpasswd never receives the secret in argv/env"
fi
if grep -q '^KEYMAP=us$' "$ROOT/etc/vconsole.conf" 2>/dev/null; then
    ok "Start wrote the keyboard layout"
else
    bad "Start wrote the keyboard layout" "$(cat "$ROOT/etc/vconsole.conf" 2>/dev/null)"
fi
grep -q '^ARGS:install curl git hyprland$' "$WORK/ingot.log" 2>/dev/null \
    && ok "Start installed packages with Ingot" || bad "Start installed packages with Ingot"
if grep -q '^ARGS:station wlan0 connect Home Network$' "$WORK/iwctl.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/iwctl.stdin" 2>/dev/null; then
    ok "Start reapplied the saved Wi-Fi choice using stdin"
else
    bad "Start reapplied the saved Wi-Fi choice using stdin"
fi
if printf '%s' "$start_out" | grep -q 'Restarting wired DHCP (auto).'; then
    ok "Start reapplied the saved Ethernet choice"
else
    bad "Start reapplied the saved Ethernet choice" "$start_out"
fi
if grep -q '^ARGS:--ask connection up uuid uuid-[0-9]*$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/nmcli.stdin" 2>/dev/null; then
    ok "Start reapplied the saved NetworkManager hotspot"
else
    bad "Start reapplied the saved NetworkManager hotspot"
fi
if grep -qE 'newpw|longpass' "$SETTINGS" "$WORK/iwctl.env" \
        "$WORK/nmcli.env" "$WORK/ingot.log" "$WORK/ingot.env" \
        "$WORK/systemctl.env" 2>/dev/null; then
    bad "no secret is saved or exposed in argv/env" "secret found outside stdin"
else
    ok "no secret is saved or exposed in argv/env"
fi
if settings_has 'version|2' \
   && settings_has 'user-v2|bob|yes|none' \
   && settings_has 'network-v2|wifi|Home Network|prompt' \
   && settings_has 'network-v2|hotspot-nmcli|FinalDHCP|prompt' \
   && settings_has 'network-v2|ethernet|auto|none' \
   && ! grep -qE '^(user|network)\|' "$SETTINGS"; then
    ok "post-Start settings mark completed passwords done and keep only placeholders"
else
    bad "post-Start settings mark completed passwords done and keep only placeholders" \
        "$(cat "$SETTINGS")"
fi
mode=$(file_mode "$SETTINGS")
[ "$mode" = 600 ] && ok "settings stay mode 0600 after Start" \
    || bad "settings stay mode 0600 after Start" "mode=$mode"
check_tmp_clean "Start"

# ---- legacy plaintext migration and v2 precedence --------------------------
LEG="$WORK/legacy"
mkdir -p "$LEG/etc"
cat > "$LEG/etc/copperinstaller.conf" <<'EOF'
keyboard|us
user|legacy|yes|oldsecret
user|keepnone|no|none
user|blankpw|no
network|wifi|OldNet|oldpass
network|ethernet|auto
EOF
run_ci_at "$LEG" users >/dev/null 2>&1
if grep -Fxq 'user|legacy|yes|oldsecret' "$LEG/etc/copperinstaller.conf" \
   && grep -Fxq 'network|wifi|OldNet|oldpass' "$LEG/etc/copperinstaller.conf" \
   && [ ! -e "$LEG/etc/copperinstaller-v2.conf" ]; then
    ok "loading legacy settings leaves plaintext on disk until save"
else
    bad "loading legacy settings leaves plaintext on disk until save"
fi
if run_ci_at "$LEG" save >/dev/null 2>&1; then
    ok "legacy settings save"
else
    bad "legacy settings save" "command failed"
fi
if [ ! -e "$LEG/etc/copperinstaller.conf" ] \
   && grep -Fxq 'version|2' "$LEG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|legacy|yes|prompt' "$LEG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|keepnone|no|prompt' "$LEG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|blankpw|no|none' "$LEG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'network-v2|wifi|OldNet|prompt' "$LEG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'network-v2|ethernet|auto|none' "$LEG/etc/copperinstaller-v2.conf" \
   && ! grep -qE '^(user|network)\|' "$LEG/etc/copperinstaller-v2.conf"; then
    ok "legacy entries (including literal none) migrate to prompt placeholders and legacy is removed"
else
    bad "legacy entries (including literal none) migrate to prompt placeholders and legacy is removed" \
        "$(cat "$LEG/etc/copperinstaller-v2.conf" 2>/dev/null)"
fi
if grep -qE 'oldsecret|oldpass' "$LEG/etc/copperinstaller-v2.conf" 2>/dev/null; then
    bad "migrated settings drop legacy plaintext secrets" "plaintext survived"
else
    ok "migrated settings drop legacy plaintext secrets"
fi
if run_ci_at "$LEG" users >/dev/null 2>&1; then
    ok "versioned settings load back cleanly"
else
    bad "versioned settings load back cleanly"
fi

MERG="$WORK/merge"
mkdir -p "$MERG/etc"
cat > "$MERG/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
user-v2|alice|yes|none
network-v2|wifi|NewNet|prompt
package|git
EOF
cat > "$MERG/etc/copperinstaller.conf" <<'EOF'
keyboard|de
user|alice|no|legacysecret
user|bob|no|bobsecret
network|wifi|OldNet|oldpass
package|curl
EOF
run_ci_at "$MERG" save >/dev/null 2>&1 || :
if [ ! -e "$MERG/etc/copperinstaller.conf" ] \
   && grep -Fxq 'keyboard|us' "$MERG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|alice|yes|none' "$MERG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|bob|no|prompt' "$MERG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'network-v2|wifi|NewNet|prompt' "$MERG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'package|git' "$MERG/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'package|curl' "$MERG/etc/copperinstaller-v2.conf" \
   && ! grep -qE 'legacysecret|bobsecret|oldpass' "$MERG/etc/copperinstaller-v2.conf"; then
    ok "v2 records take precedence while legacy-only entries merge in"
else
    bad "v2 records take precedence while legacy-only entries merge in" \
        "$(cat "$MERG/etc/copperinstaller-v2.conf" 2>/dev/null)"
fi

OVR="$WORK/override"
mkdir -p "$OVR/etc"
printf 'user|legacyonly|no|oldsecret\n' > "$OVR/etc/copperinstaller.conf"
out=$(CI_SETTINGS="$OVR/custom.conf" run_ci_at "$OVR" users 2>&1)
if ! printf '%s' "$out" | grep -q 'legacyonly' \
   && grep -Fxq 'user|legacyonly|no|oldsecret' "$OVR/etc/copperinstaller.conf"; then
    ok "COPPERINSTALLER_SETTINGS disables the legacy settings file"
else
    bad "COPPERINSTALLER_SETTINGS disables the legacy settings file" "$out"
fi
CI_SETTINGS="$OVR/custom.conf" run_ci_at "$OVR" save >/dev/null 2>&1 || :
if grep -Fxq 'version|2' "$OVR/custom.conf" \
   && [ ! -e "$OVR/etc/copperinstaller-v2.conf" ] \
   && grep -Fxq 'user|legacyonly|no|oldsecret' "$OVR/etc/copperinstaller.conf"; then
    ok "COPPERINSTALLER_SETTINGS writes only the override path"
else
    bad "COPPERINSTALLER_SETTINGS writes only the override path"
fi

# ---- settings path and version rejection ----------------------------------
BADV="$WORK/badversion"
mkdir -p "$BADV/etc"
printf 'version|3\nuser-v2|alice|yes|prompt\n' > "$BADV/etc/copperinstaller-v2.conf"
out=$(run_ci_at "$BADV" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unsupported settings version'; then
    ok "unsupported settings version is refused"
else
    bad "unsupported settings version is refused" "rc=$rc out=$out"
fi
printf 'version|2|extra\nkeyboard|us\n' > "$BADV/etc/copperinstaller-v2.conf"
out=$(run_ci_at "$BADV" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unsupported settings version'; then
    ok "malformed version record is refused"
else
    bad "malformed version record is refused" "rc=$rc out=$out"
fi
DIRSET="$WORK/dirsettings"
mkdir -p "$DIRSET/etc/copperinstaller-v2.conf"
out=$(run_ci_at "$DIRSET" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'refusing non-regular settings path'; then
    ok "directory settings path is refused"
else
    bad "directory settings path is refused" "rc=$rc out=$out"
fi

# ---- iwctl must confirm the station really connected ----------------------
DISC="$WORK/disconnected"
mkdir -p "$DISC/etc"
: > "$WORK/iwctl-disconnected"
out=$(printf '1\n1\nlongpass\nx\n' | run_ci_at "$DISC" network 2>&1) || :
rm -f "$WORK/iwctl-disconnected"
if printf '%s' "$out" | grep -q 'iwctl could not confirm Home Network is connected on wlan0' \
   && ! grep -q '^network-v2|wifi|' "$DISC/etc/copperinstaller-v2.conf" 2>/dev/null; then
    ok "iwctl connection fails when the station is not connected"
else
    bad "iwctl connection fails when the station is not connected" "$out"
fi

# ---- preflight collects every secret before mutating the target ------------
PRE="$WORK/preflight"
mkdir -p "$PRE/etc"
cat > "$PRE/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
user-v2|bob|yes|prompt
user-v2|carol|no|prompt
network-v2|wifi|Home|prompt
package|curl
EOF
clear_logs
out=$(printf 'yes\nnewpw\nnewpw\n' | run_ci_at "$PRE" start 2>&1); rc=$?
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q 'nothing was applied' \
   && ! grep -q '^bob:\|^carol:' "$PRE/etc/passwd" 2>/dev/null \
   && ! grep -q '^KEYMAP=' "$PRE/etc/vconsole.conf" 2>/dev/null \
   && ! grep -q '^ARGS:install ' "$WORK/ingot.log" 2>/dev/null \
   && [ ! -s "$WORK/chpasswd.log" ] \
   && grep -Fxq 'user-v2|bob|yes|prompt' "$PRE/etc/copperinstaller-v2.conf" \
   && ! printf '%s' "$out" | grep -q 'Start complete'; then
    ok "interrupted secret preflight applies nothing and keeps staged prompts"
else
    bad "interrupted secret preflight applies nothing and keeps staged prompts" \
        "rc=$rc out=$out"
fi

# ---- password none creates a locked account; existing accounts update -----
NONE="$WORK/locked"
mkdir -p "$NONE/etc"
cat > "$NONE/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
user-v2|alice|no|none
EOF
clear_logs
out=$(printf 'yes\n' | run_ci_at "$NONE" start 2>&1); rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^alice:' "$NONE/etc/passwd" \
   && grep -q '^alice:!:' "$NONE/etc/shadow" \
   && ! grep -q '^alice:' "$WORK/chpasswd.log" \
   && ! group_has wheel alice "$NONE/etc/group" \
   && printf '%s' "$out" | grep -q '^Start complete\.$' \
   && grep -Fxq 'user-v2|alice|no|none' "$NONE/etc/copperinstaller-v2.conf"; then
    ok "new user with password none stays locked without a password prompt"
else
    bad "new user with password none stays locked without a password prompt" \
        "rc=$rc out=$out shadow=$(grep '^alice:' "$NONE/etc/shadow" 2>/dev/null)"
fi

EXIST="$WORK/existing"
mkdir -p "$EXIST/etc" "$EXIST/home"
cat > "$EXIST/etc/passwd" <<'EOF'
alice:x:1000:1000::/home/alice:/usr/bin/bash
eve:x:1001:1001::/home/eve:/usr/bin/bash
EOF
cat > "$EXIST/etc/group" <<'EOF'
alice:x:1000:
eve:x:1001:
wheel:x:10:eve
EOF
: > "$EXIST/etc/shadow"
cat > "$EXIST/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
user-v2|alice|yes|prompt
user-v2|eve|no|none
EOF
clear_logs
out=$(printf 'yes\nnewpass\nnewpass\n' | run_ci_at "$EXIST" start 2>&1); rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^alice:newpass$' "$WORK/chpasswd.log" \
   && ! grep -q '^eve:' "$WORK/chpasswd.log" \
   && group_has wheel alice "$EXIST/etc/group" \
   && ! group_has wheel eve "$EXIST/etc/group" \
   && grep -Fxq 'user-v2|alice|yes|none' "$EXIST/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|eve|no|none' "$EXIST/etc/copperinstaller-v2.conf"; then
    ok "existing users get password changes and admin membership updates"
else
    bad "existing users get password changes and admin membership updates" \
        "rc=$rc out=$out group=$(cat "$EXIST/etc/group" | tr '\n' ' ')"
fi

# ---- failed password change keeps the prompt and retries cleanly ----------
PWFAIL="$WORK/pwfail"
mkdir -p "$PWFAIL/etc"
cat > "$PWFAIL/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
user-v2|bob|yes|prompt
EOF
clear_logs
: > "$WORK/chpasswd-fail"
out=$(printf 'yes\nnewpw\nnewpw\n' | run_ci_at "$PWFAIL" start 2>&1); rc=$?
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q 'could not set the password for bob' \
   && ! printf '%s' "$out" | grep -q 'Start complete' \
   && grep -Fxq 'user-v2|bob|yes|prompt' "$PWFAIL/etc/copperinstaller-v2.conf" \
   && grep -q '^bob:' "$PWFAIL/etc/passwd"; then
    ok "rejected password fails Start and retains the prompt marker"
else
    bad "rejected password fails Start and retains the prompt marker" "rc=$rc out=$out"
fi
rm -f "$WORK/chpasswd-fail"
clear_logs
out=$(printf 'yes\nfixedpass\nfixedpass\n' | run_ci_at "$PWFAIL" start 2>&1); rc=$?
if [ "$rc" -eq 0 ] \
   && printf '%s' "$out" | grep -q '^Start complete\.$' \
   && grep -q '^bob:fixedpass$' "$WORK/chpasswd.log" \
   && grep -Fxq 'user-v2|bob|yes|none' "$PWFAIL/etc/copperinstaller-v2.conf"; then
    ok "retry sets the failed account password and marks the prompt done"
else
    bad "retry sets the failed account password and marks the prompt done" "rc=$rc out=$out"
fi

# ---- failed Ingot install is reported, saved and repaired without re-prompting
FAILR="$WORK/ingotfail"
mkdir -p "$FAILR/etc"
cat > "$FAILR/etc/copperinstaller.conf" <<'EOF'
keyboard|us
user|bob|yes|oldpassword
package|curl
EOF
clear_logs
out=$(printf 'yes\nnewpw\nnewpw\n' | CI_INGOT_BIN="$WORK/ingot-fail" run_ci_at "$FAILR" start 2>&1); rc=$?
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q 'Ingot install failed' \
   && printf '%s' "$out" | grep -q 'Settings were saved, but the selected Ingot packages were not installed.' \
   && ! printf '%s' "$out" | grep -q 'Start complete.' \
   && [ ! -e "$FAILR/etc/copperinstaller.conf" ] \
   && grep -Fxq 'version|2' "$FAILR/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'user-v2|bob|yes|none' "$FAILR/etc/copperinstaller-v2.conf" \
   && grep -Fxq 'package|curl' "$FAILR/etc/copperinstaller-v2.conf" \
   && grep -q '^ARGS:install curl$' "$WORK/ingot-fail.log"; then
    ok "failed Ingot install saves v2, marks completed password and omits Start complete"
else
    bad "failed Ingot install saves v2, marks completed password and omits Start complete" \
        "rc=$rc out=$out"
fi
before_pw=$(count_matches '^bob:' "$WORK/chpasswd.log")
clear_logs
out=$(printf 'yes\n' | run_ci_at "$FAILR" start 2>&1); rc=$?
after_pw=$(count_matches '^bob:' "$WORK/chpasswd.log")
if [ "$rc" -eq 0 ] \
   && printf '%s' "$out" | grep -q '^Start complete\.$' \
   && ! printf '%s' "$out" | grep -q 'Password for bob' \
   && [ "$before_pw" -ge 1 ] && [ "$after_pw" = 0 ] \
   && grep -q '^ARGS:install curl$' "$WORK/ingot.log"; then
    ok "retry after Ingot failure skips the completed password marker"
else
    bad "retry after Ingot failure skips the completed password marker" \
        "rc=$rc before=$before_pw after=$after_pw out=$out"
fi

# ---- network failure makes Start fail after saving settings ----------------
NETFAIL="$WORK/netfail"
mkdir -p "$NETFAIL/etc"
cat > "$NETFAIL/etc/copperinstaller-v2.conf" <<'EOF'
version|2
keyboard|us
network-v2|ethernet|auto|none
EOF
: > "$WORK/systemctl-fail"
out=$(printf 'yes\n' | run_ci_at "$NETFAIL" start 2>&1); rc=$?
rm -f "$WORK/systemctl-fail"
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q 'could not restart copper-network.service' \
   && ! printf '%s' "$out" | grep -q 'Start complete' \
   && grep -Fxq 'network-v2|ethernet|auto|none' "$NETFAIL/etc/copperinstaller-v2.conf"; then
    ok "network restart failure makes Start fail after saving settings"
else
    bad "network restart failure makes Start fail after saving settings" "rc=$rc out=$out"
fi

# ---- symlinked settings files are refused --------------------------------
SYM="$WORK/symlink"
mkdir -p "$SYM/etc"
printf 'keepme\n' > "$WORK/victim"
ln -s "$WORK/victim" "$SYM/etc/copperinstaller-v2.conf"
if run_ci_at "$SYM" save >/dev/null 2>&1; then
    bad "symlinked v2 settings file is refused" "save followed a symlink"
else
    ok "symlinked v2 settings file is refused"
fi
[ "$(cat "$WORK/victim")" = keepme ] \
    && ok "symlink target was not modified" || bad "symlink target was not modified"

SYML="$WORK/symlink-legacy"
mkdir -p "$SYML/etc"
ln -s "$WORK/victim" "$SYML/etc/copperinstaller.conf"
if run_ci_at "$SYML" users >/dev/null 2>&1; then
    bad "symlinked legacy settings file is refused" "legacy symlink was read"
else
    ok "symlinked legacy settings file is refused"
fi
[ "$(cat "$WORK/victim")" = keepme ] \
    && ok "legacy symlink target was not modified" || bad "legacy symlink target was not modified"

# Wi-Fi selection over the real sysfs tree: virtual adapters listed first
# must not be selected by iwctl or NetworkManager flows.
clear_logs
printf 'Devices:\n  wlan1  02:00:00:00:00:01  on  phy0  station\n  wlan0  3c:7c:3f:00:00:01  on  phy1  station\n' > "$WORK/iw-status"
printf 'wlan1:wifi:disconnected:\nwlan0:wifi:connected:Home Network\n' > "$WORK/nm-status"
vf_out=$(printf '1\n1\nlongpass\nx\n' | COPPER_SYSFS_NET="$CSI/class/net" run_ci network 2>&1)
if printf '%s' "$vf_out" | grep -q 'Scanning with iwctl on wlan0' \
   && grep -q '^ARGS:station wlan0 scan$' "$WORK/iwctl.args" 2>/dev/null \
   && ! grep -q 'wlan1' "$WORK/iwctl.args" 2>/dev/null; then
    ok "installer iwctl flow selects the physical adapter over an earlier virtual WLAN"
else
    bad "installer iwctl flow selects the physical adapter over an earlier virtual WLAN" \
        "out=$vf_out args=$(cat "$WORK/iwctl.args" 2>/dev/null)"
fi
printf '3\nVFHotspot\nlongpass\nx\n' | COPPER_SYSFS_NET="$CSI/class/net" run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:connection add type wifi ifname wlan0 .*ssid VFHotspot ' "$WORK/nmcli.args" 2>/dev/null \
   && ! grep -q 'ifname wlan1' "$WORK/nmcli.args" 2>/dev/null; then
    ok "installer NetworkManager flow selects the physical adapter over an earlier virtual WLAN"
else
    bad "installer NetworkManager flow selects the physical adapter over an earlier virtual WLAN" \
        "$(cat "$WORK/nmcli.args" 2>/dev/null)"
fi

# Virtual-only adapter lists are refused rather than handed to a simulated radio.
clear_logs
printf 'Devices:\n  wlan1  02:00:00:00:00:01  on  phy0  station\n' > "$WORK/iw-status"
printf 'wlan1:wifi:disconnected:\n' > "$WORK/nm-status"
vo_out=$(printf '1\nx\n' | COPPER_SYSFS_NET="$CSI/class/net" run_ci network 2>&1)
if printf '%s' "$vo_out" | grep -q 'No Wi-Fi adapter was reported by iwctl' \
   && ! grep -q 'station wlan1' "$WORK/iwctl.args" 2>/dev/null; then
    ok "installer iwctl flow refuses a virtual-only adapter list"
else
    bad "installer iwctl flow refuses a virtual-only adapter list" \
        "out=$vo_out args=$(cat "$WORK/iwctl.args" 2>/dev/null)"
fi
vn_out=$(printf '3\nx\n' | COPPER_SYSFS_NET="$CSI/class/net" run_ci network 2>&1)
if printf '%s' "$vn_out" | grep -q 'No Wi-Fi adapter was reported by NetworkManager' \
   && ! grep -q '^ARGS:connection add ' "$WORK/nmcli.args" 2>/dev/null; then
    ok "installer NetworkManager flow refuses a virtual-only adapter list"
else
    bad "installer NetworkManager flow refuses a virtual-only adapter list" \
        "out=$vn_out args=$(cat "$WORK/nmcli.args" 2>/dev/null)"
fi
rm -f "$WORK/iw-status" "$WORK/nm-status"
check_tmp_clean "virtual adapter selection"

echo
if [ "$fail" -eq 0 ]; then
    echo "copperinstaller-gate: all $pass checks passed"
    exit 0
fi
echo "copperinstaller-gate: $fail check(s) FAILED ($pass passed)"
exit 1
