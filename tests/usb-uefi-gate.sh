#!/usr/bin/env bash
# Boot the actual ISO through UEFI from an emulated USB device.
set -euo pipefail
iso=${1:-iso/out/copper.iso}
code=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
vars=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
for file in "$iso" "$code" "$vars"; do
    [ -r "$file" ] || { echo "Missing boot input: $file" >&2; exit 2; }
done
work=$(mktemp -d)
pid=
cleanup() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
    rm -rf "$work"
}
trap cleanup EXIT
cp "$vars" "$work/vars.fd"
qemu-system-x86_64 -machine q35 -accel tcg -m 3072 -smp 2 \
    -drive if=pflash,format=raw,readonly=on,file="$code" \
    -drive if=pflash,format=raw,file="$work/vars.fd" \
    -device qemu-xhci,id=xhci \
    -drive if=none,format=raw,readonly=on,file="$iso",id=media \
    -device usb-storage,bus=xhci.0,drive=media,bootindex=1 \
    -display none -serial "file:$work/serial.log" -monitor none -no-reboot \
    >"$work/qemu.log" 2>&1 &
pid=$!
deadline=$((SECONDS + ${USB_BOOT_TIMEOUT:-360}))
while [ "$SECONDS" -lt "$deadline" ] && kill -0 "$pid" 2>/dev/null; do
    if grep -q 'copper: handing over to systemd (PID 1)' "$work/serial.log" 2>/dev/null; then
        echo 'UEFI USB boot reached systemd handover'
        exit 0
    fi
    sleep 2
done
echo 'UEFI USB boot did not reach systemd handover' >&2
tail -n 60 "$work/qemu.log" "$work/serial.log" 2>/dev/null || :
exit 1
