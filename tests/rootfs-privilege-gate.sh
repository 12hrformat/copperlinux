#!/usr/bin/env bash
# Behavior gate for verify_rootfs_privileges() and security_fingerprint() in
# iso/build.sh. Runs the real extracted functions against a synthetic rootfs:
# a clean tree passes, and every privilege/database/mode defect fails closed
# with the reason named. Root only (it chowns the fixture); unshare -r works.
# Run: sudo tests/rootfs-privilege-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$REPO/iso/build.sh"

if [ "$(id -u)" -ne 0 ]; then
    echo "tests/rootfs-privilege-gate.sh must run as root (or under unshare -r)" >&2
    exit 1
fi
[ -f "$BUILD" ] || { echo "FAIL no $BUILD" >&2; exit 1; }

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

extract() { sed -n "/^$1()/,/^}/p" "$BUILD"; }
fn=$(extract verify_rootfs_privileges)
[ -n "$fn" ] || { echo "FAIL could not extract verify_rootfs_privileges()" >&2; exit 1; }
eval "$fn"
fn=$(extract security_fingerprint)
[ -n "$fn" ] || { echo "FAIL could not extract security_fingerprint()" >&2; exit 1; }
eval "$fn"

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
FAKEBIN="$TMP/bin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/getcap" <<'EOF'
#!/bin/sh
[ "${FAKE_GETCAP_RC:-0}" -eq 0 ] || exit "${FAKE_GETCAP_RC}"
if [ -n "${FAKE_GETCAP_STDERR:-}" ]; then
    printf '%s\n' "$FAKE_GETCAP_STDERR" >&2
fi
[ -n "${FAKE_GETCAP:-}" ] || exit 0
printf '%s\n' "$FAKE_GETCAP"
EOF
chmod 0755 "$FAKEBIN/getcap"
FAILBIN="$TMP/failbin"; mkdir -p "$FAILBIN"
printf '#!/bin/sh\necho "find: simulated inventory failure" >&2\nexit 1\n' \
    > "$FAILBIN/find"
chmod 0755 "$FAILBIN/find"
PATH="$FAKEBIN:$PATH"
export PATH FAKE_GETCAP FAKE_GETCAP_RC FAKE_GETCAP_STDERR

# A minimal PATH with every command the function needs except getcap, so the
# fail-closed branch is exercised even on hosts where getcap lives in /usr/bin.
MINBIN="$TMP/minbin"; mkdir -p "$MINBIN"
for t in find stat awk sort head sed sha256sum cut mktemp rm; do
    p=$(command -v "$t") || { echo "FAIL missing host tool $t" >&2; exit 1; }
    ln -s "$p" "$MINBIN/$t"
done

fresh() {
    rm -rf "$ROOT"
    mkdir -p "$ROOT/usr/bin" "$ROOT/usr/lib/polkit-1" \
             "$ROOT/usr/lib/dbus-1.0" "$ROOT/etc" "$ROOT/root" "$ROOT/home" \
             "$ROOT/tmp" "$ROOT/var" "$ROOT/usr/share" \
             "$ROOT/bin" "$ROOT/sbin" "$ROOT/lib"
    local f
    for f in usr/bin/sudo usr/bin/su usr/bin/pkexec usr/bin/passwd usr/bin/chsh usr/bin/chfn \
             usr/bin/newgrp usr/bin/gpasswd usr/bin/mount usr/bin/umount \
             usr/bin/fusermount3 bin/fusermount bin/fusermount3 \
             usr/lib/polkit-1/polkit-agent-helper-1; do
        printf '#!/bin/sh\nexit 0\n' > "$ROOT/$f"
        chown 0:0 "$ROOT/$f"
        chmod 4755 "$ROOT/$f"
    done
    printf '#!/bin/sh\nexit 0\n' > "$ROOT/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
    chown 0:0 "$ROOT/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
    chmod 4754 "$ROOT/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
    for f in usr/bin/chage usr/bin/expiry; do
        printf '#!/bin/sh\nexit 0\n' > "$ROOT/$f"
        chown 0:0 "$ROOT/$f"
        chmod 2755 "$ROOT/$f"
    done
    printf 'root:x:0:0:root:/root:/bin/sh\n' > "$ROOT/etc/passwd"
    printf 'root:x:0:\nshadow:x:42:\n' > "$ROOT/etc/group"
    printf 'root:*:19000:0:99999:7:::\n' > "$ROOT/etc/shadow"
    printf 'root:*::\n' > "$ROOT/etc/gshadow"
    chown 0:0 "$ROOT/etc/shadow" "$ROOT/tmp" "$ROOT/root" "$ROOT/home" \
               "$ROOT/etc" "$ROOT/usr" "$ROOT/usr/bin" "$ROOT/usr/lib"
    chmod 600 "$ROOT/etc/shadow"
    if chown 0:42 "$ROOT/etc/gshadow" 2>/dev/null; then
        chmod 640 "$ROOT/etc/gshadow"
    else
        printf 'root:x:0:\nshadow:x:0:\n' > "$ROOT/etc/group"
        chown 0:0 "$ROOT/etc/gshadow"
        chmod 640 "$ROOT/etc/gshadow"
    fi
    chown 0:0 "$ROOT/etc/group"
    chmod 1777 "$ROOT/tmp"
    chmod 0755 "$ROOT/root" "$ROOT/home"
    FAKE_GETCAP=""; FAKE_GETCAP_RC=0; FAKE_GETCAP_STDERR=""
}

check_ok() {
    local label=$1 out
    if out=$(verify_rootfs_privileges "$ROOT" 2>&1); then
        ok "$label"
    else
        bad "$label" "$out"
    fi
}

check_fail() {
    local label=$1 want=$2 out
    if out=$(verify_rootfs_privileges "$ROOT" 2>&1); then
        bad "$label" "accepted the defective tree"
    elif printf '%s' "$out" | grep -qF -- "$want"; then
        ok "$label"
    else
        bad "$label" "rejected without naming '$want': $out"
    fi
}

fresh
check_ok "clean fixture root passes"

# Allowlisted extra setuid binary and setgid helper pass.
printf '#!/bin/sh\nexit 0\n' > "$ROOT/usr/bin/passwd"
chown 0:0 "$ROOT/usr/bin/passwd"; chmod 4755 "$ROOT/usr/bin/passwd"
check_ok "allowlisted setuid binary passes"

printf '#!/bin/sh\nexit 0\n' > "$ROOT/usr/bin/evil"
chown 0:0 "$ROOT/usr/bin/evil"; chmod 4755 "$ROOT/usr/bin/evil"
check_fail "unknown setuid binary rejected" "unexpected setuid/setgid file /usr/bin/evil"
rm -f "$ROOT/usr/bin/evil"

if out=$(PATH="$FAILBIN:$FAKEBIN:$PATH" verify_rootfs_privileges "$ROOT" 2>&1); then
    bad "setuid/setgid inventory producer failure fails closed" \
        "accepted with a failing find"
elif printf '%s' "$out" | grep -qF "could not inventory setuid/setgid files"; then
    ok "setuid/setgid inventory producer failure fails closed"
else
    bad "setuid/setgid inventory producer failure fails closed" "wrong message: $out"
fi

chmod 2755 "$ROOT/usr/bin/chsh"
check_fail "allowlisted file with wrong mode rejected" "allowlist requires 4755"
chmod 4755 "$ROOT/usr/bin/chsh"

if chown 1:0 "$ROOT/usr/bin/chsh" 2>/dev/null; then
    chmod 4755 "$ROOT/usr/bin/chsh"
    check_fail "privileged file owned by non-root rejected" "owned by uid 1"
    chown 0:0 "$ROOT/usr/bin/chsh"
    chmod 4755 "$ROOT/usr/bin/chsh"
else
    ok "non-root owner case runs only where uid 1 is mappable"
fi

rm -f "$ROOT/usr/bin/sudo"
check_fail "missing required sudo rejected" "required setuid binary /usr/bin/sudo is missing"
fresh

rm -f "$ROOT/usr/bin/pkexec"
check_fail "missing required pkexec rejected" "required setuid binary /usr/bin/pkexec is missing"
fresh

chmod 0755 "$ROOT/usr/bin/pkexec"
check_fail "non-setuid pkexec rejected" "expected 0:0 mode 4755"
fresh

chmod 0644 "$ROOT/etc/shadow"
check_fail "loose /etc/shadow rejected" "/etc/shadow must be 0600 root:root"
chmod 0600 "$ROOT/etc/shadow"

chmod 0644 "$ROOT/etc/gshadow"
check_fail "loose /etc/gshadow rejected" "/etc/gshadow must be 0640"
chmod 0640 "$ROOT/etc/gshadow"

printf 'root:x:0:\n' > "$ROOT/etc/group"
chown 0:0 "$ROOT/etc/gshadow"; chmod 0600 "$ROOT/etc/gshadow"
check_ok "no shadow group with 0600 gshadow passes"
chmod 0640 "$ROOT/etc/gshadow"
check_fail "no shadow group with 0640 gshadow rejected" "/etc/gshadow must be 0600 0:0"
printf 'root:x:0:\nshadow:x:42:\n' > "$ROOT/etc/group"
chown 0:0 "$ROOT/etc/gshadow"; chmod 0640 "$ROOT/etc/gshadow"
if ! chown 0:42 "$ROOT/etc/gshadow" 2>/dev/null; then
    printf 'root:x:0:\nshadow:x:0:\n' > "$ROOT/etc/group"
    chown 0:0 "$ROOT/etc/gshadow"
fi

chmod 0755 "$ROOT/tmp"
check_fail "non-1777 /tmp rejected" "/tmp must be a directory, 1777 root:root"
chmod 1777 "$ROOT/tmp"

chmod 0775 "$ROOT/root"
check_fail "group-writable /root rejected" "/root must be root:root without group/other write"
chmod 0755 "$ROOT/root"

chmod 0775 "$ROOT/home"
check_fail "group-writable /home rejected" "/home must be root:root without group/other write"
chmod 0755 "$ROOT/home"

printf 'data\n' > "$ROOT/usr/share/world.txt"
chmod 0666 "$ROOT/usr/share/world.txt"
check_fail "world-writable system file rejected" "world-writable system files found"
rm -f "$ROOT/usr/share/world.txt"

# Capabilities: the allowlisted ping capability passes, anything else fails.
printf '#!/bin/sh\nexit 0\n' > "$ROOT/usr/bin/ping"
chown 0:0 "$ROOT/usr/bin/ping"; chmod 0755 "$ROOT/usr/bin/ping"
FAKE_GETCAP="$ROOT/usr/bin/ping cap_net_raw=ep"
check_ok "ping with cap_net_raw capability passes"

FAKE_GETCAP="$ROOT/usr/bin/ping cap_net_raw=ep cap_sys_admin=ep"
check_fail "mixed ping capability rejected" "unexpected capability form"
FAKE_GETCAP="$ROOT/usr/bin/ping cap_net_raw=ep"
chmod 0755 "$ROOT/usr/bin/ping"

FAKE_GETCAP="$ROOT/usr/bin/ping cap_sys_admin=ep"
check_fail "non-allowlisted capability rejected" "unexpected file capability"
FAKE_GETCAP=""
rm -f "$ROOT/usr/bin/ping"

FAKE_GETCAP_RC=1
check_fail "getcap failure fails closed" "getcap -r failed"
FAKE_GETCAP_RC=0

FAKE_GETCAP_STDERR="getcap: /staged/usr/bin/foo: Function not implemented"
check_fail "getcap stderr diagnostic fails closed" \
    "getcap -r failed or reported diagnostics"
FAKE_GETCAP_STDERR=""

if out=$(PATH="$MINBIN" verify_rootfs_privileges "$ROOT" 2>&1); then
    bad "missing getcap fails closed" "accepted with no getcap on PATH"
elif printf '%s' "$out" | grep -qF "getcap is unavailable"; then
    ok "missing getcap fails closed"
else
    bad "missing getcap fails closed" "wrong message: $out"
fi

# Fingerprint covers metadata, not just contents.
h1=$(security_fingerprint "$ROOT")
chmod 0700 "$ROOT/usr/bin/chage"
h2=$(security_fingerprint "$ROOT")
if [ -n "$h1" ] && [ "$h1" != "$h2" ]; then
    ok "security_fingerprint changes when a mode changes"
else
    bad "security_fingerprint changes when a mode changes" "both hashes were '$h1'"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "rootfs privilege gate: all checks passed ($pass checks)"
    exit 0
fi
echo "rootfs privilege gate: $fail check(s) failed"
exit 1
