#!/bin/sh
# config-gate.sh -- the image-wide choices are real switches, not prose.
# Copper ships systemd as its only init, plus shell and audio choices.
# Rootless and buildless: this gate reads the runtime contracts from source.
# Run: tests/config-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
fail=0

ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

has() {   # has <file> <literal> <description>
    if grep -qF -- "$2" "$REPO/$1" 2>/dev/null; then
        ok "$3"
    else
        bad "$3 (no '$2' in $1)"
    fi
}

hasre() { # hasre <file> <extended-regex> <description>
    if grep -qE -- "$2" "$REPO/$1" 2>/dev/null; then
        ok "$3"
    else
        bad "$3 (nothing matching /$2/ in $1)"
    fi
}

hasnt() { # hasnt <file> <literal> <description>
    if grep -qF -- "$2" "$REPO/$1" 2>/dev/null; then
        bad "$3 ('$2' is still in $1)"
    else
        ok "$3"
    fi
}

echo "config: the shipped defaults"
if grep -qx 'shell=bash' "$REPO/iso/rootfs-overlay/etc/copper.conf" 2>/dev/null; then
    ok "/etc/copper.conf defaults shell=bash"
else
    bad "/etc/copper.conf does not default shell=bash"
fi
if grep -qx 'audio=pulseaudio' "$REPO/iso/rootfs-overlay/etc/copper.conf" 2>/dev/null; then
    ok "/etc/copper.conf defaults audio=pulseaudio"
else
    bad "/etc/copper.conf does not default audio=pulseaudio"
fi
has iso/rootfs-overlay/etc/copper.conf 'shell=bash|zsh' \
    "/etc/copper.conf names the shell choices where a user reads them"
has iso/rootfs-overlay/etc/copper.conf 'audio=pulseaudio|pipewire' \
    "/etc/copper.conf names the audio choices where a user reads them"
has iso/build.sh 'network-manager wpasupplicant iwd iw dnsmasq-base nftables' \
    "the image stages Wi-Fi managers and hotspot DHCP/firewall support"
has iso/build.sh 'iputils-ping curl rfkill linux-firmware wireless-regdb' \
    "the image stages curl, rfkill, ping and the regulatory database"
has iso/build.sh 'sources.voidlinux.org/musl-1.2.5/musl-1.2.5.tar.gz' \
    "musl has an independent source mirror fallback"
has iso/build.sh 'a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4' \
    "musl downloads are verified against the pinned source checksum"
has iso/build.sh 'attempt_timeout=20' \
    "an unreachable musl source does not stall all fallback attempts"
has iso/rootfs-overlay/etc/sysctl.d/99-copper-ping.conf \
    'net.ipv4.ping_group_range = 0 2147483647' \
    "unprivileged ping is enabled without a setuid helper"
hasnt iso/build.sh 'regulatory.db regulatory.db.p7s )' \
    "the build does not delete regulatory.db from the firmware payload"
has iso/network/copper-wifi 'device wifi list ifname' \
    "the first-boot Wi-Fi menu can scan for networks"
has iso/network/copper-wifi 'device wifi connect' \
    "the first-boot Wi-Fi menu can connect to a network"
has iso/network/copper-wifi 'connection add type wifi' \
    "the first-boot Wi-Fi menu can create a hotspot profile"
has iso/network/copper-wifi '802-11-wireless.mode ap' \
    "the hotspot profile runs in AP mode"
has iso/network/copper-wifi 'nmcli --ask connection up uuid "$candidate_uuid"' \
    "the hotspot profile asks for its password on stdin after activating a candidate"
has iso/network/copper-wifi 'iwctl' \
    "the first-boot Wi-Fi menu also offers iwctl"
has iso/network/copper-wifi 'systemctl start NetworkManager' \
    "the Wi-Fi tool starts NetworkManager when it is inactive"
has iso/network/copper-wifi 'systemctl start iwd' \
    "iwctl starts iwd and waits for its service before opening"
has iso/build.sh 'EnableNetworkConfiguration=false' \
    "NetworkManager remains the only Wi-Fi IP and DNS manager"
has iso/build.sh 'StateDirectory=iwd' \
    "iwd creates its state directory even if tmpfiles does not run"
has iso/build.sh 'usr/bin/systemctl' \
    "the ISO build requires the systemctl client in the installed image"
has iso/rootfs-overlay/usr/share/applications/copper-wifi.desktop 'sudo /usr/bin/copper-wifi' \
    "the desktop exposes the Wi-Fi scan/connect/hotspot menu after login"
hasnt iso/rootfs-overlay/etc/skel/.bash_profile '/usr/bin/startxfce' \
    "tty1 autologin lands in a shell, not a desktop session"
has iso/systemd/copper-console.service '/usr/bin/copper-console' \
    "the console unit uses the autologin helper"
has iso/systemd/copper-console '/sbin/agetty --noclear --autologin' \
    "the wizard-created user is autologged in on tty1"
has iso/systemd/copper-console 'exec /sbin/agetty --noclear tty1 linux' \
    "the helper falls back to a login prompt before the wizard"
has iso/systemd/copper-console.service 'TTYVHangup=no' \
    "boot logs stay visible on tty1"
has iso/systemd/copper-firstboot.service 'TTYPath=/dev/console' \
    "the first-boot wizard uses the active console, including serial boot tests"
has iso/systemd/copper-firstboot.service 'Before=copper-console.service copper-network.service iwd.service NetworkManager.service serial-getty@ttyS0.service' \
    "network and login services start after first-user setup"
has iso/systemd/copper-console 'install -d -o "$uid" -g "$gid" -m 0700 "$runtime"' \
    "autologin prepares the user's private runtime directory for audio and sessions"
has iso/rootfs-overlay/etc/skel/.bash_profile 'XDG_RUNTIME_DIR=/run/user/$uid' \
    "login shells export the prepared per-user runtime directory"
if [ ! -e "$REPO/iso/rootfs-overlay/etc/copper-init" ]; then
    ok "the obsolete init selector is removed"
else
    bad "the obsolete init selector is removed"
fi

echo
echo "config: systemd is the only boot init"
has iso/boot/entries 'default|Copper Linux|' \
    "the boot menu has a default Copper entry"
hasnt iso/boot/entries 'copper.init=' \
    "the boot menu has no alternate-init switch"
has iso/build.sh 'ln -sf /lib/systemd/systemd "$TGT/sbin/init"' \
    "the build links systemd as PID 1"
has iso/build.sh 'build_systemd' "all bootable build paths stage systemd"
if [ ! -e "$REPO/iso/src-init/copper-init.c" ]; then
    ok "the retired init source is removed"
else
    bad "the retired init source is removed"
fi
if grep -q 'copper\.init=' "$REPO/iso/boot/entries"; then
    bad "the default boot entry still selects another init"
else
    ok "the default boot entry selects the sole systemd init"
fi

echo
echo "config: bootloader is a provider, not a hardcoded menu"
has iso/build.sh 'BOOTLOADER=${COPPER_BOOTLOADER:-grub}' \
    "the build selects its bootloader provider with an override"
has iso/build.sh 'bootloader_configure "$TGT"' \
    "the provider renders the menu into the staged tree"
has iso/build.sh 'bootloader_make_iso "$TGT" "$OUT/copper.iso" "$WORK"' \
    "the provider packages the boot media"
has iso/live/init '/boot/copper-media' \
    "the live init finds its medium without naming a bootloader"
has iso/bootloaders/grub/provider.sh 'bootloader_check()' \
    "the GRUB provider reads its own menu back off the disc"

echo
echo "config: /init hands off only to systemd"
has iso/live/init '/lib/systemd/systemd' "/init execs systemd at the merged-usr path"
has iso/live/init 'switch_root /mnt/merged /lib/systemd/systemd' "/init execs systemd as PID 1"
hasnt iso/live/init 'copper.init=' "/init has no alternate-init branch"
# The initramfs has no cat/grep/sed: a bare external command fails under
# 2>/dev/null, making the cmdline look empty. Use the read builtin.
has iso/live/init 'read -r cmdline < /proc/cmdline' \
    "the initramfs reads the command line with the read builtin"
hasnt iso/live/init 'cat /proc/cmdline' \
    "the initramfs does not call cat, which is not in it"

echo
echo "config: the wizard asks about the person, not the plumbing"
# First-boot users cannot choose plumbing before seeing the machine; defaults are still written.
for q in 'Which desktop, xfce, niri or hyprland?' 'Desktop [xfce]:' \
         'Which shell, bash or zsh?' 'Shell [bash]:' \
         'Which audio, pulseaudio or pipewire?' 'Audio [pulseaudio]:' \
         'Which init, busybox or systemd?' 'Init [busybox]:' 'Wi-Fi'; do
    hasnt iso/firstboot/copper-firstboot.c "$q" \
        "the wizard no longer asks: $q"
done
has iso/firstboot/copper-firstboot.c 'const char *shell_word = "bash";' \
    "the default shell is bash"
has iso/firstboot/copper-firstboot.c 'const char *audio_word = "pulseaudio";' \
    "the default audio server is PulseAudio"
hasnt iso/firstboot/copper-firstboot.c 'init_word' \
    "the wizard does not select or write an init"
has iso/firstboot/copper-firstboot.c 'write_file("/etc/copper-desktop", "xfce\n", 0644)' \
    "the default desktop marker is xfce"
has iso/firstboot/copper-firstboot.c '"shell=%s\n"' \
    "the wizard still writes shell= to /etc/copper.conf"
has iso/firstboot/copper-firstboot.c '"audio=%s\n"' \
    "the wizard still writes audio= to /etc/copper.conf"
has iso/firstboot/copper-firstboot.c '-s %s %s' \
    "adduser gets the default login shell"
has iso/firstboot/copper-firstboot.c 'create_user_direct_impl(user, shell_path, owned_gid)' \
    "the direct passwd writer gets the default login shell"
has iso/firstboot/copper-firstboot.c 'cp -a /etc/skel/.zshrc' \
    "the new home still gets .zshrc for later"
has iso/firstboot/copper-firstboot.c '"/etc/copper.conf %s/etc/"' \
    "persistence carries user settings to the next boot"

echo
echo "config: systemd owns login sessions"
has iso/build.sh 'for vt in tty2 tty3 tty4 tty5 tty6' \
    "the image enables additional visible text consoles"

echo
echo "config: both launchers read the audio= switch"
for f in iso/startniri.sh iso/startxfce.sh; do
    has "$f" 'copper_audio_backend' "$f selects the audio backend"
    has "$f" 'audio[[:space:]]*=' "$f reads the audio= key from /etc/copper.conf"
    has "$f" 'pipewire-0' "$f waits for the PipeWire graph socket"
    has "$f" 'wireplumber' "$f starts the PipeWire session manager"
    has "$f" 'pipewire-pulse' "$f starts the PulseAudio-protocol front end"
    has "$f" 'pulseaudio --start' "$f still starts PulseAudio when it is chosen"
    has "$f" 'COPPER_AUDIO' "$f keeps the COPPER_AUDIO=0 gate the tests use"
done

echo
echo "config: the mixer is raised, not just a server started"
has iso/rootfs-overlay/usr/bin/copper-audio 'cmd_init' \
    "copper-audio has an init that raises the mixer"
has iso/rootfs-overlay/usr/bin/copper-audio 'sset "$_n" 80% unmute' \
    "copper-audio unmutes and raises the playback controls"
has iso/rootfs-overlay/usr/bin/copper-audio '"$_alsactl" store' \
    "copper-audio stores the mixer state through the alsactl it found"
for f in iso/startniri.sh iso/startxfce.sh; do
    has "$f" 'copper-audio init' "$f raises the mixer after starting the server"
done

echo
echo "config: the server's own sink is unmuted, not just the ALSA card"
# cava reads the default sink's monitor: a muted or null sink means bars move
# with no sound, so copper-audio must talk to the server, not just the codec.
has iso/rootfs-overlay/usr/bin/copper-audio 'server_unmute' \
    "copper-audio has a server-side unmute step"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl get-default-sink' \
    "it reads the server's default sink"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-default-sink' \
    "it repoints the default when it landed on the null output"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-sink-mute' \
    "it unmutes the sink the clients actually use"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-sink-volume' \
    "it raises the sink volume, not just the codec's"
has iso/rootfs-overlay/usr/bin/copper-audio 'pulse_ready' \
    "it waits for the Pulse socket before talking to the server"
has iso/build.sh 'for p in pulseaudio-utils; do' \
    "the gui stage requires pactl, so the unmute can run"
has iso/build.sh 'usr/bin/pactl' \
    "the gui stage asserts pactl landed in the tree"

echo
echo "config: the pulse graph finds hardware without udev"
# No udev daemon runs by default, so the stock detector hands every client the
# null sink; module-detect reads /proc/asound/devices and creates a real sink/source.
has iso/rootfs-overlay/etc/pulse/default.pa 'load-module module-detect' \
    "Copper's pulse config uses the detector that works with no udev"
hasnt iso/rootfs-overlay/etc/pulse/default.pa 'load-module module-udev-detect' \
    "the stock udev-only detector is not used"
has iso/build.sh 'etc/pulse/default.pa' \
    "the gui stage restores Copper's pulse config after the package lands"
has iso/build.sh 'for p in pavucontrol; do' \
    "the gui stage requires pavucontrol"
has iso/build.sh 'usr/bin/pavucontrol' \
    "the mixer shortcut's program is asserted in the image"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-default-source' \
    "it repoints the default source off a monitor/null device"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-source-mute' \
    "it unmutes the microphone"
has iso/rootfs-overlay/usr/bin/copper-audio 'pactl set-source-volume' \
    "it raises the microphone level"

echo
echo "config: VMware keeps its 3D renderer"
# niri refuses software EGL renderers. Forcing llvmpipe on a VMware machine that
# already has a render node leaves a live Wayland socket with nothing drawn.
has iso/startniri.sh 'niri ignores llvmpipe' \
    "the launcher says why the VMware render node is kept"
hasnt iso/startniri.sh 'if [ "$vmware" = 1 ] ||' \
    "VMware detection no longer switches on software rendering"

echo
echo "config: AppImages can mount themselves"
# AppImage runtimes need /dev/fuse and libfuse.so.2 plus a setuid helper;
# without either side the error is "Fuse not installed".
has iso/build.sh 'FUSE_FS' "the kernel config enables FUSE_FS"
has iso/live/init 'mknod /dev/fuse c 10 229' \
    "the live init makes /dev/fuse even if devtmpfs came up late"
has iso/live/init 'chmod 666 /dev/fuse' \
    "the fallback /dev/fuse node is writable by the logged-in user"
has iso/live/init 'chmod 666 /mnt/merged/dev/fuse' \
    "the merged root's /dev/fuse is writable too"
has iso/build.sh 'for p in libfuse2t64 libfuse2; do' \
    "the gui stage probes both names of libfuse.so.2"
has iso/build.sh 'for p in fuse; do' \
    "the gui stage requires fusermount from the fuse package"
has iso/build.sh 'chmod 4755 "$TGT/bin/fusermount"' \
    "fusermount is setuid so a non-root user can mount an AppImage"
has iso/build.sh 'bin/fusermount' \
    "the gui stage asserts fusermount landed in the tree"
has iso/build.sh 'ln -s ../../bin/fusermount' \
    "the /usr/bin spelling reaches the same helper"
has iso/build.sh 'ln -s ../usr/bin/bash "$TGT/bin/bash"' \
    "the gui stage links /bin/bash for AppRun shebangs"
has iso/build.sh 'usr/bin/bash bin/bash' \
    "the gui stage asserts the /bin/bash link landed"

echo
echo "config: loopback is up for local-only services"
# The kernel leaves lo administratively down. Anything binding 127.0.0.1 then
# fails with EADDRNOTAVAIL (the OpenCode server did on a live niri session).
has iso/live/init 'ip link set lo up' \
    "the live init raises lo before either init takes over"
has iso/systemd/copper-dhcp 'ip link set dev lo up' \
    "the system network helper raises loopback"

echo
echo "config: GTK's fallback names themes that exist"
has iso/rootfs-overlay/etc/gtk-3.0/settings.ini 'gtk-theme-name = ' \
    "the overlay supplies a GTK theme fallback"
has iso/rootfs-overlay/etc/gtk-3.0/settings.ini 'gtk-icon-theme-name = ' \
    "the overlay supplies an icon theme fallback"
has iso/rootfs-overlay/etc/gtk-3.0/settings.ini 'gtk-cursor-theme-name = ' \
    "the overlay supplies a cursor theme fallback"
hasnt iso/rootfs-overlay/etc/gtk-3.0/settings.ini 'Yaru' \
    "the fallback does not name a theme Copper does not ship"
# A name that is not on the image is worse than no fallback: GTK/Electron reads
# this file before XSETTINGS answers and a missing theme is a renderer SIGSEGV.
# The build checks it against the staged tree; check it against the overlay too
# so a stale package-provided name cannot pass here and fail a cold build.
gtk_theme=$(sed -n 's/^gtk-theme-name[[:space:]]*=[[:space:]]*//p' \
    "$REPO/iso/rootfs-overlay/etc/gtk-3.0/settings.ini" | head -n 1)
if [ -n "$gtk_theme" ] \
   && [ -d "$REPO/iso/rootfs-overlay/usr/share/themes/$gtk_theme" ]; then
    ok "the GTK fallback theme '$gtk_theme' ships in the overlay"
else
    bad "the GTK fallback theme '${gtk_theme:-none}' is not in the overlay"
fi
has iso/build.sh 'usr/share/$kind/$name' \
    "the build checks each GTK fallback name against the staged tree"
has iso/build.sh '-extract /etc/gtk-3.0/settings.ini' \
    "the build reads the GTK fallback back off the disc"

echo
echo "config: the build ships configured shells and audio services"
has iso/build.sh 'for p in zsh; do' "the gui stage requires an installable zsh"
has iso/build.sh 'for p in pipewire; do' "the gui stage requires pipewire"
has iso/build.sh 'for p in pipewire-pulse; do' "the gui stage requires pipewire-pulse"
has iso/build.sh 'for p in wireplumber; do' "the gui stage requires wireplumber"
has iso/build.sh 'for p in alsa-utils; do' "the gui stage requires alsa-utils"
has iso/build.sh 'usr/bin/amixer usr/sbin/alsactl usr/bin/speaker-test' \
    "the gui stage asserts the mixer tools where alsa-utils puts them"
has iso/build.sh 'ln -s ../../bin/zsh "$TGT/usr/bin/zsh"' \
    "the gui stage creates /usr/bin/zsh, which only zsh's postinst would"
has iso/rootfs-overlay/usr/bin/copper-audio '/usr/sbin/alsactl' \
    "copper-audio finds alsactl in /usr/sbin"
has iso/build.sh 'chmod 0755 "$TGT/usr/bin/copper-audio"' \
    "the rootfs stage makes copper-audio executable"
hasre iso/build.sh 'usr/bin/zsh usr/bin/pipewire usr/bin/pipewire-pulse' \
    "the gui stage asserts the audio and shell binaries in the tree"
hasre iso/build.sh '^build_unified' "the unified stage exists"
has iso/build.sh 'readlink "$TGT/sbin/init")' \
    "the unified stage asserts systemd is PID 1"
has iso/build.sh 'make_merged_usr_bridge "$TGT"' \
    "the unified stage keeps the systemd payload reachable"
hasre iso/build.sh '^  unified\)' "the unified stage is dispatachable"
hasre iso/build.sh 'systemd is Copper.s only init' "every bootable build includes systemd"

echo
echo "config: the wizard and /init agree where the writable layer lives"
# Two files that are never compiled together decide where persistence keeps its
# files: /init points overlayfs at <disk>/upper, and the wizard copies the
# answers into that same directory. One side renaming it is silent -- the disk
# mounts, the overlay is empty, and the wizard asks everything again.
has iso/live/init 'upperdir=/mnt/upper/upper' \
    "live init points the overlay upper at the disk's upper/ directory"
has iso/live/init 'Only a child partition may be persistence.' \
    "live init may use a labeled persistence partition beside the boot medium"
has iso/live/init '/bin/busybox readlink -f "$cand"' \
    "live init resolves a COPPER by-label link before protecting the boot disk"
has tests/persist.sh 'a sibling partition on the USB boot stick can be a persistence upper' \
    "persistence tests cover a same-stick COPPER data partition"
has iso/firstboot/copper-firstboot.c 'on the boot USB' \
    "the first-boot message explains same-stick persistence setup"
has iso/firstboot/copper-firstboot.c '#define PERSIST_UPPER_SUBDIR "upper"' \
    "the wizard carries the answers into that same upper/ directory"

echo
echo "config: the PPA stages survive a flapping Launchpad"
# Launchpad answers 503 intermittently and apt-get update can still exit 0,
# so retry until the pinned package has a real candidate or CI goes red.
hasre iso/build.sh '^apt_update_for\(\)' "there is a shared PPA-ready retry helper"
has iso/build.sh "apt-cache \"\$@\" policy \"\$pkg\"" \
    "the helper checks for a real candidate, not just apt's exit status"
has iso/build.sh 'policy=$(apt-cache "$@" policy "$pkg" 2>/dev/null) || policy=' \
    "the candidate probe captures first, avoiding the SIGPIPE trap"
has iso/build.sh 'policy=$(apt-cache "${GOPT[@]}" policy "$1" 2>/dev/null) || return 1' \
    "the GUI package probe captures apt output before grep"
has iso/build.sh 'CC=gcc CFLAGS="-O2 -Wno-error=incompatible-pointer-types" LDFLAGS=' \
    "sudo builds with the host glibc toolchain, not the exported musl toolchain"
has iso/build.sh 'Acquire::Retries=5' \
    "each index fetch gets its own retries too"
has iso/build.sh 'download attempt $dltry failed' \
    "a failed .deb fetch is retried, not fatal on the first 503"
has iso/build.sh 'apt_update_for niri' \
    "apt_update_for niri is used by its stage"
hasnt iso/build.sh 'apt-get "\$\{AOPT\[@\]\}" update -qq' \
    "no PPA stage trusts a bare apt-get update"

echo
echo "config: the private Noble apt indexes list one suite per line"
# One-line sources.list entries take exactly one distribution. Writing
# "noble noble-updates noble-security" made apt treat the latter two as
# component names and skip them with only a warning, so the GUI stage resolved
# release-pocket packages older than the systemd stage's updates.
has iso/build.sh 'noble_apt_sources()' \
    "the Noble apt source has one shared writer"
has iso/build.sh 'noble_apt_sources "$GA/sources.list.d/noble.list"' \
    "the GUI stage writes its Noble sources through the shared writer"
has iso/build.sh 'noble_apt_sources "$HA/etc/apt/sources.list.d/noble.list"' \
    "the Niri stage writes its Noble sources through the shared writer"
has iso/build.sh 'deb http://archive.ubuntu.com/ubuntu noble main universe restricted multiverse' \
    "the Noble sources include the release pocket"
has iso/build.sh 'deb http://archive.ubuntu.com/ubuntu noble-updates main universe restricted multiverse' \
    "the Noble sources include noble-updates on its own line"
has iso/build.sh 'deb http://archive.ubuntu.com/ubuntu noble-security main universe restricted multiverse' \
    "the Noble sources include noble-security on its own line"
hasnt iso/build.sh 'noble noble-updates noble-security' \
    "no one-line source packs several Noble suites into its distribution field"

echo
echo "config: package stages discard stale cached .debs before downloading"
# A restored iso/work cache keeps apt archive directories from earlier runs.
# When a package splits (linux-firmware -> linux-firmware-*), unpacking the
# old .deb next to the newly resolved ones makes their payloads collide.
has iso/build.sh 'rm -rf "$DG"; mkdir -p "$DG/partial"' \
    "the GUI stage clears its cached apt archive directory before downloading"
has iso/build.sh 'rm -rf "$DH"; mkdir -p "$DH/partial"' \
    "the Niri stage clears its cached apt archive directory before downloading"

echo
echo "config: build_iso strips privilege bits from desktop payload files"
# Ingot normalises payload modes when it installs them. build_iso unpacks the
# same pinned archives directly, and ml4w-extra-runtime ships a setgid-root
# camel-lock-helper-1.2, so those bits must be cleared before copying to the
# image; otherwise verify_rootfs_privileges rightly refuses to ship it.
strip_line=$(grep -nF 'find "$stage" "$desktop_stage" -type f \( -perm /6000 \) -exec chmod a-s {} +' "$REPO/iso/build.sh" | head -n1 | cut -d: -f1)
payload_copy_line=$(grep -nF 'cp -a -n "$stage"/. "$TGT"/' "$REPO/iso/build.sh" | head -n1 | cut -d: -f1)
if [ -n "$strip_line" ] && [ -n "$payload_copy_line" ] && [ "$strip_line" -lt "$payload_copy_line" ]; then
    ok "build_iso strips setuid/setgid from payload files before copying them"
else
    bad "build_iso strips setuid/setgid from payload files before copying them (strip '$strip_line', copy '$payload_copy_line')"
fi

echo
echo "config: CI builds and boots the systemd-only image"
has .github/workflows/build-iso.yml 'sudo bash iso/build.sh unified' \
    "the workflow builds the unified tree"
has .github/workflows/build-iso.yml 'mode: [grub, uefi-usb, usb, scsi, serial, systemd]' \
    "the workflow boots the systemd half of the image"
has .github/workflows/build-iso.yml 'tests/boot-gate.sh "--$MODE"' \
    "each boot mode, including systemd, runs boot-gate"
has .github/workflows/build-iso.yml 'name: copper-iso' \
    "the workflow uploads the image as copper-iso"
upload_line=$(grep -nF -- '- name: Upload copper.iso' \
    "$REPO/.github/workflows/build-iso.yml" | cut -d: -f1)
boot_line=$(grep -nE '^  boot:$' \
    "$REPO/.github/workflows/build-iso.yml" | cut -d: -f1)
boot_needs=$(awk '/^  boot:$/{f=1;next} f&&/^  [A-Za-z]/{exit} f' \
    "$REPO/.github/workflows/build-iso.yml")
if [ -n "$upload_line" ] && [ -n "$boot_line" ] && [ "$upload_line" -lt "$boot_line" ] \
   && printf '%s\n' "$boot_needs" | grep -qx '    needs: build'; then
    ok "the ISO uploads before any boot mode, including SCSI, can fail"
else
    bad "the ISO upload does not precede the SCSI gate"
fi
if grep -qF 'name: copper-iso-systemd' "$REPO/.github/workflows/build-iso.yml"; then
    bad "the workflow still uploads a second, separately-swapped ISO"
else
    ok "there is no second, separately-swapped ISO"
fi

echo
echo "config: the test driver stops where the wizard does"
for q in 'Which desktop, xfce, niri or hyprland?' \
         'Which shell, bash or zsh?' \
         'Which audio, pulseaudio or pipewire?' \
         'Which init, busybox or systemd?'; do
    hasnt tests/firstboot-drive.py "$q" \
        "the driver does not wait for: $q"
done
has tests/firstboot-drive.py 'Timezone, e.g. Europe/London' \
    "the driver ends at the last question the wizard asks"
has tests/account.sh 'records shell=bash' "the account test checks the default shell"
has tests/account.sh 'records audio=pulseaudio' "the account test checks the default audio"
has tests/account.sh 'records xfce (the default)' "the account test checks the default desktop"
has tests/shutdown-gate.sh 'systemctl --no-block' "the shutdown wrapper targets systemd"
has tests/boot-gate.sh 'systemd.show_status=1' "the boot gate starts systemd directly"
has tests/boot-gate.sh '--usb' "the boot gate covers USB mass-storage boot"
has tests/boot-gate.sh '--scsi' "the boot gate covers SCSI persistence discovery"
has iso/build.sh '--enable FUSION --enable FUSION_SAS' \
    "the kernel build enables Fusion MPT and its SAS1068 driver"
has tests/boot-gate.sh 'mptsas1068,id=scsi' \
    "the SCSI boot gate uses a SAS1068 controller"
has tests/boot-gate.sh 'wwn=0x5000c50000000001' \
    "the emulated SAS disk has a discoverable WWN"
has tests/boot-gate.sh 'the interactive first-boot wizard; ending this check' \
    "the SCSI gate stops waiting when an unanswered first-boot screen appears"
has tests/boot-gate.sh 'qemu-xhci' "the USB boot gate supplies an xHCI controller"
has tests/boot-gate.sh 'mkfs.ext4 -F -q -L COPPER' \
    "the USB boot gate prepares a labeled persistence disk"
has tests/boot-gate.sh 'the initramfs found and mounted the secondary USB persistence disk' \
    "the USB boot gate requires persistence discovery before handover"
has tests/boot-gate.sh 'handing over to systemd' \
    "the USB boot gate requires the normal systemd PID 1 handover"
has iso/live/init '/bin/busybox mdev -s' \
    "live-media discovery populates device nodes before scanning"
has iso/live/init 'while [ "$attempt" -le 30 ]' \
    "live-media discovery retries for a bounded 30 attempts"
has iso/live/init '/bin/busybox --install -s /bin' \
    "the rescue shell has commands linked for direct use"
has iso/build.sh 'CAT LS CP MV RM MKDIR FIND STAT DF DU FREE PS TOP KILL' \
    "BusyBox builds diagnostic and recovery commands for the rescue shell"
# noble prints "Starting <unit> - <Description>..." with colour escapes, not
# "Starting Copper ..."; wait for the shipped unit names/descriptions.
has tests/boot-gate.sh 'copper-(firstboot|console)\.service' \
    "the boot gate waits for the shipped systemd unit names"
has iso/systemd/copper-firstboot.service 'Description=Copper first-boot wizard' \
    "the wizard unit carries the description the boot gate waits for"

echo
echo "config: the ISO read-back agrees with the unified power wrapper"
# power_links points every power name at the wrapper on both flavours, so the
# disc check must expect the wrapper, not an applet link, on busybox too.
has iso/build.sh 'systemd is PID 1, power commands are right' \
    "the ISO verifies systemd power and login commands"

echo
if [ "$fail" -ne 0 ]; then
    echo "config: FAILED"
    exit 1
fi
echo "config: every switch agrees with itself"
