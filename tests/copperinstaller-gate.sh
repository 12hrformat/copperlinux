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
mkdir -p "$ROOT/etc" "$ROOT/etc/skel" "$ROOT/home" "$WORK/tmp"
chmod 700 "$WORK/tmp"

cat > "$WORK/index.json" <<'EOF'
{
  "curl": "network",
  "git": "tools",
  "hyprland": "desktop"
}
EOF

# Every fake helper records argv, environment and (where applicable) stdin in
# separate files. That lets the gate prove secrets only ever travel on stdin.
printf '#!/bin/sh\nprintf "ARGC=%%s\\n" "$#" >> "%s/chpasswd.args"\nenv >> "%s/chpasswd.env"\ncat >> "%s/chpasswd.log"\n' \
    "$WORK" "$WORK" "$WORK" > "$WORK/chpasswd"
cat > "$WORK/ingot" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/ingot.log"
env >> "$WORK/ingot.env"
EOF
cat > "$WORK/ingot-fail" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/ingot-fail.log"
exit 1
EOF
cat > "$WORK/iwctl" <<EOF
#!/bin/sh
printf 'ARGS:%s\n' "\$*" >> "$WORK/iwctl.args"
env >> "$WORK/iwctl.env"
case "\$1 \$2 \$3" in
    'station wlan0 connect')
        cat >> "$WORK/iwctl.stdin"
        exit 0
        ;;
esac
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
            show)
                if [ -f "$WORK/iwctl-disconnected" ]; then
                    printf 'State: disconnected\n'
                else
                    printf 'State: connected\n'
                fi
                ;;
        esac
        ;;
esac
exit 0
EOF
cat > "$WORK/nmcli" <<EOF
#!/bin/sh
printf 'ARGS:%s\n' "\$*" >> "$WORK/nmcli.args"
env >> "$WORK/nmcli.env"
case "\$*" in
    *'device status'*) printf 'wlan0:wifi:connected\n' ;;
esac
case "\${1:-}" in
    --ask|-a) cat >> "$WORK/nmcli.stdin" ;;
esac
exit 0
EOF
cat > "$WORK/systemctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/systemctl.log"
env >> "$WORK/systemctl.env"
[ "\$1" = is-active ] && exit 1
exit 0
EOF
chmod +x "$WORK/chpasswd" "$WORK/ingot" "$WORK/ingot-fail" "$WORK/iwctl" "$WORK/nmcli" "$WORK/systemctl"

run_ci_at() {
    _rc_root=$1; shift
    COPPERINSTALLER_ROOT="$_rc_root" \
    COPPERINSTALLER_INDEX="$WORK/index.json" \
    COPPERINSTALLER_INGOT="${CI_INGOT_BIN:-$WORK/ingot}" \
    COPPERINSTALLER_CHPASSWD="$WORK/chpasswd" \
    COPPERINSTALLER_IWCTL="$WORK/iwctl" \
    COPPERINSTALLER_NMCLI="$WORK/nmcli" \
    COPPERINSTALLER_SYSTEMCTL="$WORK/systemctl" \
    TMPDIR="$WORK/tmp" \
        sh "$CI" "$@"
}
run_ci() { run_ci_at "$ROOT" "$@"; }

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
file_mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo unknown
}

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }

check_tmp_clean() {
    if [ -z "$(find "$WORK/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        ok "$1: temporary directory is clean"
    else
        bad "$1: temporary directory is clean" \
            "$(find "$WORK/tmp" -mindepth 1 -print 2>/dev/null | tr '\n' ' ')"
    fi
}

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
if grep -q 'station "$nw_dev" scan' "$CI" \
   && grep -q 'device "$ih_dev" set-property Mode ap' "$CI"; then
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
check_tmp_clean "users"

# ---- add-user stages a placeholder, never applies -------------------------
if run_ci add-user bob --admin </dev/null >/dev/null 2>&1; then
    ok "add-user stages an account with --admin"
else
    bad "add-user stages an account with --admin" "command failed"
fi
settings_has 'version|2' \
    && settings_has 'user-v2|bob|yes|prompt' \
    && ok "new user staged as a versioned secret-free record" \
    || bad "new user staged as a versioned secret-free record"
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
if printf '%s' "$out" | grep -q 'hunter2\|newpw\|longpass'; then
    bad "staged table never prints a password" "plaintext appeared in users output"
else
    ok "staged table never prints a password"
fi

# ---- validation, password marker, admin toggle, removal -------------------
if printf 'x\nx\n' | run_ci add-user Bad_Name >/dev/null 2>&1; then
    bad "invalid usernames are refused" "Bad_Name was accepted"
else
    ok "invalid usernames are refused"
fi
if grep -q 'Bad_Name' "$SETTINGS" 2>/dev/null; then
    bad "invalid name made no staged user" "Bad_Name is in settings"
else
    ok "invalid name made no staged user"
fi

if run_ci passwd bob </dev/null >/dev/null 2>&1; then
    ok "passwd marks the password for a Start prompt"
else
    bad "passwd marks the password for a Start prompt" "command failed"
fi
settings_has 'user-v2|bob|yes|prompt' \
    && ok "staged password placeholder remains secret-free" \
    || bad "staged password placeholder remains secret-free"
if grep -qE 'prompt.*:|none.*:|hunter2|newpw' "$SETTINGS" 2>/dev/null; then
    bad "settings file stores only a placeholder" "unexpected password-like text"
else
    ok "settings file stores only a placeholder"
fi

if run_ci admin bob >/dev/null 2>&1 && settings_has 'user-v2|bob|no|prompt'; then
    ok "admin toggles from yes to no"
else
    bad "admin toggles from yes to no"
fi
if run_ci admin bob >/dev/null 2>&1 && settings_has 'user-v2|bob|yes|prompt'; then
    ok "admin toggles back to yes"
else
    bad "admin toggles back to yes"
fi

printf 'a\ndave\nn\nq\n' | run_ci >/dev/null 2>&1 || :
settings_has 'user-v2|dave|no|prompt' \
    && ok "interactive add-user is keyboard driven" || bad "interactive add-user is keyboard driven"

if run_ci delete-user dave >/dev/null 2>&1; then
    ok "delete-user removes a staged user"
else
    bad "delete-user removes a staged user" "command failed"
fi
if grep -q 'dave' "$SETTINGS" 2>/dev/null; then
    bad "deleted staged user is gone" "dave remains in settings"
else
    ok "deleted staged user is gone"
fi

# ---- keyboard layout step --------------------------------------------------
kb_out=$(printf '\n' | run_ci keyboard 2>&1)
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
if grep -q '^ARGS:station wlan0 scan$' "$WORK/iwctl.args" 2>/dev/null; then
    ok "network menu really scans with iwctl"
else
    bad "network menu really scans with iwctl"
fi
if grep -q '^ARGS:station wlan0 connect Home Network$' "$WORK/iwctl.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/iwctl.stdin" 2>/dev/null; then
    ok "numbered Wi-Fi choice connects via iwctl argv with stdin passphrase"
else
    bad "numbered Wi-Fi choice connects via iwctl argv with stdin passphrase"
fi
if grep -q -- '--passphrase' "$WORK/iwctl.args" 2>/dev/null; then
    bad "Wi-Fi passphrase is never an iwctl argument" "found --passphrase argv"
else
    ok "Wi-Fi passphrase is never an iwctl argument"
fi
settings_has 'network-v2|wifi|Home Network|prompt' \
    && ok "chosen Wi-Fi is saved as a target plus prompt placeholder" \
    || bad "chosen Wi-Fi is saved as a target plus prompt placeholder"

printf '2\nCopperAP\nlongpass\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:device wlan0 set-property Mode ap$' "$WORK/iwctl.args" 2>/dev/null \
   && grep -q '^ARGS:ap wlan0 start-profile CopperAP$' "$WORK/iwctl.args" 2>/dev/null; then
    ok "iwctl hotspot activates its protected AP profile by name"
else
    bad "iwctl hotspot activates its protected AP profile by name"
fi
AP_PROFILE="$ROOT/var/lib/iwd/ap/CopperAP.ap"
if [ -f "$AP_PROFILE" ] && [ "$(file_mode "$AP_PROFILE")" = 600 ] \
   && grep -Fxq '[General]' "$AP_PROFILE" \
   && grep -Fxq 'Enable=true' "$AP_PROFILE" \
   && grep -Fxq '[Security]' "$AP_PROFILE" \
   && grep -Fxq 'Passphrase=longpass' "$AP_PROFILE"; then
    ok "iwd AP profile is mode 0600 with the passphrase"
else
    bad "iwd AP profile is mode 0600 with the passphrase" \
        "mode=$(file_mode "$AP_PROFILE") content=$(cat "$AP_PROFILE" 2>/dev/null | tr '\n' ' ')"
fi
if grep -qE '^ARGS:.*longpass' "$WORK/iwctl.args" 2>/dev/null; then
    bad "iwctl hotspot password is never in argv" "found passphrase argv"
else
    ok "iwctl hotspot password is never in argv"
fi
settings_has 'network-v2|hotspot-iwctl|CopperAP|prompt' \
    && ok "iwctl hotspot is saved for Start" || bad "iwctl hotspot is saved for Start"

printf '3\nCopperDHCP\nlongpass\nx\n' | run_ci network >/dev/null 2>&1 || :
if grep -q '^ARGS:--ask connection up Copper-Hotspot$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -q '^ARGS:connection add type wifi .*802-11-wireless.mode ap .*ipv4.method shared .*ipv6.method ignore .*wifi-sec.key-mgmt wpa-psk$' "$WORK/nmcli.args" 2>/dev/null \
   && grep -Fxq 'longpass' "$WORK/nmcli.stdin" 2>/dev/null; then
    ok "NetworkManager hotspot activates a WPA-PSK AP profile with --ask stdin"
else
    bad "NetworkManager hotspot activates a WPA-PSK AP profile with --ask stdin"
fi
if grep -q 'device wifi hotspot' "$WORK/nmcli.args" 2>/dev/null; then
    bad "NetworkManager hotspot no longer uses the one-shot command" "found device wifi hotspot"
else
    ok "NetworkManager hotspot no longer uses the one-shot command"
fi
if grep -qE '^ARGS:.*password|^ARGS:.*longpass' "$WORK/nmcli.args" 2>/dev/null; then
    bad "hotspot password is never an nmcli argument" "found password argv"
else
    ok "hotspot password is never an nmcli argument"
fi
settings_has 'network-v2|hotspot-nmcli|CopperDHCP|prompt' \
    && ok "latest hotspot choice replaces the old one" || bad "latest hotspot choice replaces the old one"
if ! grep -q 'hotspot-iwctl' "$SETTINGS" 2>/dev/null; then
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
settings_has 'network-v2|ethernet|auto|none' \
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
if grep -q 'longpass' "$SETTINGS" "$WORK/iwctl.args" "$WORK/iwctl.env" \
        "$WORK/nmcli.args" "$WORK/nmcli.env" 2>/dev/null; then
    bad "network secret never reaches settings or argv/env" "longpass leaked"
else
    ok "network secret never reaches settings or argv/env"
fi
check_tmp_clean "network actions"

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
mode=$(file_mode "$SETTINGS")
[ "$mode" = 600 ] && ok "settings file is mode 0600" || bad "settings file is mode 0600" "mode=$mode"
if find "$ROOT/etc" -maxdepth 1 -name '.copperinstaller.*' -print -quit 2>/dev/null | grep -q .; then
    bad "atomic save leaves no temp beside settings" "found a leftover temp file"
else
    ok "atomic save leaves no temp beside settings"
fi
if grep -Fxq 'version|2' "$SETTINGS" \
   && grep -Fxq 'user-v2|bob|yes|prompt' "$SETTINGS" \
   && ! grep -qE '^(user|network)\|' "$SETTINGS"; then
    ok "saved settings use versioned records older readers ignore"
else
    bad "saved settings use versioned records older readers ignore" \
        "$(cat "$SETTINGS" 2>/dev/null)"
fi
check_tmp_clean "save"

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

start_out=$(printf 'yes\nnewpw\nnewpw\nlongpass\nlongpass\n' | run_ci start 2>&1)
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
    bad "confirmation and Start output mask passwords" "plaintext appeared in Start output"
else
    ok "confirmation and Start output mask passwords"
fi

# ---- Start really applied everything --------------------------------------
grep -q '^bob:' "$ROOT/etc/passwd" \
    && ok "Start created the staged user" || bad "Start created the staged user"
if grep -q '^dave:' "$ROOT/etc/passwd" 2>/dev/null; then
    bad "Start did not create deleted users" "dave was created"
else
    ok "Start did not create deleted users"
fi
group_has wheel bob \
    && ok "Start applied administrator membership" || bad "Start applied administrator membership"
if grep -q '^bob:newpw$' "$WORK/chpasswd.log" 2>/dev/null \
   && grep -q '^ARGC=0$' "$WORK/chpasswd.args" 2>/dev/null; then
    ok "Start set the requested password over chpasswd stdin only"
else
    bad "Start set the requested password over chpasswd stdin only"
fi
if grep -qE 'newpw|longpass' "$WORK/chpasswd.args" "$WORK/chpasswd.env" 2>/dev/null; then
    bad "chpasswd never receives the secret in argv/env" "secret leaked"
else
    ok "chpasswd never receives the secret in argv/env"
fi
if grep -q '^KEYMAP=us$' "$ROOT/etc/vconsole.conf" 2>/dev/null; then
    ok "Start wrote the keyboard layout"
else
    bad "Start wrote the keyboard layout" "$(cat "$ROOT/etc/vconsole.conf" 2>/dev/null)"
fi
grep -q '^install curl git hyprland$' "$WORK/ingot.log" 2>/dev/null \
    && ok "Start installed packages with Ingot" || bad "Start installed packages with Ingot"
if [ "$(grep -Fxc 'ARGS:station wlan0 connect Home Network' "$WORK/iwctl.args" 2>/dev/null || echo 0)" -ge 2 ] \
   && [ "$(grep -Fxc 'longpass' "$WORK/iwctl.stdin" 2>/dev/null || echo 0)" -ge 2 ] \
   && ! grep -q -- '--passphrase' "$WORK/iwctl.args" 2>/dev/null; then
    ok "Start reapplied the saved Wi-Fi choice using stdin"
else
    bad "Start reapplied the saved Wi-Fi choice using stdin"
fi
if printf '%s' "$start_out" | grep -q 'Restarting wired DHCP (auto).'; then
    ok "Start reapplied the saved Ethernet choice"
else
    bad "Start reapplied the saved Ethernet choice"
fi
if [ "$(grep -Fxc 'ARGS:--ask connection up Copper-Hotspot' "$WORK/nmcli.args" 2>/dev/null || echo 0)" -ge 2 ]; then
    ok "Start reapplied the saved NetworkManager hotspot"
else
    bad "Start reapplied the saved NetworkManager hotspot"
fi
if grep -qE 'newpw|longpass' "$SETTINGS" "$WORK/iwctl.args" "$WORK/iwctl.env" \
        "$WORK/nmcli.args" "$WORK/nmcli.env" "$WORK/ingot.log" "$WORK/ingot.env" \
        "$WORK/systemctl.env" 2>/dev/null; then
    bad "no secret is saved or exposed in argv/env" "secret found outside stdin"
else
    ok "no secret is saved or exposed in argv/env"
fi
if settings_has 'version|2' \
   && settings_has 'user-v2|bob|yes|prompt' \
   && settings_has 'network-v2|wifi|Home Network|prompt' \
   && settings_has 'network-v2|hotspot-nmcli|CopperDHCP|prompt' \
   && settings_has 'network-v2|ethernet|auto|none' \
   && ! grep -qE '^(user|network)\|' "$SETTINGS"; then
    ok "post-Start settings keep only versioned placeholders and targets"
else
    bad "post-Start settings keep only versioned placeholders and targets"
fi
mode=$(file_mode "$SETTINGS")
[ "$mode" = 600 ] && ok "settings stay mode 0600 after Start" \
    || bad "settings stay mode 0600 after Start" "mode=$mode"
check_tmp_clean "Start"

# ---- legacy plaintext migration and symlink refusal -----------------------
LEG="$WORK/legacy"
mkdir -p "$LEG/etc"
cat > "$LEG/etc/copperinstaller.conf" <<'EOF'
keyboard|us
user|legacy|yes|oldsecret
user|keepnone|no|none
network|wifi|OldNet|oldpass
network|ethernet|auto
EOF
if run_ci_at "$LEG" save >/dev/null 2>&1; then
    ok "legacy settings load and save"
else
    bad "legacy settings load and save" "command failed"
fi
if grep -qE 'oldsecret|oldpass' "$LEG/etc/copperinstaller.conf" 2>/dev/null; then
    bad "legacy plaintext secrets are scrubbed on load" "plaintext survived"
else
    ok "legacy plaintext secrets are scrubbed on load"
fi
if grep -Fxq 'version|2' "$LEG/etc/copperinstaller.conf" \
   && grep -Fxq 'user-v2|legacy|yes|prompt' "$LEG/etc/copperinstaller.conf" \
   && grep -Fxq 'user-v2|keepnone|no|none' "$LEG/etc/copperinstaller.conf" \
   && grep -Fxq 'network-v2|wifi|OldNet|prompt' "$LEG/etc/copperinstaller.conf" \
   && grep -Fxq 'network-v2|ethernet|auto|none' "$LEG/etc/copperinstaller.conf" \
   && ! grep -qE '^(user|network)\|' "$LEG/etc/copperinstaller.conf"; then
    ok "legacy entries migrate to versioned prompt/none placeholders"
else
    bad "legacy entries migrate to versioned prompt/none placeholders" \
        "$(cat "$LEG/etc/copperinstaller.conf" 2>/dev/null)"
fi
if run_ci_at "$LEG" users >/dev/null 2>&1; then
    ok "versioned settings load back cleanly"
else
    bad "versioned settings load back cleanly"
fi

# ---- settings path and version rejection ----------------------------------
BADV="$WORK/badversion"
mkdir -p "$BADV/etc"
printf 'version|3\nuser-v2|alice|yes|prompt\n' > "$BADV/etc/copperinstaller.conf"
out=$(run_ci_at "$BADV" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unsupported settings version'; then
    ok "unsupported settings version is refused"
else
    bad "unsupported settings version is refused" "rc=$rc out=$out"
fi
printf 'version|2|extra\nkeyboard|us\n' > "$BADV/etc/copperinstaller.conf"
out=$(run_ci_at "$BADV" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unsupported settings version'; then
    ok "malformed version record is refused"
else
    bad "malformed version record is refused" "rc=$rc out=$out"
fi
DIRSET="$WORK/dirsettings"
mkdir -p "$DIRSET/etc/copperinstaller.conf"
out=$(run_ci_at "$DIRSET" users 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'refusing non-regular settings path'; then
    ok "directory settings path is refused"
else
    bad "directory settings path is refused" "rc=$rc out=$out"
fi

# ---- iwctl must confirm the station really connected ----------------------
DISC="$WORK/disconnected"
mkdir -p "$DISC/etc"
: > "$WORK/iwctl-disconnected"
out=$(printf '1\n1\nlongpass\nx\n' | run_ci_at "$DISC" network 2>&1) || :
rm -f "$WORK/iwctl-disconnected"
if printf '%s' "$out" | grep -q 'iwctl could not confirm Home Network is connected on wlan0' \
   && ! grep -q '^network-v2|wifi|' "$DISC/etc/copperinstaller.conf" 2>/dev/null; then
    ok "iwctl connection fails when the station is not connected"
else
    bad "iwctl connection fails when the station is not connected" "$out"
fi

# ---- failed Ingot install is reported and does not claim completion -------
FAILR="$WORK/ingotfail"
mkdir -p "$FAILR/etc"
cat > "$FAILR/etc/copperinstaller.conf" <<'EOF'
version|2
keyboard|us
package|curl
EOF
out=$(printf 'yes\n' | CI_INGOT_BIN="$WORK/ingot-fail" run_ci_at "$FAILR" start 2>&1); rc=$?
if [ "$rc" -ne 0 ] \
   && printf '%s' "$out" | grep -q 'Ingot install failed' \
   && printf '%s' "$out" | grep -q 'Settings were saved, but the selected Ingot packages were not installed.' \
   && ! printf '%s' "$out" | grep -q 'Start complete.'; then
    ok "failed Ingot install returns nonzero without Start complete"
else
    bad "failed Ingot install returns nonzero without Start complete" "rc=$rc out=$out"
fi
if grep -Fxq 'version|2' "$FAILR/etc/copperinstaller.conf" \
   && grep -Fxq 'package|curl' "$FAILR/etc/copperinstaller.conf" \
   && grep -Fxq 'install curl' "$WORK/ingot-fail.log" 2>/dev/null; then
    ok "failed Ingot install still saves versioned settings"
else
    bad "failed Ingot install still saves versioned settings"
fi

SYM="$WORK/symlink"
mkdir -p "$SYM/etc"
printf 'keepme\n' > "$WORK/victim"
ln -s "$WORK/victim" "$SYM/etc/copperinstaller.conf"
if run_ci_at "$SYM" save >/dev/null 2>&1; then
    bad "symlinked settings file is refused" "save followed a symlink"
else
    ok "symlinked settings file is refused"
fi
[ "$(cat "$WORK/victim")" = keepme ] \
    && ok "symlink target was not modified" || bad "symlink target was not modified"

echo
if [ "$fail" -eq 0 ]; then
    echo "copperinstaller-gate: all $pass checks passed"
    exit 0
fi
echo "copperinstaller-gate: $fail check(s) FAILED ($pass passed)"
exit 1
