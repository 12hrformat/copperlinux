#!/bin/sh
# Gate for iso/shutdown.sh. Copper has one init: requests must go to systemd
# through systemctl --no-block. The test stubs /sbin in a private mount namespace
# so no command can power off or reboot the host.
# Root only (mount namespace). Run: sudo tests/shutdown-gate.sh

set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
WRAP="$REPO/iso/shutdown.sh"
[ "$(id -u)" -eq 0 ] || { echo "tests/shutdown-gate.sh must run as root" >&2; exit 1; }
[ -f "$WRAP" ] || { echo "FAIL $WRAP does not exist" >&2; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "skip: no unshare"; exit 0; }

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP/bin"
mkdir -p "$STUB" "$TMP/links"
cat > "$STUB/systemctl" <<'STUB'
#!/bin/sh
printf 'systemctl'
for arg do printf ' %s' "$arg"; done
printf '\n'
STUB
chmod 0755 "$STUB/systemctl"
for name in shutdown reboot poweroff halt; do ln -s "$WRAP" "$TMP/links/$name"; done
NS_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin
ns_run() {
    stub=$1; program=$2; shift 2
    # Arguments used here are fixed test tokens, not untrusted input.
    unshare -m sh -c "mount --bind '$stub' /sbin && PATH='$stub:$NS_PATH' '$program' $*" 2>/dev/null
}
ns_err() {
    stub=$1; program=$2; shift 2
    unshare -m sh -c "mount --bind '$stub' /sbin && PATH='$stub:$NS_PATH' '$program' $*" 2>&1
}
if [ "$(ns_run "$STUB" "$TMP/links/shutdown" now)" != 'systemctl --no-block poweroff' ]; then
    echo "skip: private mount namespace unavailable; cannot safely test the wrapper"
    exit 0
fi
fail=0
check() {
    program=$1 want=$2; shift 2
    got=$(ns_run "$STUB" "$TMP/links/$program" "$@")
    if [ "$got" = "$want" ]; then echo "ok   $program $* -> $want"
    else echo "FAIL $program $* -> $want (got '$got')"; fail=1; fi
}
check shutdown 'systemctl --no-block poweroff' now
check shutdown 'systemctl --no-block reboot' -r now
check shutdown 'systemctl --no-block halt' -H now
check shutdown 'systemctl --no-block poweroff' -P now
check reboot 'systemctl --no-block reboot'
check poweroff 'systemctl --no-block poweroff'
check halt 'systemctl --no-block halt'
check poweroff 'systemctl --no-block reboot' -r now

reject() {
    out=$(ns_err "$STUB" "$TMP/links/shutdown" "$@"); rc=$?
    if [ "$rc" -eq 0 ]; then echo "FAIL shutdown $* was accepted (exit 0, '$out')"; fail=1
    elif printf '%s\n' "$out" | grep -q '^systemctl'; then echo "FAIL shutdown $* reached systemctl ('$out')"; fail=1
    else echo "ok   shutdown $* rejected"; fi
}
reject +10
reject 10:00
reject -r +10
reject --bogus
reject -x
reject -r -h now
reject now now
reject now 'wall message'
help_out=$(ns_err "$STUB" "$TMP/links/shutdown" --help); help_rc=$?
if [ "$help_rc" -eq 0 ] && printf '%s' "$help_out" | grep -q '^usage:'; then
    echo "ok   shutdown --help prints usage and exits 0"
else
    echo "FAIL shutdown --help (exit $help_rc, '$help_out')"; fail=1
fi
[ "$fail" -eq 0 ] || exit 1
echo "shutdown wrapper: all good"