#!/usr/bin/env bash
# Rootless structural gate for Milestone 6 hardening:
#   - per-unit systemd sandbox directives and their deliberate exceptions
#   - default-deny nftables ruleset, helper, unit and build wiring
#   - sysctl hardening drop-in values and syntax
#   - systemd-only firewall/network ordering and removal of copper-init fallback
#   - kernel hardening symbols both enabled and asserted in build.sh
# Run: bash tests/unit-hardening-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
UNITS="$REPO/iso/systemd"
OVERLAY="$REPO/iso/rootfs-overlay"
BUILD="$REPO/iso/build.sh"
NET_UNIT="$UNITS/copper-network.service"
NFT_RULES="$OVERLAY/etc/copper/firewall.nft"
SYSCTL="$OVERLAY/etc/sysctl.d/99-copper-security.conf"
FW_HELPER="$UNITS/copper-firewall"
FW_AUTH="$UNITS/copper-hotspot-auth"
FW_UNIT="$UNITS/copper-firewall.service"

pass=0; fail=0; skip=0
ok()   { echo "  ok    $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }
skipn(){ echo "  skip  $1"; skip=$((skip + 1)); }

for f in "$BUILD" "$NET_UNIT" "$NFT_RULES" "$SYSCTL" "$FW_HELPER" "$FW_AUTH" "$FW_UNIT"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

# ---- 1. per-unit sandbox directives --------------------------------------
# Keys every non-console unit carries, and the exceptions that would break the
# unit's job if copied blindly.
baseline="NoNewPrivileges=yes PrivateTmp=yes ProtectHome=yes ProtectKernelModules=yes ProtectControlGroups=yes RestrictRealtime=yes LimitCORE=0"
declare -A protect_system=(
    [copper-firstboot.service]=yes
    [copper-network.service]=yes
    [copper-seatd.service]=yes
    [copper-vmtools.service]=yes
    [copper-tty-clear.service]=strict
    [copper-plymouth.service]=full
    [copper-plymouth-quit.service]=full
    [copper-zram.service]=full
    [copper-firewall.service]=strict
)

check_unit() {
    local u=$1 f="$UNITS/$1" key val
    if [ "$u" = copper-console.service ]; then
        if [ "$(grep -c '^LimitCORE=0$' "$f")" -eq 1 ]; then
            ok "copper-console.service bounds core dumps"
        else
            bad "copper-console.service bounds core dumps" "missing LimitCORE=0"
        fi
        for key in NoNewPrivileges PrivateTmp ProtectSystem ProtectHome ProtectKernelTunables ProtectKernelModules ProtectControlGroups RestrictRealtime; do
            if grep -qE "^$key=" "$f"; then
                bad "copper-console.service leaves session sandbox off" "found $key="
            fi
        done
        ok "copper-console.service leaves session sandbox off"
        return
    fi
    for kv in $baseline; do
        key=${kv%%=*}; val=${kv#*=}
        # firstboot writes /home for the new user; ProtectHome stays off by design.
        if [ "$u" = copper-firstboot.service ] && [ "$key" = ProtectHome ]; then
            continue
        fi
        if [ "$(grep -cE "^$key=$val$" "$f")" -eq 1 ]; then
            ok "$u sets $kv"
        else
            bad "$u sets $kv" "$(grep -E "^$key=" "$f" 2>/dev/null | tr '\n' ' ')"
        fi
    done
    if [ "$u" = copper-zram.service ]; then
        if grep -qE '^ProtectKernelTunables=' "$f"; then
            bad "$u keeps ProtectKernelTunables off" "zram writes /sys and /proc/sys"
        else
            ok "$u keeps ProtectKernelTunables off"
        fi
    else
        if [ "$(grep -c '^ProtectKernelTunables=yes$' "$f")" -eq 1 ]; then
            ok "$u sets ProtectKernelTunables=yes"
        else
            bad "$u sets ProtectKernelTunables=yes" "$(grep -E '^ProtectKernelTunables=' "$f" 2>/dev/null)"
        fi
    fi
    local want=${protect_system[$u]:-}
    if [ -n "$want" ] && [ "$(grep -cE "^ProtectSystem=$want$" "$f")" -eq 1 ]; then
        ok "$u sets ProtectSystem=$want"
    else
        bad "$u sets ProtectSystem=$want" "$(grep -E '^ProtectSystem=' "$f" 2>/dev/null)"
    fi
    if [ "$u" = copper-firstboot.service ] && grep -qE '^ProtectHome=' "$f"; then
        bad "$u leaves ProtectHome unset" "the wizard writes /home"
    fi
}

declare -A known=(
    [copper-console.service]=1 [copper-firstboot.service]=1 [copper-network.service]=1
    [copper-seatd.service]=1 [copper-vmtools.service]=1 [copper-tty-clear.service]=1
    [copper-plymouth.service]=1 [copper-plymouth-quit.service]=1 [copper-zram.service]=1
    [copper-firewall.service]=1
)
for u in copper-console.service copper-firstboot.service copper-network.service \
         copper-seatd.service copper-vmtools.service copper-tty-clear.service \
         copper-plymouth.service copper-plymouth-quit.service copper-zram.service \
         copper-firewall.service; do
    check_unit "$u"
done
unknown_unit=0
for f in "$UNITS"/*.service; do
    b=$(basename "$f")
    if [ -z "${known[$b]:-}" ]; then
        bad "every shipped service is covered by the hardening matrix" "$b is not in the gate"
        unknown_unit=1
    fi
done
[ "$unknown_unit" -eq 0 ] && ok "every shipped service is covered by the hardening matrix"

if grep -rnE '^(NoNewPrivileges|PrivateTmp|ProtectHome|ProtectKernelTunables|ProtectKernelModules|ProtectControlGroups|RestrictRealtime)=(no|false|0)$' "$UNITS"/*.service >/dev/null 2>&1; then
    bad "no unit explicitly disables a baseline protection" \
        "$(grep -rnE '^(NoNewPrivileges|PrivateTmp|ProtectHome|ProtectKernelTunables|ProtectKernelModules|ProtectControlGroups|RestrictRealtime)=(no|false|0)$' "$UNITS"/*.service | tr '\n' '|')"
else
    ok "no unit explicitly disables a baseline protection"
fi

# ---- 2. firewall ruleset, helper, unit, build wiring ---------------------
has_line() { grep -qF -- "$2" "$1"; }
has_not_line() {
    if has_line "$1" "$2"; then
        bad "$3" "found forbidden '$2' in $1"
    else
        ok "$3"
    fi
}
for pat in 'add table inet copper' 'delete table inet copper' 'table inet copper {' \
           'set hotspot_ifaces {' 'type ifname' 'size 8' \
           'chain input' 'policy drop' 'chain forward' 'chain output' 'policy accept' \
           'iifname "lo" accept' \
           'ct state established,related accept' 'ct state invalid drop' \
           'ip protocol icmp icmp type echo-request accept' \
           'meta l4proto icmpv6 icmpv6 type {' \
           'ip6 saddr fe80::/10 ip6 daddr ff02::/16 meta l4proto icmpv6 icmpv6 type mld-listener-query accept' \
           'iifname @hotspot_ifaces accept' \
           'iifname @hotspot_ifaces udp sport 68 udp dport 67 accept' \
           'iifname @hotspot_ifaces udp sport 546 udp dport 547 accept' \
           'iifname @hotspot_ifaces udp dport 53 accept' \
           'iifname @hotspot_ifaces tcp dport 53 accept' \
           'udp sport 67 udp dport 68 accept' 'udp sport 547 udp dport 546 accept'; do
    if has_line "$NFT_RULES" "$pat"; then
        ok "firewall ruleset contains: $pat"
    else
        bad "firewall ruleset contains: $pat" "missing from $NFT_RULES"
    fi
done
has_not_line "$NFT_RULES" 'flush ruleset' "firewall never flushes another owner's ruleset"
has_not_line "$NFT_RULES" 'table inet filter' "firewall does not take over an inet filter table"
has_not_line "$NFT_RULES" 'iifname "wl*"' "firewall does not grant forwarding by wireless name pattern"
has_not_line "$NFT_RULES" 'ip6 nexthdr icmpv6' "firewall matches ICMPv6 through the transport-protocol expression"
if [ "$(grep -c '^table ' "$NFT_RULES")" -eq 1 ]; then
    ok "firewall defines only the Copper-owned table"
else
    bad "firewall defines only the Copper-owned table" "found $(grep -c '^table ' "$NFT_RULES") table declarations"
fi
add_line=$(grep -n '^add table inet copper$' "$NFT_RULES" | cut -d: -f1)
del_line=$(grep -n '^delete table inet copper$' "$NFT_RULES" | cut -d: -f1)
tbl_line=$(grep -n '^table inet copper {' "$NFT_RULES" | cut -d: -f1)
if [ -n "$add_line" ] && [ -n "$del_line" ] && [ -n "$tbl_line" ] \
   && [ "$add_line" -lt "$del_line" ] && [ "$del_line" -lt "$tbl_line" ]; then
    ok "firewall atomically replaces only table inet copper"
else
    bad "firewall atomically replaces only table inet copper" "add/delete/table ordering is wrong"
fi
if [ "$(grep -c 'policy drop' "$NFT_RULES")" -ge 2 ]; then
    ok "input and forward chains both default to drop"
else
    bad "input and forward chains both default to drop" "fewer than two drop policies"
fi
if [ -x "$FW_AUTH" ]; then
    ok "hotspot authorization helper is executable"
else
    bad "hotspot authorization helper is executable" "$FW_AUTH is not executable"
fi
for pat in '[ "$(id -u)" -eq 0 ]' 'table inet copper' \
           'add element inet copper hotspot_ifaces' \
           'flush set inet copper hotspot_ifaces'; do
    if has_line "$FW_AUTH" "$pat"; then
        ok "hotspot helper contains: $pat"
    else
        bad "hotspot helper contains: $pat" "missing from $FW_AUTH"
    fi
done
if grep -qF 'RULES=/etc/copper/firewall.nft' "$FW_HELPER" \
   && grep -qF 'exec "$NFT" -f "$RULES"' "$FW_HELPER" \
   && grep -qF '/usr/sbin/nft' "$FW_HELPER"; then
    ok "firewall helper loads /etc/copper/firewall.nft with nft -f"
else
    bad "firewall helper loads /etc/copper/firewall.nft with nft -f" "missing rule path or nft invocation"
fi
shell_check=
if command -v busybox >/dev/null 2>&1; then
    shell_check="busybox sh"
elif command -v dash >/dev/null 2>&1; then
    shell_check="dash"
fi
if [ -n "$shell_check" ]; then
    if $shell_check -n "$FW_HELPER" 2>/dev/null; then
        ok "firewall helper parses under $shell_check"
    else
        bad "firewall helper parses under $shell_check" "$($shell_check -n "$FW_HELPER" 2>&1)"
    fi
else
    skipn "no busybox or dash on host; firewall helper parse skipped"
fi

for pat in 'Type=oneshot' 'RemainAfterExit=yes' 'ExecStart=/usr/bin/copper-firewall' \
           'WantedBy=copper.target'; do
    if has_line "$FW_UNIT" "$pat"; then
        ok "copper-firewall.service contains: $pat"
    else
        bad "copper-firewall.service contains: $pat" "missing from unit"
    fi
done
if grep -qE '^Before=.*copper-network\.service' "$FW_UNIT" \
   && grep -qE '^Before=.*copper-firstboot\.service' "$FW_UNIT" \
   && grep -qE '^Before=.*copper-console\.service' "$FW_UNIT"; then
    ok "firewall unit is ordered before network, wizard and console"
else
    bad "firewall unit is ordered before network, wizard and console" "missing Before= edge"
fi
if grep -qx 'Requires=copper-firewall.service' "$NET_UNIT" \
   && grep -qE '^After=.*copper-firewall\.service' "$NET_UNIT"; then
    ok "copper-network requires and starts after copper-firewall"
else
    bad "copper-network requires and starts after copper-firewall" "missing Requires=/After= edge"
fi
heredoc() { # heredoc <marker> -- print the generated block that names marker
    awk -v marker="$1" '
        index($0, marker) { inside = 1; next }
        inside && /^EOF$/   { exit }
        inside               { print }
    ' "$BUILD"
}
nm_dropin=$(heredoc 'NetworkManager.service.d/10-copper-iwd.conf')
if printf '%s\n' "$nm_dropin" | grep -qx 'Wants=dbus.service iwd.service' \
   && printf '%s\n' "$nm_dropin" | grep -qx 'Requires=copper-firewall.service' \
   && printf '%s\n' "$nm_dropin" | grep -qx 'After=dbus.service iwd.service copper-firstboot.service copper-firewall.service'; then
    ok "generated NetworkManager drop-in requires and starts after copper-firewall"
else
    bad "generated NetworkManager drop-in requires and starts after copper-firewall" \
        "missing Wants/Requires/After lines in generated drop-in"
fi
if grep -qF "grep -qx 'Requires=copper-firewall.service'" "$BUILD"; then
    ok "build asserts the NetworkManager firewall dependency"
else
    bad "build asserts the NetworkManager firewall dependency" "no Requires= assertion in iso/build.sh"
fi

for pat in 'install -D -m 0755 "$ROOT/systemd/copper-firewall"' \
           'install -D -m 0755 "$ROOT/systemd/copper-hotspot-auth"' \
           '"$TGT/usr/bin/copper-firewall"' \
           '"$TGT/usr/bin/copper-hotspot-auth"' \
           'etc/sysctl.d/99-copper-security.conf etc/copper/firewall.nft; do' \
           'for cmd in usr/sbin/nft usr/bin/copper-firewall usr/bin/copper-hotspot-auth; do' \
           'copper-firewall.service; do' \
           'copper.target.wants/copper-firewall.service'; do
    if grep -qF -- "$pat" "$BUILD"; then
        ok "build.sh wires firewall: $pat"
    else
        bad "build.sh wires firewall: $pat" "missing from iso/build.sh"
    fi
done
if grep -qF '"$ROOT/systemd/copper-firewall"' "$BUILD" \
   && grep -qF 'iso/systemd/copper-firewall' "$BUILD" \
   && grep -qF '"$ROOT/systemd/copper-hotspot-auth"' "$BUILD" \
   && grep -qF 'iso/systemd/copper-hotspot-auth' "$BUILD" \
   && grep -qF 'usr/bin/copper-hotspot-auth' "$BUILD"; then
    ok "firewall and hotspot helpers are in the stamp, POSIX parse and ISO assertion lists"
else
    bad "firewall and hotspot helpers are in the stamp, POSIX parse and ISO assertion lists" \
        "missing stamp, POSIX or ISO assertion entry"
fi

# ---- 3. sysctl hardening drop-in -----------------------------------------
declare -A seen_sysctl=()
syntax_err=0
while IFS= read -r raw || [ -n "$raw" ]; do
    line=${raw%%#*}
    trimmed=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$trimmed" ] || continue
    case "$trimmed" in
        *=*) ;;
        *) bad "sysctl line has key = value form" "$raw"; syntax_err=1; continue ;;
    esac
    key=$(printf '%s' "${trimmed%%=*}" | sed 's/[[:space:]]//g')
    val=$(printf '%s' "${trimmed#*=}" | sed 's/[[:space:]]//g')
    if ! printf '%s' "$key" | grep -qE '^(kernel|vm|fs|net)\.[A-Za-z0-9_.]+$'; then
        bad "sysctl key is a clean dotted path" "$key"
        syntax_err=1
    fi
    case "$key" in *..*) bad "sysctl key has no traversal" "$key"; syntax_err=1 ;; esac
    if [ -n "${seen_sysctl[$key]:-}" ]; then
        bad "sysctl key is not duplicated" "$key appears twice"
        syntax_err=1
    fi
    seen_sysctl[$key]=$val
done < "$SYSCTL"
[ "$syntax_err" -eq 0 ] && ok "sysctl drop-in syntax is clean and duplicate-free"

check_sysctl() {
    local key=$1 want=$2 got=${seen_sysctl[$1]:-}
    if [ "$got" = "$want" ]; then
        ok "sysctl $key = $want"
    else
        bad "sysctl $key = $want" "found '${got:-<missing>}'"
    fi
}
check_sysctl kernel.kptr_restrict 2
check_sysctl kernel.dmesg_restrict 1
check_sysctl kernel.perf_event_paranoid 3
check_sysctl kernel.unprivileged_bpf_disabled 1
check_sysctl kernel.kexec_load_disabled 1
check_sysctl kernel.yama.ptrace_scope 1
check_sysctl kernel.randomize_va_space 2
check_sysctl vm.mmap_min_addr 65536
check_sysctl net.core.bpf_jit_harden 2
check_sysctl fs.protected_hardlinks 1
check_sysctl fs.protected_symlinks 1
check_sysctl fs.protected_fifos 2
check_sysctl fs.protected_regular 2
check_sysctl fs.suid_dumpable 0
check_sysctl net.ipv4.conf.all.accept_redirects 0
check_sysctl net.ipv4.conf.default.accept_redirects 0
check_sysctl net.ipv4.conf.all.secure_redirects 0
check_sysctl net.ipv4.conf.default.secure_redirects 0
check_sysctl net.ipv4.conf.all.send_redirects 0
check_sysctl net.ipv4.conf.default.send_redirects 0
check_sysctl net.ipv4.conf.all.accept_source_route 0
check_sysctl net.ipv4.conf.default.accept_source_route 0
check_sysctl net.ipv4.conf.all.rp_filter 1
check_sysctl net.ipv4.conf.default.rp_filter 1
check_sysctl net.ipv4.icmp_echo_ignore_broadcasts 1
check_sysctl net.ipv4.conf.all.log_martians 1
check_sysctl net.ipv4.tcp_syncookies 1
check_sysctl net.ipv4.tcp_rfc1337 1
check_sysctl net.ipv6.conf.all.accept_redirects 0
check_sysctl net.ipv6.conf.default.accept_redirects 0
check_sysctl net.ipv6.conf.all.accept_source_route 0
check_sysctl net.ipv6.conf.default.accept_source_route 0
if [ "${#seen_sysctl[@]}" -lt 32 ]; then
    bad "sysctl drop-in keeps every expected key" "only ${#seen_sysctl[@]} keys parsed"
else
    ok "sysctl drop-in keeps every expected key"
fi

# ---- 4. systemd-only hardening wiring ------------------------------------
if grep -rniE 'copper-init|apply_sysctl|apply_firewall|src-init' \
       "$NFT_RULES" "$SYSCTL" "$FW_HELPER" "$FW_UNIT" "$NET_UNIT" >/dev/null 2>&1; then
    bad "hardening files no longer reference the removed copper-init fallback" \
        "$(grep -rniE 'copper-init|apply_sysctl|apply_firewall|src-init' "$NFT_RULES" "$SYSCTL" "$FW_HELPER" "$FW_UNIT" "$NET_UNIT" | head -4 | tr '\n' '|')"
else
    ok "hardening files no longer reference the removed copper-init fallback"
fi
if [ ! -e "$REPO/iso/src-init/copper-init.c" ]; then
    ok "deleted copper-init.c is not resurrected"
else
    bad "deleted copper-init.c is not resurrected" "iso/src-init/copper-init.c exists"
fi
if grep -qE '^ExecStart=/usr/bin/copper-firewall$' "$FW_UNIT" \
   && grep -qE '^RemainAfterExit=yes$' "$FW_UNIT" \
   && grep -qF 'etc/sysctl.d/99-copper-security.conf' "$BUILD"; then
    ok "systemd loads the firewall unit and stages the sysctl drop-in"
else
    bad "systemd loads the firewall unit and stages the sysctl drop-in" "missing oneshot unit or staged sysctl file"
fi

# ---- 5. kernel hardening symbols enabled and asserted --------------------
ksyms="STRICT_KERNEL_RWX RANDOMIZE_BASE HARDENED_USERCOPY FORTIFY_SOURCE \
STACKPROTECTOR STACKPROTECTOR_STRONG STRICT_DEVMEM IO_STRICT_DEVMEM \
SLAB_FREELIST_RANDOM SLAB_FREELIST_HARDENED SHUFFLE_PAGE_ALLOCATOR \
INIT_ON_ALLOC_DEFAULT_ON RANDOM_KMALLOC_CACHES SECCOMP SECCOMP_FILTER \
SECURITY_YAMA IPV6 NETFILTER NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 \
NF_TABLES_IPV6 NF_CONNTRACK NFT_CT \
NAMESPACES UTS_NS IPC_NS USER_NS PID_NS NET_NS \
CGROUPS CGROUP_BPF BPF BPF_SYSCALL SECURITY SECURITY_LANDLOCK"
for s in $ksyms; do
    if grep -qF -- "--enable $s" "$BUILD"; then
        ok "build_kernel enables $s"
    else
        bad "build_kernel enables $s" "no --enable $s in iso/build.sh"
    fi
done
cfg_fn=$(sed -n '/^require_kernel_config()/,/^}/p' "$BUILD")
missing_assert=
for s in $ksyms; do
    printf '%s\n' "$cfg_fn" | grep -qE "(^|[[:space:]])$s([[:space:]\\\\;]|$)" || missing_assert="$missing_assert $s"
done
if [ -z "$missing_assert" ]; then
    ok "require_kernel_config asserts every hardening symbol"
else
    bad "require_kernel_config asserts every hardening symbol" "missing:$missing_assert"
fi
if grep -qF 'scripts/config --set-str LSM "landlock,yama"' "$BUILD"; then
    ok "build_kernel sets the active LSM list to landlock,yama"
else
    bad "build_kernel sets the active LSM list to landlock,yama" \
        "no --set-str LSM \"landlock,yama\" in iso/build.sh"
fi
if printf '%s\n' "$cfg_fn" | grep -qF 'CONFIG_LSM="landlock(,|")'; then
    ok "require_kernel_config requires landlock to lead CONFIG_LSM"
else
    bad "require_kernel_config requires landlock to lead CONFIG_LSM" \
        "no CONFIG_LSM leading-landlock assertion in require_kernel_config"
fi

echo
echo "unit hardening gate: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
