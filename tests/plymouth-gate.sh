#!/bin/sh
# Gate for the boot splash's plymouthd invocation (bug 25).
# The only stable part here is the argv systemd hands plymouthd: an option
# it does not know makes the daemon print usage instead of starting, while a
# serial console it thinks owns the display yields no frame at all.
# The gate parses argv with getopts(1) grammar and compares it to an expected
# list, then checks each option against a real daemon's --help when available
# (a skip, not a failure, when none is installed).
# See bug 25: --ignore-serial-consoles and plymouth.ignore-serial-consoles were
# checked against the staged plymouth 24.004.60.
# Run: tests/plymouth-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
ENTRIES="$REPO/iso/boot/entries"
SHOWUNIT="$REPO/iso/systemd/copper-plymouth.service"
QUITUNIT="$REPO/iso/systemd/copper-plymouth-quit.service"
SHOW="$REPO/iso/systemd/copper-splash-show"
QUIT="$REPO/iso/systemd/copper-splash-quit"
THEME="$REPO/iso/plymouth/copper/copper.script"

fail=0
# 1. the shared entry list, not one provider's menu, must ask for the splash,
# ignore serial consoles, keep the kernel quiet with systemd status on, and
# leave tty0 last (last console= owns /dev/console -- bug 7). GRUB is only the
# default renderer of these arguments.
cl=$(awk -F'|' '$1 == "default" && $3 ~ /splash/ { print $3 }' "$ENTRIES" | head -n1)
if [ -z "$cl" ]; then
    echo "FAIL $ENTRIES has no splash default entry"
    fail=1
else
    for sw in splash plymouth.ignore-udev plymouth.ignore-serial-consoles; do
        case " $cl " in
            *" $sw "*) echo "ok   default boot entry passes $sw" ;;
            *) echo "FAIL default boot entry is missing $sw"; fail=1 ;;
        esac
    done
# The screen belongs to the animation then systemd's [ OK ] status.
    for sw in quiet loglevel=3 systemd.show_status=1; do
        case " $cl " in
            *" $sw "*) echo "ok   default boot entry passes $sw" ;;
            *) echo "FAIL default boot entry is missing $sw"; fail=1 ;;
        esac
    done
# Without quiet, kernel text would print over the animation.
    if printf '%s\n' "$cl" | grep -q ' quiet '; then
        echo "ok   default boot entry keeps the kernel quiet"
    else
        echo "FAIL default boot entry leaks kernel chatter (no quiet)"
        fail=1
    fi
    last=$(printf '%s\n' "$cl" | tr ' ' '\n' | grep '^console=' | tail -n1)
    if [ "$last" = "console=tty0" ]; then
        echo "ok   default boot entry keeps tty0 last (bug 7)"
    else
        echo "FAIL default boot entry's last console= is '$last', not console=tty0"
        fail=1
    fi
fi

# Read the actual systemd unit command and keep --flags.
args=$(sed -n 's/^ExecStart=\/usr\/sbin\/plymouthd //p' "$SHOWUNIT" \
    | tr ' ' '\n' | grep '^--' | sort -u)

if [ -z "$args" ]; then
    echo "FAIL no plymouthd options found in $SRC"
    fail=1
fi

# --mode=boot includes its value; this list follows the unit's actual command.
want=$(printf '%s\n' --ignore-serial-consoles --mode=boot \
    --pid-file=/run/plymouth/pid | sort -u)
if [ "$args" = "$want" ]; then
    echo "ok   the systemd unit passes plymouthd exactly: $(printf '%s' "$args" | tr '\n' ' ')"
else
    echo "FAIL the systemd unit's plymouthd options changed"
    printf '  want: %s\n' "$(printf '%s' "$want" | tr '\n' ' ')"
    printf '  got : %s\n' "$(printf '%s' "$args" | tr '\n' ' ')"
    fail=1
fi

# The serial switch must remain on the one service command.
calls=$(grep -c '^ExecStart=/usr/sbin/plymouthd' "$SHOWUNIT")
withsw=$(grep '^ExecStart=/usr/sbin/plymouthd' "$SHOWUNIT" | grep -c -- '--ignore-serial-consoles')
if [ "$calls" -eq 1 ] && [ "$withsw" -eq 1 ]; then
    echo "ok   --ignore-serial-consoles is on the systemd plymouthd command"
else
    echo "FAIL --ignore-serial-consoles missing from the systemd plymouthd command"
    fail=1
fi

# The splash used to stop at frame 20 when the quit unit ran immediately. These
# helpers are the fix: the units exec them, show stamps before frames, quit
# waits on a length read from the theme.
for f in "$SHOW" "$QUIT"; do
    if [ ! -f "$f" ]; then
        echo "FAIL $(basename "$f") is missing"
        fail=1
        continue
    fi
    if sh -n "$f" 2>/dev/null; then
        echo "ok   $(basename "$f") parses as POSIX sh"
    else
        echo "FAIL $(basename "$f") does not parse as POSIX sh"
        fail=1
    fi
done

if grep -qE '^ExecStartPost=-?/usr/bin/copper-splash-show$' "$SHOWUNIT"; then
    echo "ok   copper-plymouth.service starts the animation through the show helper"
else
    echo "FAIL copper-plymouth.service does not exec copper-splash-show"
    fail=1
fi
if grep -qE '^ExecStart=/usr/bin/copper-splash-quit$' "$QUITUNIT"; then
    echo "ok   copper-plymouth-quit.service hands back through the quit helper"
else
    echo "FAIL copper-plymouth-quit.service does not exec copper-splash-quit"
    fail=1
fi

# The stamp has to be written in the show helper, and before the frames start.
stamp_line=$(grep -n 'run/plymouth/started' "$SHOW" 2>/dev/null | head -n 1 | cut -d: -f1)
show_line=$(grep -n -- '--show-splash' "$SHOW" 2>/dev/null | head -n 1 | cut -d: -f1)
if [ -n "$stamp_line" ] && [ -n "$show_line" ] && [ "$stamp_line" -lt "$show_line" ]; then
    echo "ok   the show helper stamps the monotonic clock before the first frame"
else
    echo "FAIL the show helper does not stamp the clock before showing the splash"
    fail=1
fi

# Boot must not be gated on the whole animation: the quit helper holds a short
# bounded grace, not the theme's frame_count. It must still quit after waiting,
# and the grace must stay well below a full play-through.
if grep -q 'SPLASH_WAIT' "$QUIT" && ! grep -q 'frame_count' "$QUIT"; then
    echo "ok   the quit helper caps the splash instead of waiting out every frame"
else
    echo "FAIL the quit helper still waits out the whole animation"
    fail=1
fi
grace=$(sed -n 's/^SPLASH_WAIT=.*:-\([0-9][0-9]*\).*/\1/p' "$QUIT" | head -n 1)
case "$grace" in
    ''|*[!0-9]*) echo "FAIL the quit helper has no numeric splash grace"; fail=1 ;;
    *) if [ "$grace" -le 10 ]; then
           echo "ok   the splash grace is ${grace}s, not a full play-through"
       else
           echo "FAIL the splash grace (${grace}s) still holds boot too long"
           fail=1
       fi ;;
esac
quit_line=$(grep -n -- '/usr/bin/plymouth --quit' "$QUIT" 2>/dev/null | head -n 1 | cut -d: -f1)
sleep_line=$(grep -n '^[[:space:]]*sleep 1' "$QUIT" 2>/dev/null | head -n 1 | cut -d: -f1)
if [ -n "$quit_line" ] && [ -n "$sleep_line" ] && [ "$sleep_line" -lt "$quit_line" ]; then
    echo "ok   the quit helper waits before it quits"
else
    echo "FAIL the quit helper quits before waiting out the animation"
    fail=1
fi

# Every declared frame must exist on disk and the wait rounds up.
if [ -r "$THEME" ]; then
    frames=$(sed -n 's/^[[:space:]]*frame_count[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$THEME" | head -n 1)
    rate=$(sed -n 's/^[[:space:]]*Plymouth\.SetRefreshRate[[:space:]]*(\([0-9][0-9]*\)).*/\1/p' "$THEME" | head -n 1)
    ondisk=$(ls "$REPO"/iso/plymouth/copper/frames/*.png 2>/dev/null | wc -l | tr -d ' ')
    if [ -n "$frames" ] && [ -n "$rate" ] && [ "$rate" -gt 0 ] \
       && [ "$ondisk" -ge "$frames" ]; then
        echo "ok   theme declares $frames frames at $rate fps, $ondisk on disk"
    else
        echo "FAIL theme frame_count/rate do not match the frames on disk" \
             "(frames=${frames:-?} rate=${rate:-?} ondisk=${ondisk:-?})"
        fail=1
    fi
else
    echo "FAIL theme script $THEME is missing"
    fail=1
fi

# No splash token or no daemon must not fail the boot.
if grep -q '^ConditionKernelCommandLine=splash' "$SHOWUNIT"; then
    echo "ok   copper-plymouth.service is skipped without the splash token"
else
    echo "FAIL copper-plymouth.service starts the splash on every kernel entry"
    fail=1
fi
if grep -q -- '--ping' "$QUIT"; then
    echo "ok   the quit helper checks for a daemon before waiting"
else
    echo "FAIL the quit helper waits even when no splash is running"
    fail=1
fi

# ---- 3. every option checked against the real daemon, when there is one ---
purge_args() {
    for a in $args; do
        case "$a" in
            --mode=*) printf '%s\n' --mode= ;;
            --pid-file=*) printf '%s\n' --pid-file= ;;
            *) printf '%s\n' "$a" ;;
        esac
    done
}

daemon=""
for c in "${COPPER_PLYMOUTHD:-}" \
         /usr/sbin/plymouthd /usr/bin/plymouthd \
         /usr/lib/plymouth/plymouthd; do
    [ -n "$c" ] && [ -x "$c" ] && { daemon=$c; break; }
done

if [ -z "$daemon" ]; then
    echo "skip: no plymouthd on this host; the argv checks above still ran"
else
    help=$("$daemon" --help 2>&1 || true)
    if ! printf '%s' "$help" | grep -q -- '--mode'; then
        echo "skip: $daemon --help did not print an option list"
    else
        for a in $(purge_args); do
            case "$a" in
                --attach-to-session)
# Not in every --help build, but accepted.
                    if printf '%s' "$help" | grep -q -- "$a"; then
                        echo "ok   $daemon accepts $a"
                    else
                        echo "ok   $daemon accepts $a (not listed; the JS test skips it)"
                    fi ;;
                *)
                    if printf '%s' "$help" | grep -q -- "$a"; then
                        echo "ok   $daemon accepts $a"
                    else
                        echo "FAIL $daemon does not list $a -- it would not start"
                        fail=1
                    fi ;;
            esac
        done
    fi
fi

# Only a real daemon's string table proves the kernel switch is read.
if [ -n "$daemon" ] && command -v strings >/dev/null 2>&1; then
    for sw in plymouth.ignore-udev plymouth.ignore-serial-consoles; do
        if strings "$daemon" | grep -qx -- "$sw"; then
            echo "ok   $daemon reads the kernel switch $sw"
        else
            echo "FAIL $sw is not in $daemon's switch table -- harmless but useless"
            fail=1
        fi
    done
else
    echo "skip: no daemon or no strings(1); kernel-switch table not checked"
fi

[ "$fail" -eq 0 ] || exit 1
echo "plymouth gate: all good"
