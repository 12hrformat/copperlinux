#!/bin/sh
# shutdown -- Copper Linux's `shutdown` wrapper for systemd. (to be replaced)
#
#     shutdown                    power off now (the default)
#     shutdown now                power off now
#     shutdown -r now             reboot          (-R and --reboot the same)
#     shutdown -h now             power off       (-P and --poweroff the same)
#     shutdown -H now             halt            (--halt the same)
#     shutdown --help             print this usage and exit 0
#
# Also installed under the other power-command names: the name picks the default
# but flags still win. Everything else exits 1 -- a time other than "now", or a
# second conflicting mode, is refused rather than guessed (bugs 18 and 33).
# POSIX sh: the image's /bin/sh is busybox ash.

usage() {
    cat <<'EOF'
usage: shutdown [-r|-h|-H|-P] [now]
       shutdown --help
  -r, -R, --reboot     reboot
  -h, -P, --poweroff   power off (the default)
  -H, --halt           halt
only "now" is accepted as a time: this image has no scheduler.
EOF
}

die() {
    echo "shutdown: $1" >&2
    echo "Try 'shutdown --help' for the accepted arguments." >&2
    exit 1
}

mode=                           # the mode flag seen, empty until one is
time=                           # the time operand seen, empty until "now"

# Invoked as reboot/poweroff/halt, the name picks the mode; without this, `sudo reboot` would power OFF.
case "${0##*/}" in
    reboot)   name_mode=reboot ;;
    halt)     name_mode=halt ;;
    *)        name_mode=poweroff ;;      # shutdown, poweroff, anything else
esac

for arg in "$@"; do
    case "$arg" in
        -r|-R|--reboot)   want=reboot ;;
        -H|--halt)        want=halt ;;
        -h|-P|--poweroff) want=poweroff ;;
        --help|-help)     usage; exit 0 ;;
        now)
            [ -z "$time" ] || die "time given twice"
            time=now; continue ;;
        -*)                die "unknown option: $arg" ;;
        *)
            [ -z "$time" ] || die "unexpected argument: $arg"
            die "unsupported time: $arg (only 'now' is supported)" ;;
    esac
    [ -z "$mode" ] || [ "$mode" = "$want" ] \
        || die "conflicting modes: $mode and $want"
    mode=$want
done

mode=${mode:-$name_mode}

# Sync before handing over, so a persisted overlay is on disk even if an applet later skips it.
sync

command -v systemctl >/dev/null 2>&1 || {
    echo "shutdown: systemctl is unavailable; systemd is required" >&2
    exit 1
}
exec systemctl --no-block "$mode"
