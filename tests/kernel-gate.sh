#!/usr/bin/env bash
# Gate for require_kernel_config() in iso/build.sh.
# A symbol whose dependencies are unmet is accepted by scripts/config, dropped
# by olddefconfig without a word, and only discovered at boot: a dead machine
# with no disk, screen or network. Until this file, nothing tested the tester.
# Extract the shipped function with sed and run it on synthetic configs:
# a complete one must pass, and one with each symbol removed in turn must fail
# and name it. Structural only -- no kernel build.
# Run: bash tests/kernel-gate.sh   (no root needed)

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$REPO/iso/build.sh"
[ -f "$BUILD" ] || { echo "FAIL no $BUILD" >&2; exit 1; }

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Pull the real function out of build.sh; if it moves, sed finds nothing and
# the eval fails loudly, which is the point.
fn=$(sed -n '/^require_kernel_config()/,/^}/p' "$BUILD")
if [ -z "$fn" ]; then
    echo "FAIL could not extract require_kernel_config() from $BUILD" >&2
    exit 1
fi
eval "$fn"

# Scrape symbols from the function's own `for sym in` loops, not from all caps
# words: comments and messages mention VMWARE_VMXNET3, SPI, FC and QEMU too, and
# deleting one of those from the config must not be misreported here.
symbols() {
    printf '%s\n' "$fn" \
        | awk '
            /for sym in/ { inlist=1; sub(/.*for sym in/, "") }
            inlist {
                line=$0
                done = (line ~ /; *do/)
                sub(/; *do.*/, "", line)
                gsub(/\\/, " ", line)
                print line
                if (done) inlist=0
            }
        ' \
        | tr -s ' \t' '\n' \
        | grep -E '^[A-Z][A-Za-z0-9_]+$' \
        | sort -u
}

# A config that satisfies EVERY symbol the function asks for.
write_complete_config() {
    local out="$1" s
    : > "$out"
    for s in $(symbols); do
        printf 'CONFIG_%s=y\n' "$s" >> "$out"
    done
    printf 'CONFIG_LSM="landlock,yama"\n' >> "$out"
}

complete="$TMP/complete.config"
write_complete_config "$complete"

# ---- 1. the complete config passes -----------------------------------------
if out=$(require_kernel_config "$complete" 2>&1); then
    ok "a config carrying every asserted symbol passes"
else
    bad "a config carrying every asserted symbol passes" "$out"
fi

# ---- 2. each symbol, removed, is caught ------------------------------------
n=0
for s in $(symbols); do
    n=$((n + 1))
    c="$TMP/missing-$s.config"
    grep -v "^CONFIG_$s=y\$" "$complete" > "$c"
    if out=$(require_kernel_config "$c" 2>&1); then
        bad "$s missing is rejected" "the function accepted a config with no CONFIG_$s"
    elif printf '%s' "$out" | grep -q "$s"; then
        ok "$s missing is rejected, and named"
    else
        bad "$s missing is rejected, and named" "rejected but did not name it: $out"
    fi
done
echo "  (checked $n asserted symbols, one deletion each)"

# ---- 2b. active LSM list must lead with landlock ---------------------------
# Landlock compiled in is not enough: it must be in CONFIG_LSM or the Veil
# helper's kernel confinement fails closed at runtime.
check_lsm() {   # check_lsm <label> <want ok|bad> <lsm line ...>
    local label=$1 want=$2; shift 2
    local c="$TMP/lsm.config"
    grep -v '^CONFIG_LSM=' "$complete" > "$c"
    printf '%s\n' "$@" >> "$c"
    if out=$(require_kernel_config "$c" 2>&1); then got=ok; else got=bad; fi
    if [ "$got" = "$want" ]; then
        ok "CONFIG_LSM $label"
    else
        bad "CONFIG_LSM $label" "wanted $want, got $got: $out"
    fi
}
c="$TMP/lsm-missing.config"; grep -v '^CONFIG_LSM=' "$complete" > "$c"
if out=$(require_kernel_config "$c" 2>&1); then
    bad "CONFIG_LSM missing is rejected" "accepted a config with no CONFIG_LSM"
elif printf '%s' "$out" | grep -q 'CONFIG_LSM'; then
    ok "CONFIG_LSM missing is rejected, and named"
else
    bad "CONFIG_LSM missing is rejected, and named" "rejected without naming CONFIG_LSM: $out"
fi
check_lsm "not naming landlock is rejected" bad 'CONFIG_LSM="yama"'
check_lsm "landlock second is rejected" bad 'CONFIG_LSM="yama,landlock"'
check_lsm "landlock alone without yama is accepted" ok 'CONFIG_LSM="landlock"'
check_lsm "landlock first with other LSMs is accepted" ok 'CONFIG_LSM="landlock,lockdown,yama"'

# ---- 2c. simulated Wi-Fi drivers must not be built ------------------------
# mac80211_hwsim and virt_wifi create fake WLANs; userspace must only ever
# see real hardware.  Both built-in (=y) and module (=m) forms are rejected.
for sim in MAC80211_HWSIM VIRT_WIFI; do
    for val in y m; do
        c="$TMP/sim-$sim-$val.config"
        cp "$complete" "$c"
        printf 'CONFIG_%s=%s\n' "$sim" "$val" >> "$c"
        if out=$(require_kernel_config "$c" 2>&1); then
            bad "CONFIG_$sim=$val is rejected" "the function accepted a simulated Wi-Fi driver"
        elif printf '%s' "$out" | grep -q "$sim"; then
            ok "CONFIG_$sim=$val is rejected, and named"
        else
            bad "CONFIG_$sim=$val is rejected, and named" "rejected but did not name it: $out"
        fi
    done
    for line in "CONFIG_${sim}=n" "# CONFIG_${sim} is not set"; do
        c="$TMP/sim-$sim-off.config"
        cp "$complete" "$c"
        printf '%s\n' "$line" >> "$c"
        if out=$(require_kernel_config "$c" 2>&1); then
            ok "disabled simulated driver ($line) is accepted"
        else
            bad "disabled simulated driver ($line) is accepted" "$out"
        fi
    done
done

# ---- 3. a file that is not a config at all is rejected, not crashed on ------
: > "$TMP/empty.config"
if out=$(require_kernel_config "$TMP/empty.config" 2>&1); then
    bad "an empty config is rejected" "accepted an empty file"
else
    ok "an empty config is rejected"
fi

# These are the dead-machine classes: overlay upper, framebuffer, disk, NIC.
# Asserted by name so a refactor dropping a class is caught here, not at boot.
for cls in DEVTMPFS OVERLAY_FS EXT4_FS \
           FB FRAMEBUFFER_CONSOLE DRM_BOCHS DRM_VMWGFX DRM_VIRTIO_GPU \
           ATA ATA_PIIX SATA_AHCI \
           SCSI SCSI_LOWLEVEL BLK_DEV_SD BLK_DEV_NVME \
           SCSI_SYM53C8XX_2 MEGARAID_SAS \
           USB USB_PCI USB_XHCI_HCD USB_XHCI_PCI USB_STORAGE USB_UAS \
           USB_NET_DRIVERS USB_USBNET USB_NET_CDCETHER USB_NET_CDC_EEM \
           USB_NET_CDC_NCM USB_NET_RNDIS_HOST \
           USB_NET_AX8817X USB_NET_AX88179_178A USB_RTL8152 \
           FUSION FUSION_SAS SCSI_MPT3SAS VMWARE_PVSCSI SCSI_VIRTIO \
           SWAP ZRAM ZSMALLOC \
           NET INET E1000 VIRTIO_NET \
           WLAN CFG80211 MAC80211 RFKILL \
           FW_LOADER FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ \
           FW_LOADER_COMPRESS_ZSTD ZSTD_DECOMPRESS XZ_DEC \
           SOUND SND SND_ENS1370 SND_ENS1371 SND_AC97_CODEC SND_USB_AUDIO \
           NAMESPACES UTS_NS IPC_NS USER_NS PID_NS NET_NS \
           CGROUPS CGROUP_BPF BPF BPF_SYSCALL SECURITY SECURITY_LANDLOCK ; do
    if symbols | grep -qx "$cls"; then
        ok "asserts $cls"
    else
        bad "asserts $cls" "not in the asserted symbol list"
    fi
done

# Driver symbols are discovered from the resolved kernel Kconfig tree, rather
# than a manually maintained list of chipset names.
wireless_discovery_count=$(grep -Fc 'find "$KD/drivers/net/wireless"' "$BUILD" || true)
if [ "$wireless_discovery_count" -eq 2 ] \
   && grep -Fq '(menuconfig|config)' "$BUILD" \
   && grep -Fq 'config[[:space:]]+WLAN_VENDOR_' "$BUILD"; then
    ok "both wireless driver discovery walks read the kernel Kconfig tree"
else
    bad "both wireless driver discovery walks read the kernel Kconfig tree" \
        "found $wireless_discovery_count wireless Kconfig walks, expected 2"
fi

# ---- 4. generic compressed-firmware support is requested -----------------
# Symbol assertions catch olddefconfig dropping it, and enable flags prevent
# a default-off firmware loader from being silently left unset.
if grep -Fq -- '--enable FW_LOADER --enable FW_LOADER_COMPRESS \' "$BUILD" \
   && grep -Fq -- '--enable FW_LOADER_COMPRESS_XZ --enable FW_LOADER_COMPRESS_ZSTD \' "$BUILD"; then
    ok "the kernel flags enable compressed firmware loading (.xz and .zst)"
else
    bad "the kernel flags enable compressed firmware loading (.xz and .zst)" \
        "missing FW_LOADER_COMPRESS flags in iso/build.sh"
fi
if ! grep -Eq -- '--enable MT7921E|--enable RTW89|--enable [A-Z0-9_]*8852' "$BUILD"; then
    ok "no chipset-specific wireless driver is hardcoded in the kernel enable flags"
else
    bad "no chipset-specific wireless driver is hardcoded in the kernel enable flags"
fi


# ---- 5. simulated drivers are pruned and explicitly disabled ---------------
# The Kconfig discovery walks drivers/net/wireless; excluding virtual/ keeps
# mac80211_hwsim and virt_wifi out of the generated enable list.  Explicit
# --disable flags before and after discovery keep them off even if a future
# default or discovery bug requests them.
prune_count=$(grep -Fc -- '-path "$KD/drivers/net/wireless/virtual" -prune -o \' "$BUILD" || true)
if [ "$prune_count" -eq 2 ]; then
    ok "both wireless Kconfig discovery walks prune drivers/net/wireless/virtual"
else
    bad "both wireless Kconfig discovery walks prune drivers/net/wireless/virtual" \
        "found $prune_count prune expressions, expected 2"
fi
disable_count=$(grep -Fc -- '--disable MAC80211_HWSIM --disable VIRT_WIFI' "$BUILD" || true)
if [ "$disable_count" -ge 2 ] \
   && grep -Fq 'scripts/config --disable MAC80211_HWSIM --disable VIRT_WIFI' "$BUILD"; then
    ok "simulated Wi-Fi drivers are disabled in flags and again after discovery"
else
    bad "simulated Wi-Fi drivers are disabled in flags and again after discovery" \
        "found $disable_count disable occurrences"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "kernel config gate: all checks passed ($pass checks)"
    exit 0
fi
echo "kernel config gate: $fail failed"
exit 1
