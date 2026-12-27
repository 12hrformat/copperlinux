#!/usr/bin/env bash
# Sabotage suite for tests/wifi-selection-gate.sh -- prove the gate can FAIL.
# Each case copies only the files the selection gate reads, plants one exact
# defect in the shared shell selector, the installer wrapper or the desktop
# module, runs the gate, and requires a non-zero exit naming the right check.
# The negative control proves a harmless comment still passes.
# No root needed. Run: bash tests/wifi-selection-gate-sabotage.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
WIFI=iso/network/copper-wifi
INSTALLER=iso/copperinstaller/copperinstaller
DESKTOP=iso/rootfs-overlay/usr/share/copper/niri-skel/.config/copper-desktop/lib/copper_desktop/network.py
for f in tests/wifi-selection-gate.sh "$WIFI" "$INSTALLER" "$DESKTOP"; do
    [ -f "$REPO/$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { echo "FAIL no python3 (exact-string edits)" >&2; exit 1; }

fails=0

edit() { # edit <file> <old> <new>
    python3 - "$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path, encoding='utf-8').read()
if old not in s:
    sys.exit("NO-MATCH: " + old[:70])
open(path, 'w', encoding='utf-8', newline='\n').write(s.replace(old, new, 1))
PY
}

copy_gate_tree() { # copy_gate_tree <dest>
    local dest=$1
    mkdir -p "$dest/iso/network" "$dest/iso/copperinstaller" \
        "$dest/iso/rootfs-overlay/usr/share/copper/niri-skel/.config/copper-desktop/lib/copper_desktop" \
        "$dest/tests"
    cp "$REPO/$WIFI" "$dest/$WIFI"
    cp "$REPO/$INSTALLER" "$dest/$INSTALLER"
    cp "$REPO/$DESKTOP" "$dest/$DESKTOP"
    cp "$REPO/tests/wifi-selection-gate.sh" "$dest/tests/wifi-selection-gate.sh"
}

# run_case <label> <mode: pair|wifi|installer|desktop> <old> <new> <expected-regex>
run_case() {
    label=$1; mode=$2; old=$3; new=$4; expect=$5
    T=$(mktemp -d /tmp/wifi-sel-sabotage.XXXXXX) || exit 1
    copy_gate_tree "$T/repo"
    ok_edit=1
    case "$mode" in
        pair)
            edit "$T/repo/$WIFI" "$old" "$new" 2>/dev/null || ok_edit=0
            edit "$T/repo/$INSTALLER" "$old" "$new" 2>/dev/null || ok_edit=0
            ;;
        wifi)      edit "$T/repo/$WIFI" "$old" "$new" 2>&1 || ok_edit=0 ;;
        installer) edit "$T/repo/$INSTALLER" "$old" "$new" 2>&1 || ok_edit=0 ;;
        desktop)   edit "$T/repo/$DESKTOP" "$old" "$new" 2>&1 || ok_edit=0 ;;
        *) echo "BROKEN sabotage mode: $mode"; ok_edit=0 ;;
    esac
    if [ "$ok_edit" -ne 1 ]; then
        echo "BROKEN sabotage (did not apply): $label"
        fails=$((fails + 1)); rm -rf "$T"; return
    fi
    out=$(bash "$T/repo/tests/wifi-selection-gate.sh" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "$expect"; then
        echo "  ok    gate rejects: $label"
    else
        echo "  FAIL  gate MISSED: $label (rc=$rc, expected to see: $expect)"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -5 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
    rm -rf "$T"
}

echo "sabotaging the Wi-Fi selection gate, one defect at a time:"

# 1. the /sys/devices/virtual path check stops rejecting virtual devices.
run_case "virtual-path rejection neutralized" \
    pair \
    '    wdk_sysfs_root=$(dirname "$(dirname "$SYSFS_NET")")
    case "$wdk_real" in
        "$wdk_sysfs_root"/devices/virtual|"$wdk_sysfs_root"/devices/virtual/*)
            printf '\''virtual\n'\''
            return 0 ;;
    esac' \
    '    case "$wdk_real" in
        /nonexistent-virtual-path)
            printf '\''virtual\n'\''
            return 0 ;;
    esac' \
    "wlan3"

# 2. known simulated drivers (mac80211_hwsim, virt_wifi) are no longer checked.
run_case "simulated driver-name rejection removed" \
    pair \
    '            mac80211_hwsim|virt_wifi)' \
    '            no_such_simulated_driver)' \
    "vwdrv0|hwsimdrv0|driver"

# 3. stacked netdevs (virt_wifi's lower_* link) are no longer rejected.
run_case "lower_* adjacency check removed" \
    pair \
    '    for wdk_link in "$wdk_sys"/lower_*; do
        if [ -e "$wdk_link" ] || [ -L "$wdk_link" ]; then
            printf '\''virtual\n'\''
            return 0
        fi
    done
' \
    '    :
' \
    "wvlan0|lower"

# 4. dangling device links are treated as physical again.
run_case "dangling device-link rejection removed" \
    pair \
    '    if [ -z "$wdk_real" ] || [ ! -e "$wdk_real" ]; then' \
    '    if [ -z "$wdk_real" ]; then' \
    "dangling"

# 5. candidates are accepted in list order, including virtual ones.
run_case "virtual candidates lose priority exclusion" \
    pair \
    '        case "$wfs_kind" in
            physical)' \
    '        case "$wfs_kind" in
            physical|virtual)' \
    "prefers physical|virtual-only|selects the physical adapter"

# 6. unknown sysfs-absent candidates are no longer kept as a fallback.
run_case "unknown fallback removed" \
    pair \
    '            unknown)
                [ -n "$wfs_fallback" ] || wfs_fallback=$wfs_dev ;;
' \
    '            unknown) ;;
' \
    "unknown candidate|fallback"

# 7. candidate whitespace is no longer trimmed.
run_case "candidate whitespace trimming removed" \
    pair \
    '        wfs_dev=$(printf '\''%s'\'' "$wfs_line" | tr -d '\''[:space:]'\'')' \
    '        wfs_dev=$wfs_line' \
    "whitespace"

# 8. interface-name validation is neutralized.
run_case "interface-name validation removed" \
    pair \
    "        ''|.|..|.*|*[!A-Za-z0-9_.+-]*) return 1 ;;" \
    "        no_such_invalid_pattern) return 1 ;;" \
    "invalid interface name|rejects empty, traversal"

# 8b. the Linux 15-byte interface-name limit is removed.
run_case "interface-name length limit removed" \
    pair \
    '[ "${#wdk_dev}" -le 15 ] || return 1' \
    ':' \
    "interface-name-too-long|rejects invalid interface"

# 9. the desktop device filter allows virtual Wi-Fi entries through.
run_case "desktop virtual Wi-Fi filter bypassed" \
    desktop \
    '        if not (device.kind == "wifi" and _interface_backing(device.device) == "virtual")' \
    '        if True' \
    "desktop device filtering|_interface_backing"

# 10. the installer's wifi_device wrapper stops using the shared selector.
run_case "installer iwctl wrapper bypasses selector" \
    installer \
    'wifi_device() {
    "$IWCTL_BIN" device list 2>/dev/null \
        | awk '\''$1 !~ /^Devices:?$/ && $1 != "Name" && $1 ~ /[[:alnum:]]/ { print $1 }'\'' \
        | wifi_select_device
}' \
    'wifi_device() {
    "$IWCTL_BIN" device list 2>/dev/null \
        | awk '\''$1 ~ /^(wlan|wlp|wi)/ { print $1 }'\'' \
        | head -n 1
}' \
    "copperinstaller wifi_device selects|virtual-only"

# 11. the installer's nmcli wrapper stops using the shared selector.
run_case "installer nmcli wrapper bypasses selector" \
    installer \
    'nmcli_wifi_device() {
    "$NMCLI_BIN" -t -f DEVICE,TYPE device status 2>/dev/null \
        | awk -F: '\''$2 == "wifi" { print $1 }'\'' \
        | wifi_select_device
}' \
    'nmcli_wifi_device() {
    "$NMCLI_BIN" -t -f DEVICE,TYPE device status 2>/dev/null \
        | awk -F: '\''$2 == "wifi" { print $1 }'\'' \
        | head -n 1
}' \
    "copperinstaller nmcli_wifi_device selects|virtual-only"

# 12. negative control: a harmless comment edit still passes the gate.
T=$(mktemp -d /tmp/wifi-sel-sabotage.XXXXXX) || exit 1
copy_gate_tree "$T/repo"
printf '\n' >> "$T/repo/$WIFI"
out=$(bash "$T/repo/tests/wifi-selection-gate.sh" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then
    echo "  ok    negative control: harmless edit still passes (gate tests the contract)"
else
    echo "  FAIL  negative control: gate went red on a harmless blank line"
    printf '%s\n' "$out" | grep -iE 'FAIL' | head -3 | sed 's/^/          /'
    fails=$((fails + 1))
fi
rm -rf "$T"

echo
if [ "$fails" -eq 0 ]; then
    echo "wifi selection sabotage suite: the gate catches every planted defect"
    exit 0
fi
echo "wifi selection sabotage suite: $fails planting(s) NOT caught"
exit 1
