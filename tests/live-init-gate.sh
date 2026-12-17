#!/usr/bin/env bash
# Gate for the live initramfs persistence hardening in iso/live/init.
# Extracts the real shell functions, rewrites /bin/busybox and the mount point
# to local stubs, and proves: copper.persist= validation, filesystem allowlist,
# rw,nosuid,nodev on the persistence upper, refusal of symlinked upper/work,
# and no auto-scan when an explicit device/tag was requested.
# Rootless, no mounts. Run: bash tests/live-init-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
INIT="$REPO/iso/live/init"
[ -f "$INIT" ] || { echo "FAIL no $INIT" >&2; exit 1; }

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP/busybox"
REAL_SED=$(command -v sed) || { echo "FAIL no host sed" >&2; exit 1; }
cat > "$STUB" <<EOF
#!/bin/sh
app=\$1; shift
case "\$app" in
    blkid)
        [ -n "\${FAKE_BLKID:-}" ] && printf '%s\n' "\$FAKE_BLKID"
        exit "\${FAKE_BLKID_RC:-0}" ;;
    sed)
        exec "$REAL_SED" "\$@" ;;
    mount)
        printf '%s\n' "\$*" >> "\$MOUNT_LOG"
        [ "\${FAKE_FAIL_ALL:-0}" = 1 ] && exit 1
        exit 0 ;;
    findfs)
        [ -n "\${FAKE_FINDFS:-}" ] && { printf '%s\n' "\$FAKE_FINDFS"; exit 0; }
        exit 1 ;;
    blkid_scan)
        exit 1 ;;
    *)
        printf '%s\n' "\$app \$*" >> "\$BB_LOG"
        exit 0 ;;
esac
EOF
chmod +x "$STUB"
mkdir -p "$TMP/upper"

# ---- copper.persist= validator ------------------------------------------
fn=$(sed -n '/^_valid_persist_arg() {/,/^}/p' "$INIT")
[ -n "$fn" ] || { echo "FAIL could not extract _valid_persist_arg()" >&2; exit 1; }
eval "$fn"

valid_args="auto off LABEL=COPPER UUID=1234ABCD-56EF PARTLABEL=copper_root PARTUUID=01234567-89ab /dev/sda1 /dev/disk/by-label/COPPER /dev/mapper/vg-root /dev/nvme0n1p2"
for a in $valid_args; do
    if _valid_persist_arg "$a"; then
        ok "accepts copper.persist=$a"
    else
        bad "accepts copper.persist=$a" "rejected a legitimate value"
    fi
done

bad_args=(
    "LABEL=COPPER;reboot"
    'LABEL=COPPER$(id)'
    'LABEL=`id`'
    'LABEL=COPPER|cat'
    "LABEL=COPPER&true"
    "LABEL=COPPER reboot"
    "/dev/../etc/passwd"
    "LABEL=COPPER..x"
    "/etc/passwd"
    "LABEL="
    "PARTUUID="
    "/dev/"
    "/dev//sda1"
    "foo"
    "LABEL=COPPER
"
)
for a in "${bad_args[@]}"; do
    if _valid_persist_arg "$a"; then
        bad "rejects copper.persist=$(printf '%q' "$a")" "accepted a malformed value"
    else
        ok "rejects copper.persist=$(printf '%q' "$a")"
    fi
done
long_arg="LABEL=$(printf '%0300d' 0)"
if _valid_persist_arg "$long_arg"; then
    bad "rejects overlong copper.persist value" "accepted a 306-byte argument"
else
    ok "rejects overlong copper.persist value"
fi

# ---- _upper_mount filesystem allowlist and mount options ----------------
mount_fn=$(sed -n '/^_upper_mount() {/,/^}/p' "$INIT")
[ -n "$mount_fn" ] || { echo "FAIL could not extract _upper_mount()" >&2; exit 1; }
NOTICE_LOG="$TMP/notice"
MOUNT_LOG="$TMP/mount"
export NOTICE_LOG MOUNT_LOG
notice() { printf '%s\n' "$*" >> "$NOTICE_LOG"; }
mount_fn_t=$(printf '%s\n' "$mount_fn" | sed "s#/bin/busybox#$STUB#g; s#/mnt/upper#$TMP/upper#g")
eval "$mount_fn_t"

reset_logs() { : > "$MOUNT_LOG"; : > "$NOTICE_LOG"; }

for fs in ext4 ext3 ext2 vfat msdos exfat btrfs xfs f2fs; do
    reset_logs; FAKE_BLKID="DEV TYPE=\"$fs\""; FAKE_FAIL_ALL=0; export FAKE_BLKID FAKE_FAIL_ALL
    if _upper_mount /dev/fake && grep -qE "^-t $fs -o rw,nosuid,nodev /dev/fake " "$MOUNT_LOG"; then
        ok "mounts allowed filesystem $fs with rw,nosuid,nodev"
    else
        bad "mounts allowed filesystem $fs with rw,nosuid,nodev" "$(cat "$MOUNT_LOG" 2>/dev/null)"
    fi
done

for fs in iso9660 squashfs ntfs ntfs3 udf; do
    reset_logs; FAKE_BLKID="DEV TYPE=\"$fs\""; FAKE_FAIL_ALL=0; export FAKE_BLKID FAKE_FAIL_ALL
    if _upper_mount /dev/fake; then
        bad "refuses disallowed filesystem $fs" "accepted it"
    elif [ -s "$MOUNT_LOG" ]; then
        bad "refuses disallowed filesystem $fs" "attempted mount: $(cat "$MOUNT_LOG")"
    elif grep -qF "$fs" "$NOTICE_LOG"; then
        ok "refuses disallowed filesystem $fs"
    else
        bad "refuses disallowed filesystem $fs" "no notice naming the type"
    fi
done

# No TYPE= from blkid: the device is refused, never mounted by guessing.
reset_logs; FAKE_BLKID=""; FAKE_FAIL_ALL=0; export FAKE_BLKID FAKE_FAIL_ALL
if _upper_mount /dev/fake; then
    bad "untyped device is refused as persistence" "accepted it"
elif [ -s "$MOUNT_LOG" ]; then
    bad "untyped device is refused as persistence" "attempted mount: $(cat "$MOUNT_LOG")"
elif grep -qF "no filesystem type" "$NOTICE_LOG"; then
    ok "untyped device is refused as persistence"
else
    bad "untyped device is refused as persistence" "no notice naming the missing type"
fi

reset_logs; FAKE_BLKID=""; FAKE_FAIL_ALL=1; export FAKE_BLKID FAKE_FAIL_ALL
if _upper_mount /dev/fake; then
    bad "untyped device under failing mounts returns nonzero" "returned success"
elif [ -s "$MOUNT_LOG" ]; then
    bad "untyped device under failing mounts returns nonzero" "attempted mount: $(cat "$MOUNT_LOG")"
else
    ok "untyped device under failing mounts returns nonzero without mounting"
fi
FAKE_BLKID=""; FAKE_FAIL_ALL=0; export FAKE_BLKID FAKE_FAIL_ALL

case "$mount_fn" in
    *'-o rw "$dev"'*|*'-o rw "') bad "no persistence mount uses plain rw" "found plain -o rw" ;;
    *) ok "no persistence mount uses plain rw" ;;
esac

# ---- explicit copper.persist= must not fall through to scanning ---------
probe_log="$TMP/probe"
probe_fn=$(sed -n '/^find_upper_once() {/,/^}/p' "$INIT")
[ -n "$probe_fn" ] || { echo "FAIL could not extract find_upper_once()" >&2; exit 1; }
mkdir -p "$TMP/sys/sda" "$TMP/dev/disk/by-label" "$TMP/dev/sda1" 2>/dev/null || true
probe_fn_t=$(printf '%s\n' "$probe_fn" | sed "s#/bin/busybox#$STUB#g; s#/sys/class/block#$TMP/sys#g; s#/dev/#$TMP/dev/#g")
_upper_use_candidate() { return 1; }
_upper_probe() { printf '%s\n' "$1" >> "$probe_log"; return 1; }
eval "$probe_fn_t"

: > "$probe_log"; FAKE_FINDFS=/dev/nonexistent; export FAKE_FINDFS
if find_upper_once LABEL=COPPER; then
    bad "explicit LABEL= does not accept a rejected candidate" "returned success"
elif [ -s "$probe_log" ]; then
    bad "explicit LABEL= never scans other devices" "scanned: $(tr '\n' ' ' < "$probe_log")"
else
    ok "explicit LABEL= never scans other devices"
fi

: > "$probe_log"; FAKE_FINDFS=""; export FAKE_FINDFS
find_upper_once auto || true
if [ -s "$probe_log" ]; then
    ok "auto still scans block devices when no candidate is found"
else
    bad "auto still scans block devices when no candidate is found" "probe log is empty"
fi

# ---- find_upper refuses malformed values before touching devices ---------
find_fn=$(sed -n '/^find_upper() {/,/^}/p' "$INIT")
[ -n "$find_fn" ] || { echo "FAIL could not extract find_upper()" >&2; exit 1; }
find_fn_t=$(printf '%s\n' "$find_fn" | sed "s#/bin/busybox#$STUB#g")
called_log="$TMP/called"
export BB_LOG="$TMP/bb.log"
find_upper_once() { printf '%s\n' "$1" >> "$called_log"; return 1; }
eval "$find_fn_t"

for badval in 'LABEL=COPPER;reboot' '../../etc' 'foo bar'; do
    : > "$NOTICE_LOG"; : > "$called_log"
    cmdline="quiet copper.persist=$badval"
    if find_upper; then
        bad "find_upper rejects copper.persist=$badval" "returned success"
    elif [ -s "$called_log" ]; then
        bad "find_upper rejects copper.persist=$badval before probing" "probed devices"
    elif ! grep -qF "invalid copper.persist" "$NOTICE_LOG"; then
        bad "find_upper rejects copper.persist=$badval before probing" "no notice"
    else
        ok "find_upper rejects copper.persist=$badval before probing"
    fi
done

: > "$called_log"
cmdline="copper.persist=off"
if find_upper; then
    bad "copper.persist=off disables persistence" "returned success"
elif [ -s "$called_log" ]; then
    bad "copper.persist=off disables persistence" "probed devices"
else
    ok "copper.persist=off disables persistence"
fi

: > "$called_log"
cmdline="copper.persist=auto"
if find_upper; then
    bad "copper.persist=auto still calls the finder" "returned failure"
elif [ ! -s "$called_log" ]; then
    bad "copper.persist=auto still calls the finder" "finder was never called"
else
    ok "copper.persist=auto still calls the finder"
fi

# ---- symlink refusal for upper/ and work/ --------------------------------
if grep -qF '[ -L /mnt/upper/upper ] || [ -L /mnt/upper/work ]' "$INIT" \
   && grep -qF 'umount /mnt/upper' "$INIT"; then
    ok "pre-planted symlinked upper/work is detected and unmounted"
else
    bad "pre-planted symlinked upper/work is detected and unmounted" \
        "missing symlink check or unmount in live/init"
fi
# The symlink check must happen before overlay mount or mkdir on the path.
ln_sym=$(grep -nF '[ -L /mnt/upper/upper ]' "$INIT" | cut -d: -f1)
ln_mkdir=$(grep -nF 'mkdir -p /mnt/upper/upper /mnt/upper/work' "$INIT" | cut -d: -f1)
if [ -n "$ln_sym" ] && [ -n "$ln_mkdir" ] && [ "$ln_sym" -lt "$ln_mkdir" ]; then
    ok "symlink check runs before mkdir on the upper/work paths"
else
    bad "symlink check runs before mkdir on the upper/work paths" "symlink=$ln_sym mkdir=$ln_mkdir"
fi

# ---- preserved contracts --------------------------------------------------
if grep -qF 'mount -t tmpfs -o nosuid,nodev,noexec,size=50% tmpfs /mnt/merged/tmp' "$INIT"; then
    ok "hardened /tmp tmpfs mount line is unchanged"
else
    bad "hardened /tmp tmpfs mount line is unchanged" "line moved or changed"
fi
if grep -qF '_upper_use_candidate() {' "$INIT" \
   && grep -qF 'Only a child partition may be persistence.' "$INIT"; then
    ok "live-media exclusion contract is intact"
else
    bad "live-media exclusion contract is intact" "missing candidate function or comment"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "live init gate: all checks passed ($pass checks)"
    exit 0
fi
echo "live init gate: $fail check(s) failed"
exit 1
