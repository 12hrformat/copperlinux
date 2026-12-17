#!/usr/bin/env bash
# Rootless structural gate for Milestone 6 hardening:
#   - per-unit systemd sandbox directives and their deliberate exceptions
#   - default-deny nftables ruleset, helper, unit and build wiring
#   - sysctl hardening drop-in values and syntax
#   - copper-init apply_sysctl/apply_firewall hooks and order before DHCP
#   - kernel hardening symbols both enabled and asserted in build.sh
# Run: bash tests/unit-hardening-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
UNITS="$REPO/iso/systemd"
OVERLAY="$REPO/iso/rootfs-overlay"
BUILD="$REPO/iso/build.sh"
INIT_C="$REPO/iso/src-init/copper-init.c"
NFT_RULES="$OVERLAY/etc/copper/firewall.nft"
SYSCTL="$OVERLAY/etc/sysctl.d/99-copper-security.conf"
FW_HELPER="$UNITS/copper-firewall"
FW_UNIT="$UNITS/copper-firewall.service"

pass=0; fail=0; skip=0
ok()   { echo "  ok    $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }
skipn(){ echo "  skip  $1"; skip=$((skip + 1)); }

for f in "$BUILD" "$INIT_C" "$NFT_RULES" "$SYSCTL" "$FW_HELPER" "$FW_UNIT"; do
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
for pat in 'flush ruleset' 'table inet filter' 'chain input' 'policy drop' 'chain forward' \
           'chain output' 'policy accept' 'iifname "lo" accept' \
           'ct state established,related accept' 'ct state invalid drop' \
           'ip protocol icmp icmp type echo-request accept' 'ip6 nexthdr icmpv6' \
           'udp sport 67 udp dport 68 accept' 'udp sport 547 udp dport 546 accept'; do
    if has_line "$NFT_RULES" "$pat"; then
        ok "firewall ruleset contains: $pat"
    else
        bad "firewall ruleset contains: $pat" "missing from $NFT_RULES"
    fi
done
if [ "$(grep -c 'policy drop' "$NFT_RULES")" -ge 2 ]; then
    ok "input and forward chains both default to drop"
else
    bad "input and forward chains both default to drop" "fewer than two drop policies"
fi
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

for pat in 'install -D -m 0755 "$ROOT/systemd/copper-firewall"' \
           '"$TGT/usr/bin/copper-firewall"' \
           'etc/sysctl.d/99-copper-security.conf etc/copper/firewall.nft' \
           'for cmd in usr/sbin/nft usr/bin/copper-firewall; do' \
           'copper-firewall.service; do' \
           'copper.target.wants/copper-firewall.service'; do
    if grep -qF -- "$pat" "$BUILD"; then
        ok "build.sh wires firewall: $pat"
    else
        bad "build.sh wires firewall: $pat" "missing from iso/build.sh"
    fi
done
if grep -qF '"$ROOT/systemd/copper-firewall"' "$BUILD" \
   && grep -qF 'iso/systemd/copper-firewall"' "$BUILD"; then
    ok "firewall helper is in the systemd stamp and POSIX parse lists"
else
    bad "firewall helper is in the systemd stamp and POSIX parse lists" "missing stamp or POSIX list entry"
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

# ---- 4. copper-init hooks ------------------------------------------------
ln_def_sysctl=$(grep -n '^static void apply_sysctl(void)' "$INIT_C" | cut -d: -f1)
ln_def_fw=$(grep -n '^static void apply_firewall(void)' "$INIT_C" | cut -d: -f1)
ln_call_sysctl=$(grep -n '^    apply_sysctl();$' "$INIT_C" | cut -d: -f1)
ln_call_fw=$(grep -n '^    apply_firewall();$' "$INIT_C" | cut -d: -f1)
ln_net=$(grep -n '^    bring_up_network();$' "$INIT_C" | cut -d: -f1)
if [ -n "$ln_def_sysctl" ] && [ -n "$ln_def_fw" ] \
   && [ -n "$ln_call_sysctl" ] && [ -n "$ln_call_fw" ] && [ -n "$ln_net" ] \
   && [ "$ln_def_sysctl" -lt "$ln_call_sysctl" ] \
   && [ "$ln_def_fw" -lt "$ln_call_fw" ] \
   && [ "$ln_call_sysctl" -lt "$ln_call_fw" ] \
   && [ "$ln_call_fw" -lt "$ln_net" ]; then
    ok "copper-init applies sysctl then firewall before bring_up_network()"
else
    bad "copper-init applies sysctl then firewall before bring_up_network()" \
        "defs=$ln_def_sysctl,$ln_def_fw calls=$ln_call_sysctl,$ln_call_fw net=$ln_net"
fi
for pat in '/etc/sysctl.d' 'strstr(key, "..")' '"/proc/sys/%s"' \
           'execl(nft, "nft", "-f", rules' '/etc/copper/firewall.nft' '/usr/sbin/nft'; do
    if grep -qF -- "$pat" "$INIT_C"; then
        ok "copper-init contains: $pat"
    else
        bad "copper-init contains: $pat" "missing from copper-init.c"
    fi
done
if grep -qF 'snprintf(path, sizeof path, "/proc/sys/%s", key)' "$INIT_C"; then
    ok "copper-init writes sysctl keys under /proc/sys only"
else
    bad "copper-init writes sysctl keys under /proc/sys only" "missing /proc/sys path construction"
fi
if command -v gcc >/dev/null 2>&1; then
    if gout=$(gcc -std=c11 -Wall -Wextra -Werror -fsyntax-only "$INIT_C" 2>&1); then
        ok "copper-init.c compiles warning-free with -Wall -Wextra -Werror"
    else
        bad "copper-init.c compiles warning-free with -Wall -Wextra -Werror" \
            "$(printf '%s' "$gout" | head -3 | tr '\n' '|')"
    fi
else
    skipn "no gcc on host; copper-init.c compile check skipped"
fi

# ---- 5. kernel hardening symbols enabled and asserted --------------------
ksyms="STRICT_KERNEL_RWX RANDOMIZE_BASE HARDENED_USERCOPY FORTIFY_SOURCE \
STACKPROTECTOR STACKPROTECTOR_STRONG STRICT_DEVMEM IO_STRICT_DEVMEM \
SLAB_FREELIST_RANDOM SLAB_FREELIST_HARDENED SHUFFLE_PAGE_ALLOCATOR \
INIT_ON_ALLOC_DEFAULT_ON RANDOM_KMALLOC_CACHES SECCOMP SECCOMP_FILTER \
SECURITY_YAMA IPV6 NETFILTER NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 \
NF_TABLES_IPV6 NF_CONNTRACK NFT_CT"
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

echo
echo "unit hardening gate: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
