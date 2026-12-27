#!/usr/bin/env bash
# Sabotage suite for tests/kernel-gate.sh — prove the gate can FAIL.
# A gate that only ever goes green is not a gate; this one must go red when
# the build stops asserting something or asserts the wrong name.
# Each case copies the repo, plants one exact-string defect in iso/build.sh,
# runs the gate in the copy, and requires a non-zero exit naming the right thing.
# Defects: a dropped symbol, a misspelling olddefconfig would silently drop,
# an emptied loop and a removed block. Flags-only changes are a control.
# No root needed. Run: bash tests/kernel-gate-sabotage.sh
#

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$REPO/tests/kernel-gate.sh" ] || { echo "FAIL no tests/kernel-gate.sh" >&2; exit 1; }
[ -f "$REPO/iso/build.sh" ]        || { echo "FAIL no iso/build.sh" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL no python3 (exact-string edits)" >&2; exit 1; }

fails=0

# edit <file> <old> <new> — exact, single replacement, or fail loudly.
edit() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path, encoding='utf-8').read()
if old not in s:
    sys.exit("NO-MATCH: " + old[:70])
open(path, 'w', encoding='utf-8').write(s.replace(old, new, 1))
PY
}

# The sabotage copy only needs these two files. Copying the full workspace also
# copies ignored kernel/rootfs build trees and makes this small gate needlessly slow.
copy_gate_tree() {
    local dest=$1
    mkdir -p "$dest/iso" "$dest/tests"
    cp "$REPO/iso/build.sh" "$dest/iso/build.sh"
    cp "$REPO/tests/kernel-gate.sh" "$dest/tests/kernel-gate.sh"
}

# run_case <label> <old> <new> <expected-text-regex>
run_case() {
    label=$1; old=$2; new=$3; expect=$4
    T=$(mktemp -d /tmp/kernel-sabotage.XXXXXX) || exit 1
    copy_gate_tree "$T/repo"
    if ! msg=$(edit "$T/repo/iso/build.sh" "$old" "$new" 2>&1); then
        echo "BROKEN sabotage (did not apply): $label -- $msg"
        fails=$((fails + 1)); rm -rf "$T"; return
    fi
    out=$(bash "$T/repo/tests/kernel-gate.sh" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "$expect"; then
        echo "  ok    gate rejects: $label"
    else
        echo "  FAIL  gate MISSED: $label (rc=$rc, expected to see: $expect)"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -4 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
    rm -rf "$T"
}

echo "sabotaging the kernel config gate, one defect at a time:"

# 1. a storage symbol drops out of the assert loop by refactor: the flag list
# is right but the assert list forgot a controller, so that machine has no disk.
run_case "FUSION_SAS dropped from the assert loop" \
    '  for sym in SCSI SCSI_LOWLEVEL FUSION FUSION_SAS SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \
             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do' \
    '  for sym in SCSI SCSI_LOWLEVEL FUSION SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \
             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do' \
    "FUSION_SAS|not in the asserted symbol list"

# 2. a misspelling that scripts/config accepts and olddefconfig silently drops
# (the DRM_VMWARE mistake). Both the flag and the assert loop are misspelled;
# a flags-only change is the negative control below.
T=$(mktemp -d /tmp/kernel-sabotage.XXXXXX) || exit 1
copy_gate_tree "$T/repo"
python3 - "$T/repo/iso/build.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
before = s
# the enable flag
s = s.replace('--enable VMWARE_PVSCSI', '--enable VMW_PVSCSI', 1)
# the asserted loop
s = s.replace('for sym in SCSI SCSI_LOWLEVEL FUSION FUSION_SAS SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \\\n'
              '             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do',
              'for sym in SCSI SCSI_LOWLEVEL FUSION FUSION_SAS SCSI_MPT3SAS VMW_PVSCSI SCSI_VIRTIO \\\n'
              '             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do', 1)
# both halves have to land: a flags-only misspelling is the negative
# control's territory, not this case, so a half-applied planting is
# reported as broken instead of run as something weaker than intended
if s.count('VMW_PVSCSI') != 2:
    sys.exit('NO-MATCH: expected to misspell both the flag and the assert loop')
open(p, 'w', encoding='utf-8').write(s)
PY
if [ $? -ne 0 ]; then
    echo "BROKEN sabotage (did not apply): VMWARE_PVSCSI misspelled"
    fails=$((fails + 1))
else
    out=$(bash "$T/repo/tests/kernel-gate.sh" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "VMWARE_PVSCSI|not in the asserted symbol list"; then
        echo "  ok    gate rejects: VMWARE_PVSCSI misspelled as VMW_PVSCSI"
    else
        echo "  FAIL  gate MISSED: VMWARE_PVSCSI misspelled as VMW_PVSCSI (rc=$rc)"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -4 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
fi
rm -rf "$T"

# 3. the whole storage block is removed: nothing asserts SCSI any more.
run_case "the whole storage assert block is removed" \
    '  for sym in SCSI SCSI_LOWLEVEL FUSION FUSION_SAS SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \
             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do
    grep -qx "CONFIG_$sym=y" "$cfg" || missing="$missing $sym"
  done' \
    '  true' \
    "SCSI|not in the asserted symbol list"

# 4. the loop is emptied but still present: a text grep would pass this.
run_case "the storage assert loop is emptied (looks present, checks nothing)" \
    '  for sym in SCSI SCSI_LOWLEVEL FUSION FUSION_SAS SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \
             SCSI_SYM53C8XX_2 MEGARAID_SAS ; do' \
    '  for sym in ; do' \
    "SCSI|asserted symbol list|empty"

# 5. negative control: enable flags removed, asserts kept. The gate still
# passes because flags are build_kernel's business, not this contract.
T=$(mktemp -d /tmp/kernel-sabotage.XXXXXX) || exit 1
copy_gate_tree "$T/repo"
if edit "$T/repo/iso/build.sh" \
    '      --enable SCSI --enable SCSI_LOWLEVEL \
      --enable FUSION --enable FUSION_SAS \
      --enable SCSI_MPT3SAS --enable VMWARE_PVSCSI --enable SCSI_VIRTIO \' \
    '' >/dev/null 2>&1; then
    out=$(bash "$T/repo/tests/kernel-gate.sh" 2>&1); rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  ok    negative control: assert list intact still passes (gate tests the contract)"
    else
        echo "  FAIL  negative control: gate went red on a flags-only change it does not test"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -3 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
else
    echo "  WARN  negative-control planting did not apply (flags moved); skipping"
fi
rm -rf "$T"

# 6. the Landlock active-LSM assertion is removed: CONFIG_LSM goes unchecked.
run_case "the CONFIG_LSM assertion is removed" \
    '  if ! grep -Eq '"'"'^CONFIG_LSM="landlock(,|")'"'"' "$cfg"; then
    echo "kernel: CONFIG_LSM does not lead with landlock; Copper Veil needs it" >&2
    exit 1
  fi' \
    '  :' \
    "CONFIG_LSM"

# 7. the LSM check accepts landlock anywhere in the list instead of leading it.
run_case "CONFIG_LSM may list landlock second" \
    '  if ! grep -Eq '"'"'^CONFIG_LSM="landlock(,|")'"'"' "$cfg"; then' \
    '  if ! grep -Eq '"'"'^CONFIG_LSM="[^"]*landlock'"'"' "$cfg"; then' \
    "CONFIG_LSM"

# 8. compressed firmware support drops out of the assert loop: olddefconfig
# then drops ZSTD and Noble's .zst firmware cannot load, with no explanation.
run_case "FW_LOADER_COMPRESS_ZSTD dropped from the assert loop" \
    '  for sym in WLAN CFG80211 MAC80211 RFKILL \
             FW_LOADER FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ \
             FW_LOADER_COMPRESS_ZSTD ZSTD_DECOMPRESS XZ_DEC ; do' \
    '  for sym in WLAN CFG80211 MAC80211 RFKILL \
             FW_LOADER FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ \
             ZSTD_DECOMPRESS XZ_DEC ; do' \
    "FW_LOADER_COMPRESS_ZSTD|not in the asserted symbol list"

# 9. wireless Kconfig discovery is removed from both generated symbol walks.
T=$(mktemp -d /tmp/kernel-sabotage.XXXXXX) || exit 1
copy_gate_tree "$T/repo"
python3 - "$T/repo/iso/build.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'find "$KD/drivers/net/wireless"'
if s.count(old) != 2:
    sys.exit(f'NO-MATCH: expected two wireless discovery walks, found {s.count(old)}')
s = s.replace(old, 'find "$KD/drivers/net/ethernet"')
open(p, 'w', encoding='utf-8').write(s)
PY
if [ $? -ne 0 ]; then
    echo "BROKEN sabotage (did not apply): wireless Kconfig discovery removed"
    fails=$((fails + 1))
else
    out=$(bash "$T/repo/tests/kernel-gate.sh" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE 'wireless driver discovery walks'; then
        echo "  ok    gate rejects: wireless Kconfig discovery removed"
    else
        echo "  FAIL  gate MISSED: wireless Kconfig discovery removed (rc=$rc)"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -4 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
fi
rm -rf "$T"

# 11. the simulated-driver rejection block is removed: olddefconfig could leave
# mac80211_hwsim or virt_wifi enabled and userspace would see fake WLANs.
run_case "simulated Wi-Fi driver rejection is removed" \
    '  if [ -n "$sim" ]; then
    echo "kernel: simulated Wi-Fi driver must not be built: $sim" >&2
    echo "        mac80211_hwsim/virt_wifi would expose fake WLANs to userspace." >&2
    exit 1
  fi' \
    '  :' \
    "simulated|MAC80211_HWSIM|VIRT_WIFI"

# 11. the rejection only looks for =y, silently allowing =m modules.
run_case "simulated Wi-Fi rejection allows =m" \
    "  sim=\$(grep -E '^CONFIG_(MAC80211_HWSIM|VIRT_WIFI)=(y|m)\$' \"\$cfg\" || true)" \
    "  sim=\$(grep -E '^CONFIG_(MAC80211_HWSIM|VIRT_WIFI)=y\$' \"\$cfg\" || true)" \
    "MAC80211_HWSIM"

# 12. one Kconfig discovery walk stops pruning virtual/ so hwsim/virt_wifi
# re-enter the generated enable list.
run_case "a wireless Kconfig walk stops pruning virtual/" \
    "      -path \"\$KD/drivers/net/wireless/virtual\" -prune -o " \
    "" \
    "virtual|prune"

# 13. the post-discovery --disable is removed: a default or discovery bug could
# request the simulated drivers after discovery.
run_case "the post-discovery simulated-driver disable is removed" \
    '    scripts/config --disable MAC80211_HWSIM --disable VIRT_WIFI' \
    '    :' \
    "simulated|disable|MAC80211_HWSIM"

# 14. the enable flags drop compressed-firmware support even though the assert
# loop still lists it: a default-off kernel option would be left unset.
run_case "compressed-firmware enable flags are removed" \
    '      --enable FW_LOADER --enable FW_LOADER_COMPRESS \
      --enable FW_LOADER_COMPRESS_XZ --enable FW_LOADER_COMPRESS_ZSTD \
' \
    '      --enable FW_LOADER \
' \
    "FW_LOADER_COMPRESS"

echo
if [ "$fails" -eq 0 ]; then
    echo "kernel config sabotage suite: the gate catches every planted defect"
    exit 0
fi
echo "kernel config sabotage suite: $fails planting(s) NOT caught"
exit 1
