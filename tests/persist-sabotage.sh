#!/usr/bin/env bash
# Sabotage suite for tests/persist.sh — prove the persistence gate can FAIL.
# Each case plants one wrong decision against the real gate, because a test
# written with the code it guards certifies nothing.
# Root only (the gate uses a mount namespace). Run: sudo tests/persist-sabotage.sh
#
#
# NOTE: unlike systemd-gate-sabotage.sh, only the source file is copied and
# pointed at by PERSIST_SRC. The gate already supports that redirection, so
# the defect is in the file under test and nowhere else.

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)

if [ "$(id -u)" -ne 0 ]; then
    echo "tests/persist-sabotage.sh must run as root: sudo tests/persist-sabotage.sh" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "FAIL no python3 (used for exact-string sabotage edits)" >&2
    exit 1
fi

# Each case runs the whole gate in its own mount namespace and private root,
# so cases can run beside one another. Most of a case is the wizard waiting on
# terminal timing, so the cases sleep side by side instead of queueing up.
JOBS=${PERSIST_SABOTAGE_JOBS:-4}
case "$JOBS" in ''|*[!0-9]*|0) JOBS=1 ;; esac
RESULTS=$(mktemp -d /tmp/persist-sabotage-results.XXXXXX) || exit 1
trap 'rm -rf "$RESULTS"' EXIT
ncase=0
active=0

# edit <file> <old> <new> — exact, single replacement, or fail loudly.
edit() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path, encoding='utf-8').read()
if old not in s:
    sys.exit("NO-MATCH: " + old[:60])
open(path, 'w', encoding='utf-8').write(s.replace(old, new, 1))
PY
}

# run_case <label> <old> <new> <expected-text>
#   Compiles the sabotaged wizard and runs the real persistence gate at it.
run_case() {
    label=$1; old=$2; new=$3; expect=$4
    ncase=$((ncase + 1))
    idx=$ncase
    (
        fail=0
        T=$(mktemp -d /tmp/persist-sabotage.XXXXXX) || exit 1
        mkdir -p "$T/iso/firstboot"
        cp "$REPO/iso/firstboot/copper-firstboot.c" "$T/iso/firstboot/copper-firstboot.c"
        if ! msg=$(edit "$T/iso/firstboot/copper-firstboot.c" "$old" "$new" 2>&1); then
            echo "BROKEN sabotage (did not apply): $label -- $msg"
            fail=$((fail + 1))
        else
            # A private ROOT so concurrent/interrupted runs cannot collide.
            out=$(PERSIST_SRC="$T/iso/firstboot/copper-firstboot.c" \
                  PERSIST_ROOT="$T/root" COPPER_FIRSTBOOT_TIMEOUT=10 \
                  bash "$REPO/tests/persist.sh" 2>&1); rc=$?
            if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "$expect"; then
                echo "  ok    gate rejects: $label"
            else
                echo "  FAIL  gate MISSED: $label (rc=$rc, expected to see: $expect)"
                printf '%s\n' "$out" | grep -E '^FAIL' | head -4 | sed 's/^/          /'
                fail=$((fail + 1))
            fi
        fi
        printf '%s\n' "$fail" > "$RESULTS/$idx.fail"
        rm -rf "$T"
        exit 0
    ) > "$RESULTS/$idx.out" 2>&1 &
    active=$((active + 1))
    if [ "$active" -ge "$JOBS" ]; then
        wait -n || :
        active=$((active - 1))
    fi
}

echo "sabotaging persistence, one decision at a time:"

# 1. removing auto-claim sends an already-COPPER disk back to the ERASE prompt.
run_case "already-COPPER disks are no longer auto-claimed (back to empty-only)" \
    'if (n == 1 && (disk_is_copper(disks[0]) ||
                   (!is_partition_device(disks[0]) && !disk_has_fs(disks[0]) &&
                    !disk_has_partitions(disks[0])))) {' \
    'if (n == 1 && (!is_partition_device(disks[0]) && !disk_has_fs(disks[0]) &&
                    !disk_has_partitions(disks[0]))) {' \
    "the already-COPPER disk was not recognised and reclaimed"

# 2. treating any filesystem as Copper's would silently take someone's data.
run_case "a foreign filesystem is taken without ERASE (label test always true)" \
    'if (n == 1 && (disk_is_copper(disks[0]) ||
                   (!is_partition_device(disks[0]) && !disk_has_fs(disks[0]) &&
                    !disk_has_partitions(disks[0])))) {' \
    'if (n == 1 && (1 || (!is_partition_device(disks[0]) && !disk_has_fs(disks[0]) &&
                    !disk_has_partitions(disks[0])))) {' \
    "a foreign filesystem was taken without asking|a foreign filesystem was formatted without ERASE"

# 3. claiming a COPPER disk but still formatting it destroys its session.
run_case "the already-COPPER path formats the disk anyway (loses the session)" \
    '        if (already) {
            /* Nothing to format, and no countdown: the disk is already a
               persistence disk and there is no destructive act to escape. The
               session that was on it comes back on the next boot. */
            printf("  Already on: your files are kept on /dev/%s and are still\n",
                   disks[0]);
            printf("  here after a reboot. Nothing to set up.\n");
        } else {' \
    '        if (already) {
            format_persistence_disk(disks[0]);
            printf("  Already on: your files are kept on /dev/%s and are still\n",
                   disks[0]);
            printf("  here after a reboot. Nothing to set up.\n");
        } else {' \
    "an already-COPPER disk was formatted"

# 4. claiming but not rebooting leaves the session in RAM: a silent no-op.
run_case "the already-COPPER path forgets to reboot into the disk" \
    '        carry_firstboot_answers(disks[0], user);
        reboot_into_persistence();
        return 1;
    }

    /* More than one candidate' \
    '        carry_firstboot_answers(disks[0], user);
        return 1;
    }

    /* More than one candidate' \
    "already-COPPER path did not reach the reboot"

# 5. answering into the disk root instead of the overlay upper/ layer: every
# file lands in a directory no boot reads, so the next boot asks everything
# again while the wizard reports success.
run_case "the answers are carried to the disk root, not the overlay upper" \
    '    char upper[512];
    int n = snprintf(upper, sizeof upper, "%s/%s", mnt, PERSIST_UPPER_SUBDIR);' \
    '    char upper[512];
    int n = snprintf(upper, sizeof upper, "%s", mnt);' \
    "did not reach upper/etc|written to the disk root"

# 6. accepting mmcblk<non-digits> puts mmcblk0boot0/mmcblk0rpmb in the list a
# person can pick; erasing boot0 can leave the board unbootable.
run_case "eMMC hardware partitions are offered as disks again" \
    '        if (strcmp(classes[i], "mmcblk") == 0) {
            for (; *rest; rest++) {
                if (!isdigit((unsigned char)*rest)) return 0;
            }
        }' \
    '        if (strcmp(classes[i], "mmcblk") == 0) {
            for (; *rest; rest++) {
                if (0) return 0;
            }
        }' \
    "an eMMC hardware partition was offered as a disk to erase"

# 7. the dd probe fails on a dead or short device; treating that exit as a
# blank disk would auto-format the only spare instead of asking for ERASE.
run_case "a failed dd probe is read as an empty disk" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if (st == 0 && out[0] == '\0') return 0;
    return 1;" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if ((st == 0 && out[0] == '\0') || st == 4) return 0;
    return 1;" \
    "dd probe failure"

# 8. blkid status 2 is no longer trusted; treating it as blank skips ERASE.
run_case "blkid exit 2 is read as an empty disk" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if (st == 0 && out[0] == '\0') return 0;
    return 1;" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if ((st == 0 && out[0] == '\0') || st == 2) return 0;
    return 1;" \
    "standalone blkid status 2"

# 9. non-empty output from a standalone blkid is still data, even without
# TYPE=/UUID=. Ignoring it would format a partitioned disk without ERASE.
run_case "non-empty blkid output is read as an empty disk" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if (st == 0 && out[0] == '\0') return 0;
    return 1;" \
    "    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if (st == 0) return 0;
    return 1;" \
    "non-empty non-TYPE blkid output"

# 10. dropping the BusyBox exclusion lets a busybox blkid symlink answer as a
# standalone probe, which is the inconclusive case the dd+standalone rule exists
# to keep on the ERASE list.
run_case "BusyBox blkid symlinks are accepted as a standalone probe" \
    '"case ${rp##*/} in busybox) continue ;; esac; "' \
    '""' \
    "BusyBox blkid fallback"

# 11. accepting a marker with wrong owner or writable mode trusts a file any
# user could rewrite; the page would scan and format from a planted marker.
run_case "untrusted live-boot marker owner/mode is accepted" \
    '    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 ||
        (st.st_mode & 0022) != 0 || st.st_size <= 0 || st.st_size > 1024) {' \
    '    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > 1024) {' \
    "world-writable marker"

# 12. treating any open failure as "no marker" skips the persistence page for a
# symlinked marker instead of refusing it visibly.
run_case "a symlinked live-boot marker is treated as absent" \
    '    int fd = open(PERSIST_MARKER, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return (errno == ENOENT || errno == ENOTDIR) ? 0 : -1;' \
    '    int fd = open(PERSIST_MARKER, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;' \
    "symlink marker"

# 13. silently ignoring an unknown key accepts a marker whose schema was not
# understood, guessing which state the writer meant.
run_case "an unknown marker key is ignored instead of refused" \
    '            snprintf(reason, sizeof reason, "%s", line + 15);
        } else {
            return -1;
        }
        line = nl + 1;' \
    '            snprintf(reason, sizeof reason, "%s", line + 15);
        } else {
            ;
        }
        line = nl + 1;' \
    "unknown-key marker"

# 14. dropping the off branch turns copper.persist=off into "disk not usable",
# the wrong explanation for a session the user explicitly asked to stay in RAM.
run_case "copper.persist=off loses its explanation" \
    '    if (strcmp(boot_persist_kind, "off") == 0) {
        printf("  Persistence was disabled by copper.persist=off -- running this\n");
        printf("  session in RAM. Nothing is scanned, formatted or copied.\n");
        return 1;
    }
' \
    '' \
    "persist=off marker did not explain the boot decision"

# 15. ignoring the recorded failure reason lets a requested-but-unresolved disk
# fall through into the scan and auto-format path the boot already ruled out.
run_case "a blocked persistence reason falls through to the scan" \
    'if (strcmp(boot_persist_reason, "none") != 0) {' \
    'if (0) {' \
    "mount-failed marker"

wait
fails=0
idx=1
while [ "$idx" -le "$ncase" ]; do
    cat "$RESULTS/$idx.out"
    fails=$((fails + $(cat "$RESULTS/$idx.fail" 2>/dev/null || echo 1)))
    idx=$((idx + 1))
done

echo
if [ "$fails" -eq 0 ]; then
    echo "persistence sabotage suite: the gate catches every planted defect"
    exit 0
fi
echo "persistence sabotage suite: $fails planting(s) NOT caught"
exit 1
