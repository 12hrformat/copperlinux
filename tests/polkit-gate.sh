#!/bin/sh
# Prove the system bus, polkit daemon and session agent can meet.
# An agent alone is a promise: polkitd needs D-Bus activation, the messagebus
# and polkitd accounts, the setuid helper, and a rule naming wheel (the wizard's
# user is in neither sudo nor admin). Otherwise a prompt cannot authorise.
# Everything here is static; actual dbus-daemon binding needs a boot (bug 45).
# Run: sh tests/polkit-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
PASSWD="$REPO/iso/rootfs-overlay/etc/passwd"
GROUP="$REPO/iso/rootfs-overlay/etc/group"
RULE="$REPO/iso/rootfs-overlay/etc/polkit-1/rules.d/10-copper-wheel.rules"
BUILD="$REPO/iso/build.sh"
CONSOLE="$REPO/iso/systemd/copper-console.service"

fails=0
ok()  { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n        %s\n' "$1" "${2:-}"; fails=$((fails + 1)); }

eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "wanted '$2', got '$3'"; fi; }

for f in "$PASSWD" "$GROUP" "$RULE" "$BUILD" "$CONSOLE"; do
    [ -f "$f" ] || { echo "  FAIL  $f does not exist"; exit 1; }
done

# ---- systemd owns the bus and starts it with the system session ----------
if grep -q 'for u in dbus.socket dbus.service' "$BUILD" \
   && grep -q 'sockets.target.wants/\$u' "$BUILD"; then
    ok "the systemd stage enables D-Bus socket activation"
else
    bad "the systemd stage enables D-Bus socket activation"
fi
if grep -q '^After=copper-firstboot.service copper-seatd.service copper-network.service$' "$CONSOLE"; then
    ok "the normal login starts after first-boot account creation"
else
    bad "the normal login starts after first-boot account creation" \
        "copper-console.service is not ordered after copper-firstboot.service"
fi


pw_id()  { awk -F: -v n="$1" '$1 == n { print $3 }' "$PASSWD"; }
pw_gid() { awk -F: -v n="$1" '$1 == n { print $4 }' "$PASSWD"; }
gr_id()  { awk -F: -v n="$1" '$1 == n { print $3 }' "$GROUP"; }

for u in messagebus polkitd; do
    uid=$(pw_id "$u")
    gid=$(pw_gid "$u")
    ggid=$(gr_id "$u")
    if [ -n "$uid" ] && [ -n "$gid" ] && [ -n "$ggid" ] \
       && [ "$gid" = "$ggid" ] \
       && [ "$uid" -gt 100 ] && [ "$uid" -lt 1000 ] \
       && [ "$ggid" -gt 100 ] && [ "$ggid" -lt 1000 ]; then
        ok "the overlay ships $u:$uid:$gid with a matching group"
    else
        bad "the overlay ships $u:$uid:$gid with a matching group" \
            "passwd gid ${gid:-?}, group gid ${ggid:-?}"
    fi
done
if [ "$(pw_id messagebus)" != "$(pw_id polkitd)" ]; then
    ok "the two service accounts have different uids"
else
    bad "the two service accounts have different uids" "both are $(pw_id messagebus)"
fi

# ---- the helper the agent runs ------------------------------------------
if grep -qF 'usr/lib/polkit-1/polkit-agent-helper-1' "$BUILD"; then
    ok "the build knows the helper's real path"
else
    bad "the build knows the helper's real path" "not named in build.sh"
fi
fixes=$(grep -c 'chmod 4755 "$TGT/usr/lib/polkit-1/polkit-agent-helper-1"' "$BUILD" 2>/dev/null || true)
if [ "$fixes" -ge 2 ]; then
    ok "both the niri stage and the iso pin make it setuid root"
else
    bad "both the niri stage and the iso pin make it setuid root" \
        "$fixes chmod site(s), wanted at least 2"
fi
if grep -q 'extract /usr/lib/polkit-1/polkit-agent-helper-1' "$BUILD"; then
    ok "the ISO's helper mode is read back off the disc, not trusted from the tree"
else
    bad "the ISO's helper mode is read back off the disc, not trusted from the tree" \
        "no xorriso extract for the helper"
fi

# ---- pkexec: the Copper Veil GUI's fixed privilege bridge ----------------
if grep -q 'usr/bin/pkexec' "$BUILD"; then
    ok "the build knows pkexec is required for the GUI privilege bridge"
else
    bad "the build knows pkexec is required for the GUI privilege bridge" "not gated"
fi
pfix=$(grep -c 'chmod 4755 "\$TGT/usr/bin/pkexec"' "$BUILD" 2>/dev/null || true)
if [ "$pfix" -ge 2 ]; then
    ok "both the package stage and the final iso pin make pkexec setuid root"
else
    bad "both the package stage and the final iso pin make pkexec setuid root" \
        "$pfix chmod site(s), wanted at least 2"
fi
if grep -q 'extract /usr/bin/pkexec' "$BUILD"; then
    ok "the ISO's pkexec mode is read back off the disc"
else
    bad "the ISO's pkexec mode is read back off the disc" \
        "no xorriso extract for pkexec"
fi

# ---- the pieces polkitd activates ---------------------------------------
if grep -qF 'usr/share/dbus-1/system-services/org.freedesktop.PolicyKit1.service' "$BUILD"; then
    ok "the build requires polkitd's system-bus activation file"
else
    bad "the build requires polkitd's system-bus activation file" "not gated"
fi
if grep -qF 'usr/share/dbus-1/system.conf' "$BUILD"; then
    ok "the build requires the system bus's own configuration"
else
    bad "the build requires the system bus's own configuration" "not gated"
fi

# ---- polkit's idea of an administrator ----------------------------------
if grep -qF 'return ["unix-group:wheel"];' "$RULE"; then
    ok "polkit treats wheel as the admin group"
else
    bad "polkit treats wheel as the admin group" \
        "the rule does not return unix-group:wheel"
fi
base=$(basename "$RULE")
num=${base%%-*}
if [ -n "$num" ] && [ "$num" -lt 49 ]; then
    ok "the rule loads before Ubuntu's sudo/admin rules"
else
    bad "the rule loads before Ubuntu's sudo/admin rules" \
        "$base sorts at $num, after 49-ubuntu-admin.rules"
fi

# ---- the image does not carry the removed alternate init -----------------
if [ ! -e "$REPO/iso/src-init/copper-init.c" ] \
   && [ ! -e "$REPO/iso/rootfs-overlay/etc/copper-init" ]; then
    ok "the image has no alternate init source or selector"
else
    bad "the image has no alternate init source or selector"
fi

if [ "$fails" -eq 0 ]; then
    echo "all polkit checks passed"
    exit 0
fi
echo "FAILED: $fails check(s)"
exit 1
