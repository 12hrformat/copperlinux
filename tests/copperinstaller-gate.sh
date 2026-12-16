#!/bin/sh
# Gate for copperinstaller: staged, archinstall-shaped setup with a final
# confirmation. Everything runs against a scratch root and fake helpers, so no
# host account is touched and no network is used.
# Run: sh tests/copperinstaller-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
CI="$REPO/iso/copperinstaller/copperinstaller"
[ -f "$CI" ] || { echo "gate: $CI missing" >&2; exit 1; }

WORK=$(mktemp -d /tmp/copperinstaller-gate.XXXXXX) || exit 1
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
ROOT="$WORK/root"
SETTINGS="$ROOT/etc/copperinstaller.conf"

mkdir -p "$ROOT/etc" "$ROOT/etc/skel" "$ROOT/home"

cat > "$WORK/index.json" <<'EOF'
{
  "curl": "network",
  "git": "tools",
  "hyprland": "desktop"
}
EOF

printf '#!/bin/sh\ncat >> "%s/chpasswd.log"\n' "$WORK" > "$WORK/chpasswd"
cat > "$WORK/ingot" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/ingot.log"
EOF
cat > "$WORK/iwctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/iwctl.log"
case "\$1 \$2" in
    'device list')
        printf 'Devices:\n  %-20s %-12s %s\n' 'wlan0' 'connected' 'Home Network'
        ;;
    'station wlan0')
        case "\$3" in
            scan) ;;
            get-networks)
                printf 'Networks:\n'
                printf '  %3s  %-24s %-10s %s\n' '#' 'Network name' 'Security' 'Signal'
                printf '  %3s  %-24s %-10s %s\n' 1 'Home Network' psk 90
                ;;
            show) printf 'State: connected\n' ;;
            connect) printf 'Connected\n' ;;
        esac
        ;;
esac
EOF
cat > "$WORK/nmcli" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/nmcli.log"
case "\$*" in
    *'device status'*) printf 'wlan0:wifi:connected\n' ;;
esac
EOF
cat > "$WORK/systemctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/systemctl.log"
[ "\$1" = is-active ] && exit 1
exit 0
EOF
chmod +x "$WORK/chpasswd" "$WORK/ingot" "$WORK/iwctl" "$WORK/nmcli" "$WORK/systemctl"

run_ci() {
    COPPERINSTALLER_ROOT="$ROOT" \
    COPPERINSTALLER_INDEX="$WORK/index.json" \
    COPPERINSTALLER_INGOT="$WORK/ingot" \
    COPPERINSTALLER_CHPASSWD="$WORK/chpasswd" \
    COPPERINSTALLER_IWCTL="$WORK/iwctl" \
    COPPERINSTALLER_NMCLI="$WORK/nmcli" \
    COPPERINSTALLER_SYSTEMCTL="$WORK/systemctl" \
        sh "$CI" "$@"
}

settings_has() { grep -Fxq "$1" "$SETTINGS" 2>/dev/null; }
group_has() {
    awk -F: -v g="$1" -v u="$2" '
        $1 == g {
            n = split($4, a, ",")
            for (i = 1; i <= n; i++) if (a[i] == u) found=1
            exit
        }
        END { exit found ? 0 : 1 }
    ' "$ROOT/etc/group"
}

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }

# ---- shape: no Arch installer, no location menu, Ingot is explicit --------
if grep -qE 'pacman|pacstrap|arch-chroot|region|mirror' "$CI"; then
    bad "no Arch-only or location menu" "found a forbidden command/menu in $CI"
else
    ok "no Arch-only or location menu"
fi
if grep -q '"$INGOT_BIN" install' "$CI"; then
    ok "package installs go through Ingot"
else
    bad "package installs go through Ingot" "no ingot install call in $CI"
fi
if grep -q 'Are you sure? These are your current settings:' "$CI"; then
    ok "Start asks for confirmation with the settings"
else
    bad "Start asks for confirmation with the settings" "confirmation text missing"
fi
if grep -q 'iwctl is the default Wi-Fi tool' "$CI"; then
    ok "network section defaults to iwctl"
else
    bad "network section defaults to iwctl" "default label missing"
fi
if grep -q 'station "$nw_dev" scan' "$CI" && grep -q 'ap "$ih_dev" start' "$CI"; then
    ok "network section scans and starts APs with iwctl"
else
    bad "network section scans and starts APs with iwctl" "iwctl calls missing"
fi
if head -1 "$CI" | grep -q '^#!/bin/sh$'; then
    ok "POSIX sh shebang (busybox ash compatible)"
else
    bad "POSIX sh shebang (busybox ash compatible)" "first line is not #!/bin/sh"
fi

# ---- defaults and staged user table ---------------------------------------
out=$(run_ci users 2>&1)
if printf '%s' "$out" | grep -q 'keyboard: us (default'; then
    ok "keyboard defaults to US"
else
    bad "keyboard defaults to US" "$out"
fi
if printf '%s' "$out" | grep -q 'users:' && printf '%s' "$out" | grep -q '(none)'; then
    ok "initial staged user table is empty"
else
    bad "initial staged user table is empty" "$out"
fi

# ---- add-user stages, never applies ---------------------------------------
if printf 'hunter2\nhunter2\n' | run_ci add-user bob --admin >/dev/null 2>&1; then
    ok "add-user accepts a password and --admin"
else
    bad "add-user accepts a password and --admin" "command failed"
fi
settings_has 'user|bob|yes|hunter2' \
    && ok "new user staged with admin" || bad "new user staged with admin"
if grep -q '^bob:' "$ROOT/etc/passwd" 2>/dev/null; then
    bad "staging does not touch accounts" "bob reached passwd before Start"
else
    ok "staging does not touch accounts"
fi
if [ -f "$WORK/ingot.log" ]; then
    bad "staging does not install packages" "ingot ran before Start"
else
    ok "staging does not install packages"
fi

out=$(run_ci users 2>&1)
if printf '%s' "$out" | grep -q 'bob.*admin=yes.*password=set'; then
    ok "staged table shows admin and masked password"
else
    bad "staged table shows admin and masked password" "$out"
fi
if printf '%s' "$out" | grep -q 'hunter2'; then
    bad "staged table never prints the password" "plaintext appeared in users output"
else
    ok "staged table never prints the password"
fi

# ---- validation, password, admin toggle, removal --------------------------
if printf 'x\nx\n' | run_ci add-user Bad_Name >/dev/null 2>&1; then
    bad "invalid usernames are refused" "Bad_Name was accepted"
else
    ok "invalid usernames are refused"
fi
settings_has 'user|Bad_Name|no|x' \
    && bad "invalid name made no staged user" "Bad_Name is in settings" \
    || ok "invalid name made no staged user"

if printf 'newpw\nnewpw\n' | run_ci passwd bob >/dev/null 2>&1; then
    ok "passwd stages a new password"
else
    bad "passwd stages a new password" "command failed"
fi
settings_has 'user|bob|yes|newpw' \
    && ok "staged password replaced" || bad "staged password replaced"

if run_ci admin bob >/dev/null 2>&1 && settings_has 'user|bob|no|newpw'; then
    ok "admin toggles from yes to no"
else
    bad "admin toggles from yes to no"
fi
if run_ci admin bob >/dev/null 2>&1 && settings_has 'user|bob|yes|newpw'; then
    ok "admin toggles back to yes"
else
    bad "admin toggles back to yes"
fi

printf 'a\ndave\ns3cret\ns3cret\nn\nq\n' | run_ci >/dev/null 2>&1 || :
settings_has 'user|dave|no|s3cret' \
    && ok "interactive add-user is keyboard driven" || bad "interactive add-user is keyboard driven"

if run_ci delete-user dave >/dev/null 2>&1; then
    ok "delete-user removes a staged user"
else
    bad "delete-user removes a staged user" "command failed"
fi
if settings_has 'user|dave|no|s3cret'; then
    bad "deleted staged user is gone" "dave remains in settings"
else
    ok "deleted staged user is gone"
fi

# ---- keyboard layout step --------------------------------------------------
kb_out=$(run_ci keyboard 2>&1)
if printf '%s' "$kb_out" | grep -q 'More layouts are coming soon'; then
    ok "keyboard step advertises future layouts"
else
    bad "keyboard step advertises future layouts" "$kb_out"
fi
settings_has 'keyboard|us' \
    && ok "keyboard step stages the default layout" || bad "keyboard step stages the default layout"

# ---- network: interactive iwctl scan/connect, hotspots, Ethernet -----------
net_out=$(printf '1\n1\nlongpass\nx\n' | run_ci network 2>&1)
if printf '%s' "$net_out" | grep -q 'iwctl is the default Wi-Fi tool'; then
    ok "network menu advertises iwctl as default"
else
    bad "network menu advertises iwctl as default" "$net_out"
fi
if grep -q '^station wlan0 scan$' "$WORK/iwctl.log" 2>/dev/null; then
    ok "network menu really scans with iwctl"
else
    bad "network menu really scans with iwctl"
fi
if grep -q '^--passphrase=longpass station wlan0 connect Home Network$' "$WORK/iwctl.log" 2>/dev/null; then
    ok "numbered Wi-Fi choice connects with iwctl"
else
    bad "numbered Wi-Fi choice connects with iwctl"
fi
settings_has 'network|wifi|Home Network|longpass' \
    && ok "chosen Wi-Fi is saved for Start" || bad "chosen Wi-Fi is saved for Start"

printf '2\nCopperAP\nlongpass\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^device wlan0 set-property Mode ap$' "$WORK/iwctl.log" \
   && grep -q '^ap wlan0 start CopperAP longpass$' "$WORK/iwctl.log"; then
    ok "iwctl hotspot starts interactively"
else
    bad "iwctl hotspot starts interactively"
fi
settings_has 'network|hotspot-iwctl|CopperAP|longpass' \
    && ok "iwctl hotspot is saved for Start" || bad "iwctl hotspot is saved for Start"

printf '3\nCopperDHCP\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q 'device wifi hotspot.*ssid CopperDHCP' "$WORK/nmcli.log" 2>/dev/null; then
    ok "NetworkManager hotspot fallback is available"
else
    bad "NetworkManager hotspot fallback is available"
fi
settings_has 'network|hotspot-nmcli|CopperDHCP|longpass' \
    && ok "latest hotspot choice replaces the old one" || bad "latest hotspot choice replaces the old one"
if ! settings_has 'network|hotspot-iwctl|CopperAP|longpass'; then
    ok "old hotspot backend is cleared"
else
    bad "old hotspot backend is cleared" "iwctl hotspot survived the NM choice"
fi

printf '4\n\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^restart copper-network.service$' "$WORK/systemctl.log" 2>/dev/null; then
    ok "Ethernet uses copper-network.service"
else
    bad "Ethernet uses copper-network.service"
fi
settings_has 'network|ethernet|auto' \
    && ok "Ethernet choice is saved for Start" || bad "Ethernet choice is saved for Start"

net_out=$(run_ci users 2>&1)
if printf '%s' "$net_out" | grep -q 'wifi.*Home Network.*password=set' \
   && printf '%s' "$net_out" | grep -q 'hotspot-nmcli.*CopperDHCP.*password=set' \
   && printf '%s' "$net_out" | grep -q 'ethernet.*auto'; then
    ok "settings table shows network choices"
else
    bad "settings table shows network choices" "$net_out"
fi
if printf '%s' "$net_out" | grep -q 'longpass'; then
    bad "settings table masks network passwords" "plaintext passphrase appeared"
else
    ok "settings table masks network passwords"
fi

# ---- Ingot package picker --------------------------------------------------
out=$(run_ci packages 2>&1)
for row in 'curl.*network' 'git.*tools' 'hyprland.*desktop'; do
    if printf '%s' "$out" | grep -q "$row"; then
        ok "index row: $row"
    else
        bad "index row: $row" "$out"
    fi
done

if run_ci install curl git >/dev/null 2>&1; then
    ok "install command stages packages"
else
    bad "install command stages packages" "command failed"
fi
settings_has 'package|curl' && settings_has 'package|git' \
    && ok "packages staged from names" || bad "packages staged from names"

# 3 is hyprland in the sorted index; d finishes the picker.
if printf '3\nd\n' | run_ci select-packages >/dev/null 2>&1; then
    ok "interactive Ingot picker accepts number keys"
else
    bad "interactive Ingot picker accepts number keys" "command failed"
fi
settings_has 'package|hyprland' \
    && ok "interactive picker staged a package" || bad "interactive picker staged a package"
out=$(run_ci packages 2>&1)
if printf '%s' "$out" | grep -q '\[X\].*curl'; then
    ok "package list marks selected rows"
else
    bad "package list marks selected rows" "$out"
fi

# ---- save for later --------------------------------------------------------
if run_ci save >/dev/null 2>&1; then
    ok "save writes the settings file"
else
    bad "save writes the settings file" "command failed"
fi
[ -f "$SETTINGS" ] && ok "settings file exists" || bad "settings file exists"
if command -v stat >/dev/null 2>&1; then
    mode=$(stat -c %a "$SETTINGS" 2>/dev/null || stat -f %Lp "$SETTINGS" 2>/dev/null || echo unknown)
    [ "$mode" = 600 ] && ok "settings file is mode 0600" || bad "settings file is mode 0600" "mode=$mode"
fi

# ---- Start: cancel first, then confirm ------------------------------------
cancel_out=$(printf 'no\n' | run_ci start 2>&1)
if printf '%s' "$cancel_out" | grep -q 'Start cancelled; nothing was applied.'; then
    ok "Start can be cancelled"
else
    bad "Start can be cancelled" "$cancel_out"
fi
if grep -q '^bob:' "$ROOT/etc/passwd" 2>/dev/null || [ -f "$WORK/ingot.log" ]; then
    bad "cancelled Start applies nothing" "accounts or packages changed"
else
    ok "cancelled Start applies nothing"
fi

start_out=$(printf 'yes\n' | run_ci start 2>&1)
if printf '%s' "$start_out" | grep -q 'Are you sure? These are your current settings:'; then
    ok "Start shows the confirmation prompt"
else
    bad "Start shows the confirmation prompt" "$start_out"
fi
if printf '%s' "$start_out" | grep -q 'keyboard: us' \
   && printf '%s' "$start_out" | grep -q 'bob.*admin=yes.*password=set' \
   && printf '%s' "$start_out" | grep -q 'wifi.*Home Network.*password=set' \
   && printf '%s' "$start_out" | grep -q 'curl git hyprland'; then
    ok "confirmation shows the complete settings block"
else
    bad "confirmation shows the complete settings block" "$start_out"
fi
if printf '%s' "$start_out" | grep -qE 'newpw|longpass'; then
    bad "confirmation masks saved passwords" "plaintext appeared in Start output"
else
    ok "confirmation masks saved passwords"
fi

# ---- Start really applied everything --------------------------------------
grep -q '^bob:' "$ROOT/etc/passwd" \
    && ok "Start created the staged user" || bad "Start created the staged user"
grep -q '^dave:' "$ROOT/etc/passwd" \
    && bad "Start did not create deleted users" "dave was created" \
    || ok "Start did not create deleted users"
group_has wheel bob \
    && ok "Start applied administrator membership" || bad "Start applied administrator membership"
grep -q '^bob:newpw$' "$WORK/chpasswd.log" \
    && ok "Start set the staged password" || bad "Start set the staged password"
if grep -q '^KEYMAP=us$' "$ROOT/etc/vconsole.conf" 2>/dev/null; then
    ok "Start wrote the keyboard layout"
else
    bad "Start wrote the keyboard layout" "$(cat "$ROOT/etc/vconsole.conf" 2>/dev/null)"
fi
grep -q '^install curl git hyprland$' "$WORK/ingot.log" 2>/dev/null \
    && ok "Start installed packages with Ingot" || bad "Start installed packages with Ingot"
if [ "$(grep -c '^--passphrase=longpass station wlan0 connect Home Network$' "$WORK/iwctl.log" 2>/dev/null || echo 0)" -ge 2 ]; then
    ok "Start reapplied the saved Wi-Fi choice"
else
    bad "Start reapplied the saved Wi-Fi choice"
fi
if printf '%s' "$start_out" | grep -q 'Restarting wired DHCP (auto).'; then
    ok "Start reapplied the saved Ethernet choice"
else
    bad "Start reapplied the saved Ethernet choice"
fi
if [ "$(grep -c 'device wifi hotspot.*ssid CopperDHCP' "$WORK/nmcli.log" 2>/dev/null || echo 0)" -ge 2 ]; then
    ok "Start reapplied the saved NetworkManager hotspot"
else
    bad "Start reapplied the saved NetworkManager hotspot"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "copperinstaller-gate: all $pass checks passed"
    exit 0
fi
echo "copperinstaller-gate: $fail check(s) FAILED ($pass passed)"
exit 1
