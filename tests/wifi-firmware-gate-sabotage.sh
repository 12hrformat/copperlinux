#!/usr/bin/env bash
# Sabotage suite for tests/wifi-firmware-gate.sh -- prove the gate can FAIL.
# A gate that only ever goes green is not a gate.  Each case copies only the
# files the firmware gate reads, plants one exact defect in iso/wifi-firmware.py
# or iso/build.sh, runs the gate, and requires a non-zero exit naming the right
# contract.  The negative control proves a harmless edit still passes.
# No root needed. Run: bash tests/wifi-firmware-gate-sabotage.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
for f in tests/wifi-firmware-gate.sh iso/wifi-firmware.py iso/build.sh; do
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
    mkdir -p "$dest/iso" "$dest/tests"
    cp "$REPO/iso/build.sh" "$dest/iso/build.sh"
    cp "$REPO/iso/wifi-firmware.py" "$dest/iso/wifi-firmware.py"
    cp "$REPO/tests/wifi-firmware-gate.sh" "$dest/tests/wifi-firmware-gate.sh"
}

# run_case <label> <file-under-iso> <old> <new> <expected-text-regex>
run_case() {
    label=$1; file=$2; old=$3; new=$4; expect=$5
    T=$(mktemp -d /tmp/wifi-fw-sabotage.XXXXXX) || exit 1
    copy_gate_tree "$T/repo"
    if ! msg=$(edit "$T/repo/iso/$file" "$old" "$new" 2>&1); then
        echo "BROKEN sabotage (did not apply): $label -- $msg"
        fails=$((fails + 1)); rm -rf "$T"; return
    fi
    out=$(bash "$T/repo/tests/wifi-firmware-gate.sh" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qE "$expect"; then
        echo "  ok    gate rejects: $label"
    else
        echo "  FAIL  gate MISSED: $label (rc=$rc, expected to see: $expect)"
        printf '%s\n' "$out" | grep -iE 'FAIL' | head -4 | sed 's/^/          /'
        fails=$((fails + 1))
    fi
    rm -rf "$T"
}

echo "sabotaging the Wi-Fi firmware gate, one defect at a time:"

# 1. the generic regulatory database disappears from the required contract.
run_case "regulatory database dropped from CRITICAL_FIRMWARE" \
    wifi-firmware.py \
    '    "regulatory.db",' \
    '' \
    "CRITICAL_FIRMWARE|regulatory.db"

# 2. the missing-critical check no longer fails the build.
run_case "missing_critical check bypassed" \
    wifi-firmware.py \
    '    if missing_critical:
' \
    '    if False:
' \
    "missing critical firmware|required wireless firmware is missing"

# 3. .zst resolution is dropped although Noble's firmware is almost all .zst.
run_case ".zst dropped from COMPRESSED_SUFFIXES" \
    wifi-firmware.py \
    'COMPRESSED_SUFFIXES = ("", ".zst", ".xz")' \
    'COMPRESSED_SUFFIXES = ("", ".xz")' \
    "zst"

# 4. .xz resolution is dropped.
run_case ".xz dropped from COMPRESSED_SUFFIXES" \
    wifi-firmware.py \
    'COMPRESSED_SUFFIXES = ("", ".zst", ".xz")' \
    'COMPRESSED_SUFFIXES = ("", ".zst")' \
    "xz"

# 5. traversal and empty path components stop being rejected.
run_case "unsafe path component validation removed" \
    wifi-firmware.py \
    '    if any(part in ("", ".", "..") for part in parts):
' \
    '    if False:
' \
    "unsafe path component|validate_relative rejects unsafe name"

# 6. symlinks escaping the firmware root are no longer rejected.
run_case "realpath containment check removed" \
    wifi-firmware.py \
    '        real.relative_to(root_real)
' \
    '        pass
' \
    "symlink escaping|escape/secret"

# 7. staged firmware permissions change from 0644.
run_case "firmware mode changed from 0644" \
    wifi-firmware.py \
    '        os.chmod(target, 0o644)
' \
    '        os.chmod(target, 0o600)
' \
    "0644|mode"

# 8. the staging manifest is never written.
run_case "report write skipped" \
    wifi-firmware.py \
    '    if report_path is not None:
' \
    '    if False:
' \
    "helper unit checks completed|report|manifest"

# 9. non-wireless built-in modules' firmware is pulled into the initramfs.
run_case "WIRELESS_PREFIXES broadened to all net drivers" \
    wifi-firmware.py \
    'WIRELESS_PREFIXES = ("drivers/net/wireless/", "net/wireless/")' \
    'WIRELESS_PREFIXES = ("drivers/net/", "net/wireless/")' \
    "non-wireless|counts only built-in wireless modules"

# 10. malformed metadata key validation is relaxed.
run_case "metadata key validation relaxed" \
    wifi-firmware.py \
    '        if key.count(".") != 1:
' \
    '        if key.count(".") < 1:
' \
    "key is not module.field|key with two dots"

# 11. empty metadata records are no longer rejected as empty.
run_case "empty modinfo record check removed" \
    wifi-firmware.py \
    '        if not raw_record:
' \
    '        if False:
' \
    "record [0-9]+ is empty|malformed metadata \\(empty record\\)"

# 12. conflicting module.file records are silently overwritten.
run_case "conflicting module.file check removed" \
    wifi-firmware.py \
    '            if module in files and files[module] != value:
' \
    '            if False:
' \
    "conflicting file records|conflicting module.file records"

# 13. the initramfs stops searching /usr/lib/firmware (Ubuntu Noble's symlink).
run_case "build.sh drops the /usr/lib/firmware root" \
    build.sh \
    '    --firmware-root "$TGT/usr/lib/firmware" \
' \
    '' \
    "/usr/lib/firmware"

# 14. the initramfs no longer asserts the staged payload before packing.
run_case "initramfs payload assertion removed" \
    build.sh \
    '  if ! require_wifi_firmware_payload "$INITRD/lib/firmware" "initramfs"; then
    echo "initramfs: wireless firmware payload is incomplete; built-in radios cannot probe" >&2
    exit 1
  fi
' \
    '' \
    "initramfs payload is asserted|payload assertion"

# 15. a chipset firmware name is reintroduced as a global build requirement.
run_case "chipset firmware hardcoded into build requirements" \
    build.sh \
    '  for rel in regulatory.db regulatory.db.p7s ; do' \
    '  for rel in regulatory.db regulatory.db.p7s vendor-a/radio-a.bin ; do' \
    "only generic regulatory database files are globally required"

# 16. compressed-firmware enable flags disappear from the kernel config.
run_case "compressed-firmware enable flags removed" \
    build.sh \
    '      --enable FW_LOADER_COMPRESS_XZ --enable FW_LOADER_COMPRESS_ZSTD \
' \
    '' \
    "compressed firmware"

# 17. negative control: a harmless comment edit still passes the gate, so the
# suite is testing the contract rather than any textual change.
T=$(mktemp -d /tmp/wifi-fw-sabotage.XXXXXX) || exit 1
copy_gate_tree "$T/repo"
printf '\n# negative control comment\n' >> "$T/repo/iso/wifi-firmware.py"
out=$(bash "$T/repo/tests/wifi-firmware-gate.sh" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then
    echo "  ok    negative control: harmless edit still passes (gate tests the contract)"
else
    echo "  FAIL  negative control: gate went red on a harmless comment edit"
    printf '%s\n' "$out" | grep -iE 'FAIL' | head -3 | sed 's/^/          /'
    fails=$((fails + 1))
fi
rm -rf "$T"

echo
if [ "$fails" -eq 0 ]; then
    echo "wifi firmware sabotage suite: the gate catches every planted defect"
    exit 0
fi
echo "wifi firmware sabotage suite: $fails planting(s) NOT caught"
exit 1
