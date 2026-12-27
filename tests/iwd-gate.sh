#!/bin/sh
# iwd-gate.sh -- prove the shipped iwd stack can start and hand Wi-Fi to NetworkManager.
# Rootless and buildless by default: it reads the build wiring, the launcher and
# the shipped config. With --root DIR it also checks a staged or built tree.
# Run: sh tests/iwd-gate.sh [--root DIR]

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$REPO/iso/build.sh"
WIFI="$REPO/iso/network/copper-wifi"
FIRSTBOOT="$REPO/iso/systemd/copper-firstboot.service"
FIRSTBOOT_C="$REPO/iso/firstboot/copper-firstboot.c"
LIVE_INIT="$REPO/iso/live/init"
PASSWD="$REPO/iso/rootfs-overlay/etc/passwd"
GROUP="$REPO/iso/rootfs-overlay/etc/group"
SHADOW="$REPO/iso/rootfs-overlay/etc/shadow"
TMPFILES="$REPO/iso/rootfs-overlay/etc/tmpfiles.d/99-copper.conf"

fails=0
ok()  { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n        %s\n' "$1" "${2:-}"; fails=$((fails + 1)); }

line() { # line <file> <exact-line> <description>
    if grep -Fqx "$2" "$1" 2>/dev/null; then
        ok "$3"
    else
        bad "$3" "missing exact line '$2' in $1"
    fi
}

has() { # has <file> <literal> <description>
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        ok "$3"
    else
        bad "$3" "missing '$2' in $1"
    fi
}

hasnt() { # hasnt <file> <literal> <description>
    if grep -qF -- "$2" "$1" 2>/dev/null; then
        bad "$3" "'$2' is still in $1"
    else
        ok "$3"
    fi
}

heredoc() { # heredoc <marker> -- print the generated block that names marker
    awk -v marker="$1" '
        index($0, marker) { inside = 1; next }
        inside && /^EOF$/   { exit }
        inside               { print }
    ' "$BUILD"
}

block_line() { # block_line <block> <exact-line> <description>
    if printf '%s\n' "$1" | grep -Fqx "$2"; then
        ok "$3"
    else
        bad "$3" "generated block is missing exact line '$2'"
    fi
}

block_hasnt() { # block_hasnt <block> <exact-line> <description>
    if printf '%s\n' "$1" | grep -qx "$2"; then
        bad "$3" "generated block still has '$2'"
    else
        ok "$3"
    fi
}

for f in "$BUILD" "$WIFI" "$FIRSTBOOT" "$FIRSTBOOT_C" "$LIVE_INIT" "$PASSWD" "$GROUP" "$SHADOW" "$TMPFILES"; do
    [ -f "$f" ] || { echo "  FAIL  $f is missing"; exit 1; }
done

echo "iwd: the build stages and gates the real daemon"

has "$BUILD" 'network-manager wpasupplicant iwd iw dnsmasq-base nftables' \
    "the GUI package set stages iwd"
has "$BUILD" 'usr/libexec/iwd' \
    "the ISO asserts the iwd daemon, not only iwctl"
has "$BUILD" 'usr/lib/systemd/system/iwd.service' \
    "the ISO asserts iwd's service file"
has "$BUILD" 'usr/share/dbus-1/system-services/net.connman.iwd.service' \
    "the ISO asserts iwd's D-Bus activation file"
has "$BUILD" 'usr/share/dbus-1/system.d/iwd-dbus.conf' \
    "the ISO asserts iwd's D-Bus policy"

echo "iwd: iwd does the radio work and NetworkManager does IP/DNS"

line "$GROUP" 'netdev:x:110:' \
    "the image defines the group required by iwd's D-Bus policy"
has "$FIRSTBOOT_C" '"dialout", "cdrom", "netdev", "_seatd", NULL' \
    "first boot grants the created desktop user iwd access through netdev"

line "$BUILD" 'wifi.backend=iwd' \
    "NetworkManager uses iwd as its Wi-Fi backend"
line "$BUILD" 'EnableNetworkConfiguration=false' \
    "iwd does not run a second DHCP/DNS manager"
has "$WIFI" 'device wifi list ifname' \
    "the Wi-Fi menu scans through NetworkManager"
has "$WIFI" 'device wifi connect' \
    "the Wi-Fi menu connects through NetworkManager"
has "$WIFI" 'iwctl' \
    "the Wi-Fi menu still offers iwd directly"
has "$WIFI" 'systemctl start iwd' \
    "the menu can start iwd before opening iwctl"

echo "iwd: the unit graph survives a failed daemon"

has "$LIVE_INIT" 'rm -rf /mnt/merged/var/run' \
    "every boot clears stale persisted /var/run runtime state"
has "$LIVE_INIT" 'system bus path is /var/run -> /run' \
    "the initramfs reports the runtime D-Bus path it established"
has "$REPO/tests/boot-gate.sh" 'ExecStartPost=/bin/sh -c' \
    "the QEMU boot test checks iwd's actual start result"
has "$REPO/tests/boot-gate.sh" 'ExecStopPost=/bin/sh -c' \
    "the QEMU boot test reports iwd startup failure instead of a status-line timeout"
has "$REPO/tests/boot-gate.sh" 'DeviceAllow=/dev/ttyS0 rw' \
    "the QEMU boot test's probe can reach the serial console under DevicePolicy=closed"

# Read the generated drop-ins, not the whole build script: build_iso asserts
# these exact lines too, and a grep over the whole file would pass on the
# assertion even if the build stopped writing the unit.
nm_dropin=$(heredoc 'NetworkManager.service.d/10-copper-iwd.conf')
iwd_dropin=$(heredoc 'iwd.service.d/10-copper-firstboot.conf')
state_dropin=$(heredoc 'iwd.service.d/20-copper-state.conf')

block_line "$nm_dropin" 'Wants=dbus.service iwd.service' \
    "NetworkManager wants iwd, so a failed iwd cannot fail NM"
block_hasnt "$nm_dropin" 'Requires=iwd.service' \
    "NetworkManager no longer requires iwd.service"
block_line "$nm_dropin" 'Requires=copper-firewall.service' \
    "NetworkManager requires the firewall so a failed load leaves the host offline"
block_line "$nm_dropin" 'After=dbus.service iwd.service copper-firstboot.service copper-firewall.service' \
    "NetworkManager starts after the bus, iwd, account creation and firewall"
block_line "$iwd_dropin" 'Wants=dbus.service' \
    "iwd wants the system bus"
block_line "$iwd_dropin" 'After=dbus.service copper-firstboot.service' \
    "iwd starts after the bus and account creation"
has "$BUILD" 'ln -sf /lib/systemd/system/iwd.service' \
    "iwd is enabled with copper.target"
has "$FIRSTBOOT" \
    'Before=copper-console.service copper-network.service iwd.service NetworkManager.service' \
    "the wizard runs before iwd and NetworkManager"
has "$BUILD" 'sockets.target.wants/$u' \
    "the D-Bus socket is activated for iwd and NetworkManager"

echo "iwd: missing state cannot kill the service again"

has "$BUILD" 'rm -f "$TGT/var/run"' \
    "the rootfs stage clears a cached compatibility link before package layers merge"
rootfs_stage_line=$(grep -n '^build_rootfs()' "$BUILD" | cut -d: -f1)
reset_link_line=$(grep -n 'rm -f "$TGT/var/run"' "$BUILD" | cut -d: -f1)
systemd_stage_line=$(grep -n '^build_systemd()' "$BUILD" | cut -d: -f1)
compat_link_line=$(grep -n 'ln -sfn /run "$TGT/var/run"' "$BUILD" | cut -d: -f1)
if [ -n "$rootfs_stage_line" ] && [ -n "$reset_link_line" ] &&
   [ -n "$systemd_stage_line" ] && [ -n "$compat_link_line" ] &&
   [ "$reset_link_line" -gt "$rootfs_stage_line" ] &&
   [ "$reset_link_line" -lt "$systemd_stage_line" ]; then
    ok "the cached compatibility link is reset before layers merge"
else
    bad "the cached compatibility link is reset before layers merge"
fi
has "$BUILD" 'ln -sfn /run "$TGT/var/run"' \
    "the image maps iwd's legacy /var/run socket path to /run"
has "$BUILD" 'cp -a "$TGT/var/run/." "$TGT/run/"' \
    "the image preserves staged runtime files when fixing /var/run"
if [ -n "$systemd_stage_line" ] && [ -n "$compat_link_line" ] &&
   [ "$compat_link_line" -gt "$systemd_stage_line" ]; then
    ok "the /var/run compatibility link is applied after package layers are staged"
else
    bad "the /var/run compatibility link is applied after package layers are staged"
fi

block_line "$state_dropin" 'StateDirectory=iwd' \
    "systemd recreates /var/lib/iwd even if tmpfiles did not run"
block_line "$state_dropin" 'StateDirectory=ead' \
    "systemd recreates /var/lib/ead for iwd's EAD state"
block_line "$state_dropin" 'StateDirectoryMode=0700' \
    "iwd's state directories stay private"
line "$TMPFILES" 'd /var/lib/iwd 0700 root root -' \
    "tmpfiles declares /var/lib/iwd with iwd's expected mode and owner"
line "$TMPFILES" 'd /var/lib/ead 0700 root root -' \
    "tmpfiles declares /var/lib/ead"
has "$BUILD" '$TGT/var/lib/iwd' \
    "the systemd stage creates /var/lib/iwd in the image"
has "$BUILD" '$TGT/var/lib/ead' \
    "the systemd stage creates /var/lib/ead in the image"
if grep -q '^messagebus:' "$PASSWD" \
   && grep -q '^messagebus:' "$GROUP" \
   && grep -q '^messagebus:' "$SHADOW"; then
    ok "messagebus exists in passwd, group and shadow for iwd's D-Bus"
else
    bad "messagebus exists in passwd, group and shadow for iwd's D-Bus"
fi

echo "iwd: the regulatory database reaches the firmware loader"

has "$BUILD" 'iputils-ping curl rfkill linux-firmware wireless-regdb' \
    "the ISO stages the broad Linux firmware and regulatory packages"
hasnt "$BUILD" 'rm -rf "$fw/ath9k_htc"' \
    "the build does not strip Qualcomm/Atheros USB firmware"
hasnt "$BUILD" '"$fw/rtwlwifi" "$fw/rtw88" "$fw/rtw89"' \
    "the build does not strip Realtek firmware"
hasnt "$BUILD" '"$fw/brcm"' \
    "the build does not strip Broadcom firmware"
hasnt "$BUILD" '"$fw/mediatek" "$fw/mrvl"' \
    "the build does not strip MediaTek or Marvell firmware"
hasnt "$BUILD" 'iwlwifi-*.ucode.zst' \
    "the build retains compressed Intel firmware variants"
hasnt "$BUILD" 'regulatory.db regulatory.db.p7s )' \
    "the stale-firmware sweep keeps regulatory.db"
has "$BUILD" 'lib/firmware/regulatory.db' \
    "the ISO asserts regulatory.db in /lib/firmware"
has "$BUILD" 'usr/lib/firmware/regulatory.db' \
    "the ISO asserts regulatory.db in /usr/lib/firmware"
has "$BUILD" 'no regulatory.db landed in either firmware root' \
    "the build fails when regulatory.db did not land"

echo "iwd: the kernel exposes the crypto iwd needs (af_alg)"

has "$BUILD" '--enable CRYPTO_USER_API_HASH --enable CRYPTO_USER_API_SKCIPHER' \
    "the kernel config enables the af_alg hash/skcipher userspace API iwd needs"
has "$BUILD" '--enable KEY_DH_OPERATIONS' \
    "the kernel config enables DH operations iwd needs for SAE/EAP"
has "$BUILD" '--enable CRYPTO_CMAC --enable CRYPTO_HMAC' \
    "the kernel config enables CMAC/HMAC iwd needs"
has "$BUILD" '--enable CRYPTO_AES' \
    "the kernel config enables AES iwd needs"
has "$BUILD" '--enable CRYPTO_SHA256' \
    "the kernel config enables SHA256 iwd needs"
has "$BUILD" 'CRYPTO_USER_API_HASH CRYPTO_USER_API_SKCIPHER' \
    "the kernel olddefconfig guard asserts iwd crypto survives"
has "$BUILD" 'kernel: crypto needed by iwd did not survive olddefconfig' \
    "the build fails loudly if iwd crypto is dropped"

echo "iwd: built-in wireless firmware reaches the initramfs"

has "$BUILD" 'python3 "$ROOT/wifi-firmware.py"' \
    "the initramfs build runs the firmware staging helper"
has "$BUILD" '--modinfo "$MODINFO"' \
    "the helper reads the freshly built kernel's modules.builtin.modinfo"
has "$BUILD" '--firmware-root "$TGT/lib/firmware"' \
    "the helper searches the rootfs /lib/firmware tree"
has "$BUILD" '--firmware-root "$TGT/usr/lib/firmware"' \
    "the helper also searches /usr/lib/firmware"
has "$BUILD" '--dest "$INITRD/lib/firmware"' \
    "the helper writes firmware into the initramfs"
has "$BUILD" 'require_wifi_firmware_payload "$INITRD/lib/firmware" "initramfs" --intel' \
    "the initramfs asserts the wireless firmware payload before packing"
has "$BUILD" 'require_wifi_firmware_payload "$TGT/lib/firmware" "iso" --intel' \
    "the ISO stage asserts the wireless firmware payload"
has "$BUILD" '--enable FW_LOADER_COMPRESS_XZ --enable FW_LOADER_COMPRESS_ZSTD' \
    "the kernel enables compressed firmware loading for Noble's .zst/.xz files"
has "$BUILD" 'FW_LOADER_COMPRESS_ZSTD ZSTD_DECOMPRESS XZ_DEC' \
    "the kernel config guard asserts the compressed firmware decompressors"
has "$BUILD" '--disable MAC80211_HWSIM --disable VIRT_WIFI' \
    "the kernel disables the simulated Wi-Fi drivers"

echo "iwd: a phone USB tether can appear after boot and get a DHCP lease"

TETHER_RULE="$REPO/iso/rootfs-overlay/etc/udev/rules.d/99-copper-usbnet.rules"
line "$TETHER_RULE" \
    'ACTION=="add", SUBSYSTEM=="net", ENV{DEVPATH}=="*usb*", TAG+="systemd", ENV{SYSTEMD_WANTS}+="copper-network.service"' \
    "a late USB net device re-triggers copper-network.service"
has "$BUILD" 'etc/udev/rules.d/99-copper-usbnet.rules' \
    "the ISO asserts the USB net hotplug rule is staged"
has "$BUILD" 'ENV{SYSTEMD_WANTS}+="copper-network.service"' \
    "the ISO verifies the hotplug rule still wants copper-network.service"
has "$BUILD" '--enable USB_NET_DRIVERS --enable USB_USBNET' \
    "the kernel enables the built-in USB networking framework"
has "$BUILD" '--enable USB_NET_CDC_NCM --enable USB_NET_RNDIS_HOST' \
    "the kernel enables CDC-NCM and RNDIS for phone USB tethering"
has "$BUILD" 'kernel: USB network support did not survive olddefconfig' \
    "the build fails loudly if built-in USB net drivers are dropped"

firmware_present() { # firmware_present <root> <relative-name>
    fp_root=$1 fp_rel=$2
    for fp_base in "$fp_root/lib/firmware" "$fp_root/usr/lib/firmware"; do
        for fp_suffix in "" .zst .xz; do
            if [ -s "$fp_base/$fp_rel$fp_suffix" ]; then
                return 0
            fi
        done
    done
    return 1
}

root=
if [ $# -gt 0 ]; then
    if [ "$1" != --root ] || [ $# -ne 2 ]; then
        echo "usage: $0 [--root DIR]" >&2
        exit 2
    fi
    root=$2
    [ -d "$root" ] || { echo "  FAIL  $root is not a directory"; exit 1; }

    echo "iwd: checking the staged tree at $root"
    if [ -L "$root/var/run" ] && [ "$(readlink "$root/var/run")" = /run ]; then
        ok "the staged image maps /var/run to /run for iwd's system bus"
    else
        bad "the staged image maps /var/run to /run for iwd's system bus"
    fi
    for rel in usr/libexec/iwd \
               usr/lib/systemd/system/iwd.service \
               usr/share/dbus-1/system-services/net.connman.iwd.service \
               usr/share/dbus-1/system.d/iwd-dbus.conf \
               etc/iwd/main.conf \
               etc/NetworkManager/conf.d/10-copper.conf \
               etc/systemd/system/NetworkManager.service.d/10-copper-iwd.conf \
               etc/systemd/system/iwd.service.d/10-copper-firstboot.conf \
               etc/systemd/system/iwd.service.d/20-copper-state.conf \
               etc/tmpfiles.d/99-copper.conf; do
        if [ -s "$root/$rel" ]; then
            ok "$rel is present in the staged tree"
        else
            bad "$rel is present in the staged tree" "$root/$rel is missing or empty"
        fi
    done
    if [ -x "$root/usr/libexec/iwd" ]; then
        ok "the staged iwd daemon is executable"
    else
        bad "the staged iwd daemon is executable" "$root/usr/libexec/iwd is not executable"
    fi
    line "$root/etc/iwd/main.conf" 'EnableNetworkConfiguration=false' \
        "the staged iwd does not manage IP/DNS"
    line "$root/etc/NetworkManager/conf.d/10-copper.conf" 'wifi.backend=iwd' \
        "the staged NetworkManager uses iwd"
    line "$root/etc/systemd/system/NetworkManager.service.d/10-copper-iwd.conf" \
        'Wants=dbus.service iwd.service' \
        "the staged NetworkManager drop-in still wants, not requires, iwd"
    line "$root/etc/systemd/system/NetworkManager.service.d/10-copper-iwd.conf" \
        'Requires=copper-firewall.service' \
        "the staged NetworkManager drop-in requires the Copper firewall"
    line "$root/etc/systemd/system/NetworkManager.service.d/10-copper-iwd.conf" \
        'After=dbus.service iwd.service copper-firstboot.service copper-firewall.service' \
        "the staged NetworkManager drop-in starts after the Copper firewall"
    if [ -x "$root/usr/bin/copper-hotspot-auth" ]; then
        ok "the staged hotspot authorization helper is executable"
    else
        bad "the staged hotspot authorization helper is executable" \
            "$root/usr/bin/copper-hotspot-auth is missing or not executable"
    fi
    line "$root/etc/systemd/system/iwd.service.d/20-copper-state.conf" \
        'StateDirectory=iwd' \
        "the staged iwd drop-in recreates /var/lib/iwd"
    line "$root/etc/systemd/system/iwd.service.d/20-copper-state.conf" \
        'StateDirectory=ead' \
        "the staged iwd drop-in recreates /var/lib/ead"
    line "$root/etc/udev/rules.d/99-copper-usbnet.rules" \
        'ACTION=="add", SUBSYSTEM=="net", ENV{DEVPATH}=="*usb*", TAG+="systemd", ENV{SYSTEMD_WANTS}+="copper-network.service"' \
        "the staged image re-runs copper-dhcp when a USB tether appears"
    if [ -d "$root/var/lib/iwd" ] && [ -d "$root/var/lib/ead" ]; then
        ok "the staged image has iwd and EAD state directories"
    else
        bad "the staged image has iwd and EAD state directories"
    fi
    for fw_name in regulatory.db regulatory.db.p7s \
        mediatek/WIFI_MT7922_patch_mcu_1_1_hdr.bin \
        mediatek/WIFI_RAM_CODE_MT7922_1.bin \
        mediatek/WIFI_MT7961_patch_mcu_1_2_hdr.bin \
        mediatek/WIFI_RAM_CODE_MT7961_1.bin \
        mediatek/WIFI_MT7961_patch_mcu_1a_2_hdr.bin \
        mediatek/WIFI_RAM_CODE_MT7961_1a.bin \
        rtw89/rtw8852b_fw-1.bin; do
        if firmware_present "$root" "$fw_name"; then
            ok "the staged image has $fw_name (raw, .zst or .xz)"
        else
            bad "the staged image has $fw_name (raw, .zst or .xz)"
        fi
    done
fi

if [ "$fails" -ne 0 ]; then
    echo "iwd-gate: $fails check(s) FAILED"
    exit 1
fi
echo "iwd-gate: all checks passed"
