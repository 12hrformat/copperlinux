#!/usr/bin/env bash
# Run this branch's tests, and be honest about which ones did not run.
# Root gates exercise real namespaces, sockets and chroots; the rest are
# stubbed or static, and each gate below is named with why it may skip.
# A past known-failure list was deleted when the port landed; red is red.
# boot-gate.sh needs a built ISO and QEMU, so CI runs it beside the build.
# Run as root:  sudo tests/branch-gate.sh
# Non-root runs smoke.sh only, and says so.

set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 1

ROOT=0
[ "$(id -u)" -eq 0 ] && ROOT=1

pass=0
fail=0
skip=0

# check <label> <ok|bad|skipped> [detail]
# Every status needs an arm or the test silently vanishes from the summary.
record() {
    case "$2" in
        ok)    printf '  PASS       %-24s %s\n' "$1" "${3:-}" ; pass=$((pass + 1)) ;;
        bad)   printf '  FAIL       %-24s %s\n' "$1" "${3:-}" ; fail=$((fail + 1)) ;;
        skipped)
                printf '  SKIPPED    %-24s %s\n' "$1" "${3:-}"
                printf '             (not run, and not counted as passing)\n'
                skip=$((skip + 1)) ;;
        *)     printf '  FAIL       %-24s unknown status: %s\n' "$1" "$2" ; fail=$((fail + 1)) ;;
    esac
}

echo "=== branch: $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
echo "=== uid $(id -u)"


# ---------------------------------------------------------------------------
echo
echo "--- tests/startxfce-gate.sh: the startxfce launcher ---"
# A real gate; each missing piece names itself and returns its own exit code.
if [ "$ROOT" -ne 1 ]; then
    record startxfce-gate.sh skipped "needs root for the socket stubs"
elif out=$(bash tests/startxfce-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record startxfce-gate.sh ok "$n checks"
else
    record startxfce-gate.sh bad "a startxfce check failed"
# Report failures in full: capping at N lines hides failures after N passes.
    printf '%s\n' "$out" | grep -E '^  FAIL|^        ' | sed 's/^/    /'
    oks=$(printf '%s\n' "$out" | grep -cE '^  ok' || true)
    printf '    (%s checks passed; the failures are the lines above)\n' "$oks"
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/xprobe-gate.sh: the real xprobe binary vs a synthetic X server ---"
# Compiles the real xprobe and asserts its 0/1/2/3 exit-code contract; needs a
# C compiler and python3, and skips cleanly where neither exists.
if out=$(bash tests/xprobe-gate.sh 2>&1); then
    case "$out" in
        *SKIPPED*)
            record xprobe-gate.sh skipped "no C compiler on this host" ;;
        *)
            n=$(printf '%s' "$out" | grep -c '^  ok' || true)
            record xprobe-gate.sh ok "$n checks" ;;
    esac
else
    record xprobe-gate.sh bad "a real-xprobe check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^        ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/startniri-gate.sh: the niri launcher ---"
# Stubbed compositor and private paths keep this off the host's session; one
# case needs python3 to bind a real socket and skips without it.
if ! command -v python3 >/dev/null 2>&1; then
    record startniri-gate.sh skipped "no python3 on this host"
elif out=$(sh tests/startniri-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record startniri-gate.sh ok "$n checks"
else
    record startniri-gate.sh bad "a niri launcher check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^        ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/starthyprland-gate.sh: the Hyprland launcher ---"
# Stubbed compositor and private paths; the exit-code contract is the thing
# under test, since a script branching on 20/21/22/23 breaks silently.
if out=$(sh tests/starthyprland-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record starthyprland-gate.sh skipped "$n checks ran; $ns skipped (no python3 to bind a seatd socket)"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record starthyprland-gate.sh ok "$n checks"
    fi
else
    record starthyprland-gate.sh bad "a hyprland launcher check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^        ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/bootloader-gate.sh: shared entries and the provider hooks ---"
# Buildless: renders the shipped provider and reads the build wiring.
if out=$(sh tests/bootloader-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^ok' || true)
    record bootloader-gate.sh ok "$n checks"
else
    record bootloader-gate.sh bad "a bootloader provider check failed"
    printf '%s\n' "$out" | grep -E '^FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/plymouth-gate.sh: the splash switches and the daemon's argv ---"
# Reads the shipped entries and units; checks a real plymouthd only if present.
if out=$(sh tests/plymouth-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^skip' || true)
    if [ "$ns" -gt 0 ]; then
        record plymouth-gate.sh skipped "$n checks ran; $ns skipped (no plymouthd/strings here)"
        printf '%s\n' "$out" | grep '^skip' | sed 's/^/    /'
    else
        record plymouth-gate.sh ok "$n checks"
    fi
else
    record plymouth-gate.sh bad "a splash check failed"
    printf '%s\n' "$out" | grep -E '^FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/account-gate.sh: proves tests/account.sh catches real bugs ---"
if [ "$ROOT" -ne 1 ]; then
    record account-gate.sh skipped "needs root; CI runs it with sudo"
elif out=$(bash tests/account-gate.sh 2>&1); then
    record account-gate.sh ok "all three sabotages proved"
else
# All three sabotages apply now; there is nothing left to classify.
    record account-gate.sh bad "exit $?"
    printf '%s\n' "$out" | tail -15 | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
# ---------------------------------------------------------------------------
echo
echo "--- tests/persist.sh: the wizard's disk choice for persistence ---"
if [ "$ROOT" -ne 1 ]; then
    record persist.sh skipped "needs root for the mount namespace"
elif out=$(bash tests/persist.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^ok' || true)
    record persist.sh ok "$n checks"
else
    record persist.sh bad "a persistence check failed"
# Keep the whole transcript: a death before the FAIL line is the reason.
    printf '%s\n' "$out" | tail -60 | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/shutdown-gate.sh: shutdown maps flags onto the right applet ---"
# Root for the mount namespace; `shutdown -r now` must reboot, not power off.
if [ "$ROOT" -ne 1 ]; then
    record shutdown-gate.sh skipped "needs root for the mount namespace"
elif out=$(bash tests/shutdown-gate.sh 2>&1); then
    if printf '%s' "$out" | grep -q '^skip:'; then
        record shutdown-gate.sh skipped "no private mount namespace"
    else
        n=$(printf '%s' "$out" | grep -c '^ok' || true)
        record shutdown-gate.sh ok "$n checks"
    fi
else
    record shutdown-gate.sh bad "a shutdown-wrapper check failed"
    printf '%s\n' "$out" | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/ingot-gate.sh: ingot against a fake Pages repo ---"
# Needs python3/wget/tar; installs into a scratch root, never the live tree.
if out=$(bash tests/ingot-gate.sh 2>&1); then
    record ingot-gate.sh ok "all ingot checks passed"
else
    nfail=$(printf '%s\n' "$out" | grep -c '^  FAIL ' || true)
    record ingot-gate.sh bad "exit $? with $nfail failed assertions"
    printf '%s\n' "$out" | grep -E '^  FAIL |^    summary' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/ingot-security-gate.sh: ingot destructive-path regressions ---"
# Same fake-repo model, aimed at shared ownership, traversal, tar modes and JSON.
if out=$(bash tests/ingot-security-gate.sh 2>&1); then
    record ingot-security-gate.sh ok "all ingot security checks passed"
else
    nfail=$(printf '%s\n' "$out" | grep -c '^  FAIL ' || true)
    record ingot-security-gate.sh bad "exit $? with $nfail failed assertions"
    printf '%s\n' "$out" | grep -E '^  FAIL |^    summary' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/copperinstaller-gate.sh: archinstall-shaped users, Ingot packages ---"
# Scratch root and fake helpers: no host accounts, no network, no Arch tooling.
if out=$(sh tests/copperinstaller-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record copperinstaller-gate.sh ok "$n checks"
else
    record copperinstaller-gate.sh bad "a copperinstaller check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/iwd-gate.sh: the iwd stack can start and hand Wi-Fi to NM ---"
# Rootless and buildless: reads the build wiring, the launcher and the config.
if out=$(sh tests/iwd-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record iwd-gate.sh ok "$n checks"
else
    record iwd-gate.sh bad "an iwd runtime check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^        ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/systemd-gate.sh: the systemd PID-1 swap, structurally ---"
# Root: chroots into the staged tree so ExecStart resolves as at boot. Runs the
# real build_systemd with apt/dpkg stubbed; structural, not a boot claim.
if [ "$ROOT" -ne 1 ]; then
    record systemd-gate.sh skipped "needs root to chroot for the unit check"
elif out=$(bash tests/systemd-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record systemd-gate.sh skipped "$n checks ran; $ns skipped (not a passing unit-parse run)"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record systemd-gate.sh ok "$n checks (structural -- not a boot)"
    fi
else
    record systemd-gate.sh bad "a systemd-migration check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/systemd-gate-sabotage.sh: prove that gate can go red ---"
# Nine planted defects, one at a time, must each be caught; needs root.
if [ "$ROOT" -ne 1 ]; then
    record systemd-gate-sabotage.sh skipped "needs root to chroot for the unit check"
elif out=$(bash tests/systemd-gate-sabotage.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record systemd-gate-sabotage.sh ok "$n sabotages, all caught"
else
    record systemd-gate-sabotage.sh bad "the gate missed a planted defect"
    printf '%s\n' "$out" | grep -E '^  FAIL|^BROKEN' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/persist-sabotage.sh: prove the persistence gate can go red ---"
# persist.sh asserts decisions, not devices; this plants 15 wrong decisions
# in the wizard and requires the gate to catch each. Needs root.
if [ "$ROOT" -ne 1 ]; then
    record persist-sabotage.sh skipped "needs root for the mount namespace"
elif out=$(bash tests/persist-sabotage.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record persist-sabotage.sh ok "$n sabotages, all caught"
else
    record persist-sabotage.sh bad "the gate missed a planted defect"
    printf '%s\n' "$out" | grep -E '^  FAIL|^BROKEN' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/kernel-release-gate.sh: automatic, signed LTS resolution ---"
if out=$(bash tests/kernel-release-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record kernel-release-gate.sh ok "$n checks"
else
    record kernel-release-gate.sh bad "kernel version resolution or verification is broken"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/kernel-gate.sh: the kernel config asserts what it needs ---"
# A dropped kernel symbol boots to a shell with no disk, screen or network;
# the shipped function is run against synthetic configs, each symbol deleted.
if out=$(bash tests/kernel-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record kernel-gate.sh ok "$n checks"
else
    record kernel-gate.sh bad "a kernel-config assertion is missing or wrong"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/kernel-gate-sabotage.sh: prove that gate can go red ---"
# A gate that only goes green certifies nothing; four defects are planted.
if out=$(bash tests/kernel-gate-sabotage.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record kernel-gate-sabotage.sh ok "$n sabotages, all caught"
else
    record kernel-gate-sabotage.sh bad "the gate missed a planted defect"
    printf '%s\n' "$out" | grep -E '^  FAIL|^BROKEN' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/wifi-firmware-gate.sh: real radio firmware reaches the initramfs ---"
# Rootless: exercises the staging helper against fixture firmware trees and
# checks the kernel/initramfs/ISO wiring.
if ! command -v python3 >/dev/null 2>&1; then
    record wifi-firmware-gate.sh skipped "no python3 on this host"
elif out=$(bash tests/wifi-firmware-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record wifi-firmware-gate.sh ok "$n checks"
else
    record wifi-firmware-gate.sh bad "a Wi-Fi firmware staging check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/wifi-firmware-gate-sabotage.sh: prove that gate can go red ---"
if ! command -v python3 >/dev/null 2>&1; then
    record wifi-firmware-gate-sabotage.sh skipped "no python3 on this host"
elif out=$(bash tests/wifi-firmware-gate-sabotage.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record wifi-firmware-gate-sabotage.sh ok "$n sabotages, all caught"
else
    record wifi-firmware-gate-sabotage.sh bad "the gate missed a planted defect"
    printf '%s\n' "$out" | grep -E '^  FAIL|^BROKEN' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/wifi-selection-gate.sh: real adapters beat simulated WLANs ---"
# Rootless: extracts the shared shell selector from copper-wifi and
# copperinstaller, drives it over a synthetic sysfs tree, and checks the
# desktop module wiring.
if out=$(bash tests/wifi-selection-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record wifi-selection-gate.sh ok "$n checks"
else
    record wifi-selection-gate.sh bad "a real-vs-simulated Wi-Fi selection check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/wifi-selection-gate-sabotage.sh: prove that gate can go red ---"
if out=$(bash tests/wifi-selection-gate-sabotage.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record wifi-selection-gate-sabotage.sh ok "$n sabotages, all caught"
else
    record wifi-selection-gate-sabotage.sh bad "the gate missed a planted defect"
    printf '%s\n' "$out" | grep -E '^  FAIL|^BROKEN' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/font-gate.sh: the console font and the glyphs Copper draws ---"
# One bitmap font, no fallback: a missing glyph is a question mark on tty1.
# Reads the real font table and fastfetch config; needs python3.
if ! command -v python3 >/dev/null 2>&1; then
    record font-gate.sh skipped "no python3 on this host"
elif out=$(bash tests/font-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record font-gate.sh ok "$n checks"
else
    record font-gate.sh bad "a console-font check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/firstboot-eof-gate.sh: the wizard cannot hot-loop on EOF ---"
# Runs the real wizard on closed stdin with no tty; needs a C compiler and
# setsid, and the apply path uses absolute /bin/busybox paths for safety.
if out=$(sh tests/firstboot-eof-gate.sh 2>&1); then
    case "$out" in
        *SKIPPED*)
            record firstboot-eof-gate.sh skipped "no C compiler or setsid here" ;;
        *)
            n=$(printf '%s' "$out" | grep -c '^  ok' || true)
            record firstboot-eof-gate.sh ok "$n checks" ;;
    esac
else
    record firstboot-eof-gate.sh bad "the wizard looped or mis-reported on EOF"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/polkit-gate.sh: the bus, the daemon and the agent can meet ---"
# Static wiring checks; actual dbus-daemon binding needs a boot (bug 45).
if out=$(sh tests/polkit-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record polkit-gate.sh ok "$n checks"
else
    record polkit-gate.sh bad "a system-bus/polkit check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/network-gate.sh: a lease always leaves a resolver ---"
# A lease without a search domain left only public DNS and broke lookups on
# networks that block it; the real lease script runs against a stub ip(8).
if out=$(sh tests/network-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record network-gate.sh ok "$n checks"
else
    record network-gate.sh bad "the lease script does not always leave a resolver"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/console-gate.sh: the prompt names you, the shell knows its tty ---"
# The prompt shipped as a literal with no user and nothing set TERM; both
# startup files are exercised against a stub tty(1). Unprivileged.
if out=$(bash tests/console-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record console-gate.sh ok "$n checks"
else
    record console-gate.sh bad "the console prompt or TERM fallback regressed"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/config-gate.sh: every image-wide switch agrees with itself ---"
# Reads both ends of the init, shell and audio switches; a rename on one side
# still boots but ignores the user's answer, so every pair is checked here.
if out=$(sh tests/config-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    record config-gate.sh ok "$n checks"
else
    record config-gate.sh bad "a config-switch check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/hardening-gate.sh: ownership, /tmp, launchers, gshadow, home ---"
# Reads the shipped scripts and runs `copper` with no arguments. Rootless.
if out=$(sh tests/hardening-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record hardening-gate.sh ok "$n checks"
else
    record hardening-gate.sh bad "a live-image hardening check regressed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/identity-gate.sh: all version files come from os-release ---"
if out=$(sh tests/identity-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record identity-gate.sh ok "$n checks"
else
    record identity-gate.sh bad "a generated identity file drifted"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/firstboot-validators.sh: wizard input cannot reach a shell ---"
# Compiles the shipped validators, including the leading-dash rejection.
if out=$(sh tests/firstboot-validators.sh 2>&1); then
    case "$out" in
        *SKIPPED*)
            record firstboot-validators.sh skipped "no C compiler on this host" ;;
        *)
            n=$(printf '%s' "$out" | grep -c '^  ok' || true)
            record firstboot-validators.sh ok "$n checks" ;;
    esac
else
    record firstboot-validators.sh bad "a wizard validator accepted unsafe input"
    printf '%s\n' "$out" | grep -E '^  FAIL|^       ' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/account.sh: the wizard writes parseable account files ---"
if [ "$ROOT" -ne 1 ]; then
    record account.sh skipped "needs root for the mount namespace"
elif out=$(bash tests/account.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^ok' || true)
    record account.sh ok "$n checks"
else
    record account.sh bad "an account-file check failed"
    printf '%s\n' "$out" | tail -30 | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/firstboot-account.sh: wizard account helpers and admin answer ---"
if [ "$ROOT" -ne 1 ]; then
    record firstboot-account.sh skipped "needs root for the mount namespace"
elif out=$(bash tests/firstboot-account.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record firstboot-account.sh ok "$n checks"
else
    record firstboot-account.sh bad "a firstboot account check failed"
    printf '%s\n' "$out" | tail -40 | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/ingot-hardening-gate.sh: signed metadata and transactional installs ---"
if out=$(bash tests/ingot-hardening-gate.sh 2>&1); then
    record ingot-hardening-gate.sh ok "all ingot hardening checks passed"
else
    record ingot-hardening-gate.sh bad "an ingot hardening check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL|summary' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/rootfs-privilege-gate.sh: setuid/capability allowlist and fingerprint ---"
if [ "$ROOT" -ne 1 ]; then
    record rootfs-privilege-gate.sh skipped "needs root for the synthetic rootfs"
elif out=$(bash tests/rootfs-privilege-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record rootfs-privilege-gate.sh ok "$n checks"
else
    record rootfs-privilege-gate.sh bad "a rootfs privilege check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/fetch-gate.sh: pinned HTTPS-only build downloads ---"
if out=$(bash tests/fetch-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record fetch-gate.sh skipped "$n checks ran; $ns skipped"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record fetch-gate.sh ok "$n checks"
    fi
else
    record fetch-gate.sh bad "a build-download integrity check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/hotspot-gate.sh: firewall set, helper and Wi-Fi hotspot flow ---"
if out=$(bash tests/hotspot-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record hotspot-gate.sh skipped "$n checks ran; $ns skipped"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record hotspot-gate.sh ok "$n checks"
    fi
else
    record hotspot-gate.sh bad "a hotspot firewall or Wi-Fi check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/unit-hardening-gate.sh: units, nftables, sysctl, kernel flags ---"
if out=$(bash tests/unit-hardening-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record unit-hardening-gate.sh skipped "$n checks ran; $ns skipped"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record unit-hardening-gate.sh ok "$n checks"
    fi
else
    record unit-hardening-gate.sh bad "a unit/firewall/sysctl hardening check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/live-init-gate.sh: persistence argument and filesystem validation ---"
if out=$(bash tests/live-init-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record live-init-gate.sh ok "$n checks"
else
    record live-init-gate.sh bad "a live-init persistence check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/workflow-gate.sh: CI permissions, pins, cache and artifact flags ---"
if out=$(bash tests/workflow-gate.sh 2>&1); then
    n=$(printf '%s' "$out" | grep -c '^  ok' || true)
    record workflow-gate.sh ok "$n checks"
else
    record workflow-gate.sh bad "a workflow hardening check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/veil-gate.sh: Copper Veil domains, leases, handoff, ledger ---"
# Root: real transient systemd units, Landlock, mounts and helper binaries.
# On hosts without Landlock ABI >= 6 the gate reports those checks as skipped.
if out=$(bash tests/veil-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record veil-gate.sh skipped "$n checks ran; $ns skipped (not counted as passing)"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record veil-gate.sh ok "$n checks"
    fi
else
    record veil-gate.sh bad "a Copper Veil security or isolation check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/veil-ui-gate.sh: Copper Veil GUI, backend and desktop binds ---"
# Root: integration through a fake elevate wrapper to the real CLI and compiled
# helpers.  GTK 3 smoke runs on a headless display when available; otherwise
# each smoke check is an explicit skip and is never counted as passing.
if out=$(bash tests/veil-ui-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip  ' || true)
    if [ "$ns" -gt 0 ]; then
        record veil-ui-gate.sh skipped "$n checks ran; $ns skipped (not counted as passing)"
        printf '%s\n' "$out" | grep '^  skip  ' | sed 's/^/    /'
    else
        record veil-ui-gate.sh ok "$n checks"
    fi
else
    record veil-ui-gate.sh bad "a Copper Veil GUI or desktop integration check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/niri-desktop-gate.sh: Copper Desktop Niri suite surface ---"
if out=$(sh tests/niri-desktop-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record niri-desktop-gate.sh skipped "$n checks ran; $ns skipped (not counted as passing)"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record niri-desktop-gate.sh ok "$n checks"
    fi
else
    record niri-desktop-gate.sh bad "a Copper Desktop Niri suite check failed"
    printf '%s\n' "$out" | grep -E '^  FAIL' | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "--- tests/liquidmetal-gate.sh: LiquidMetal backend, UI payload and packaging ---"
if out=$(sh tests/liquidmetal-gate.sh 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^  ok' || true)
    ns=$(printf '%s\n' "$out" | grep -c '^  skip' || true)
    if [ "$ns" -gt 0 ]; then
        record liquidmetal-gate.sh skipped "$n checks ran; $ns optional GTK integration check(s) skipped (GTK 3 typelibs, PyGObject, D-Bus or Xvfb unavailable)"
        printf '%s\n' "$out" | grep '^  skip' | sed 's/^/    /'
    else
        record liquidmetal-gate.sh ok "$n checks"
    fi
else
    record liquidmetal-gate.sh bad "a LiquidMetal check failed"
    printf '%s\n' "$out" | tail -50 | sed 's/^/    /'
fi

# ---------------------------------------------------------------------------
echo
echo "=== summary ==="
echo "  passed    $pass"
echo "  skipped   $skip"
echo "  failed    $fail"
echo
if [ "$fail" -ne 0 ]; then
    echo "FAILED: a gate above failed. That is a regression, not a known gap."
    exit 1
fi
if [ "$skip" -ne 0 ]; then
    echo "PASSED, with tests not run."
    echo
    echo "The skipped checks are named above and are not counted as passing."
    echo "Root-required skips disappear when CI runs this file with sudo;"
    echo "host-tool skips remain visible in CI output."
    exit 0
fi
echo "PASSED, no tests skipped."
exit 0
