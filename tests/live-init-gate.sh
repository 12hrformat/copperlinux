#!/usr/bin/env bash
# Gate for the live initramfs persistence hardening in iso/live/init.
# Extracts the real shell functions, rewrites /bin/busybox and the mount point
# to local stubs, and proves: copper.persist= validation, filesystem allowlist,
# rw,nosuid,nodev on the persistence upper, refusal of symlinked upper/work,
# no auto-scan when an explicit device/tag was requested, PARTUUID/PARTLABEL
# resolution from GPT/MBR tables verified against sysfs, and the live-boot
# marker schema written safely through a fresh name.
# Rootless, no mounts. Run: bash tests/live-init-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
INIT="$REPO/iso/live/init"
[ -f "$INIT" ] || { echo "FAIL no $INIT" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL no python3" >&2; exit 1; }

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fix"
STUB="$TMP/busybox"
REAL_SED=$(command -v sed) || { echo "FAIL no host sed" >&2; exit 1; }
REAL_BB=$(command -v busybox 2>/dev/null || :)
cat > "$STUB" <<EOF
#!/bin/sh
app=\$1; shift
case "\$app" in
    blkid)
        [ -n "\${FAKE_BLKID:-}" ] && printf '%s\n' "\$FAKE_BLKID"
        exit "\${FAKE_BLKID_RC:-0}" ;;
    sed)
        exec "$REAL_SED" "\$@" ;;
    hexdump|cut|readlink|mkdir|rm|chmod|mv)
        if [ -n "$REAL_BB" ] && [ "\$app" = hexdump -o "\$app" = cut -o "\$app" = readlink ]; then
            exec "$REAL_BB" "\$app" "\$@"
        fi
        exec "\$app" "\$@" ;;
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
BB_LOG="$TMP/bb.log"; export BB_LOG
NOTICE_LOG="$TMP/notice"
MOUNT_LOG="$TMP/mount"
SAY_LOG="$TMP/say"
export NOTICE_LOG MOUNT_LOG SAY_LOG

# ---- build GPT/MBR fixtures -----------------------------------------------
python3 - "$FIX" <<'PY'
import os, struct, sys, uuid

root = sys.argv[1]
dev = os.path.join(root, "dev")
sysdir = os.path.join(root, "sys")
classdir = os.path.join(sysdir, "class", "block")
os.makedirs(dev)
os.makedirs(classdir)

def guid_le(s):
    return uuid.UUID(s).bytes_le

def make_gpt(path, bs, entries, num_entries=128):
    ent_lba = 2
    nlb = max(ent_lba + 2 + (num_entries * 128 + bs - 1) // bs, 4096)
    size = nlb * bs
    with open(path, "wb") as f:
        f.truncate(size)
        hdr = bytearray(92)
        hdr[0:8] = b"EFI PART"
        struct.pack_into("<I", hdr, 8, 0x00010000)
        struct.pack_into("<I", hdr, 12, 92)
        struct.pack_into("<Q", hdr, 24, 1)
        struct.pack_into("<Q", hdr, 32, size // bs - 1)
        struct.pack_into("<Q", hdr, 40, 34)
        struct.pack_into("<Q", hdr, 48, size // bs - 34)
        hdr[56:72] = guid_le("00000000-0000-0000-0000-000000000001")
        struct.pack_into("<Q", hdr, 72, ent_lba)
        struct.pack_into("<I", hdr, 80, num_entries)
        struct.pack_into("<I", hdr, 84, 128)
        f.seek(bs)
        f.write(hdr)
        for num, type_guid, uniq, first, last, name in entries:
            e = bytearray(128)
            if type_guid:
                e[0:16] = guid_le(type_guid) if isinstance(type_guid, str) else type_guid
            if uniq:
                e[16:32] = guid_le(uniq)
            struct.pack_into("<QQQ", e, 32, first, last, 0)
            nm = name.encode("utf-16-le")
            assert len(nm) <= 72, name
            e[56:56 + len(nm)] = nm
            f.seek(ent_lba * bs + (num - 1) * 128)
            f.write(e)

def mbr_block(sig, entries):
    img = bytearray(512)
    struct.pack_into("<I", img, 440, sig)
    for slot, (boot, typ, start, size) in entries.items():
        off = 446 + 16 * (slot - 1)
        img[off] = boot
        img[off + 4] = typ
        struct.pack_into("<II", img, off + 8, start, size)
    img[510] = 0x55
    img[511] = 0xAA
    return bytes(img)

def make_mbr(path, sig, entries, ebrs=()):
    with open(path, "wb") as f:
        f.write(mbr_block(sig, entries))
        for lba, e0, e1 in ebrs:
            f.seek(lba * 512)
            f.write(mbr_block(0, {1: e0, 2: e1}))

def add_disk(disk, bs=512):
    d = os.path.join(sysdir, "devices", "pci0", "block", disk)
    os.makedirs(os.path.join(d, "queue"), exist_ok=True)
    with open(os.path.join(d, "queue", "logical_block_size"), "w") as f:
        f.write("%d\n" % bs)
    os.symlink(d, os.path.join(classdir, disk))
    return d

def add_part(disk, part, num, start):
    d = os.path.join(sysdir, "devices", "pci0", "block", disk, part)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "partition"), "w") as f:
        f.write("%d\n" % num)
    with open(os.path.join(d, "start"), "w") as f:
        f.write("%d\n" % start)
    os.symlink(d, os.path.join(classdir, part))
    open(os.path.join(dev, part), "wb").close()

T = "0fc63daf-8483-4772-8e79-3d69d8477de4"

# sda: GPT, 512-byte sectors, entries 1..4
add_disk("sda")
make_gpt(os.path.join(dev, "sda"), 512, [
    (1, T, "01234567-89ab-cdef-0123-456789abcdef", 2048, 4095, "copper_root   "),
    (2, T, "11111111-2222-3333-4444-555555555555", 4096, 6143, "copper_other"),
    (3, None, "33333333-3333-3333-3333-333333333333", 6144, 8191, "unused_slot"),
    (4, T, "44444444-4444-4444-4444-444444444444", 8192, 10239, "c\u00f6pper\U0001f600  "),
])
add_part("sda", "sda1", 1, 2048)
add_part("sda", "sda2", 2, 4096)
add_part("sda", "sda3", 3, 6144)
add_part("sda", "sda4", 4, 8192)

# sdb: GPT on a 4Kn device (entries at LBA 2 => byte 8192, kernel start in 512b units)
add_disk("sdb", 4096)
make_gpt(os.path.join(dev, "sdb"), 4096, [
    (1, T, "bbbbbbbb-cccc-dddd-eeee-ffffffffffff", 2048, 4095, "fourk"),
])
add_part("sdb", "sdb1", 1, 2048 * 8)

# sdc + sdd: same PARTUUID and PARTLABEL on two disks => ambiguous
for dsk in ("sdc", "sdd"):
    add_disk(dsk)
    make_gpt(os.path.join(dev, dsk), 512, [
        (1, T, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", 2048, 4095, "dup"),
    ])
    add_part(dsk, dsk + "1", 1, 2048)

# sde: GPT entry start disagrees with sysfs start
add_disk("sde")
make_gpt(os.path.join(dev, "sde"), 512, [
    (1, T, "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee", 2048, 4095, "mismatch"),
])
add_part("sde", "sde1", 1, 4096)

# sdf: MBR, one primary partition
add_disk("sdf")
make_mbr(os.path.join(dev, "sdf"), 0xa1b2c3d4, {1: (0x80, 0x83, 2048, 2048)})
add_part("sdf", "sdf1", 1, 2048)

# sdg: MBR extended chain, logical partitions 5 and 6
add_disk("sdg")
make_mbr(os.path.join(dev, "sdg"), 0x0badf00d,
         {1: (0x00, 0x83, 2048, 100), 2: (0x00, 0x05, 4096, 10000)},
         ebrs=[
             (4096, (0x00, 0x83, 63, 500), (0x00, 0x05, 2000, 5000)),
             (4096 + 2000, (0x00, 0x83, 63, 500), (0x00, 0x00, 0, 0)),
         ])
add_part("sdg", "sdg5", 5, 4096 + 63)
add_part("sdg", "sdg6", 6, 4096 + 2000 + 63)

# sdh: protective MBR (type EE) only
add_disk("sdh")
make_mbr(os.path.join(dev, "sdh"), 0x11223344, {1: (0x00, 0xee, 1, 1000)})
add_part("sdh", "sdh1", 1, 1)

# sdi: MBR with zero disk signature
add_disk("sdi")
make_mbr(os.path.join(dev, "sdi"), 0, {1: (0x00, 0x83, 2048, 2048)})
add_part("sdi", "sdi1", 1, 2048)
PY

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

# ---- PARTUUID/PARTLABEL resolver ----------------------------------------
resolver_fn=$(sed -n '/^_hex_at() {/,/^_upper_mount() {/p' "$INIT" | sed '$d')
[ -n "$resolver_fn" ] || { echo "FAIL could not extract resolver functions" >&2; exit 1; }
case "$resolver_fn" in
    *_hex_at*_part_gpt_uuid*_part_gpt_label*_part_mbr_uuid*_resolve_part_selector*)
        ;;
    *) echo "FAIL resolver block incomplete" >&2; exit 1 ;;
esac
resolver_fn_t=$(printf '%s\n' "$resolver_fn" \
    | sed "s#/bin/busybox#$STUB#g; s#/sys/class/block#$FIX/sys/class/block#g; s#/dev/#$FIX/dev/#g")
eval "$resolver_fn_t"

resolves_to() { # selector expected-part -> rc 0 when resolver prints the expected node
    _r_out=$(_resolve_part_selector "$1" 2>/dev/null); _r_rc=$?
    [ "$_r_rc" -eq 0 ] && [ "$_r_out" = "$FIX/dev/$2" ]
}

if resolves_to "PARTUUID=01234567-89ab-cdef-0123-456789abcdef" sda1; then
    ok "GPT PARTUUID resolves to the single matching partition"
else
    bad "GPT PARTUUID resolves to the single matching partition" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTUUID=01234567-89AB-CDEF-0123-456789ABCDEF" sda1; then
    ok "PartUUID match is case-insensitive"
else
    bad "PartUUID match is case-insensitive" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTUUID=11111111-2222-3333-4444-555555555555" sda2; then
    ok "second GPT partition resolves by its own UUID"
else
    bad "second GPT partition resolves by its own UUID" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTLABEL=copper_root" sda1; then
    ok "GPT PARTLABEL resolves with trailing spaces trimmed"
else
    bad "GPT PARTLABEL resolves with trailing spaces trimmed" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTLABEL=copper_other" sda2; then
    ok "second GPT partition resolves by its own label"
else
    bad "second GPT partition resolves by its own label" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTLABEL=cöpper😀" sda4; then
    ok "GPT PARTLABEL decodes UTF-8 and surrogate pairs"
else
    bad "GPT PARTLABEL decodes UTF-8 and surrogate pairs" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTUUID=bbbbbbbb-cccc-dddd-eeee-ffffffffffff" sdb1; then
    ok "4Kn GPT resolves using header and entry offsets in 4Kn sectors"
else
    bad "4Kn GPT resolves using header and entry offsets in 4Kn sectors" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTLABEL=fourk" sdb1; then
    ok "4Kn GPT label resolves"
else
    bad "4Kn GPT label resolves" "out=$_r_out rc=$_r_rc"
fi

if _part_gpt_uuid sda3 >/dev/null 2>&1; then
    bad "GPT entry with all-zero type GUID is rejected" "accepted unused slot"
else
    ok "GPT entry with all-zero type GUID is rejected"
fi
if _part_gpt_uuid sde1 >/dev/null 2>&1; then
    bad "GPT entry whose start disagrees with sysfs is rejected" "accepted start mismatch"
else
    ok "GPT entry whose start disagrees with sysfs is rejected"
fi
_o=$(_resolve_part_selector "PARTUUID=eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] && [ -z "$_o" ]; then
    ok "start-mismatch partition never resolves"
else
    bad "start-mismatch partition never resolves" "rc=$_rc out=$_o"
fi

_o=$(_resolve_part_selector "PARTUUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] && [ -z "$_o" ]; then
    ok "duplicate PARTUUID across two disks is refused (no guess)"
else
    bad "duplicate PARTUUID across two disks is refused (no guess)" "rc=$_rc out=$_o"
fi
_o=$(_resolve_part_selector "PARTLABEL=dup" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] && [ -z "$_o" ]; then
    ok "duplicate PARTLABEL across two disks is refused (no guess)"
else
    bad "duplicate PARTLABEL across two disks is refused (no guess)" "rc=$_rc out=$_o"
fi

if resolves_to "PARTUUID=a1b2c3d4-01" sdf1; then
    ok "MBR primary partition PARTUUID resolves as <disk-sig>-<n>"
else
    bad "MBR primary partition PARTUUID resolves as <disk-sig>-<n>" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTUUID=0badf00d-05" sdg5; then
    ok "MBR logical partition 5 resolves through the EBR chain"
else
    bad "MBR logical partition 5 resolves through the EBR chain" "out=$_r_out rc=$_r_rc"
fi
if resolves_to "PARTUUID=0BADF00D-06" sdg6; then
    ok "MBR logical partition 6 resolves case-insensitively"
else
    bad "MBR logical partition 6 resolves case-insensitively" "out=$_r_out rc=$_r_rc"
fi
_o=$(_resolve_part_selector "PARTUUID=11223344-01" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] && [ -z "$_o" ]; then
    ok "protective MBR (type EE) entry is rejected"
else
    bad "protective MBR (type EE) entry is rejected" "rc=$_rc out=$_o"
fi
_o=$(_resolve_part_selector "PARTUUID=00000000-01" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] && [ -z "$_o" ]; then
    ok "MBR with zero disk signature is rejected"
else
    bad "MBR with zero disk signature is rejected" "rc=$_rc out=$_o"
fi
_o=$(_resolve_part_selector "PARTLABEL=copper_root" 2>/dev/null); _rc=$?
if [ "$_rc" -ne 0 ] || [ "$_o" != "$FIX/dev/sda1" ]; then
    bad "PARTLABEL ignores disks without GPT" "rc=$_rc out=$_o"
else
    ok "PARTLABEL ignores disks without GPT"
fi

# ---- _upper_mount filesystem allowlist and mount options ----------------
mount_fn=$(sed -n '/^_upper_mount() {/,/^}/p' "$INIT")
[ -n "$mount_fn" ] || { echo "FAIL could not extract _upper_mount()" >&2; exit 1; }
notice() { printf '%s\n' "$*" >> "$NOTICE_LOG"; }
say() { printf '%s\n' "$*" >> "$SAY_LOG"; }
mount_fn_t=$(printf '%s\n' "$mount_fn" | sed "s#/bin/busybox#$STUB#g; s#/mnt/upper#$TMP/upper#g")
eval "$mount_fn_t"

reset_logs() { : > "$MOUNT_LOG"; : > "$NOTICE_LOG"; : > "$SAY_LOG"; }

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
probe_fn_t=$(printf '%s\n' "$probe_fn" \
    | sed "s#/bin/busybox#$STUB#g; s#/sys/class/block#$FIX/sys/class/block#g; s#/dev/#$FIX/dev/#g")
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

# find_upper_once dispatches PARTUUID/PARTLABEL to the resolver and still
# refuses to scan when the explicit selector resolves to nothing.
cand_log="$TMP/cand"
_upper_use_candidate() {
    printf '%s\n' "$1" >> "$cand_log"
    [ -n "$1" ] || return 1
    UPPER_DEV=$1
    return 0
}
: > "$probe_log"; : > "$cand_log"
if find_upper_once "PARTUUID=01234567-89ab-cdef-0123-456789abcdef"; then
    if [ "$(tail -n 1 "$cand_log")" = "$FIX/dev/sda1" ]; then
        ok "find_upper_once dispatches PARTUUID= to the resolver"
    else
        bad "find_upper_once dispatches PARTUUID= to the resolver" "cand=$(tail -n 1 "$cand_log")"
    fi
else
    bad "find_upper_once dispatches PARTUUID= to the resolver" "returned failure"
fi
: > "$probe_log"; : > "$cand_log"
if find_upper_once "PARTLABEL=copper_other"; then
    if [ "$(tail -n 1 "$cand_log")" = "$FIX/dev/sda2" ]; then
        ok "find_upper_once dispatches PARTLABEL= to the resolver"
    else
        bad "find_upper_once dispatches PARTLABEL= to the resolver" "cand=$(tail -n 1 "$cand_log")"
    fi
else
    bad "find_upper_once dispatches PARTLABEL= to the resolver" "returned failure"
fi
: > "$probe_log"; : > "$cand_log"
if find_upper_once "PARTUUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"; then
    bad "ambiguous PARTUUID= fails without scanning" "returned success"
elif [ -s "$probe_log" ]; then
    bad "ambiguous PARTUUID= fails without scanning" "scanned: $(tr '\n' ' ' < "$probe_log")"
else
    ok "ambiguous PARTUUID= fails without scanning"
fi
: > "$probe_log"; : > "$cand_log"
if find_upper_once "PARTUUID=eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"; then
    bad "mismatched PARTUUID= fails without scanning" "returned success"
elif [ -s "$probe_log" ]; then
    bad "mismatched PARTUUID= fails without scanning" "scanned: $(tr '\n' ' ' < "$probe_log")"
else
    ok "mismatched PARTUUID= fails without scanning"
fi

# ---- find_upper records kind, reason and diagnostics ---------------------
find_fn=$(sed -n '/^find_upper() {/,/^}/p' "$INIT")
[ -n "$find_fn" ] || { echo "FAIL could not extract find_upper()" >&2; exit 1; }
find_fn_t=$(printf '%s\n' "$find_fn" | sed "s#/bin/busybox#$STUB#g")
called_log="$TMP/called"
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
    elif [ "$PERSIST_KIND" != invalid ] || [ "$PERSIST_REASON" != invalid ]; then
        bad "find_upper marks invalid copper.persist=$badval" "kind=$PERSIST_KIND reason=$PERSIST_REASON"
    else
        ok "find_upper rejects copper.persist=$badval before probing"
    fi
done

: > "$called_log"; : > "$SAY_LOG"
cmdline="copper.persist=off"
if find_upper; then
    bad "copper.persist=off disables persistence" "returned success"
elif [ -s "$called_log" ]; then
    bad "copper.persist=off disables persistence" "probed devices"
elif [ "$PERSIST_KIND" != off ] || [ "$PERSIST_REASON" != off ]; then
    bad "copper.persist=off records kind/reason off" "kind=$PERSIST_KIND reason=$PERSIST_REASON"
elif ! grep -qF "persistence disabled by copper.persist=off" "$SAY_LOG"; then
    bad "copper.persist=off explains the RAM session" "say log: $(cat "$SAY_LOG")"
else
    ok "copper.persist=off disables persistence"
fi

: > "$called_log"
cmdline="copper.persist=auto"
if find_upper; then
    bad "copper.persist=auto still calls the finder" "returned failure"
elif [ ! -s "$called_log" ]; then
    bad "copper.persist=auto still calls the finder" "finder was never called"
elif [ "$PERSIST_KIND" != auto ] || [ "$PERSIST_REASON" != none ]; then
    bad "auto with no disk records kind=auto reason=none" "kind=$PERSIST_KIND reason=$PERSIST_REASON"
else
    ok "copper.persist=auto still calls the finder"
fi

: > "$called_log"; : > "$NOTICE_LOG"
cmdline="copper.persist=PARTUUID=01234567-89ab-cdef-0123-456789abcdef"
if find_upper; then
    bad "unresolved selector reports failure" "returned success"
elif [ "$PERSIST_KIND" != selector ] || [ "$PERSIST_REASON" != unresolved ]; then
    bad "unresolved selector records kind=selector reason=unresolved" "kind=$PERSIST_KIND reason=$PERSIST_REASON"
elif ! grep -qF "matched no usable persistence device" "$NOTICE_LOG"; then
    bad "unresolved selector prints an explanation" "notice=$(cat "$NOTICE_LOG")"
else
    ok "unresolved selector records kind/reason and explains RAM session"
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
ln_mkdir=$(grep -nF 'mkdir -p /mnt/upper/upper /mnt/upper/work' "$INIT" | head -n 1 | cut -d: -f1)
if [ -n "$ln_sym" ] && [ -n "$ln_mkdir" ] && [ "$ln_sym" -lt "$ln_mkdir" ]; then
    ok "symlink check runs before mkdir on the upper/work paths"
else
    bad "symlink check runs before mkdir on the upper/work paths" "symlink=$ln_sym mkdir=$ln_mkdir"
fi

# ---- live-boot marker: schema, safe write, symlink refusal ---------------
marker_fn=$(sed -n '/^write_live_marker() {/,/^}/p' "$INIT")
[ -n "$marker_fn" ] || { echo "FAIL could not extract write_live_marker()" >&2; exit 1; }
marker_fn_t=$(printf '%s\n' "$marker_fn" \
    | sed "s#/bin/busybox#$STUB#g; s#/mnt/merged#$TMP/merged#g")
RESCUE_LOG="$TMP/rescue"; export RESCUE_LOG
rescue() { printf '%s\n' "$*" >> "$RESCUE_LOG"; exit 77; }
eval "$marker_fn_t"

MERGED="$TMP/merged"
MARKER="$MERGED/var/lib/copper/live-boot"
MEDIA=/dev/sr0
UPPER_DEV=""
PERSIST_KIND=auto
PERSIST_REASON=none

rm -rf "$MERGED"; mkdir -p "$MERGED"; : > "$RESCUE_LOG"
( write_live_marker ); _rc=$?
if [ "$_rc" -eq 0 ] && [ -f "$MARKER" ] && [ ! -L "$MARKER" ]; then
    ok "write_live_marker writes the live-boot marker"
else
    bad "write_live_marker writes the live-boot marker" "rc=$_rc rescue=$(cat "$RESCUE_LOG")"
fi
expected_marker=$(printf '%s\n' \
    'media=/dev/sr0' 'upper=ram' 'persist=auto' 'persist_state=ram' 'persist_reason=none')
if [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$expected_marker" ]; then
    ok "RAM marker carries media/upper/persist/state/reason"
else
    bad "RAM marker carries media/upper/persist/state/reason" "content=$(cat "$MARKER" 2>/dev/null)"
fi
if [ "$(wc -l < "$MARKER" 2>/dev/null)" = 5 ]; then
    ok "live-boot marker has exactly five records"
else
    bad "live-boot marker has exactly five records" "lines=$(wc -l < "$MARKER" 2>/dev/null)"
fi
if [ "$(stat -c %a "$MARKER" 2>/dev/null)" = 644 ]; then
    ok "live-boot marker is world-readable (0644)"
else
    bad "live-boot marker is world-readable (0644)" "mode=$(stat -c %a "$MARKER" 2>/dev/null)"
fi
if [ -z "$(find "$MERGED/var/lib/copper" -maxdepth 1 -name '.live-boot.*' 2>/dev/null)" ]; then
    ok "no temporary marker file is left behind"
else
    bad "no temporary marker file is left behind" "$(find "$MERGED/var/lib/copper" -maxdepth 1 -name '.live-boot.*' 2>/dev/null)"
fi

MEDIA=/dev/sr0; UPPER_DEV=/dev/sdy1; PERSIST_KIND=selector; PERSIST_REASON=mounted
: > "$RESCUE_LOG"
( write_live_marker ); _rc=$?
expected_marker=$(printf '%s\n' \
    'media=/dev/sr0' 'upper=/dev/sdy1' 'persist=selector' 'persist_state=mounted' 'persist_reason=mounted')
if [ "$_rc" -eq 0 ] && [ "$(cat "$MARKER" 2>/dev/null)" = "$expected_marker" ]; then
    ok "mounted marker records the upper device and mounted state"
else
    bad "mounted marker records the upper device and mounted state" "rc=$_rc content=$(cat "$MARKER" 2>/dev/null)"
fi

# A pre-planted symlink at the marker path is replaced, never followed.
printf 'untouched\n' > "$TMP/victim"
rm -f "$MARKER"; ln -s "$TMP/victim" "$MARKER"
: > "$RESCUE_LOG"
UPPER_DEV=""; PERSIST_KIND=auto; PERSIST_REASON=none
( write_live_marker ); _rc=$?
if [ "$_rc" -eq 0 ] && [ ! -L "$MARKER" ] && [ -f "$MARKER" ]; then
    ok "write_live_marker replaces a symlink at the marker path"
else
    bad "write_live_marker replaces a symlink at the marker path" "rc=$_rc rescue=$(cat "$RESCUE_LOG")"
fi
if [ "$(cat "$TMP/victim" 2>/dev/null)" = untouched ]; then
    ok "symlink target outside the overlay is not overwritten"
else
    bad "symlink target outside the overlay is not overwritten" "victim=$(cat "$TMP/victim" 2>/dev/null)"
fi
if [ -f "$MARKER" ] && grep -qF 'persist_reason=none' "$MARKER" && [ "$(stat -c %a "$MARKER")" = 644 ]; then
    ok "replacement marker has fresh 0644 content"
else
    bad "replacement marker has fresh 0644 content" "mode=$(stat -c %a "$MARKER" 2>/dev/null)"
fi

# Symlinked directories under /var are refused outright.
for linkpath in "$MERGED/var" "$MERGED/var/lib/copper"; do
    rm -rf "$MERGED" "$TMP/outside"
    mkdir -p "$MERGED/var/lib" "$TMP/outside"
    if [ "$linkpath" = "$MERGED/var" ]; then
        rm -rf "$MERGED/var"
        ln -s "$TMP/outside" "$MERGED/var"
    else
        ln -s "$TMP/outside" "$MERGED/var/lib/copper"
    fi
    : > "$RESCUE_LOG"
    ( write_live_marker ); _rc=$?
    if [ "$_rc" -eq 77 ] && grep -qF "symlink" "$RESCUE_LOG" \
       && [ ! -e "$TMP/outside/lib/copper/live-boot" ] && [ ! -e "$TMP/outside/live-boot" ]; then
        ok "write_live_marker refuses symlinked ${linkpath#"$MERGED"/}"
    else
        bad "write_live_marker refuses symlinked ${linkpath#"$MERGED"/}" \
            "rc=$_rc rescue=$(cat "$RESCUE_LOG")"
    fi
done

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
