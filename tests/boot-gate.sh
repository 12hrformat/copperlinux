#!/usr/bin/env bash
# boot-gate.sh -- boot the built ISO in QEMU and prove the machine comes up.
# Every other gate is structural or stubbed, so all can be green while the disc
# does not start: GRUB, kernel, initramfs, medium discovery, overlay and PID 1
# only exist together on the ISO.
# grub asserts the systemd initramfs handover and network; --serial proves the
# first-boot wizard gets a console; --systemd boots the same sole PID 1 directly.
# Uses KVM when usable, TCG otherwise; BOOT_TIMEOUT covers slow emulation.
#
#   tests/boot-gate.sh iso/out/copper.iso
#   tests/boot-gate.sh --serial iso/out/copper.iso
#   BOOT_TIMEOUT=600 tests/boot-gate.sh            # slow software emulation
#
# Exit: 0 booted, 1 did not, 2 usage or missing tool/ISO.

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
QEMU=${QEMU:-qemu-system-x86_64}
TIMEOUT=${BOOT_TIMEOUT:-300}
MEM=${BOOT_MEM:-1024}
CPUS=${BOOT_CPUS:-2}
MODE=grub
ISO=

usage() {
    cat <<'EOF'
boot-gate.sh -- boot a Copper ISO in QEMU and check it comes up

  tests/boot-gate.sh [--grub|--usb|--scsi|--serial|--systemd] [--timeout=N] [iso]

  --grub        boot through the disc's own GRUB (default)
  --usb         boot the ISO from an emulated xHCI USB mass-storage device
  --scsi        boot with persistence on an emulated LSI SAS SCSI disk
  --serial      boot kernel+initrd directly with ttyS0 as the console
  --systemd     boot kernel+initrd directly and watch systemd reach the Copper units
  --timeout=N   seconds to wait for a milestone (default 300, BOOT_TIMEOUT)

Environment:
  QEMU          the emulator to run (default qemu-system-x86_64)
  BOOT_TIMEOUT  deadline in seconds (default 300)
  BOOT_MEM      guest memory in MiB (default 1024)
  BOOT_CPUS     guest vCPUs (default 2)

Exit: 0 booted, 1 did not, 2 usage or missing tool/ISO.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --grub)     MODE=grub ;;
    --usb)      MODE=usb ;;
    --scsi)     MODE=scsi ;;
    --serial)   MODE=serial ;;
    --systemd)  MODE=systemd ;;
    --timeout=*) TIMEOUT=${1#*=} ;;
    --timeout)  shift; TIMEOUT=${1:-} ;;
    --help|-h)  usage; exit 0 ;;
    -*)         echo "boot-gate: unknown option $1" >&2; usage >&2; exit 2 ;;
    *)
        [ -z "$ISO" ] || { echo "boot-gate: more than one ISO given" >&2; exit 2; }
        ISO=$1
        ;;
    esac
    shift
done

[ -n "$ISO" ] || ISO=$REPO/iso/out/copper.iso
[ -f "$ISO" ] || {
    echo "boot-gate: no ISO at $ISO" >&2
    echo "  build one first: sudo bash iso/build.sh iso" >&2
    exit 2
}
command -v "$QEMU" >/dev/null 2>&1 || {
    echo "boot-gate: $QEMU is not installed (install qemu-system-x86)" >&2
    exit 2
}
case "$TIMEOUT" in
    ''|*[!0-9]*) echo "boot-gate: timeout must be a number of seconds" >&2; exit 2 ;;
esac
[ "$TIMEOUT" -gt 0 ] || { echo "boot-gate: timeout must be positive" >&2; exit 2; }

WORK=$(mktemp -d)
LOG=$WORK/serial.log
QEMU_PID=

say() { printf 'boot-gate: %s\n' "$*"; }
note_ok()  { printf '  ok   %s\n' "$1"; }
note_bad() { printf '  FAIL %s\n' "$1"; }

stop_qemu() {
    [ -n "$QEMU_PID" ] || return 0
    kill "$QEMU_PID" 2>/dev/null
    for _ in 1 2 3 4 5; do
        kill -0 "$QEMU_PID" 2>/dev/null || break
        sleep 1
    done
    kill -9 "$QEMU_PID" 2>/dev/null
    wait "$QEMU_PID" 2>/dev/null
    QEMU_PID=
}

cleanup() {
    stop_qemu
    rm -rf "$WORK"
}
trap cleanup EXIT
# Ctrl-C must exit so cleanup is not followed by grepping a deleted log.
trap 'exit 130' INT
trap 'exit 143' TERM

# Use KVM only when this user can open /dev/kvm; fall back quietly otherwise.
ACCEL=()
if [ -r /dev/kvm ] && [ -w /dev/kvm ] &&
   "$QEMU" -accel help 2>/dev/null | grep -qw kvm; then
    ACCEL=(-accel kvm -cpu host)
    ACCEL_NAME=kvm
else
    ACCEL=(-accel tcg,thread=multi)
    ACCEL_NAME=tcg
fi

# start_qemu <extra args...>
start_qemu() {
    : > "$LOG"
    "$QEMU" -m "$MEM" -smp "$CPUS" -no-reboot \
        -display none -serial stdio -monitor none \
        -audiodev driver=none,id=aud0 \
        -device intel-hda -device hda-duplex,audiodev=aud0 \
        "${ACCEL[@]}" "$@" </dev/null >"$LOG" 2>&1 &
    QEMU_PID=$!
}

# wait_for <extended-regex> <what> [unexpected extended-regex]
#   0 seen, 1 deadline, 2 the kernel panicked, 3 qemu exited, 4 unexpected wizard
wait_for() {
    local rx=$1 what=$2 unexpected=${3:-}
    local deadline=$((SECONDS + TIMEOUT))

    while [ "$SECONDS" -lt "$deadline" ]; do
        if grep -qE "$rx" "$LOG" 2>/dev/null; then
            return 0
        fi
        # A persistence gate must not sit for the full boot timeout after the
        # initramfs has already handed off to the interactive first-boot
        # wizard. QEMU's stdin is intentionally closed in CI, so there is no
        # human to answer that screen; its appearance means the expected
        # pre-handover persistence marker was missed.
        if [ -n "$unexpected" ] && grep -qE "$unexpected" "$LOG" 2>/dev/null; then
            say "$what was not found before the interactive first-boot wizard; ending this check"
            return 4
        fi
        if grep -qE 'Kernel panic|Attempted to kill init|not syncing:' \
                "$LOG" 2>/dev/null; then
            say "the kernel panicked while waiting for $what"
            return 2
        fi
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            say "QEMU exited while waiting for $what"
            return 3
        fi
        sleep 1
    done
    say "timed out after ${TIMEOUT}s waiting for $what"
    return 1
}

report() { # report <wait_for status> <description>
    case "$1" in
        0) note_ok "$2" ;;
        *) note_bad "$2" ;;
    esac
}

# The last console screenful says whether it stopped in GRUB, kernel or PID 1.
dump_log() {
    [ -s "$LOG" ] || { say "the serial console is empty"; return; }
    if [ "${DUMP_BEFORE_WIZARD:-0}" = 1 ]; then
        say "last 40 serial lines before the unanswered first-boot wizard:"
        sed -E '/Welcome to Copper Linux|Copper Linux  -  first boot setup/,$d' "$LOG" |
            tail -n 40 | sed 's/^/  | /'
        say "interactive wizard output omitted; CI has no input attached"
        return
    fi
    say "last 40 serial lines:"
    tail -n 40 "$LOG" | sed 's/^/  | /'
}

failed=0

say "booting $ISO in $MODE mode ($ACCEL_NAME, ${MEM}MiB, ${CPUS} vCPU, ${TIMEOUT}s)"

case "$MODE" in
grub)
# -boot d boots the disc; the NIC is explicit because build.sh asserts E1000.
# The skip lines only shorten the wait and are still reported as failures.
    command -v mkfs.ext4 >/dev/null 2>&1 || {
        echo "boot-gate: the default systemd service check needs mkfs.ext4" >&2
        exit 2
    }
    mkdir -p "$WORK/persist-root/upper/etc" \
             "$WORK/persist-root/upper/var/run/dbus" \
             "$WORK/persist-root/upper/etc/systemd/system/iwd.service.d"
    printf 'gate-user\nBoot Gate\n' > "$WORK/persist-root/upper/etc/copper-firstboot.done"
    : > "$WORK/persist-root/upper/var/run/dbus/stale-runtime-marker"
    # iwd's packaged unit sets DevicePolicy=closed. The kernel enforces that
    # device cgroup policy through BPF, so the probe's shell must be granted
    # the serial node explicitly or its echo exits 1 and iwd never reports.
    cat > "$WORK/persist-root/upper/etc/systemd/system/iwd.service.d/99-boot-gate.conf" <<'EOF'
[Service]
DeviceAllow=/dev/ttyS0 rw
ExecStartPost=/bin/sh -c 'echo copper: boot-gate iwd active > /dev/ttyS0'
ExecStopPost=/bin/sh -c 'echo copper: boot-gate iwd failed > /dev/ttyS0'
EOF
    truncate -s 128M "$WORK/boot-gate-persist.img"
    mkfs.ext4 -F -q -L COPPER -d "$WORK/persist-root" \
        "$WORK/boot-gate-persist.img" || {
        echo "boot-gate: could not seed the systemd service-check disk" >&2
        exit 1
    }
    start_qemu -cdrom "$ISO" -boot d -nic user,model=e1000 \
        -drive if=none,format=raw,file="$WORK/boot-gate-persist.img",id=gatepersist \
        -device virtio-blk-pci,drive=gatepersist

# The handover is stricter than any prompt: /init must find the medium.
    wait_for 'copper: handing over to systemd \(PID 1\)' "the initramfs handover"; rc=$?
    report "$rc" "GRUB, the kernel, the initramfs and the overlay reached PID 1"
    [ "$rc" -eq 0 ] || failed=1

    wait_for 'copper: system bus path is /var/run -> /run' \
        "the live overlay fixing the legacy D-Bus socket path"; rc=$?
    report "$rc" "the persistent overlay cannot mask iwd's system bus socket"
    [ "$rc" -eq 0 ] || failed=1

    wait_for 'copper: boot-gate iwd (active|failed)' \
        "the iwd startup result"; rc=$?
    if [ "$rc" -eq 0 ] && grep -q 'copper: boot-gate iwd active' "$LOG"; then
        note_ok "iwd started successfully under systemd"
    else
        note_bad "iwd started successfully under systemd"
        failed=1
    fi

# Without the handover, waiting another deadline only delays the report.
    if [ "$failed" -eq 0 ]; then
        wait_for 'copper(-[a-z]+)?: .*(is up, asking DHCP|no network interface|skipping DHCP)' \
            "the network setup"; rc=$?
# The skip lines mean the interface never came up, so they are failures; they
# just end the wait quickly. The prefix varies: busybox logs "copper:", while
# systemd's DHCP and lease units log as copper-dhcp:/copper-net:.
        if [ "$rc" -eq 0 ] && grep -qE 'copper(-[a-z]+)?: .*is up, asking DHCP' "$LOG"; then
            note_ok "systemd network service brought the emulated NIC up"
        else
            [ "$rc" -eq 0 ] && say "systemd reported no usable network interface"
            note_bad "systemd network service brought the emulated NIC up"
            failed=1
        fi
    fi
    ;;

# The kernel/initramfs are loaded directly so this gate isolates live-media
# discovery from firmware support for booting an ISO formatted USB device.
usb)
    command -v xorriso >/dev/null 2>&1 || {
        echo "boot-gate: --usb needs xorriso to extract the kernel" >&2
        exit 2
    }
    command -v mkfs.ext4 >/dev/null 2>&1 || {
        echo "boot-gate: --usb needs mkfs.ext4 for the persistence disk" >&2
        exit 2
    }
    truncate -s 128M "$WORK/usb-persist.img"
    mkfs.ext4 -F -q -L COPPER "$WORK/usb-persist.img" || {
        echo "boot-gate: could not prepare the COPPER persistence disk" >&2
        exit 1
    }
    xorriso -osirrox on -indev "$ISO" \
        -extract /boot/vmlinuz "$WORK/vmlinuz" \
        -extract /boot/initrd.img "$WORK/initrd.img" \
        >/dev/null 2>"$WORK/xorriso.err" || {
        say "could not extract the kernel and initrd from the ISO"
        sed 's/^/  | /' "$WORK/xorriso.err" >&2
        exit 1
    }

    start_qemu -kernel "$WORK/vmlinuz" -initrd "$WORK/initrd.img" \
        -append 'console=ttyS0,115200 rdinit=/init nosplash' \
        -device qemu-xhci,id=xhci \
        -drive if=none,format=raw,readonly=on,file="$ISO",id=usbmedia \
        -device usb-storage,bus=xhci.0,drive=usbmedia \
        -drive if=none,format=raw,file="$WORK/usb-persist.img",id=usbpersist \
        -device usb-storage,bus=xhci.0,drive=usbpersist \
        -nic user,model=e1000

# Persistence must be found on the second USB mass-storage device, while /init
# still excludes the USB device carrying the live ISO.
    wait_for 'persistent upper: /dev/sd[a-z] carries the COPPER label' \
        "the USB COPPER persistence disk"; rc=$?
    report "$rc" "the initramfs found and mounted the secondary USB persistence disk"
    [ "$rc" -eq 0 ] || failed=1

# The handover is stricter than any prompt: /init must find the medium.
    wait_for 'copper: handing over to systemd \(PID 1\)' "the initramfs handover"; rc=$?
    report "$rc" "xHCI USB storage, the initramfs and overlay reached PID 1"
    [ "$rc" -eq 0 ] || failed=1
    ;;
scsi)
    command -v xorriso >/dev/null 2>&1 || {
        echo "boot-gate: --scsi needs xorriso to extract the kernel" >&2
        exit 2
    }
    command -v mkfs.ext4 >/dev/null 2>&1 || {
        echo "boot-gate: --scsi needs mkfs.ext4 for the persistence disk" >&2
        exit 2
    }
    truncate -s 128M "$WORK/scsi-persist.img"
    mkfs.ext4 -F -q -L COPPER "$WORK/scsi-persist.img" || {
        echo "boot-gate: could not prepare the COPPER persistence disk" >&2
        exit 1
    }
    xorriso -osirrox on -indev "$ISO" \
        -extract /boot/vmlinuz "$WORK/vmlinuz" \
        -extract /boot/initrd.img "$WORK/initrd.img" \
        >/dev/null 2>"$WORK/xorriso.err" || {
        say "could not extract the kernel and initrd from the ISO"
        sed 's/^/  | /' "$WORK/xorriso.err" >&2
        exit 1
    }

    start_qemu -kernel "$WORK/vmlinuz" -initrd "$WORK/initrd.img" \
        -append 'console=ttyS0,115200 rdinit=/init nosplash' \
        -cdrom "$ISO" \
        -device mptsas1068,id=scsi \
        -drive if=none,format=raw,file="$WORK/scsi-persist.img",id=scsipersist \
        -device scsi-hd,bus=scsi.0,drive=scsipersist,wwn=0x5000c50000000001 \
        -nic user,model=e1000

    wait_for 'persistent upper: /dev/sd[a-z] carries the COPPER label' \
        "the SCSI COPPER persistence disk" 'Welcome to Copper Linux|Copper Linux  -  first boot setup'; rc=$?
    [ "$rc" -eq 4 ] && DUMP_BEFORE_WIZARD=1
    report "$rc" "the mptsas SAS1068 controller exposed the persistence disk"
    [ "$rc" -eq 0 ] || failed=1
    wait_for 'copper: handing over to systemd \(PID 1\)' "the initramfs handover"; rc=$?
    report "$rc" "SCSI persistence, the initramfs and overlay reached PID 1"
    [ "$rc" -eq 0 ] || failed=1
    ;;
serial)
    command -v xorriso >/dev/null 2>&1 || {
        echo "boot-gate: --serial needs xorriso to extract the kernel" >&2
        exit 2
    }
    xorriso -osirrox on -indev "$ISO" \
        -extract /boot/vmlinuz "$WORK/vmlinuz" \
        -extract /boot/initrd.img "$WORK/initrd.img" \
        >/dev/null 2>"$WORK/xorriso.err" || {
        say "could not extract the kernel and initrd from the ISO"
        sed 's/^/  | /' "$WORK/xorriso.err" >&2
        exit 1
    }

# ttyS0 is the only console; nosplash keeps Plymouth off the serial log.
    start_qemu -kernel "$WORK/vmlinuz" -initrd "$WORK/initrd.img" \
        -append 'console=ttyS0,115200 rdinit=/init nosplash' \
        -cdrom "$ISO" -nic user,model=e1000

    wait_for 'Welcome to Copper Linux' "the first-boot wizard"; rc=$?
    report "$rc" "the wizard started on a terminal (kernel, /init, overlay, console)"
    [ "$rc" -eq 0 ] || failed=1
    ;;
systemd)
# Boot the only init directly on serial, since a headless guest has no tty0.
    command -v xorriso >/dev/null 2>&1 || {
        echo "boot-gate: --systemd needs xorriso to extract the kernel" >&2
        exit 2
    }
    xorriso -osirrox on -indev "$ISO" \
        -extract /boot/vmlinuz "$WORK/vmlinuz" \
        -extract /boot/initrd.img "$WORK/initrd.img" \
        >/dev/null 2>"$WORK/xorriso.err" || {
        say "could not extract the kernel and initrd from the ISO"
        sed 's/^/  | /' "$WORK/xorriso.err" >&2
        exit 1
    }

    start_qemu -kernel "$WORK/vmlinuz" -initrd "$WORK/initrd.img" \
        -append 'console=ttyS0,115200 rdinit=/init nosplash systemd.show_status=1' \
        -cdrom "$ISO" -nic user,model=e1000

# The initramfs has one handover path: systemd is PID 1 on every boot.
    wait_for 'handing over to systemd \(PID 1\)' \
        "the initramfs handing over to systemd"; rc=$?
    report "$rc" "/init exec'd /lib/systemd/systemd as PID 1"
    [ "$rc" -eq 0 ] || failed=1

# Systemd starts the wizard as a unit, so wait for "Starting/Started", not its
# greeting: a busybox boot never prints these. Match the shipped unit NAME and
# Description, since noble wraps the name in colour escapes.
    if [ "$failed" -eq 0 ]; then
        wait_for 'copper-(firstboot|console)\.service.*Copper (first-boot wizard|console)' \
            "systemd starting the Copper units"; rc=$?
        report "$rc" "systemd started the Copper units (wizard/console)"
        [ "$rc" -eq 0 ] || failed=1
    fi
    ;;
esac

# A milestone can be seen and the machine dead a second later. Check again
# after a short pause so a later panic cannot slip through.
if [ "$failed" -eq 0 ]; then
    sleep 3
    if grep -qE 'Kernel panic|Attempted to kill init|not syncing:' "$LOG"; then
        note_bad "the kernel panicked after the milestones were seen"
        failed=1
    else
        note_ok "the guest was still alive after the milestones"
    fi
fi

if [ "$failed" -ne 0 ]; then
    dump_log
    echo "boot-gate: FAILED"
    exit 1
fi

stop_qemu
echo "boot-gate: the image booted"
exit 0
