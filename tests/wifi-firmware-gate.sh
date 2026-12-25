#!/usr/bin/env bash
# Gate for Wi-Fi firmware staging into the live initramfs.
# Built-in wireless drivers probe before /init mounts the overlay, so the
# firmware they ask for must be in the initramfs under the exact name, with
# .zst/.xz suffixes preserved for the compressed firmware loader.  Noble's
# linux-firmware is almost entirely compressed; a raw-name-only copy leaves
# the real radio without firmware at boot.
#
# Exercises iso/wifi-firmware.py against real fixture trees (resolution order,
# wildcards, critical coverage, malformed metadata, path/symlink safety), then
# runs build.sh's payload assertion and checks the initramfs/ISO wiring.
# Run: bash tests/wifi-firmware-gate.sh   (no root needed)

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$REPO/iso/build.sh"
HELPER="$REPO/iso/wifi-firmware.py"

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

for f in "$BUILD" "$HELPER"; do
    [ -f "$f" ] || { echo "  FAIL  $f is missing"; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { echo "  FAIL  python3 is missing"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# The firmware names the real drivers require: cfg80211's regulatory database,
# the MediaTek MT7921/MT7922 (MT7961) set, and the Realtek rtw89 8852B image.
# Keep this list independent of the helper so a dropped name is a failure.
CRITICAL_FIRMWARE="
regulatory.db
regulatory.db.p7s
mediatek/WIFI_MT7922_patch_mcu_1_1_hdr.bin
mediatek/WIFI_RAM_CODE_MT7922_1.bin
mediatek/WIFI_MT7961_patch_mcu_1_2_hdr.bin
mediatek/WIFI_RAM_CODE_MT7961_1.bin
mediatek/WIFI_MT7961_patch_mcu_1a_2_hdr.bin
mediatek/WIFI_RAM_CODE_MT7961_1a.bin
rtw89/rtw8852b_fw-1.bin
"

echo "wifi-firmware: helper behavior against fixture firmware trees"

py_out=$(python3 -B - "$HELPER" <<'PY' 2>&1
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

HELPER = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("wifi_firmware", HELPER)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)

CRITICAL = [
    "regulatory.db",
    "regulatory.db.p7s",
    "mediatek/WIFI_MT7922_patch_mcu_1_1_hdr.bin",
    "mediatek/WIFI_RAM_CODE_MT7922_1.bin",
    "mediatek/WIFI_MT7961_patch_mcu_1_2_hdr.bin",
    "mediatek/WIFI_RAM_CODE_MT7961_1.bin",
    "mediatek/WIFI_MT7961_patch_mcu_1a_2_hdr.bin",
    "mediatek/WIFI_RAM_CODE_MT7961_1a.bin",
    "rtw89/rtw8852b_fw-1.bin",
]

failures = 0


def record(cond: bool, label: str, detail: str = "") -> None:
    global failures
    if cond:
        print(f"ok: {label}")
    else:
        failures += 1
        print(f"FAIL: {label}" + (f" -- {detail}" if detail else ""))


def meta(path: Path, records: list[object], trailing_nul: bool = True) -> None:
    raw = b"\0".join(r.encode("utf-8") if isinstance(r, str) else r for r in records)
    if records and trailing_nul:
        raw += b"\0"
    path.write_bytes(raw)


def critical_records() -> list[str]:
    return [
        "mt7921e.file=drivers/net/wireless/mediatek/mt76/mt7921/mt7921e",
        "mt7921e.firmware=mediatek/WIFI_MT7922_patch_mcu_1_1_hdr.bin",
        "mt7921e.firmware=mediatek/WIFI_RAM_CODE_MT7922_1.bin",
        "mt7921e.firmware=mediatek/WIFI_MT7961_patch_mcu_1_2_hdr.bin",
        "mt7921e.firmware=mediatek/WIFI_RAM_CODE_MT7961_1.bin",
        "mt7921e.firmware=mediatek/WIFI_MT7961_patch_mcu_1a_2_hdr.bin",
        "mt7921e.firmware=mediatek/WIFI_RAM_CODE_MT7961_1a.bin",
        "rtw89_8852be.file=drivers/net/wireless/realtek/rtw89/rtw8852be",
        "rtw89_8852be.firmware=rtw89/rtw8852b_fw-1.bin",
        "cfg80211.file=net/wireless/core",
        "cfg80211.firmware=regulatory.db",
        "cfg80211.firmware=regulatory.db.p7s",
    ]


def populate(root: Path, suffix: str = ".zst") -> None:
    for index, name in enumerate(CRITICAL):
        target = root / (name + suffix)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(f"critical-{index}:{name}{suffix}".encode())


def make_fixture(
    base: Path,
    name: str,
    extra_records: list[object] | None = None,
    suffix: str = ".zst",
    setup=None,
    trailing_nul: bool = True,
) -> tuple[Path, Path, Path]:
    d = base / name
    root1 = d / "root1"
    root2 = d / "root2"
    root1.mkdir(parents=True)
    root2.mkdir(parents=True)
    populate(root1, suffix)
    meta_file = d / "modules.builtin.modinfo"
    meta(meta_file, critical_records() + list(extra_records or []), trailing_nul)
    if setup is not None:
        setup(root1, root2, d)
    return meta_file, root1, root2


def expect_error(label: str, fn, contains: str = "") -> None:
    try:
        fn()
    except fw.FirmwareError as exc:
        text = str(exc)
        record(contains in text, label, f"error did not mention {contains!r}: {text}")
    except Exception as exc:  # noqa: BLE001 - report the unexpected class
        record(False, label, f"unexpected {type(exc).__name__}: {exc}")
    else:
        record(False, label, "no error was raised")


with tempfile.TemporaryDirectory(prefix="wifi-fw-gate-") as td:
    base = Path(td)

    # ---- the helper's critical list matches the contract -------------------
    record(
        list(fw.CRITICAL_FIRMWARE) == CRITICAL,
        "CRITICAL_FIRMWARE names the regulatory, MediaTek and rtw89 payloads",
        f"got {list(fw.CRITICAL_FIRMWARE)!r}",
    )

    # ---- full selection: compressed critical, wildcard, roots, report ------
    def full_setup(root1: Path, root2: Path, _d: Path) -> None:
        for rel, data in (
            ("wild/dir/a.bin", b"root1-a"),
            ("wild/dir/b.bin.zst", b"root1-b-zst"),
            ("wild/dir/sub/c.bin", b"nested-not-a-file"),
            ("not-wireless.bin", b"not-wireless"),
            ("link-target/inside.bin", b"inside"),
        ):
            p = root1 / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
        for rel, data in (
            ("wild/dir/a.bin", b"root2-a"),
            ("wild/dir/d.bin.xz", b"root2-d-xz"),
        ):
            p = root2 / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
        os.symlink(root1 / "link-target/inside.bin", root1 / "link-between.bin")
        outside = _d / "outside-secret.bin"
        outside.write_bytes(b"SECRET-OUTSIDE")
        escape_dir = root1 / "escape"
        escape_dir.mkdir()
        os.symlink(outside, escape_dir / "secret.bin")

    extra = [
        "wild_mod.file=drivers/net/wireless/wild/wild",
        "wild_mod.firmware=wild/dir/*",
        "legacy_mod.file=drivers/net/wireless/legacy/legacy",
        "legacy_mod.firmware=legacy/absent.bin",
        "e1000.file=drivers/net/ethernet/intel/e1000/e1000",
        "e1000.firmware=not-wireless.bin",
        "link_mod.file=drivers/net/wireless/link/link",
        "link_mod.firmware=link-between.bin",
        "link_mod.firmware=escape/secret.bin",
    ]
    meta_file, root1, root2 = make_fixture(
        base, "full", extra, setup=full_setup, trailing_nul=False
    )
    dest = base / "full-dest"
    report_path = base / "reports" / "wifi-firmware.manifest.json"
    report = fw.stage_firmware(meta_file, [root1, root2], dest, report_path)
    expected_missing = ["escape/secret.bin", "legacy/absent.bin"]
    record(report["modules"] == 6, "counts only built-in wireless modules", f"got {report['modules']}")
    record(report["declared"] == 13, "counts unique declared firmware names", f"got {report['declared']}")
    record(report["missing"] == expected_missing, "tolerates unavailable legacy firmware and reports it", f"got {report['missing']}")
    record(report["copied"] == 13, "copies critical firmware plus wildcard and symlink matches", f"got {report['copied']}")
    for name in CRITICAL:
        copied = dest / (name + ".zst")
        record(copied.is_file() and copied.read_bytes().startswith(b"critical-"), f"critical {name} staged with .zst suffix")
    record((dest / "wild/dir/a.bin").read_bytes() == b"root1-a", "the first firmware root wins for overlapping wildcard files")
    record((dest / "wild/dir/b.bin.zst").is_file(), "wildcards select compressed firmware and keep .zst")
    record((dest / "wild/dir/d.bin.xz").read_bytes() == b"root2-d-xz", "wildcards fall back to the second firmware root")
    record(not (dest / "wild/dir/sub/c.bin").exists(), "wildcards ignore directories/nested non-matches")
    record(not (dest / "not-wireless.bin").exists(), "firmware from non-wireless built-in modules is not copied")
    record(not (dest / "legacy/absent.bin").exists(), "missing legacy firmware creates no empty file")
    record(not (dest / "escape/secret.bin").exists(), "a symlink escaping the firmware root is not copied")
    record((dest / "link-between.bin").read_bytes() == b"inside", "a symlink contained in the firmware root is copied")
    modes = {stat.S_IMODE(p.stat().st_mode) for p in dest.rglob("*") if p.is_file()}
    record(modes == {0o644}, "every staged firmware file is mode 0644", f"got {sorted(oct(m) for m in modes)}")
    stored_report = json.loads(report_path.read_text(encoding="utf-8"))
    actual_files = sorted(p.relative_to(dest).as_posix() for p in dest.rglob("*") if p.is_file())
    expected_bytes = sum((dest / rel).stat().st_size for rel in actual_files)
    record(stored_report["files"] == actual_files == sorted(stored_report["files"]), "report lists every staged file")
    record(stored_report["bytes"] == expected_bytes, "report byte count matches staged files")
    record(
        stored_report["modules"] == report["modules"]
        and stored_report["declared"] == report["declared"]
        and stored_report["missing"] == report["missing"]
        and stored_report["copied"] == report["copied"],
        "report JSON matches the returned manifest",
    )
    cli_dest = base / "cli-dest"
    proc = subprocess.run(
        [
            sys.executable, "-B", str(HELPER),
            "--modinfo", str(meta_file),
            "--firmware-root", str(root1),
            "--firmware-root", str(root2),
            "--dest", str(cli_dest),
        ],
        capture_output=True,
        text=True,
    )
    record(
        proc.returncode == 0 and "staged 13 files" in proc.stdout
        and (cli_dest / "wild/dir/a.bin").is_file(),
        "the command-line entry point stages firmware and reports counts",
        f"rc={proc.returncode} out={proc.stdout!r} err={proc.stderr!r}",
    )

    # ---- raw, .zst and .xz critical payloads are all accepted --------------
    for suffix, tag in (("", "raw"), (".zst", "zst"), (".xz", "xz")):
        mf, r1, r2 = make_fixture(base, f"critical-{tag}", suffix=suffix)
        out = base / f"critical-{tag}-dest"
        rep = fw.stage_firmware(mf, [r1, r2], out)
        record(
            rep["bytes"] > 0
            and all((out / (name + suffix)).is_file() for name in CRITICAL)
            and not (out / (CRITICAL[0] + (".zst" if suffix != ".zst" else ".xz"))).exists(),
            f"critical firmware is accepted as {tag} and keeps its suffix",
        )

    # ---- resolution order: raw over .zst over .xz, first root wins --------
    def order_setup(root1: Path, root2: Path, _d: Path) -> None:
        (root1 / "order.bin").write_bytes(b"root1-raw")
        (root1 / "order.bin.zst").write_bytes(b"root1-zst")
        (root1 / "order.bin.xz").write_bytes(b"root1-xz")
        (root2 / "order.bin").write_bytes(b"root2-raw")
        (root2 / "order.bin.xz").write_bytes(b"root2-xz")

    order_extra = [
        "order_mod.file=drivers/net/wireless/order/order",
        "order_mod.firmware=order.bin",
    ]
    mf, r1, r2 = make_fixture(base, "order", order_extra, setup=order_setup)
    for step, dest_name, want in (
        ("raw", "order.bin", b"root1-raw"),
        ("zst", "order.bin.zst", b"root1-zst"),
        ("xz", "order.bin.xz", b"root1-xz"),
        ("root2-raw", "order.bin", b"root2-raw"),
        ("root2-xz", "order.bin.xz", b"root2-xz"),
    ):
        out = base / f"order-dest-{step}"
        fw.stage_firmware(mf, [r1, r2], out)
        target = out / dest_name
        record(
            target.is_file() and target.read_bytes() == want,
            f"firmware resolution chooses {step} in loader order",
            f"wanted {dest_name}={want!r}, present={sorted(p.name for p in out.rglob('*'))}" if not target.is_file() else "",
        )
        if step == "raw":
            (r1 / "order.bin").unlink()
        elif step == "zst":
            (r1 / "order.bin.zst").unlink()
        elif step == "xz":
            (r1 / "order.bin.xz").unlink()
        elif step == "root2-raw":
            (r2 / "order.bin").unlink()

    # ---- each missing critical payload fails and names itself --------------
    for name in CRITICAL:
        d = base / ("missing-" + name.replace("/", "_"))
        root1 = d / "root1"
        root2 = d / "root2"
        root1.mkdir(parents=True)
        root2.mkdir()
        populate(root1)
        (root1 / (name + ".zst")).unlink()
        meta_file = d / "modinfo"
        meta(meta_file, critical_records())
        expect_error(
            f"missing critical firmware {name} fails and names it",
            lambda mf=meta_file, a=root1, b=root2, o=d / "dest": fw.stage_firmware(mf, [a, b], o),
            name,
        )

    # ---- zero selected payloads and missing wireless modules fail ----------
    d = base / "zero"
    root1 = d / "root1"; root2 = d / "root2"
    root1.mkdir(parents=True); root2.mkdir()
    meta_file = d / "modinfo"
    meta(meta_file, [
        "wl.file=drivers/net/wireless/wl/wl",
        "wl.firmware=wl/nothing-here.bin",
    ])
    expect_error(
        "metadata with no available wireless firmware is rejected",
        lambda: fw.stage_firmware(meta_file, [root1, root2], d / "dest"),
        "no declared wireless firmware exists",
    )
    meta(meta_file, ["wl.file=drivers/net/wireless/wl/wl"])
    expect_error(
        "wireless modules that declare no firmware are rejected",
        lambda: fw.stage_firmware(meta_file, [root1, root2], d / "dest"),
        "declare no firmware",
    )
    meta(meta_file, [
        "e1000.file=drivers/net/ethernet/intel/e1000/e1000",
        "e1000.firmware=critical.bin",
    ])
    expect_error(
        "metadata with only non-wireless modules is rejected",
        lambda: fw.stage_firmware(meta_file, [root1, root2], d / "dest"),
        "no built-in wireless modules",
    )

    # ---- malformed modules.builtin.modinfo records are rejected ------------
    malformed: list[tuple[str, object, str]] = [
        ("empty file", [], "metadata file is empty"),
        ("empty record", [b""], "record 1 is empty"),
        ("record without '='", ["just-a-record"], "has no '='"),
        ("key without a dot", ["mt7921e=value"], "key is not module.field"),
        ("key with two dots", ["mt7921e.file.extra=value"], "key is not module.field"),
        ("empty module part", [".file=drivers/net/wireless/x"], "empty key part"),
        ("empty field part", ["mt7921e.=value"], "empty key part"),
        ("whitespace in key", ["mt7921e. file=drivers/net/wireless/x"], "unsafe key"),
        ("empty firmware name", ["wl.file=drivers/net/wireless/wl/wl", "wl.firmware="], "empty firmware name"),
        ("non-UTF-8 record", [b"wl.file=drivers/net/wireless/\xff"], "not UTF-8"),
        ("no module.file records", ["mt7921e.firmware=critical.bin"], "no module.file records"),
        (
            "conflicting module.file records",
            [
                "mt7921e.file=drivers/net/wireless/mediatek/mt76/mt7921/mt7921e",
                "mt7921e.file=drivers/net/wireless/other/other",
            ],
            "conflicting file records",
        ),
        (
            "empty interior record",
            [
                "mt7921e.file=drivers/net/wireless/mediatek/mt76/mt7921/mt7921e",
                b"",
                "mt7921e.firmware=critical.bin",
            ],
            "record 2 is empty",
        ),
    ]
    for label, records, want_error in malformed:
        d = base / ("malformed-" + label.replace(" ", "-").replace("'", ""))
        d.mkdir()
        mf = d / "modinfo"
        if records == []:
            mf.write_bytes(b"")
        else:
            raw = b"\0".join(r.encode() if isinstance(r, str) else r for r in records) + b"\0"
            mf.write_bytes(raw)
        root = d / "root"
        root.mkdir()
        expect_error(
            f"malformed metadata ({label}) is rejected for {want_error!r}",
            lambda p=mf, r=root, o=d / "dest": fw.stage_firmware(p, [r], o),
            want_error,
        )

    # ---- unsafe firmware names never reach the filesystem ------------------
    unsafe_names = [
        ("/absolute.bin", "firmware name is absolute"),
        ("/etc/*", "firmware name is absolute"),
        ("../escape.bin", "unsafe path component"),
        ("a/../escape.bin", "unsafe path component"),
        ("a/./b.bin", "unsafe path component"),
        ("a//b.bin", "unsafe path component"),
        ("../*", "unsafe path component"),
        ("a/b\x01.bin", "control characters"),
        ("a/b\x7f.bin", "control characters"),
        ("a/b\x00.bin", "control characters"),
        ("", "empty firmware name"),
    ]
    for bad_name, want_error in unsafe_names:
        expect_error(
            f"validate_relative rejects unsafe name {bad_name!r} for {want_error!r}",
            lambda n=bad_name: fw.validate_relative(n),
            want_error,
        )
    expect_error(
        "validate_relative rejects NUL as a control character",
        lambda: fw.validate_relative("a/b\x00.bin"),
        "control characters",
    )
    for index, (bad_name, want_error) in enumerate(unsafe_names):
        d = base / f"unsafe-{index}"
        root = d / "root"
        root.mkdir(parents=True)
        mf = d / "modinfo"
        meta(mf, [
            "wl.file=drivers/net/wireless/wl/wl",
            "wl.firmware=" + bad_name,
        ])
        meta_want = "has no '='" if "\x00" in bad_name else want_error
        expect_error(
            f"unsafe firmware name {bad_name!r} is rejected for {meta_want!r}",
            lambda p=mf, r=root, o=d / "dest": fw.stage_firmware(p, [r], o),
            meta_want,
        )

    # ---- destination path safety ------------------------------------------
    d = base / "dest-safety"
    mf, r1, r2 = make_fixture(
        d, "m",
        ["order.file=drivers/net/wireless/order/order", "order.firmware=order.bin"],
        setup=lambda a, _b, _d: (a / "order.bin").write_bytes(b"payload"),
    )
    outside = d / "outside"
    outside.mkdir()
    link_dest = d / "dest-link"
    os.symlink(outside, link_dest)
    expect_error(
        "a symlink destination firmware root is rejected",
        lambda: fw.stage_firmware(mf, [r1, r2], link_dest),
        "destination firmware root is a symlink",
    )
    (outside / "order.bin").write_bytes(b"untouched")
    comp_dest = d / "dest-component"
    comp_dest.mkdir()
    os.symlink(outside, comp_dest / "order.bin")
    os.symlink(outside, comp_dest / "critical-link")
    expect_error(
        "a symlink file at a destination path is rejected",
        lambda: fw.stage_firmware(mf, [r1, r2], comp_dest),
        "destination path is not a regular file",
    )
    record((outside / "order.bin").read_bytes() == b"untouched", "a rejected destination symlink leaves its target untouched")

    # ---- destination symlink directory component is rejected --------------
    d2 = base / "dest-component-dir"
    mf2, r12, r22 = make_fixture(d2, "m")
    dd = d2 / "dest"
    dd.mkdir()
    outside2 = d2 / "outside"
    outside2.mkdir()
    os.symlink(outside2, dd / "mediatek")
    expect_error(
        "a symlink directory in the destination tree is rejected",
        lambda: fw.stage_firmware(mf2, [r12, r22], dd),
        "destination component is a symlink",
    )

    # ---- existing regular destination file is overwritten to 0644 ----------
    d3 = base / "dest-overwrite"
    mf3, r13, r23 = make_fixture(d3, "m")
    dd3 = d3 / "dest"
    (dd3 / "mediatek").mkdir(parents=True)
    target = dd3 / "mediatek/WIFI_MT7922_patch_mcu_1_1_hdr.bin.zst"
    target.write_bytes(b"old")
    os.chmod(target, 0o600)
    fw.stage_firmware(mf3, [r13, r23], dd3)
    record(
        target.read_bytes().startswith(b"critical-") and stat.S_IMODE(target.stat().st_mode) == 0o644,
        "an existing firmware file is replaced and reset to mode 0644",
    )

if failures:
    print(f"firmware helper unit checks: {failures} failed")
    raise SystemExit(1)
PY
)
py_rc=$?
while IFS= read -r line; do
    case "$line" in
        "ok: "*) ok "${line#ok: }" ;;
        "FAIL: "*) bad "${line#FAIL: }" ;;
    esac
done < <(printf '%s\n' "$py_out")
if [ "$py_rc" -ne 0 ] && ! printf '%s\n' "$py_out" | grep -q '^FAIL: '; then
    bad "firmware helper unit checks completed" "python exited $py_rc: $(printf '%s\n' "$py_out" | tail -n 3 | tr '\n' ' ')"
fi

echo
echo "wifi-firmware: require_wifi_firmware_payload() rejects empty payloads"

fn=$(sed -n '/^require_wifi_firmware_payload()/,/^}/p' "$BUILD")
if [ -z "$fn" ]; then
    bad "extract require_wifi_firmware_payload() from iso/build.sh" "function not found"
else
    eval "$fn"
fi

make_payload() { # make_payload <dir> <suffix> [--no-intel]
    local dir=$1 suffix=$2 no_intel=${3:-} rel
    rm -rf "$dir"
    mkdir -p "$dir"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        mkdir -p "$dir/$(dirname "$rel")"
        printf 'firmware' > "$dir/$rel$suffix"
    done <<EOF
$CRITICAL_FIRMWARE
EOF
    if [ "$no_intel" != --no-intel ]; then
        printf 'intel' > "$dir/iwlwifi-test.ucode$suffix"
    fi
}

make_payload "$TMP/fw-zst" .zst
if out=$(require_wifi_firmware_payload "$TMP/fw-zst" test --intel 2>&1); then
    ok "a complete .zst payload with Intel firmware passes --intel"
else
    bad "a complete .zst payload with Intel firmware passes --intel" "$out"
fi
if out=$(require_wifi_firmware_payload "$TMP/fw-zst" test 2>&1); then
    ok "a complete .zst payload passes without --intel"
else
    bad "a complete .zst payload passes without --intel" "$out"
fi
if out=$(require_wifi_firmware_payload "$TMP/fw-zst" test --no-such-flag 2>&1); then
    ok "an unrecognised option does not silently require Intel"
else
    bad "an unrecognised option does not silently require Intel" "$out"
fi

make_payload "$TMP/fw-raw" ""
if out=$(require_wifi_firmware_payload "$TMP/fw-raw" test --intel 2>&1); then
    bad "a raw-only payload is rejected" "accepted files with no compressed payload"
elif printf '%s' "$out" | grep -q 'no compressed'; then
    ok "a raw-only payload is rejected for having no compressed firmware"
else
    bad "a raw-only payload is rejected for having no compressed firmware" "$out"
fi

make_payload "$TMP/fw-xz" .xz
if out=$(require_wifi_firmware_payload "$TMP/fw-xz" test --intel 2>&1); then
    ok "a complete .xz payload passes"
else
    bad "a complete .xz payload passes" "$out"
fi

make_payload "$TMP/fw-no-intel" .zst --no-intel
if out=$(require_wifi_firmware_payload "$TMP/fw-no-intel" test --intel 2>&1); then
    bad "missing Intel firmware is rejected with --intel" "accepted payload without iwlwifi-*.ucode*"
elif printf '%s' "$out" | grep -q 'Intel Wi-Fi firmware'; then
    ok "missing Intel firmware is rejected and named"
else
    bad "missing Intel firmware is rejected and named" "$out"
fi
if out=$(require_wifi_firmware_payload "$TMP/fw-no-intel" test 2>&1); then
    ok "Intel firmware is optional without --intel"
else
    bad "Intel firmware is optional without --intel" "$out"
fi

while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    rm -f "$TMP/fw-zst/$rel" "$TMP/fw-zst/$rel.zst" "$TMP/fw-zst/$rel.xz"
    if out=$(require_wifi_firmware_payload "$TMP/fw-zst" test --intel 2>&1); then
        bad "missing critical payload $rel is rejected" "accepted payload without $rel"
    elif printf '%s' "$out" | grep -qF "$rel"; then
        ok "missing critical payload $rel is rejected and named"
    else
        bad "missing critical payload $rel is rejected and named" "$out"
    fi
    make_payload "$TMP/fw-zst" .zst
done <<EOF
$CRITICAL_FIRMWARE
EOF

if out=$(require_wifi_firmware_payload "$TMP/does-not-exist" test 2>&1); then
    bad "a missing firmware directory is rejected" "accepted a missing directory"
else
    ok "a missing firmware directory is rejected"
fi

echo
echo "wifi-firmware: initramfs and ISO wiring"

initrd_fn=$(awk '/^build_initramfs\(\)/,/^}/' "$BUILD")
if [ -z "$initrd_fn" ]; then
    bad "extract build_initramfs() from iso/build.sh"
else
    ok "extracted build_initramfs() from iso/build.sh"
fi

initrd_has() { # initrd_has <literal> <description>
    if printf '%s\n' "$initrd_fn" | grep -qF -- "$1"; then
        ok "$2"
    else
        bad "$2" "missing '$1' in build_initramfs()"
    fi
}

initrd_has 'MODINFO="$DL/linux-$KREL/modules.builtin.modinfo"' \
    "the initramfs reads the freshly built kernel's built-in module metadata"
initrd_has 'lib/firmware' \
    "the initramfs creates /lib/firmware"
initrd_has 'python3 "$ROOT/wifi-firmware.py"' \
    "build_initramfs() runs the firmware staging helper"
initrd_has '--modinfo "$MODINFO"' \
    "the helper parses modules.builtin.modinfo"
initrd_has '--firmware-root "$TGT/lib/firmware"' \
    "the helper searches /lib/firmware in the staged rootfs"
initrd_has '--firmware-root "$TGT/usr/lib/firmware"' \
    "the helper also searches /usr/lib/firmware"
initrd_has '--dest "$INITRD/lib/firmware"' \
    "the helper writes firmware into the initramfs tree"
initrd_has '--report "$WORK/wifi-firmware.manifest.json"' \
    "the helper records a staging manifest"
initrd_has 'require_wifi_firmware_payload "$INITRD/lib/firmware" "initramfs" --intel' \
    "the initramfs payload is asserted before packing"
initrd_has 'if [ ! -r "$MODINFO" ]' \
    "a missing kernel metadata file fails the initramfs build"

helper_line=$(printf '%s\n' "$initrd_fn" | grep -nF 'python3 "$ROOT/wifi-firmware.py"' | head -n1 | cut -d: -f1)
cpio_line=$(printf '%s\n' "$initrd_fn" | grep -nF 'cpio --null -o --format=newc' | head -n1 | cut -d: -f1)
assert_line=$(printf '%s\n' "$initrd_fn" | grep -nF 'require_wifi_firmware_payload "$INITRD/lib/firmware"' | head -n1 | cut -d: -f1)
if [ -n "$helper_line" ] && [ -n "$cpio_line" ] && [ -n "$assert_line" ] \
   && [ "$helper_line" -lt "$cpio_line" ] && [ "$assert_line" -lt "$cpio_line" ]; then
    ok "firmware staging and payload assertion happen before the cpio archive is packed"
else
    bad "firmware staging and payload assertion happen before the cpio archive is packed" \
        "helper=$helper_line assert=$assert_line cpio=$cpio_line"
fi

if [ "$(printf '%s\n' "$initrd_fn" | grep -Fc '"$ROOT/wifi-firmware.py"')" -ge 3 ] \
   && [ "$(printf '%s\n' "$initrd_fn" | grep -Fc '"$MODINFO"')" -ge 4 ]; then
    ok "the initramfs stamp hashes the helper and kernel module metadata"
else
    bad "the initramfs stamp hashes the helper and kernel module metadata" \
        "helper refs=$(printf '%s\n' "$initrd_fn" | grep -Fc '"$ROOT/wifi-firmware.py"') modinfo refs=$(printf '%s\n' "$initrd_fn" | grep -Fc '"$MODINFO"')"
fi

if grep -Fq 'require_wifi_firmware_payload "$TGT/lib/firmware" "iso" --intel' "$BUILD"; then
    ok "the ISO stage asserts the staged firmware payload with --intel"
else
    bad "the ISO stage asserts the staged firmware payload with --intel"
fi

while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if grep -Fq "$rel" "$BUILD" && grep -Fq "$rel" "$HELPER"; then
        ok "critical firmware $rel is listed by both build.sh and the helper"
    else
        bad "critical firmware $rel is listed by both build.sh and the helper"
    fi
done <<EOF
$CRITICAL_FIRMWARE
EOF

if grep -Fq 'rtw89/rtw8852b_fw.bin' "$BUILD" || grep -Fq 'rtw89/rtw8852b_fw.bin' "$HELPER"; then
    bad "the stale rtw8852b_fw.bin name without -1 is gone" \
        "kernel 6.12 declares rtw89/rtw8852b_fw-1.bin"
else
    ok "the stale rtw8852b_fw.bin name without -1 is gone"
fi

if grep -Fq -- '--enable FW_LOADER_COMPRESS_XZ --enable FW_LOADER_COMPRESS_ZSTD' "$BUILD" \
   && grep -Fq 'FW_LOADER_COMPRESS_ZSTD ZSTD_DECOMPRESS XZ_DEC' "$BUILD"; then
    ok "the kernel enables and asserts compressed firmware loading for .zst and .xz"
else
    bad "the kernel enables and asserts compressed firmware loading for .zst and .xz"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "wifi firmware gate: all checks passed ($pass checks)"
    exit 0
fi
echo "wifi firmware gate: $fail failed"
exit 1
