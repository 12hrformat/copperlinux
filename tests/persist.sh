#!/bin/sh
# Persistence: which disks does the wizard take, does it format the right one,
# and does it ever touch a disk it must not?
# Run as root:  sudo tests/persist.sh
# A disk labelled COPPER is the writable layer, so the wizard's disk choice is
# destructive. One blank spare is taken automatically, anything else returns
# to a list where ERASE must be typed, and the boot medium, mounted disks and
# the disk in upper= are never offered.
# The gate runs in a mount namespace with stub mkfs/blkid and a fake /sys/block;
# COPPER_PERSIST_NO_REBOOT keeps the wizard from rebooting the test machine.

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
ROOT=${PERSIST_ROOT:-/tmp/copper-persist-test}
WIZ=$ROOT/wizard
DRIVER="$REPO/tests/firstboot-drive.py"
# PERSIST_SRC exists so a gate test can point this at a sabotaged copy later.
SRC=${PERSIST_SRC:-$REPO/iso/firstboot/copper-firstboot.c}
# Set for the one case that proves where the answers are carried: a directory
# stands in for the freshly formatted disk, so no mount or loop device is needed.
CARRY_ROOT=

if [ "$(id -u)" -ne 0 ]; then
    echo "tests/persist.sh must run as root: sudo tests/persist.sh" >&2
    exit 1
fi

fail=0
ok()  { printf 'ok   : %s\n' "$1"; }
bad() { fail=1; printf 'FAIL : %s\n' "$1"; }

echo "persistence: which disks does the wizard offer, and what does it run?"
echo

command -v unshare >/dev/null 2>&1 || { echo "FAIL : unshare not available" >&2; exit 1; }

rm -rf "$ROOT"
mkdir -p "$ROOT/etc" "$ROOT/home" "$ROOT/mnt" "$ROOT/bin" "$ROOT/calls" \
         "$ROOT/var/lib/copper" \
         "$ROOT/sys/block/sdy" "$ROOT/sys/block/sdz" "$ROOT/sys/block/sr0" \
         "$ROOT/sys/block/mmcblk0boot0" "$ROOT/sys/block/mmcblk0rpmb"

# Build the wizard from the real source, so the test tracks shipped code.
if ! gcc -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter \
         -I "$(dirname "$SRC")" "$SRC" -o "$WIZ"; then
    echo "FAIL : copper-firstboot.c did not build" >&2
    exit 1
fi

cp -a /etc/. "$ROOT/etc/" 2>/dev/null
printf 'root:x:0:0:root:/root:/bin/sh\n'   > "$ROOT/etc/passwd"
printf 'root:x:0:\n'                         > "$ROOT/etc/group"
printf 'root:!:19000:0:99999:7:::\n'         > "$ROOT/etc/shadow"
# Baseline account state: the wizard refuses to reuse an existing account, so
# every run starts from a clean database like a fresh live boot.
cp "$ROOT/etc/passwd" "$ROOT/passwd.base"
cp "$ROOT/etc/group"  "$ROOT/group.base"
cp "$ROOT/etc/shadow" "$ROOT/shadow.base"

# media=/dev/sdz1 means sdz is the boot medium and is never a candidate;
# upper=ram with persist=auto/reason=none is the live session that may offer
# a disk. The marker schema has five fixed keys.
printf 'media=/dev/sdz1\nupper=ram\npersist=auto\npersist_state=ram\npersist_reason=none\n' \
    > "$ROOT/var/lib/copper/live-boot"

# Whole disks and the disc. Sizes are 512-byte sectors, the unit sysfs uses.
echo 41943040 > "$ROOT/sys/block/sdy/size"   # 20 GiB, spare: the one to offer
echo 83886080 > "$ROOT/sys/block/sdz/size"   # 40 GiB, but it is the medium
echo 1048576  > "$ROOT/sys/block/sr0/size"   # the disc; never a disk to offer
# eMMC hardware partitions: whole block devices in sysfs, never wipeable disks.
echo 4194304  > "$ROOT/sys/block/mmcblk0boot0/size"
echo 4194304  > "$ROOT/sys/block/mmcblk0rpmb/size"

# Stub mkfs records its command line; no device is ever formatted.
cat > "$ROOT/bin/mkfs.ext4" <<EOF
#!/bin/sh
echo "\$@" >> "$ROOT/calls/mkfs"
exit 0
EOF
chmod +x "$ROOT/bin/mkfs.ext4"

# Stub dd: the blank probe reads one sector first. It records each call and
# fails when the dd-fail flag exists.
cat > "$ROOT/bin/dd" <<EOF
#!/bin/sh
echo "\$@" >> "$ROOT/calls/dd"
if [ -f "$ROOT/dd-fail" ]; then
    exit 1
fi
exit 0
EOF
chmod +x "$ROOT/bin/dd"

# Stub blkid distinguishes "has a filesystem" from "is Copper's". With no flag
# set it exits 0 and prints nothing, which is the one conclusive blank answer.
# blkid-exit2 / blkid-exit1 force those statuses; fail-probe fails per device;
# blkid-noise prints non-empty output without TYPE=/UUID=.
cat > "$ROOT/bin/blkid" <<EOF
#!/bin/sh
echo "\$0 \$1" >> "$ROOT/calls/blkid"
if [ -f "$ROOT/blkid-exit2" ]; then
    exit 2
fi
if [ -f "$ROOT/blkid-exit1" ]; then
    exit 1
fi
if [ -f "$ROOT/fail-probe" ] && grep -qx "\$1" "$ROOT/fail-probe"; then
    exit 1
fi
if [ -f "$ROOT/blkid-noise" ]; then
    echo "PTTYPE=gpt"
    exit 0
fi
if [ -f "$ROOT/is-copper" ] && grep -qx "\$1" "$ROOT/is-copper"; then
    echo "\$1: LABEL=\"COPPER\" UUID=1234-5678 TYPE=ext4"
elif [ -f "$ROOT/has-fs" ] && grep -qx "\$1" "$ROOT/has-fs"; then
    echo "\$1: UUID=1234-5678 TYPE=ext4"
fi
exit 0
EOF
chmod +x "$ROOT/bin/blkid"

# The image's shell is /bin/busybox. A host without it gets a shim so the
# answers-carry step really runs: the shim execs the applet by name, and PATH
# already points at $ROOT/bin then /usr/bin:/bin. Without this the copy failed
# on an absent applet and the test would have proved nothing about the layout.
cat > "$ROOT/bin/busybox" <<'EOF'
#!/bin/sh
exec "$@"
EOF
chmod +x "$ROOT/bin/busybox"

# Run the driver from $ROOT under /tmp: the private /home bind would hide a
# driver living in the repo on CI runners.
cp "$DRIVER" "$ROOT/driver.py"

# run_wizard [prompt|answer ...]
#   Drives the wizard in the namespace and leaves its transcript in $out and its
#   exit status in $rc. The extra steps are passed through to the driver.
run_wizard() {
    : > "$ROOT/calls/mkfs"
    : > "$ROOT/calls/dd"
    : > "$ROOT/calls/blkid"
    cp "$ROOT/passwd.base" "$ROOT/etc/passwd"
    cp "$ROOT/group.base"  "$ROOT/etc/group"
    cp "$ROOT/shadow.base" "$ROOT/etc/shadow"
    rm -rf "$ROOT/home"/* "$ROOT/etc/copper-firstboot.done"
    firstboot_timeout=${COPPER_FIRSTBOOT_TIMEOUT:-15}
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$ROOT/var'  /var  || exit 1
        mount --bind '$ROOT/sys'  /sys  || exit 1
        mount --bind '$ROOT/etc'  /etc  || exit 1
        mount --bind '$ROOT/home' /home || exit 1
        mount --bind '$ROOT/mnt'  /mnt  || exit 1
        if [ -f '$ROOT/want-busybox-blkid' ]; then
            mount -t tmpfs tmpfs /usr/sbin || exit 1
            ln -s busybox /usr/sbin/blkid || exit 1
            echo '#!/bin/sh' > /usr/sbin/busybox || exit 1
            echo 'exit 0' >> /usr/sbin/busybox || exit 1
            chmod 0755 /usr/sbin/busybox || exit 1
        else
            for blk in /usr/sbin/blkid /sbin/blkid /bin/blkid /usr/bin/blkid; do
                if [ -e \"\$blk\" ]; then
                    mount --bind '$ROOT/bin/blkid' \"\$blk\" || exit 1
                fi
            done
            if [ ! -e /usr/sbin/blkid ] && [ ! -e /sbin/blkid ] && \
               [ ! -e /bin/blkid ] && [ ! -e /usr/bin/blkid ]; then
                mount -t tmpfs tmpfs /usr/sbin || exit 1
                cp '$ROOT/bin/blkid' /usr/sbin/blkid || exit 1
                chmod 0755 /usr/sbin/blkid || exit 1
            fi
        fi
        cd /tmp
        export PATH='$ROOT/bin:/usr/bin:/bin'
        export COPPER_PERSIST_SECONDS=1
        export COPPER_PERSIST_NO_REBOOT=1
        export COPPER_PERSIST_CARRY_ROOT='$CARRY_ROOT'
        export COPPER_BUSYBOX='$ROOT/bin/busybox'
        export COPPER_FIRSTBOOT_TIMEOUT='$firstboot_timeout'
        exec python3 '$ROOT/driver.py' '$WIZ' \"\$@\"
    " sh "$@" 2>&1)
    rc=$?
}

show() { printf '%s\n' "$out" | tail -25 | sed 's/^/      /'; }

# write_marker <media> <upper> <persist> <persist_state> <persist_reason>
write_marker() {
    printf 'media=%s\nupper=%s\npersist=%s\npersist_state=%s\npersist_reason=%s\n' \
        "$1" "$2" "$3" "$4" "$5" > "$ROOT/var/lib/copper/live-boot"
}

# 1. one blank disk is taken without a question; only main()'s closing hold
# is answered.
run_wizard "Press Enter to continue|"
if [ "$rc" -eq 0 ]; then
    ok "wizard finished the automatic run"
else
    bad "wizard exited $rc on the automatic run"
    show
fi

if printf '%s' "$out" | grep -q 'empty disk is attached'; then
    ok "one empty spare disk was taken without being asked about"
else
    bad "the wizard did not take the single empty disk automatically"
    show
fi
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    bad "the disk list was still shown when there was only one candidate"
    show
else
    ok "no disk list when the choice was not a choice"
fi
if printf '%s' "$out" | grep -q 'press Enter to skip'; then
    ok "the countdown said which disk it was about and offered the way out"
else
    bad "the automatic format gave no countdown and no way to stop it"
    show
fi
if printf '%s' "$out" | grep -q 'Reboot to turn persistence on'; then
    ok "the run did not reboot the machine (COPPER_PERSIST_NO_REBOOT honored)"
else
    bad "the automatic path ignored COPPER_PERSIST_NO_REBOOT"
    show
fi

if printf '%s' "$out" | grep -q 'sdz'; then
    bad "sdz was offered -- it carries the medium this machine booted from"
    show
else
    ok "the boot medium sdz was never offered"
fi
if printf '%s' "$out" | grep -q 'sr0'; then
    bad "sr0 was offered -- that is the disc, not a disk to erase"
    show
else
    ok "the disc sr0 was never offered"
fi
if printf '%s' "$out" | grep -q 'mmcblk0boot0\|mmcblk0rpmb'; then
    bad "an eMMC hardware partition was offered as a disk to erase"
    show
else
    ok "eMMC hardware partitions were never offered"
fi

if grep -q -- '-q -F -L COPPER /dev/sdy' "$ROOT/calls/mkfs"; then
    ok "mkfs.ext4 ran as: $(cat "$ROOT/calls/mkfs")"
else
    bad "mkfs.ext4 was not called with the COPPER label on /dev/sdy"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
if grep -q 'if=/dev/sdy' "$ROOT/calls/dd" && \
   grep -Eq '^(/sbin|/usr/sbin|/bin|/usr/bin)/blkid /dev/sdy$' "$ROOT/calls/blkid"; then
    ok "the blank-disk shortcut probed with dd and standalone blkid first"
else
    bad "the blank-disk path did not run the dd and blkid probes"
fi

# ------------------------------------------------- 2. the countdown can stop
run_wizard "press Enter to skip|" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'Skipped'; then
    ok "pressing Enter at the countdown stopped it"
else
    bad "the countdown could not be stopped"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "the disk was formatted even though the countdown was stopped: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when the countdown was stopped"
fi

# 3. a disk with files is not a counting decision: the list comes back.
echo /dev/sdy > "$ROOT/has-fs"
run_wizard "Disk to keep files on|" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    ok "a single disk with a filesystem on it was listed instead of taken"
else
    bad "a disk with files on it was taken automatically"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "a disk with a filesystem on it was formatted: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when that disk was left alone"
fi
rm -f "$ROOT/has-fs"

# 3b. a partition table is not a blank disk: even with no filesystem on the
# whole disk, the partition layout is data and must go through ERASE. The
# wizard decides this from sysfs, not blkid, whose table support differs.
mkdir -p "$ROOT/sys/block/sdy/sdy1"
: > "$ROOT/sys/block/sdy/sdy1/partition"
run_wizard "Disk to keep files on|" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    ok "a partitioned disk was listed instead of taken"
else
    bad "a partitioned disk was taken silently"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "a partitioned disk was formatted without ERASE: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when the disk had a partition table"
fi
rm -rf "$ROOT/sys/block/sdy/sdy1"

# --------------------------------------- 4. two disks: the choice is a choice
mkdir -p "$ROOT/sys/block/sdw"
echo 20971520 > "$ROOT/sys/block/sdw/size"   # 10 GiB

run_wizard "Disk to keep files on|sdy" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'sdw'; then
    ok "both spare disks were listed when there was more than one"
else
    bad "the second spare disk was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/sdy' "$ROOT/calls/mkfs"; then
    ok "the picked disk was the one formatted: $(cat "$ROOT/calls/mkfs")"
else
    bad "the picked disk was not the one formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi

# ------------------------------- 5. a disk that was never listed, typed by hand
run_wizard "Disk to keep files on|sdz" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'not one of the disks'; then
    ok "typing the boot medium by hand was refused"
else
    bad "the wizard did not say it refused sdz"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "sdz was formatted even though it was never offered: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when an unoffered disk was typed"
fi

# ------------------------------------------------------------- 6. no pick
run_wizard "Disk to keep files on|" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'Nothing selected'; then
    ok "pressing Enter alone skipped persistence"
else
    bad "the skip path did not say it was skipping"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "a disk was formatted on the skip path: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when no disk was picked"
fi
rm -rf "$ROOT/sys/block/sdw"

# 7. upper= names the disk holding this machine's files: never a candidate.
# With a real disk there persistence is already on, so the page must say so,
# print no "nothing is saved", and name upper= as a device path.
write_marker /dev/sdz1 /dev/sdy auto mounted mounted
run_wizard "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'Already on'; then
    ok "a boot with persistence already on says so"
else
    bad "the wizard did not report that persistence was already on"
    show
fi
if printf '%s' "$out" | grep -q 'nothing is saved'; then
    bad "the wizard claimed nothing is saved while upper= was /dev/sdy"
    show
else
    ok "no 'nothing is saved' text when persistence was already on"
fi
# upper= is a device path, so print it back as one, not a bare name.
if printf '%s' "$out" | grep -q 'kept on /dev/sdy'; then
    ok "the disk already in use was named as a device path"
else
    bad "the page did not name /dev/sdy as the disk already in use"
    show
fi
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    bad "a disk list was shown when persistence needed nothing"
    show
else
    ok "no disk list when there was nothing left to set up"
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "the writable layer disk was formatted: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when the only disk was already in use"
fi
write_marker /dev/sdz1 ram auto ram none

# 8. without /init's marker the persistence page must not appear at all.
mv "$ROOT/var/lib/copper/live-boot" "$ROOT/var/lib/copper/live-boot.off"
run_wizard
if printf '%s' "$out" | grep -q 'Keeping your files'; then
    bad "the persistence page ran without /init's live marker"
    show
else
    ok "no persistence page without the live marker"
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "a disk was formatted without the live marker"
else
    ok "the wizard left the disks alone when it was not a Copper boot"
fi
mv "$ROOT/var/lib/copper/live-boot.off" "$ROOT/var/lib/copper/live-boot"

# 9. a COPPER-labelled disk is already a persistence disk: reuse it silently,
# with no list, countdown or mkfs, even though upper=ram says persistence is
# not on yet. That is the re-run-a-VM case.
echo /dev/sdy > "$ROOT/is-copper"
run_wizard "Press Enter to continue|"
rm -f "$ROOT/is-copper"
if printf '%s' "$out" | grep -q 'Already on'; then
    ok "a disk already carrying the COPPER label was claimed without a question"
else
    bad "the already-COPPER disk was not recognised and reclaimed"
    show
fi
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    bad "the ERASE list was shown for a disk that is already Copper's"
    show
else
    ok "no disk list for an already-COPPER disk"
fi
if printf '%s' "$out" | grep -q 'press Enter to skip\|Type ERASE'; then
    bad "an already-COPPER disk still offered a format or an ERASE"
    show
else
    ok "neither a countdown nor an ERASE was offered for a disk Copper owns"
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "an already-COPPER disk was formatted (losing its previous session): $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted -- the disk's existing contents are kept"
fi
if printf '%s' "$out" | grep -q 'Reboot to turn persistence on'; then
    ok "the reclaimed disk still takes the boot into persistence"
else
    bad "the already-COPPER path did not reach the reboot"
    show
fi

# 10. a foreign filesystem is still not taken silently: the label, not the
# presence of a filesystem, decides whether ERASE is required.
echo /dev/sdy > "$ROOT/has-fs"
run_wizard "Disk to keep files on|" \
           "Press Enter to continue|"
rm -f "$ROOT/has-fs"
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    ok "a foreign filesystem was still listed, not claimed"
else
    bad "a foreign filesystem was taken without asking"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "a foreign filesystem was formatted without ERASE: $(cat "$ROOT/calls/mkfs")"
else
    ok "nothing was formatted when the disk held foreign data"
fi

# 11. IDE disks enumerate as /dev/hdX; the candidate predicate and /init's
# find_upper used to stop at sd/vd/nvme/mmcblk and miss them.
mkdir -p "$ROOT/sys/block/hda"
echo 20971520 > "$ROOT/sys/block/hda/size"   # 10 GiB, IDE spare
run_wizard "Disk to keep files on|hda" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'hda'; then
    ok "an IDE spare was offered as the persistence disk"
else
    bad "an IDE spare was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/hda' "$ROOT/calls/mkfs"; then
    ok "the IDE disk was the one formatted: $(cat "$ROOT/calls/mkfs")"
else
    bad "the IDE disk was not the one formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
rm -rf "$ROOT/sys/block/hda"

# 12. the other whole-disk classes a VM or host can present are candidates
# too: Xen (xvd), NVDIMM (pmem) and s390 DASD (dasd). zram is compressed RAM,
# not storage, and must never appear in the list.
mkdir -p "$ROOT/sys/block/xvda" "$ROOT/sys/block/pmem0" \
         "$ROOT/sys/block/dasda" "$ROOT/sys/block/zram0"
echo 20971520 > "$ROOT/sys/block/xvda/size"    # 10 GiB, Xen spare
echo 10485760 > "$ROOT/sys/block/pmem0/size"   #  5 GiB, NVDIMM
echo 10485760 > "$ROOT/sys/block/dasda/size"   #  5 GiB, DASD
echo  1048576 > "$ROOT/sys/block/zram0/size"   # compressed RAM, never a disk

run_wizard "Disk to keep files on|xvda" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'xvda'; then
    ok "a Xen disk was offered as the persistence disk"
else
    bad "a Xen disk was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/xvda' "$ROOT/calls/mkfs"; then
    ok "the Xen disk was the one formatted: $(cat "$ROOT/calls/mkfs")"
else
    bad "the Xen disk was not the one formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
if printf '%s' "$out" | grep -q 'zram0'; then
    bad "zram0 was offered -- that is compressed RAM, not a disk"
else
    ok "zram0 was never offered"
fi

run_wizard "Disk to keep files on|pmem0" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'pmem0'; then
    ok "an NVDIMM disk was offered as the persistence disk"
else
    bad "an NVDIMM disk was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/pmem0' "$ROOT/calls/mkfs"; then
    ok "the NVDIMM disk was the one formatted"
else
    bad "the NVDIMM disk was not the one formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi

run_wizard "Disk to keep files on|dasda" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'dasda'; then
    ok "a s390 DASD was offered as the persistence disk"
else
    bad "a s390 DASD was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/dasda' "$ROOT/calls/mkfs"; then
    ok "the s390 DASD was the one formatted"
else
    bad "the s390 DASD was not the one formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
rm -rf "$ROOT/sys/block/xvda" "$ROOT/sys/block/pmem0" \
       "$ROOT/sys/block/dasda" "$ROOT/sys/block/zram0"

# 12b. A second partition on the boot USB can hold persistence. The ISO
# partition itself remains excluded and choosing the sibling still requires
# typing ERASE because it is an existing partition.
mkdir -p "$ROOT/sys/block/sdz/sdz1" "$ROOT/sys/block/sdz/sdz2" \
         "$ROOT/sys/class/block/sdz1" "$ROOT/sys/class/block/sdz2"
echo 1 > "$ROOT/sys/block/sdz/sdz1/partition"
echo 2 > "$ROOT/sys/block/sdz/sdz2/partition"
echo 1 > "$ROOT/sys/class/block/sdz1/partition"
echo 2 > "$ROOT/sys/class/block/sdz2/partition"
echo 1048576 > "$ROOT/sys/class/block/sdz1/size"
echo 20971520 > "$ROOT/sys/class/block/sdz2/size"
run_wizard "Disk to keep files on|sdz2" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'sdz2'; then
    ok "the unused sibling partition on the boot USB was offered"
else
    bad "the unused sibling partition on the boot USB was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/sdz2' "$ROOT/calls/mkfs"; then
    ok "USB persistence formatted only the selected sibling partition"
else
    bad "USB persistence did not format the selected sibling partition"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
if grep -q -- '-q -F -L COPPER /dev/sdz1' "$ROOT/calls/mkfs" || \
   grep -q -- '-q -F -L COPPER /dev/sdz ' "$ROOT/calls/mkfs"; then
    bad "USB persistence touched the boot partition or whole boot device"
else
    ok "USB persistence left the boot partition and whole device untouched"
fi
rm -rf "$ROOT/sys/block/sdz/sdz1" "$ROOT/sys/block/sdz/sdz2" \
       "$ROOT/sys/class/block/sdz1" "$ROOT/sys/class/block/sdz2"

# 13. the answers must be carried into the disk's upper/ directory, which is the
# overlay upperdir /init points at on the next boot. The disk root is never read
# by any boot, so a copy there looks like success and is thrown away -- that was
# the bug this case exists for. The directory stands in for the mounted disk.
rm -rf "$ROOT"/carry.*
CARRY_ROOT="$ROOT/carry.$$"
mkdir -p "$CARRY_ROOT"
CR=$CARRY_ROOT
run_wizard "Press Enter to continue|"
CARRY_ROOT=
if [ -s "$CR/upper/etc/copper-firstboot.done" ]; then
    ok "the answers were carried into upper/etc, where the next boot looks"
else
    bad "the answers did not reach upper/etc (the next boot would ask again)"
    show
fi
if head -n 1 "$CR/upper/etc/copper-firstboot.done" 2>/dev/null \
        | grep -qx 'bo'; then
    ok "the carried marker names the account the wizard just made"
else
    bad "the carried marker does not name the account the wizard made"
fi
if grep -q '^bo:' "$CR/upper/etc/passwd" 2>/dev/null; then
    ok "the account files were carried with the marker"
else
    bad "the account files are missing from upper/etc"
fi
if [ -d "$CR/upper/home" ]; then
    ok "home was carried into the same upper layer"
else
    bad "home is missing from the carried upper layer"
fi
if [ -e "$CR/etc" ] || [ -e "$CR/home" ]; then
    bad "the answers were written to the disk root, where no boot reads them"
else
    ok "nothing was written to the disk root"
fi
rm -rf "$CR"
if printf '%s' "$out" | grep -q 'next boot does not ask again'; then
    ok "the success line only prints after the marker was read back"
else
    bad "the wizard did not confirm the answers were read back"
    show
fi

# 13b. eMMC: a whole card (mmcblk<digits>) is a legitimate disk to offer, but
# the hardware boot/RPMB partitions (mmcblk0boot0, mmcblk0rpmb) must never be
# listed or chosen. They are present in the baseline fake sysfs above.
mkdir -p "$ROOT/sys/block/mmcblk0"
echo 41943040 > "$ROOT/sys/block/mmcblk0/size"
run_wizard "Disk to keep files on|mmcblk0" \
           "Type ERASE (capital letters) to go ahead|ERASE" \
           "Press Enter to continue|"
if printf '%s' "$out" | grep -q 'mmcblk0boot0\|mmcblk0rpmb'; then
    bad "an eMMC hardware partition was offered as a disk to erase"
    show
else
    ok "eMMC hardware partitions were excluded from the disk list"
fi
if printf '%s' "$out" | grep -q 'mmcblk0 '; then
    ok "the whole eMMC card mmcblk0 was offered"
else
    bad "the whole eMMC card mmcblk0 was not offered"
    show
fi
if grep -q -- '-q -F -L COPPER /dev/mmcblk0' "$ROOT/calls/mkfs"; then
    ok "the chosen whole eMMC card was formatted"
else
    bad "the chosen whole eMMC card was not formatted"
    printf '      calls recorded: %s\n' "$(cat "$ROOT/calls/mkfs" 2>/dev/null || echo none)"
fi
if grep -q -- 'mmcblk0boot0\|mmcblk0rpmb' "$ROOT/calls/mkfs"; then
    bad "an eMMC hardware partition was offered as a disk to erase"
else
    ok "no eMMC hardware partition was formatted"
fi
rm -rf "$ROOT/sys/block/mmcblk0"

# 13c. a failed filesystem probe must never look like an empty disk. Status 2
# means "no filesystem"; any other nonzero status is inconclusive and must
# require the explicit ERASE path.
echo /dev/sdy > "$ROOT/fail-probe"
run_wizard "Disk to keep files on|" \
           "Press Enter to continue|"
rm -f "$ROOT/fail-probe"
if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
    ok "a failed filesystem probe was treated as present data"
else
    bad "a failed filesystem probe was read as an empty disk"
    show
fi
if [ -s "$ROOT/calls/mkfs" ]; then
    bad "the disk was formatted after its filesystem probe failed"
    show
else
    ok "nothing was formatted when the filesystem probe failed"
fi

# 13d. Conclusive blank only: dd must succeed and a standalone blkid must
# exit 0 with no output. Every other probe outcome is data and must force the
# ERASE list instead of the automatic format.
expect_list_no_format() {
    label=$1
    run_wizard "Disk to keep files on|" \
               "Press Enter to continue|"
    if printf '%s' "$out" | grep -q 'Disk to keep files on'; then
        ok "$label forces the ERASE list"
    else
        bad "$label was read as a blank disk"
        show
    fi
    if [ -s "$ROOT/calls/mkfs" ]; then
        bad "$label still formatted a disk: $(cat "$ROOT/calls/mkfs")"
    else
        ok "$label formatted nothing"
    fi
}

touch "$ROOT/dd-fail"
expect_list_no_format "dd probe failure"
rm -f "$ROOT/dd-fail"
if grep -q 'if=/dev/sdy' "$ROOT/calls/dd"; then
    ok "the dd probe actually ran before its failure was reported"
else
    bad "dd probe failure was not caused by the probe"
fi

touch "$ROOT/blkid-exit2"
expect_list_no_format "standalone blkid status 2"
rm -f "$ROOT/blkid-exit2"

touch "$ROOT/blkid-exit1"
expect_list_no_format "standalone blkid status 1"
rm -f "$ROOT/blkid-exit1"

touch "$ROOT/blkid-noise"
expect_list_no_format "non-empty non-TYPE blkid output"
rm -f "$ROOT/blkid-noise"

touch "$ROOT/want-busybox-blkid"
expect_list_no_format "BusyBox blkid fallback"
rm -f "$ROOT/want-busybox-blkid"
stray=$(grep -Ev "^$ROOT/bin/blkid " "$ROOT/calls/blkid" 2>/dev/null)
if [ -z "$stray" ]; then
    ok "the BusyBox-symlinked blkid was never invoked as a standalone probe"
else
    bad "a standalone blkid was still invoked in the BusyBox fallback case: $stray"
fi

# 13e. The live marker is a strict five-key schema. Anything malformed,
# untrusted or inconsistent stops the page with an explanation and no scan.
expect_marker_refused() {
    label=$1
    run_wizard "Press Enter to continue|"
    if printf '%s' "$out" | grep -q 'live boot record is malformed'; then
        ok "$label marker is refused"
    else
        bad "$label marker was not refused"
        show
    fi
    if printf '%s' "$out" | grep -q 'empty disk is attached\|Disk to keep files on' ||
       [ -s "$ROOT/calls/mkfs" ]; then
        bad "$label marker still reached scan or format"
        show
    else
        ok "$label marker skipped scan and format"
    fi
    if printf '%s' "$out" | grep -q 'Nothing to set up\|disk below and it is wiped'; then
        bad "$label marker still printed a storage decision"
        show
    fi
}

printf 'media=/dev/sdz1\nupper=ram\npersist=auto\npersist_reason=none\n' \
    > "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "missing-key"

printf 'media=/dev/sdz1\nupper=ram\npersist=auto\npersist_state=ram\npersist_reason=none\nextra=1\n' \
    > "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "unknown-key"

printf 'media=/dev/sdz1\nupper=ram\npersist=auto\npersist_state=ram\npersist_state=ram\n' \
    > "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "duplicate-key"

write_marker /dev/sdz1 ram auto ram none
chmod 0666 "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "world-writable"
chmod 0644 "$ROOT/var/lib/copper/live-boot"

chown 1000:0 "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "wrong-owner"
chown 0:0 "$ROOT/var/lib/copper/live-boot"

mv "$ROOT/var/lib/copper/live-boot" "$ROOT/var/lib/copper/valid-marker"
ln -s "$ROOT/var/lib/copper/valid-marker" "$ROOT/var/lib/copper/live-boot"
expect_marker_refused "symlink"
rm -f "$ROOT/var/lib/copper/live-boot"
mv "$ROOT/var/lib/copper/valid-marker" "$ROOT/var/lib/copper/live-boot"

for badline in \
    "upper=ram,persist=auto,persist_state=mounted,persist_reason=mounted" \
    "upper=/dev/sdy,persist=auto,persist_state=mounted,persist_reason=none" \
    "upper=/dev/sdy,persist=auto,persist_state=ram,persist_reason=none" \
    "upper=ram,persist=auto,persist_state=ram,persist_reason=mounted" \
    "upper=ram,persist=selector,persist_state=ram,persist_reason=none" \
    "upper=ram,persist=auto,persist_state=ram,persist_reason=off" \
    "upper=ram,persist=off,persist_state=ram,persist_reason=none" \
    "upper=ram,persist=auto,persist_state=weird,persist_reason=none" \
    "upper=/dev/sdy,persist=selector,persist_state=mounted,persist_reason=rejected"
do
    printf 'media=/dev/sdz1\n' > "$ROOT/var/lib/copper/live-boot"
    printf '%s\n' "$badline" | tr ',' '\n' >> "$ROOT/var/lib/copper/live-boot"
    expect_marker_refused "inconsistent($badline)"
done

# 13f. Valid markers where the boot command already decided RAM: off, an
# invalid selector, and a requested disk that failed must show why and skip
# scanning, formatting and carrying.
expect_trapped() {
    label=$1; pattern=$2
    run_wizard "Press Enter to continue|"
    if printf '%s' "$out" | grep -qF "$pattern"; then
        ok "$label marker prints $pattern"
    else
        bad "$label marker did not explain the boot decision"
        show
    fi
    if printf '%s' "$out" | grep -q 'empty disk is attached\|Disk to keep files on\|Already on' ||
       [ -s "$ROOT/calls/mkfs" ]; then
        bad "$label marker still scanned, claimed or formatted"
        show
    else
        ok "$label marker skipped scan, claim and format"
    fi
}

write_marker /dev/sdz1 ram off ram off
expect_trapped "persist=off" "copper.persist=off"

write_marker /dev/sdz1 ram invalid ram invalid
expect_trapped "invalid selector" "not valid"

write_marker /dev/sdz1 ram auto ram mount-failed
expect_trapped "auto mount-failed" "mount-failed"

write_marker /dev/sdz1 ram auto ram rejected
expect_trapped "auto rejected" "rejected"

write_marker /dev/sdz1 ram selector ram unresolved
expect_trapped "selector unresolved" "unresolved"

write_marker /dev/sdz1 ram selector ram mount-failed
expect_trapped "selector mount-failed" "mount-failed"

write_marker /dev/sdz1 ram auto ram none

# 13g. Whole-disk class predicate, called directly.
cat > "$ROOT/diskname.c" <<EOF
#define main copper_firstboot_unused_main
#include "$SRC"
#undef main
static int nfail;
int main(void) {
    const char *yes[] = {"sda","hdz","vda","xvda","nvme0n1","mmcblk0",
                         "pmem0","ubd0","dasda",NULL};
    const char *no[] = {"sr0","loop0","ram0","zram0","dm-0","md0","nbd0",
                        "rbd0","mmcblk0boot0","mmcblk0rpmb","","s","nvme",
                        "mmcblk",NULL};
    for (int i = 0; yes[i]; i++)
        if (!is_disk_name(yes[i])) { printf("FAIL yes %s\\n", yes[i]); nfail++; }
    for (int i = 0; no[i]; i++)
        if (is_disk_name(no[i])) { printf("FAIL no %s\\n", no[i]); nfail++; }
    return nfail ? 1 : 0;
}
EOF
if gcc -std=c11 -w "$ROOT/diskname.c" -o "$ROOT/diskname" 2>"$ROOT/diskname.cc" &&
   "$ROOT/diskname"; then
    ok "is_disk_name accepts storage classes and rejects optical/ram/virtual/hardware partitions"
else
    bad "is_disk_name class predicate is wrong"
    sed 's/^/      /' "$ROOT/diskname.cc" 2>/dev/null
fi

# 14. The boot device itself is never a writable upper, but a deliberately
# pre-labelled COPPER partition beside the ISO on the same USB stick is safe.
# Exercise /init's real candidate predicate against a fake sysfs device tree.
INIT_TREE="$ROOT/init-tree"
BLOCK_TREE="$INIT_TREE/sys/class/block"
SCSI_SYS="$INIT_TREE/sys/devices/pci/usb/block/sda"
mkdir -p "$BLOCK_TREE" "$SCSI_SYS/sda1" "$SCSI_SYS/sda2" \
         "$INIT_TREE/sys/devices/pci/usb/block/sdb"
echo 1 > "$SCSI_SYS/sda1/partition"
echo 2 > "$SCSI_SYS/sda2/partition"
ln -s "$SCSI_SYS" "$BLOCK_TREE/sda"
ln -s "$SCSI_SYS/sda1" "$BLOCK_TREE/sda1"
ln -s "$SCSI_SYS/sda2" "$BLOCK_TREE/sda2"
ln -s "$INIT_TREE/sys/devices/pci/usb/block/sdb" "$BLOCK_TREE/sdb"
mkdir -p "$INIT_TREE/dev"
mknod "$INIT_TREE/dev/sda" b 8 0
mknod "$INIT_TREE/dev/sda1" b 8 1
mknod "$INIT_TREE/dev/sda2" b 8 2
mknod "$INIT_TREE/dev/sdb" b 8 16
sed -n '/^_upper_use_candidate() {/,/^}/p' "$REPO/iso/live/init" \
    | sed "s#/sys/class/block#$BLOCK_TREE#g" > "$INIT_TREE/candidate.sh"
if [ ! -s "$INIT_TREE/candidate.sh" ]; then
    bad "could not load /init's live-media protection predicate"
else
    . "$INIT_TREE/candidate.sh"
    MEDIA="$INIT_TREE/dev/sda"
    UPPER_DEV=
    if _upper_use_candidate "$INIT_TREE/dev/sda"; then
        bad "the whole USB boot device was accepted as its own persistence upper"
    else
        ok "the whole USB boot device remains excluded from persistence"
    fi
    UPPER_DEV=
    if _upper_use_candidate "$INIT_TREE/dev/sda2"; then
        ok "a sibling partition on the USB boot stick can be a persistence upper"
    else
        bad "a COPPER partition beside the USB live image was rejected"
    fi
    MEDIA="$INIT_TREE/dev/sda1"
    UPPER_DEV=
    if _upper_use_candidate "$INIT_TREE/dev/sda1"; then
        bad "the exact USB boot partition was accepted as persistence"
    else
        ok "the exact USB boot partition remains excluded"
    fi
fi

echo
if [ $fail -gt 0 ]; then
    echo "$fail check(s) failed"
    exit 1
fi
echo "persistence: all good"
