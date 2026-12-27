#!/usr/bin/env bash
# Gate for real-hardware Wi-Fi interface selection.
# Simulated radios (mac80211_hwsim, virt_wifi, plain virtual netdevs, stacked
# upper devices and dangling sysfs links) must never win selection over a
# physically backed adapter in copper-wifi, copperinstaller or desktop code.
# Extracts the shipped shell selector from both scripts, proves the shared
# block is identical, exercises it against a synthetic sysfs tree, and runs
# the real copper-wifi script through its selection loop with stubs.
# Run: bash tests/wifi-selection-gate.sh   (no root needed)

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
WIFI="$REPO/iso/network/copper-wifi"
INSTALLER="$REPO/iso/copperinstaller/copperinstaller"
DESKTOP="$REPO/iso/rootfs-overlay/usr/share/copper/niri-skel/.config/copper-desktop/lib/copper_desktop/network.py"

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

for f in "$WIFI" "$INSTALLER" "$DESKTOP"; do
    [ -f "$f" ] || { echo "  FAIL  $f is missing"; exit 1; }
done

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---- synthetic sysfs ------------------------------------------------------
SYS="$TMP/sysfs"
mkdir -p "$SYS/class/net" \
    "$SYS/class/net/wlan0" "$SYS/class/net/wlan1" "$SYS/class/net/wlan2" \
    "$SYS/class/net/wlan3" \
    "$SYS/class/net/wvlan0" "$SYS/class/net/vwdrv0" "$SYS/class/net/hwsimdrv0" \
    "$SYS/devices/pci0000:00/0000:00:14.3/net/wlan0" \
    "$SYS/devices/pci0000:00/0000:00:15.0/net/wvlan0" \
    "$SYS/devices/pci0000:00/0000:00:16.0/net/vwdrv0" \
    "$SYS/devices/pci0000:00/0000:00:17.0/net/hwsimdrv0" \
    "$SYS/devices/pci0000:00/0000:00:18.0/net/wlan2" \
    "$SYS/devices/virtual/net/wlan1" \
    "$SYS/devices/virtual/net/wlan3" \
    "$SYS/devices/pci0000:00/0000:00:99.0/net" \
    "$SYS/bus/virtual/drivers/bridge" \
    "$SYS/bus/pci/drivers/mt7921e" \
    "$SYS/bus/pci/drivers/rtw89" \
    "$SYS/bus/pci/drivers/virt_wifi" \
    "$SYS/bus/platform/drivers/mac80211_hwsim"

ln -s "$SYS/devices/pci0000:00/0000:00:14.3/net/wlan0" "$SYS/class/net/wlan0/device"
ln -s "$SYS/bus/pci/drivers/mt7921e" "$SYS/devices/pci0000:00/0000:00:14.3/net/wlan0/driver"

# hwsim: device link lives under /sys/devices/virtual.
ln -s "$SYS/devices/virtual/net/wlan1" "$SYS/class/net/wlan1/device"
ln -s "$SYS/bus/platform/drivers/mac80211_hwsim" "$SYS/devices/virtual/net/wlan1/driver"

# A virtual-path device whose driver is not one of the known simulated names
# must still be classified virtual by the /sys/devices/virtual check alone.
ln -s "$SYS/devices/virtual/net/wlan3" "$SYS/class/net/wlan3/device"
ln -s "$SYS/bus/virtual/drivers/bridge" "$SYS/devices/virtual/net/wlan3/driver"

# virt_wifi can expose a physical-looking device link and inherit mt7921e.
# The lower_* adjacency must still classify it as virtual.
ln -s "$SYS/devices/pci0000:00/0000:00:15.0/net/wvlan0" "$SYS/class/net/wvlan0/device"
ln -s "$SYS/bus/pci/drivers/mt7921e" "$SYS/devices/pci0000:00/0000:00:15.0/net/wvlan0/driver"
ln -s "$SYS/class/net/wlan0" "$SYS/class/net/wvlan0/lower_wlan0"

# virt_wifi driver name on an otherwise physical-looking path.
ln -s "$SYS/devices/pci0000:00/0000:00:16.0/net/vwdrv0" "$SYS/class/net/vwdrv0/device"
ln -s "$SYS/bus/pci/drivers/virt_wifi" "$SYS/devices/pci0000:00/0000:00:16.0/net/vwdrv0/driver"

# mac80211_hwsim driver name on an otherwise physical-looking path.
ln -s "$SYS/devices/pci0000:00/0000:00:17.0/net/hwsimdrv0" "$SYS/class/net/hwsimdrv0/device"
ln -s "$SYS/bus/platform/drivers/mac80211_hwsim" "$SYS/devices/pci0000:00/0000:00:17.0/net/hwsimdrv0/driver"

# Second physical adapter on another real driver (Realtek rtw89).
ln -s "$SYS/devices/pci0000:00/0000:00:18.0/net/wlan2" "$SYS/class/net/wlan2/device"
ln -s "$SYS/bus/pci/drivers/rtw89" "$SYS/devices/pci0000:00/0000:00:18.0/net/wlan2/driver"

# A netdev with no device link at all is virtual.
mkdir -p "$SYS/class/net/plain0"

# A dangling device link must be rejected, not treated as physical.
mkdir -p "$SYS/class/net/dangling"
ln -s "$SYS/devices/pci0000:00/0000:00:99.0/net/gone" "$SYS/class/net/dangling/device"

# wlan9 is deliberately absent from /sys/class/net: unknown fallback.

# ---- extract the shipped selector ----------------------------------------
extract_selector() { # extract_selector <script>
    awk '
        index($0, "SYSFS_NET=${COPPER_SYSFS_NET:-/sys/class/net}") == 1 { on=1 }
        on { print }
        on && index($0, "wifi_select_device()") == 1 { insel=1 }
        insel && $0 == "}" { exit }
    ' "$1"
}

CLASS_WIFI="$TMP/selector-wifi.sh"
CLASS_INST="$TMP/selector-installer.sh"
extract_selector "$WIFI" > "$CLASS_WIFI"
extract_selector "$INSTALLER" > "$CLASS_INST"

for pair in "copper-wifi:$CLASS_WIFI" "copperinstaller:$CLASS_INST"; do
    name=${pair%%:*}; file=${pair#*:}
    if grep -q '^wifi_device_kind()' "$file" \
       && grep -q '^wifi_select_device()' "$file" \
       && grep -q 'COPPER_SYSFS_NET' "$file"; then
        ok "extracted wifi_device_kind and wifi_select_device from $name"
    else
        bad "extracted wifi_device_kind and wifi_select_device from $name" \
            "selector block missing or moved"
    fi
done

normalize_selector() {
    sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$1" | sed '/^[[:space:]]*$/d'
}
if diff -u <(normalize_selector "$CLASS_WIFI") <(normalize_selector "$CLASS_INST") >"$TMP/selector.diff"; then
    ok "copper-wifi and copperinstaller share the identical selector block"
else
    bad "copper-wifi and copperinstaller share the identical selector block" \
        "$(head -n 10 "$TMP/selector.diff" | tr '\n' ' ')"
fi

kind_of() { # kind_of <classifier> <interface>
    COPPER_SYSFS_NET="$SYS/class/net" sh -c '. "$1"; wifi_device_kind "$2"' sh "$1" "$2" 2>/dev/null
}

select_from() { # select_from <classifier>, candidates on stdin
    COPPER_SYSFS_NET="$SYS/class/net" sh -c '. "$1"; wifi_select_device' sh "$1"
}

for pair in "copper-wifi:$CLASS_WIFI" "copperinstaller:$CLASS_INST"; do
    name=${pair%%:*}; cls=${pair#*:}

    expect_kind() { # expect_kind <iface> <want>
        local out
        if out=$(kind_of "$cls" "$1") && [ "$out" = "$2" ]; then
            ok "$name classifies $1 as $2"
        else
            bad "$name classifies $1 as $2" "got rc=$? out='$out'"
        fi
    }
    expect_kind wlan0 physical
    expect_kind wlan2 physical
    expect_kind wlan1 virtual
    expect_kind wlan3 virtual
    expect_kind wvlan0 virtual
    expect_kind vwdrv0 virtual
    expect_kind hwsimdrv0 virtual
    expect_kind plain0 virtual
    expect_kind dangling virtual
    expect_kind wlan9 unknown
    expect_kind wlan0+ unknown

    invalid_ok=1
    for bad_iface in '' '.' '..' '.hidden' 'a/b' 'a b' 'wlan0;rm' 'wlan*' 'interface-name-too-long'; do
        if out=$(kind_of "$cls" "$bad_iface"); then
            bad "$name rejects invalid interface name '$bad_iface'" "accepted as '$out'"
            invalid_ok=0
        elif [ -n "$out" ]; then
            bad "$name rejects invalid interface name '$bad_iface'" "printed '$out'"
            invalid_ok=0
        fi
    done
    [ "$invalid_ok" -eq 1 ] && ok "$name rejects empty, traversal, glob and separator interface names"

    expect_select() { # expect_select <label> <expected> <candidates via stdin>
        local label=$1 want=$2 out rc
        out=$(select_from "$cls")
        rc=$?
        if [ "$rc" -eq 0 ] && [ "$out" = "$want" ]; then
            ok "$name $label"
        else
            bad "$name $label" "wanted '$want', got rc=$rc out='$out'"
        fi
    }
    expect_select "prefers physical wlan0 over earlier virtual candidates" "wlan0" <<EOF
wlan1
wlan3
wvlan0
vwdrv0
plain0
dangling
wlan0
EOF
    expect_select "prefers wlan2 when it is the only physical adapter" "wlan2" <<EOF
wlan1
wlan2
EOF
    expect_select "uses unknown candidates only as a fallback" "wlan9" <<EOF
wlan1
wlan9
EOF
    expect_select "a later physical adapter beats an earlier unknown fallback" "wlan0" <<EOF
wlan9
wlan0
EOF
    out=$(printf '   wlan1   \n\t wlan0\t\n' | select_from "$cls")
    if [ "$out" = "wlan0" ]; then
        ok "$name trims whitespace from candidate lines"
    else
        bad "$name trims whitespace from candidate lines" "got '$out'"
    fi
    expect_select "ignores invalid candidate lines" "wlan0" <<EOF
../wlan0
bad/name
wlan0
EOF

    out=$(select_from "$cls" <<'EOF'
wlan1
wlan3
wvlan0
plain0
dangling
EOF
)
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
        ok "$name rejects a virtual-only candidate list"
    else
        bad "$name rejects a virtual-only candidate list" "rc=$rc out='$out'"
    fi

    # Missing sysfs entirely is treated as unknown, not physical, and remains
    # available as a fallback for restricted mounts and stubs.
    out=$(COPPER_SYSFS_NET="$TMP/no-such-sysfs" sh -c '. "$1"; wifi_device_kind "$2"' sh "$cls" wlan0 2>/dev/null)
    if [ "$out" = unknown ]; then
        ok "$name treats a missing sysfs tree as unknown"
    else
        bad "$name treats a missing sysfs tree as unknown" "got '$out'"
    fi
    out=$(printf 'wlan0\n' | COPPER_SYSFS_NET="$TMP/no-such-sysfs" sh -c '. "$1"; wifi_select_device' sh "$cls" 2>/dev/null)
    if [ "$out" = wlan0 ]; then
        ok "$name falls back to an unknown candidate when sysfs is absent"
    else
        bad "$name falls back to an unknown candidate when sysfs is absent" "got '$out'"
    fi
done

# ---- real copper-wifi script through its selection loop ------------------
echo
echo "wifi-selection: copper-wifi script with stubbed nmcli/iwctl"

STUB="$TMP/stub"
mkdir -p "$STUB"
cat > "$STUB/id" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-u" ]; then
    printf '0\n'
    exit 0
fi
exec /usr/bin/id "$@"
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
case "${1:-}" in
    clear|allow|deny) exit 0 ;;
    *) exit 0 ;;
esac
EOF
cat > "$STUB/nmcli" <<'EOF'
#!/bin/sh
case "$*" in
    'radio wifi on') exit 0 ;;
    '-t -f DEVICE,TYPE device status') cat "$NM_STATUS" ;;
    *) exit 0 ;;
esac
EOF
cat > "$STUB/iwctl" <<'EOF'
#!/bin/sh
case "$*" in
    'device list') cat "$IW_STATUS" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$STUB/id" "$STUB/systemctl" "$STUB/sleep" \
    "$STUB/copper-hotspot-auth" "$STUB/nmcli" "$STUB/iwctl"

printf 'wlan1:wifi\nwvlan0:wifi\nplain0:wifi\nwlan0:wifi\nwlan9:wifi\n' > "$TMP/nm-mixed"
printf 'wlan1:wifi\nwvlan0:wifi\nvwdrv0:wifi\nplain0:wifi\ndangling:wifi\n' > "$TMP/nm-virtual"
printf 'wlan9:wifi\n' > "$TMP/nm-unknown"

run_wifi_script() { # run_wifi_script <status-file> <input>
    printf '%b' "$2" | env PATH="$STUB:/usr/bin:/bin" \
        COPPER_SYSFS_NET="$SYS/class/net" NM_STATUS="$1" \
        sh "$WIFI" >"$TMP/wifi.out" 2>"$TMP/wifi.err"
}

if run_wifi_script "$TMP/nm-mixed" '5\n'; then
    if grep -q '^Copper Wi-Fi on wlan0$' "$TMP/wifi.out" \
       && ! grep -q 'wlan1\|wvlan0\|plain0\|wlan9' "$TMP/wifi.out"; then
        ok "copper-wifi selects the physical adapter when simulated WLANs are listed first"
    else
        bad "copper-wifi selects the physical adapter when simulated WLANs are listed first" \
            "out=$(tr '\n' '|' < "$TMP/wifi.out")"
    fi
else
    bad "copper-wifi selects the physical adapter when simulated WLANs are listed first" \
        "rc=$? err=$(cat "$TMP/wifi.err")"
fi

if run_wifi_script "$TMP/nm-unknown" '5\n'; then
    if grep -q '^Copper Wi-Fi on wlan9$' "$TMP/wifi.out"; then
        ok "copper-wifi falls back to unknown candidates when no physical adapter exists"
    else
        bad "copper-wifi falls back to unknown candidates when no physical adapter exists" \
            "out=$(tr '\n' '|' < "$TMP/wifi.out")"
    fi
else
    bad "copper-wifi falls back to unknown candidates when no physical adapter exists" \
        "rc=$? err=$(cat "$TMP/wifi.err")"
fi

if run_wifi_script "$TMP/nm-virtual" '5\n'; then
    bad "copper-wifi refuses to select a virtual-only adapter list" \
        "script succeeded: $(tr '\n' '|' < "$TMP/wifi.out")"
elif grep -q 'No Wi-Fi adapter is available' "$TMP/wifi.out"; then
    ok "copper-wifi refuses to select a virtual-only adapter list"
else
    bad "copper-wifi refuses to select a virtual-only adapter list" \
        "out=$(tr '\n' '|' < "$TMP/wifi.out") err=$(cat "$TMP/wifi.err")"
fi

# ---- copperinstaller wrappers -------------------------------------------
echo
echo "wifi-selection: copperinstaller iwctl/nmcli wrappers"

{
    printf '. "%s"\n' "$CLASS_INST"
    awk '/^wifi_device\(\)/,/^}/' "$INSTALLER"
    awk '/^nmcli_wifi_device\(\)/,/^}/' "$INSTALLER"
} > "$TMP/installer-wrappers.sh"

if grep -q '^wifi_device()' "$TMP/installer-wrappers.sh" \
   && grep -q '^nmcli_wifi_device()' "$TMP/installer-wrappers.sh"; then
    ok "extracted copperinstaller wifi_device and nmcli_wifi_device wrappers"
else
    bad "extracted copperinstaller wifi_device and nmcli_wifi_device wrappers"
fi

printf 'Devices:\n  wlan1  02:00:00:00:00:01  on  phy0  station\n  wlan0  3c:7c:3f:00:00:01  on  phy1  station\n' > "$TMP/iw-mixed"
printf 'Devices:\n  wlan1  02:00:00:00:00:01  on  phy0  station\n  wvlan0  3c:7c:3f:00:00:02  on  phy1  station\n' > "$TMP/iw-virtual"
printf 'Devices:\n  wlan9  3c:7c:3f:00:00:09  on  phy2  station\n' > "$TMP/iw-unknown"
printf 'Devices:\n  wlo0  3c:7c:3f:00:00:10  on  phy3  station\n  wlx001122334455  3c:7c:3f:00:00:11  on  phy4  station\n' > "$TMP/iw-predictable-names"

run_installer_wrapper() { # run_installer_wrapper <function> <iw-status> <nm-status>
    env COPPER_SYSFS_NET="$SYS/class/net" IWCTL_BIN="$STUB/iwctl" NMCLI_BIN="$STUB/nmcli" \
        IW_STATUS="$2" NM_STATUS="$3" \
        sh -c '. "$1"; "$2"' sh "$TMP/installer-wrappers.sh" "$1"
}

if [ "$(run_installer_wrapper wifi_device "$TMP/iw-mixed" "$TMP/nm-mixed")" = wlan0 ]; then
    ok "copperinstaller wifi_device selects the physical adapter over earlier hwsim"
else
    bad "copperinstaller wifi_device selects the physical adapter over earlier hwsim" \
        "got '$(run_installer_wrapper wifi_device "$TMP/iw-mixed" "$TMP/nm-mixed")'"
fi
if [ "$(run_installer_wrapper nmcli_wifi_device "$TMP/iw-mixed" "$TMP/nm-mixed")" = wlan0 ]; then
    ok "copperinstaller nmcli_wifi_device selects the physical adapter over virtual entries"
else
    bad "copperinstaller nmcli_wifi_device selects the physical adapter over virtual entries" \
        "got '$(run_installer_wrapper nmcli_wifi_device "$TMP/iw-mixed" "$TMP/nm-mixed")'"
fi
if [ "$(run_installer_wrapper wifi_device "$TMP/iw-unknown" "$TMP/nm-unknown")" = wlan9 ] \
   && [ "$(run_installer_wrapper nmcli_wifi_device "$TMP/iw-unknown" "$TMP/nm-unknown")" = wlan9 ]; then
    ok "copperinstaller wrappers keep unknown candidates as a fallback"
else
    bad "copperinstaller wrappers keep unknown candidates as a fallback"
fi
if [ "$(run_installer_wrapper wifi_device "$TMP/iw-predictable-names" "$TMP/nm-unknown")" = wlo0 ]; then
    ok "copperinstaller iwctl parser accepts wlo and wlx predictable interface names"
else
    bad "copperinstaller iwctl parser accepts wlo and wlx predictable interface names"
fi

for wrapper in wifi_device nmcli_wifi_device; do
    out=$(run_installer_wrapper "$wrapper" "$TMP/iw-virtual" "$TMP/nm-virtual")
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
        ok "copperinstaller $wrapper rejects a virtual-only adapter list"
    else
        bad "copperinstaller $wrapper rejects a virtual-only adapter list" \
            "rc=$rc out='$out'"
    fi
done

# ---- desktop wiring is not allowed to bypass the classifier --------------
echo
echo "wifi-selection: desktop network module wiring"

if grep -q '^_SYSFS_NET = Path("/sys/class/net")' "$DESKTOP" \
   && grep -q '^_VIRTUAL_WIFI_DRIVERS = frozenset({"mac80211_hwsim", "virt_wifi"})' "$DESKTOP" \
   && grep -q '^def _interface_backing' "$DESKTOP" \
   && grep -q '^def _resolve_wifi_interface' "$DESKTOP"; then
    ok "the desktop network module defines the physical/virtual classifier and resolver"
else
    bad "the desktop network module defines the physical/virtual classifier and resolver"
fi
if grep -q '_interface_backing(device.device) == "virtual"' "$DESKTOP" \
   && grep -q '_resolve_wifi_interface(interface)' "$DESKTOP"; then
    ok "desktop device filtering and scan/connect resolve through the classifier"
else
    bad "desktop device filtering and scan/connect resolve through the classifier"
fi
if grep -q 'except (OSError, RuntimeError)' "$DESKTOP"; then
    ok "sysfs hotplug and symlink-loop errors do not crash desktop Wi-Fi detection"
else
    bad "sysfs hotplug and symlink-loop errors do not crash desktop Wi-Fi detection"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "wifi selection gate: all checks passed ($pass checks)"
    exit 0
fi
echo "wifi selection gate: $fail failed"
exit 1
