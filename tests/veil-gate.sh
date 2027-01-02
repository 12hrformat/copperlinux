#!/usr/bin/env bash
# Gate for Copper Veil (iso/veil): strict policy schema, domain layout,
# privacy leases and gates, Landlock exec helper, bounded handoff helper,
# append-only rotation ledger, and the root-only CLI wiring into the image.
#
# Sections:
#   1. rootless static checks (sources, build.sh, tmpfiles, workflow, C
#      safety invariants) and helper compilation (-std=c11 -Wall -Wextra
#      -Werror -O2);
#   2. root runtime: real layout, CLI validation/corruption handling, lease
#      lifecycle, direct exec-helper Landlock/env tests, real transient
#      systemd units for session isolation/network policy/exit codes/timeouts/
#      revocation, PTY and busybox sh, handoff CLI/helper and seccomp fault
#      injection, ledger append/rotation/clear and preflight failures.
#
# Every runtime section names its prerequisites and emits explicit
# "skip" lines when a prerequisite is genuinely unavailable (missing
# compiler, Landlock ABI < 6, systemd-run unusable, tmpfs mount refused,
# no python3/curl/ip, non-x86_64).  Skips are never counted as passing.
#
# Run: sudo bash tests/veil-gate.sh   (rootless run does the static section)

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
CLI="$REPO/iso/veil/copper-veil"
EXEC_C="$REPO/iso/veil/copper-veil-exec.c"
HANDOFF_C="$REPO/iso/veil/copper-veil-handoff.c"
PTY_C="$REPO/iso/veil/copper-veil-pty.c"
CAP_PROBE="$REPO/iso/veil/copper-veil-capabilities"
BUILD="$REPO/iso/build.sh"
TMPFILES="$REPO/iso/rootfs-overlay/etc/tmpfiles.d/99-copper.conf"
WORKFLOW="$REPO/.github/workflows/build-iso.yml"
BRANCH_GATE="$REPO/tests/branch-gate.sh"
UI_LAUNCH="$REPO/iso/veil/copper-veil-ui"
UI_BACKEND="$REPO/iso/veil/ui/backend.py"
UI_MAIN="$REPO/iso/veil/ui/main.py"
UI_VIEW="$REPO/iso/veil/ui/view.py"
UI_APPLICATIONS="$REPO/iso/veil/ui/applications.py"
DESKTOP="$REPO/iso/rootfs-overlay/usr/share/applications/copper-veil.desktop"

pass=0; fail=0; skip=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL  %s -- %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }
skipn(){ printf '  skip  %s: %s\n' "$1" "$2"; skip=$((skip + 1)); }

for f in "$CLI" "$EXEC_C" "$HANDOFF_C" "$PTY_C" "$CAP_PROBE" "$BUILD" "$TMPFILES" "$WORKFLOW" "$BRANCH_GATE" "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$DESKTOP"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

CAP=$(mktemp -d "${TMPDIR:-/tmp}/veil-gate-cap.XXXXXX") || { echo "FAIL mktemp" >&2; exit 1; }
OUT="$CAP/out"; ERR="$CAP/err"; STATIC_BIN="$CAP/bin"
mkdir -p "$STATIC_BIN"
BASE=
SYN_ADDED=0
SRV_PID=
cleanup() {
    if [ -n "${SRV_PID:-}" ]; then
        kill "$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    if [ -n "${BASE:-}" ] && [ -d "$BASE" ]; then
        if command -v systemctl >/dev/null 2>&1 && [ -d "$BASE/run/leases" ]; then
            for _lf in "$BASE/run/leases"/*; do
                [ -f "$_lf" ] || continue
                case "$_lf" in *.gate) continue ;; esac
                _unit="copper-veil-${_lf##*/}"
                systemctl stop "$_unit" >/dev/null 2>&1 || true
                systemctl kill --kill-who=all --signal=SIGKILL "$_unit" >/dev/null 2>&1 || true
            done
        fi
        if command -v awk >/dev/null 2>&1 && [ -r /proc/self/mountinfo ]; then
            for _mp in $(awk -v b="$BASE/" 'index($5,b)==1{print $5}' /proc/self/mountinfo | sort -r); do
                umount "$_mp" 2>/dev/null || true
            done
        fi
        rm -rf -- "$BASE" 2>/dev/null || true
    fi
    if [ "$SYN_ADDED" = 1 ] && command -v ip >/dev/null 2>&1; then
        ip addr del 198.51.100.1/32 dev lo 2>/dev/null || true
    fi
    if [ -n "${OUTSIDE_DIR:-}" ] && [ -d "$OUTSIDE_DIR" ]; then
        rm -rf -- "$OUTSIDE_DIR" 2>/dev/null || true
    fi
    rm -rf -- "$CAP" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

req() { # label file pattern...
    _l=$1; _f=$2; shift 2
    _m=""
    for _p in "$@"; do
        grep -qF -- "$_p" "$_f" || _m="$_m [$_p]"
    done
    if [ -z "$_m" ]; then ok "$_l"; else bad "$_l" "missing in ${_f##*/}:$_m"; fi
}
req_re() { # label file regex...
    _l=$1; _f=$2; shift 2
    _m=""
    for _p in "$@"; do
        grep -qE -- "$_p" "$_f" || _m="$_m /$_p/"
    done
    if [ -z "$_m" ]; then ok "$_l"; else bad "$_l" "missing in ${_f##*/}:$_m"; fi
}
forbid() { # label file pattern
    if grep -qE -- "$3" "$2"; then
        bad "$1" "forbidden pattern /$3/ present in ${2##*/}"
    else
        ok "$1"
    fi
}
extract_fn() { # file funcname -> stdout
    awk -v n="$2" '$0 == n "() {" {on=1} on {print} on && /^}/ {exit}' "$1"
}
run_cap() { "$@" >"$OUT" 2>"$ERR"; RC=$?; }

# ---------------------------------------------------------------- static
echo "=== static: sources, build wiring, schema invariants"

if [ -s "$CLI" ] && [ -s "$EXEC_C" ] && [ -s "$HANDOFF_C" ] && [ -s "$PTY_C" ] && [ -s "$CAP_PROBE" ] && [ -s "$BUILD" ]; then
    ok "Copper Veil sources and build.sh are present and non-empty"
else
    bad "Copper Veil sources and build.sh are present and non-empty" "missing or empty file"
fi
if [ "$(head -n 1 "$CLI")" = "#!/bin/sh" ]; then
    ok "CLI shebang is #!/bin/sh"
else
    bad "CLI shebang is #!/bin/sh" "got: $(head -n 1 "$CLI")"
fi
if LC_ALL=C grep -q "$(printf '\r')" "$CLI" "$EXEC_C" "$HANDOFF_C" "$PTY_C" "$CAP_PROBE" "$BUILD" "$TMPFILES" "$WORKFLOW" "$BRANCH_GATE" "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$DESKTOP" 2>/dev/null; then
    bad "veil sources and edited files use LF line endings" "CR byte found"
else
    ok "veil sources and edited files use LF line endings"
fi
if [ -s "$UI_LAUNCH" ] && [ -s "$UI_BACKEND" ] && [ -s "$UI_MAIN" ] && [ -s "$UI_VIEW" ] && [ -s "$UI_APPLICATIONS" ] && [ -s "$DESKTOP" ]; then
    ok "Copper Veil GUI launcher, Python modules and desktop entry are present and non-empty"
else
    bad "Copper Veil GUI launcher, Python modules and desktop entry are present and non-empty" "missing or empty file"
fi
_eol_ok=1
for f in "$CLI" "$EXEC_C" "$HANDOFF_C" "$PTY_C" "$CAP_PROBE"; do
    [ "$(tail -c 1 -- "$f" | wc -l | tr -d ' ')" = 1 ] || _eol_ok=0
done
if [ "$_eol_ok" = 1 ]; then ok "veil sources end with a newline"; else bad "veil sources end with a newline" "missing trailing LF"; fi
_gui_text_ok=1
for f in "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$UI_APPLICATIONS" "$DESKTOP"; do
    [ "$(tail -c 1 -- "$f" | wc -l | tr -d ' ')" = 1 ] || _gui_text_ok=0
    LC_ALL=C grep -q '[^ -~]' "$f" 2>/dev/null && _gui_text_ok=0
done
if [ "$_gui_text_ok" = 1 ]; then
    ok "Copper Veil GUI files are printable ASCII, LF-only, and newline-terminated"
else
    bad "Copper Veil GUI files are printable ASCII, LF-only, and newline-terminated" "non-ASCII, CR, tab or missing trailing LF"
fi

if command -v dash >/dev/null 2>&1; then
    if dash -n "$CLI" 2>"$ERR"; then
        ok "dash -n parses iso/veil/copper-veil"
    else
        bad "dash -n parses iso/veil/copper-veil" "$(tr '\n' '|' < "$ERR")"
    fi
else
    skipn "dash -n parses iso/veil/copper-veil" "dash not installed"
fi
if command -v busybox >/dev/null 2>&1; then
    if busybox sh -n "$CLI" 2>"$ERR"; then
        ok "busybox sh -n parses iso/veil/copper-veil"
    else
        bad "busybox sh -n parses iso/veil/copper-veil" "$(tr '\n' '|' < "$ERR")"
    fi
else
    skipn "busybox sh -n parses iso/veil/copper-veil" "busybox not installed"
fi

# ---- build.sh wiring
_bc=$(extract_fn "$BUILD" build_copper)
if [ -n "$_bc" ]; then
    printf '%s\n' "$_bc" > "$CAP/build_copper.txt"
    req "build_copper compiles all three helpers with -std=c11" "$CAP/build_copper.txt" \
        '$CC $CFLAGS -std=c11 -o "$TGT/usr/lib/copper/veil/copper-veil-exec"' \
        '"$ROOT/veil/copper-veil-exec.c"' \
        '$CC $CFLAGS -std=c11 -o "$TGT/usr/lib/copper/veil/copper-veil-handoff"' \
        '"$ROOT/veil/copper-veil-handoff.c"' \
        '$CC $CFLAGS -std=c11 -o "$TGT/usr/lib/copper/veil/copper-veil-pty"' \
        '"$ROOT/veil/copper-veil-pty.c"'
    req "build_copper installs the CLI 0755 and helpers 0755 (no setuid)" "$CAP/build_copper.txt" \
        'install -m 0755 "$ROOT/veil/copper-veil" "$TGT/usr/bin/copper-veil"' \
        'chmod 0755 "$TGT/usr/lib/copper/veil/copper-veil-exec"' \
        '"$TGT/usr/lib/copper/veil/copper-veil-handoff"' \
        '"$TGT/usr/lib/copper/veil/copper-veil-pty"' \
        '[ -x "$TGT/usr/bin/copper-veil" ]' \
        '[ -x "$TGT/usr/lib/copper/veil/copper-veil-exec" ]' \
        '[ -x "$TGT/usr/lib/copper/veil/copper-veil-handoff" ]' \
        '[ -x "$TGT/usr/lib/copper/veil/copper-veil-pty" ]'
    req "build_copper installs the GUI launcher 0755 and Python modules 0644 (no setuid)" "$CAP/build_copper.txt" \
        'install -m 0755 "$ROOT/veil/copper-veil-ui" "$TGT/usr/bin/copper-veil-ui"' \
        'mkdir -p "$TGT/usr/lib/copper/veil/ui"' \
        'chmod 0755 "$TGT/usr/lib/copper/veil/ui"' \
        'install -m 0644 "$ROOT/veil/ui/backend.py" "$TGT/usr/lib/copper/veil/ui/backend.py"' \
        'install -m 0644 "$ROOT/veil/ui/main.py" "$TGT/usr/lib/copper/veil/ui/main.py"' \
        'install -m 0644 "$ROOT/veil/ui/view.py" "$TGT/usr/lib/copper/veil/ui/view.py"' \
        'install -m 0644 "$ROOT/veil/ui/applications.py" "$TGT/usr/lib/copper/veil/ui/applications.py"' \
        '[ -x "$TGT/usr/bin/copper-veil-ui" ]' \
        '[ -r "$TGT/usr/lib/copper/veil/ui/backend.py" ]' \
        '[ -r "$TGT/usr/lib/copper/veil/ui/main.py" ]' \
        '[ -r "$TGT/usr/lib/copper/veil/ui/view.py" ]' \
        '[ -r "$TGT/usr/lib/copper/veil/ui/applications.py" ]'
    req "build_copper skips rebuild only when the CLI, helpers, GUI launcher and modules are present" "$CAP/build_copper.txt" \
        '&& [ -x "$TGT/usr/bin/copper-veil" ] \' \
        '&& [ -x "$TGT/usr/bin/copper-veil-ui" ] \' \
        '&& [ -x "$TGT/usr/lib/copper/veil/copper-veil-exec" ] \' \
        '&& [ -x "$TGT/usr/lib/copper/veil/copper-veil-handoff" ] \' \
        '&& [ -x "$TGT/usr/lib/copper/veil/copper-veil-pty" ] \' \
        '&& [ -r "$TGT/usr/lib/copper/veil/ui/backend.py" ] \' \
        '&& [ -r "$TGT/usr/lib/copper/veil/ui/main.py" ] \' \
        '&& [ -r "$TGT/usr/lib/copper/veil/ui/view.py" ] \'
    if grep -nE '(chmod|install)[^\n]*(4[0-9]{3}|2[0-9]{3}|u\+s|g\+s)[^\n]*veil' "$CAP/build_copper.txt" >/dev/null; then
        bad "build_copper never grants setuid/setgid to veil artefacts" "setuid/setgid mode on veil file"
    else
        ok "build_copper never grants setuid/setgid to veil artefacts"
    fi
    _ok=1
    for pat in '"$ROOT/veil/copper-veil"' '"$ROOT/veil/copper-veil-exec.c"' '"$ROOT/veil/copper-veil-handoff.c"' '"$ROOT/veil/copper-veil-pty.c"' '"$ROOT/veil/copper-veil-capabilities"' '"$ROOT/veil/copper-veil-ui"' '"$ROOT/veil/ui/backend.py"' '"$ROOT/veil/ui/main.py"' '"$ROOT/veil/ui/view.py"' '"$ROOT/veil/ui/applications.py"'; do
        [ "$(printf '%s\n' "$_bc" | grep -cF -- "$pat")" -ge 2 ] || _ok=0
    done
    if [ "$_ok" = 1 ]; then
        ok "build_copper skip-guard and stamp_set hash all ten veil inputs"
    else
        bad "build_copper skip-guard and stamp_set hash all ten veil inputs" "input list mismatch"
    fi
    req "build_copper presence loop covers CLI, helpers, GUI launcher and UI modules" "$CAP/build_copper.txt" \
        'usr/bin/copper-veil usr/bin/copper-veil-ui \' \
        'usr/lib/copper/veil/copper-veil-exec \' \
        'usr/lib/copper/veil/copper-veil-handoff \' \
        'usr/lib/copper/veil/copper-veil-pty' \
        'usr/lib/copper/veil/copper-veil-capabilities; do' \
        'for f in usr/lib/copper/veil/ui/backend.py \' \
        'usr/lib/copper/veil/ui/main.py \' \
        'usr/lib/copper/veil/ui/view.py \' \
        'usr/lib/copper/veil/ui/applications.py; do' \
        'if [ ! -r "$TGT/$f" ]; then'
else
    bad "build_copper function found in build.sh" "extraction returned nothing"
fi

_as=$(extract_fn "$BUILD" assert_shell_scripts_parse)
if printf '%s\n' "$_as" | grep -qF 'iso/veil/copper-veil'; then
    ok "assert_shell_scripts_parse includes iso/veil/copper-veil"
else
    bad "assert_shell_scripts_parse includes iso/veil/copper-veil" "not in extracted function"
fi
if printf '%s\n' "$_as" | grep -qF 'iso/veil/copper-veil-ui'; then
    ok "assert_shell_scripts_parse includes iso/veil/copper-veil-ui"
else
    bad "assert_shell_scripts_parse includes iso/veil/copper-veil-ui" "not in extracted function"
fi

_bg=$(extract_fn "$BUILD" build_gui)
if [ -n "$_bg" ]; then
    printf '%s\n' "$_bg" > "$CAP/build_gui.txt"
    req "build_gui packages and verifies python3, python3-gi and gir1.2-gtk-3.0 for the Copper Veil GUI" "$CAP/build_gui.txt" \
        'python3 python3-gi gir1.2-gtk-3.0 \' \
        'usr/bin/python3 \' \
        'usr/lib/python3/dist-packages/gi/__init__.py \' \
        'usr/lib/x86_64-linux-gnu/girepository-1.0/Gtk-3.0.typelib \' \
        '[ -x "$TGT/usr/bin/python3" ]' \
        '[ -r "$TGT/usr/lib/python3/dist-packages/gi/__init__.py" ]' \
        '[ -r "$TGT/usr/lib/x86_64-linux-gnu/girepository-1.0/Gtk-3.0.typelib" ]' \
        '[ ! -x "$TGT/usr/bin/python3" ]' \
        '[ ! -r "$TGT/usr/lib/python3/dist-packages/gi/__init__.py" ]' \
        '[ ! -r "$TGT/usr/lib/x86_64-linux-gnu/girepository-1.0/Gtk-3.0.typelib" ]'
else
    bad "build_gui function found in build.sh" "extraction returned nothing"
fi

_bs=$(extract_fn "$BUILD" build_systemd)
if [ -n "$_bs" ]; then
    printf '%s\n' "$_bs" > "$CAP/build_systemd.txt"
    req "build_systemd asserts veil CLI, helpers and util-linux/systemd tools are executable" "$CAP/build_systemd.txt" \
        'usr/bin/copper-veil \' \
        'usr/lib/copper/veil/copper-veil-exec \' \
        'usr/lib/copper/veil/copper-veil-handoff \' \
        'usr/lib/copper/veil/copper-veil-pty' \
        'usr/bin/systemd-run usr/bin/systemctl usr/bin/flock \' \
        'usr/bin/mount usr/bin/umount; do'
else
    bad "build_systemd function found in build.sh" "extraction returned nothing"
fi

_bk=$(extract_fn "$BUILD" build_kernel | tr '\n' ' ')
if [ -n "${_bk// /}" ]; then
    printf '%s\n' "$_bk" > "$CAP/build_kernel.txt"
    req "build_kernel enables namespaces, cgroups, BPF, SECURITY and SECURITY_LANDLOCK" "$CAP/build_kernel.txt" \
        '--enable NAMESPACES --enable UTS_NS --enable IPC_NS --enable USER_NS' \
        '--enable PID_NS --enable NET_NS --enable CGROUPS --enable CGROUP_BPF' \
        '--enable BPF --enable BPF_SYSCALL --enable SECURITY --enable SECURITY_LANDLOCK'
    req "build_kernel sets the active LSM list to landlock,yama" "$CAP/build_kernel.txt" \
        'scripts/config --set-str LSM "landlock,yama"'
else
    bad "build_kernel enables namespaces, cgroups, BPF and Landlock" "function not found"
fi

_rk=$(extract_fn "$BUILD" require_kernel_config)
if [ -n "$_rk" ]; then
    printf '%s\n' "$_rk" > "$CAP/require_kernel_config.txt"
    req "require_kernel_config asserts namespace/cgroup/BPF/LSM symbols" "$CAP/require_kernel_config.txt" \
        'NAMESPACES UTS_NS IPC_NS USER_NS PID_NS NET_NS \' \
        'CGROUPS CGROUP_BPF BPF BPF_SYSCALL SECURITY SECURITY_LANDLOCK \'
    req "require_kernel_config requires landlock to lead CONFIG_LSM" "$CAP/require_kernel_config.txt" \
        "grep -Eq '^CONFIG_LSM=\"landlock(,|\")' \"\$cfg\""
else
    bad "require_kernel_config function found in build.sh" "extraction returned nothing"
fi

# ---- tmpfiles
_tf_ok=1
for line in \
    'd /var/lib/copper 0700 root root -' \
    'd /var/lib/copper/veil 0700 root root -' \
    'd /var/lib/copper/veil/domains 0700 root root -' \
    'd /var/lib/copper/veil/ledger 0700 root root -' \
    'd /run/copper 0700 root root -' \
    'd /run/copper/veil 0700 root root -' \
    'd /run/copper/veil/leases 0700 root root -' \
    'd /run/copper/veil/domains 0700 root root -' \
    'd /run/copper-veil 0711 root root -'; do
    grep -qxF -- "$line" "$TMPFILES" || _tf_ok=0
done
if [ "$_tf_ok" = 1 ]; then
    ok "tmpfiles creates veil state/runtime (0700) and workspace root (0711)"
else
    bad "tmpfiles creates veil state/runtime (0700) and workspace root (0711)" "missing expected d line"
fi

# ---- workflow and branch-gate wiring
_wf_ok=1
grep -qF 'tests/veil-gate.sh' "$WORKFLOW" || _wf_ok=0
grep -qF 'iso/veil/copper-veil; do' "$WORKFLOW" || _wf_ok=0
[ "$(grep -cF "'iso/veil/**'" "$WORKFLOW")" -eq 2 ] || _wf_ok=0
if [ "$_wf_ok" = 1 ]; then
    ok "build-iso.yml checks veil-gate, parses the CLI, and hashes iso/veil/** in both caches"
else
    bad "build-iso.yml checks veil-gate, parses the CLI, and hashes iso/veil/** in both caches" "wiring mismatch"
fi
req "branch-gate runs veil-gate and records skips as skipped, not passing" "$BRANCH_GATE" \
    'bash tests/veil-gate.sh' \
    'record veil-gate.sh skipped' \
    "ns=\$(printf '%s\\n' \"\$out\" | grep -c '^  skip' || true)" \
    "record veil-gate.sh ok"

# ---- C helper invariants: copper-veil-exec.c
req "exec helper requires Landlock ABI >= 6" "$EXEC_C" \
    '#define LL_MIN_ABI 6' \
    'abi < LL_MIN_ABI'
req "exec helper handles FS rights 0..14 only and no network rights" "$EXEC_C" \
    '#define LL_HANDLED_FS ((1ULL << 15) - 1)' \
    'attr.handled_access_fs = LL_HANDLED_FS;' \
    'attr.handled_access_net = 0;'
req_re "exec helper scopes abstract unix sockets and signals" "$EXEC_C" \
    '#define LL_SCOPE_ABSTRACT_UNIX_SOCKET \(1ULL << 0\)' \
    '#define LL_SCOPE_SIGNAL[[:space:]]+\(1ULL << 1\)' \
    '#define LL_SCOPES \(LL_SCOPE_ABSTRACT_UNIX_SOCKET \| LL_SCOPE_SIGNAL\)'
req "exec helper prints its scopes in --check" "$EXEC_C" \
    'printf("landlock_scopes=abstract-unix-socket,signal\n");' \
    'printf("landlock_abi=%ld\n", abi);'
req "exec helper sets no_new_privs and applies Landlock before exec" "$EXEC_C" \
    'prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)' \
    'syscall(SYS_landlock_restrict_self, ruleset_fd, 0U)' \
    'execvp(argv[cmd_index], &argv[cmd_index]);'
req "exec helper rejects missing, non-regular, non-root, writable, oversized or NUL gates" "$EXEC_C" \
    '#define GATE_MAX_BYTES 256' \
    'open(gate_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)' \
    '!S_ISREG(st.st_mode)' \
    'st.st_uid != 0' \
    '(st.st_mode & 0022) != 0' \
    'st.st_size <= 0 || st.st_size > GATE_MAX_BYTES' \
    "if (buf[i] == '\\0')" \
    'strcmp(t1, "active") != 0' \
    'strcmp(t2, expected_id) != 0' \
    'exp <= (unsigned long long)now'
_main_awk='awk '"'"'
/^int main\(int argc/ { inmain=1 }
inmain && /verify_gate\(gate, lease\)/ { v++; if (v==1) v1=NR; else if (v==2) v2=NR }
inmain && /sanitize_env\(\)/ { s=NR }
inmain && /prepare_landlock\(workspace\)/ { p=NR }
inmain && /enforce_landlock\(ruleset_fd\)/ { e=NR }
END { exit !(v==2 && v1 && s && p && e && v1<s && s<p && v2>p && v2<e) }
'"'"' "$EXEC_C"'
if eval "$_main_awk"; then
    ok "exec helper checks the gate early and again after ruleset setup before restrict"
else
    bad "exec helper checks the gate early and again after ruleset setup before restrict" "gate-check ordering in main() differs"
fi
req "exec helper clears and rebuilds a fixed environment whitelist" "$EXEC_C" \
    'clearenv()' \
    '"HOME", "PATH", "TMPDIR", "USER", "LOGNAME", "LANG", "TERM",' \
    '"XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",' \
    '"XDG_STATE_HOME", "COPPER_VEIL_DOMAIN", "COPPER_VEIL_INBOX",' \
    '"COPPER_VEIL_OUTBOX"' \
    'strcmp(name, "COPPER_VEIL_OUTBOX") == 0' \
    'strcmp(name, "XDG_CONFIG_HOME") == 0' \
    'setenv(keep[i], saved[i], 1)'
req "exec helper Landlock rules: system dirs, /dev, workspace; no /tmp" "$EXEC_C" \
    '"/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/proc", "/sys"' \
    'LL_FS_EXECUTE | LL_FS_READ_FILE | LL_FS_READ_DIR' \
    'add_path_rule(ruleset_fd, "/dev", dev_access, 1, 0, 1)' \
    'add_path_rule(ruleset_fd, workspace, ws_access, 1, 1, 1)' \
    '~(LL_FS_MAKE_CHAR | LL_FS_MAKE_BLOCK)'
if grep -qF '"/tmp"' "$EXEC_C"; then
    bad "exec helper grants no /tmp Landlock rule" "found literal /tmp in helper"
else
    ok "exec helper grants no /tmp Landlock rule"
fi
req "exec helper exit contract 125/126/127/2" "$EXEC_C" \
    'return 125;' 'return 126;' 'return 127;' 'return usage();'
forbid "C helpers do not call system()/popen()" "$EXEC_C" '\b(system|popen|execl|execlp)[[:space:]]*\('

# ---- C helper invariants: copper-veil-handoff.c
req "handoff helper bounds files at 256 MiB (metadata and copy loop)" "$HANDOFF_C" \
    '#define MAX_BYTES (256ULL * 1024ULL * 1024ULL)' \
    '(uint64_t)src_st.st_size > MAX_BYTES' \
    'total + (uint64_t)n > MAX_BYTES' \
    'src_st.st_size < 0'
req "handoff helper opens roots and outbox/inbox without following symlinks" "$HANDOFF_C" \
    'if (lstat(path, &st) != 0)' \
    'open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)' \
    'openat(from_fd, "outbox",' \
    'openat(to_fd, "inbox",' \
    '#define RESOLVE_BENEATH       0x08' \
    '#define RESOLVE_NO_SYMLINKS   0x04' \
    '#define RESOLVE_NO_MAGICLINKS 0x02' \
    'RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS |' \
    'RESOLVE_NO_MAGICLINKS);' \
    'how.flags = (uint64_t)(O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);' \
    'syscall(SYS_openat2, outbox_fd, name, &how, sizeof(how))' \
    'S_ISREG(src_st.st_mode)'
req "handoff helper creates an exclusive 0600 temp, verifies and publishes atomically" "$HANDOFF_C" \
    '".copper-handoff-%s"' \
    'O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC' \
    'fchmod(tmp_fd, 0600)' \
    'fchown(tmp_fd, dst_st.st_uid, dst_st.st_gid)' \
    'fsync(tmp_fd)' \
    'memcmp(digest_a, digest_b, 32) != 0' \
    'syscall(SYS_renameat2, inbox_fd, tmpname, inbox_fd, name,' \
    'RENAME_NOREPLACE) != 0' \
    'fsync(inbox_fd)' \
    'tmp_created && !renamed && inbox_fd >= 0' \
    'unlinkat(inbox_fd, tmpname, 0)'
req "handoff helper re-checks source inode, size, mtime and ctime" "$HANDOFF_C" \
    'fstatat(outbox_fd, name, &src_st3, AT_SYMLINK_NOFOLLOW)' \
    '!times_equal(&src_st, &src_st2)' \
    '!same_file(&src_st, &src_st3)'
req "handoff helper hashes source and read-back copy with SHA-256" "$HANDOFF_C" \
    'sha256_final(&sha, digest_a)' \
    'sha256_final(&sha, digest_b)' \
    'sha256_init(&sha)'
_n_sha=$(grep -cF 'sha256_init(&sha)' "$HANDOFF_C" || true)
if [ "$_n_sha" -eq 2 ]; then
    ok "handoff helper initialises SHA-256 for both copy and verification"
else
    bad "handoff helper initialises SHA-256 for both copy and verification" "sha256_init count=$_n_sha"
fi
req_re "handoff helper defines x86_64 syscall numbers and failure codes 2..9" "$HANDOFF_C" \
    '#define SYS_openat2 437' '#define SYS_renameat2 316' '#define SYS_getrandom 318' \
    'return 2;' 'fail\(3,' 'fail\(4,' 'fail\(5,' 'fail\(6,' 'fail\(7,' 'fail\(8,' 'fail\(9,'
req "handoff helper refuses unsafe fallbacks and validates names/roots" "$HANDOFF_C" \
    'openat2 is unavailable; refusing unsafe fallback' \
    'renameat2(RENAME_NOREPLACE) unavailable' \
    'clean_abs_path' 'valid_name' \
    'strcmp(from_arg, to_arg) == 0' \
    'same_file(&from_st, &to_st)'
forbid "handoff helper does not call system()/popen()" "$HANDOFF_C" '\b(system|popen|execl|execlp)[[:space:]]*\('

# ---- C helper invariants: copper-veil-pty.c
req "pty helper allocates its own PTY and hands TTYPath to systemd-run --wait" "$PTY_C" \
    'posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)' \
    'grantpt(master) != 0 || unlockpt(master) != 0' \
    'ptsname(master)' \
    'child_argv[n++] = (char *)"systemd-run";' \
    '"--property=StandardInput=tty"' \
    '"--property=StandardOutput=tty"' \
    '"--property=StandardError=tty"' \
    '"--property=TTYPath=%s"' \
    'execvp("systemd-run", child_argv);'
req "pty helper rejects --pty/--pipe, owns raw terminal state and restores it" "$PTY_C" \
    'copper-veil-pty: --pty/--pipe must not be passed to the proxy' \
    'cfmakeraw(&raw)' \
    'term_restore(&terms);' \
    'tcsetattr(STDIN_FILENO, TCSANOW, &ts->in_attr)' \
    'tcsetattr(STDOUT_FILENO, TCSANOW, &ts->out_attr)'
req "pty helper uses bounded buffers, handles initial master EIO and does a final drain" "$PTY_C" \
    '#define BUF_SIZE 65536' \
    'if (errno == EIO) {' \
    'master_paused = 1;' \
    'retry_at = now_ms() + RETRY_MS;' \
    'systemd-run has exited, so the unit is finished.' \
    'close(master);'
forbid "pty helper does not use a shell or exec wrappers" "$PTY_C" '\b(system|popen|execl|execlp|execv)[[:space:]]*\('

# ---- CLI invariants: iso/veil/copper-veil
req "CLI is root-only but serves help to non-root" "$CLI" \
    '[ "$(id -u)" = "0" ] || die "copper-veil must be run as root"' \
    'help|--help|-h)'
if awk '
    /help\|--help\|-h\)/ && !h { h=NR }
    /\[ "\$\(id -u\)" = "0" \]/ && !r { r=NR }
    END { exit !(h && r && h < r) }
' "$CLI"; then
    ok "CLI dispatches help before the root check"
else
    bad "CLI dispatches help before the root check" "help branch is not before root check"
fi
if grep -qE '(^|[^A-Za-z0-9_])eval([^A-Za-z0-9_]|$)' "$CLI"; then
    bad "CLI never uses eval" "found eval in CLI"
else
    ok "CLI never uses eval"
fi
req "CLI spawns sessions via env -i and a fixed --setenv whitelist" "$CLI" \
    'set -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin TERM="$_lrun_term" "$@"' \
    '"$LIB/$PTY_HELPER" -- "$@"' \
    '--setenv=HOME="$_lrun_ws/home"' \
    '--setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
    '--setenv=TMPDIR="$_lrun_ws/tmp"' \
    '--setenv=XDG_CONFIG_HOME="$_lrun_ws/home/.config"' \
    '--setenv=XDG_CACHE_HOME="$_lrun_ws/home/.cache"' \
    '--setenv=XDG_DATA_HOME="$_lrun_ws/home/.local/share"' \
    '--setenv=XDG_STATE_HOME="$_lrun_ws/home/.local/state"' \
    '--setenv=USER="$_lrun_owner"' \
    '--setenv=LOGNAME="$_lrun_owner"' \
    '--setenv=LANG=C.UTF-8' \
    '--setenv=TERM="$_lrun_term"' \
    '--setenv=COPPER_VEIL_DOMAIN="$_lrun_domain"' \
    '--setenv=COPPER_VEIL_INBOX="$_lrun_ws/inbox"' \
    '--setenv=COPPER_VEIL_OUTBOX="$_lrun_ws/outbox"'
req "CLI transient unit uses systemd-run --system --wait --quiet and disables env expansion" "$CLI" \
    'set -- systemd-run --system --wait --quiet \' \
    '--expand-environment=no --unit="$_lrun_unit" --pipe "$@"' \
    'set -- --system --wait --quiet --expand-environment=no \' \
    '"$LIB/$PTY_HELPER" -- "$@"' \
    'systemctl show --property=Result --value \' \
    'systemctl reset-failed "$_lrun_unit"' \
    '_lrun_use_pty=0' \
    'if [ -t 0 ] && [ -t 1 ]; then' \
    '"$@" 9>&-'
req "CLI unit identity, private namespaces, mounts at workspace with read-only gate" "$CLI" \
    '--property=Type=exec' \
    '--property=User="$_lrun_uid"' \
    '--property=Group="$_lrun_gid"' \
    '--property=RuntimeMaxSec="${_lrun_remaining}s"' \
    '--property=TimeoutStopSec=5s' \
    '--property=SendSIGKILL=yes' \
    '--property=KillMode=control-group' \
    '--property=WorkingDirectory="$_lrun_ws/home"' \
    '--property=BindPaths="$_lrun_root:$_lrun_ws"' \
    '--property=BindReadOnlyPaths="$_lrun_gate:$_lrun_ws/.copper-lease"' \
    '--property=ReadWritePaths="$_lrun_ws"' \
    '--property=InaccessiblePaths=-/home -/root -/run/dbus -/run/user -/run/media -/mnt -/media -/srv -/dev/shm -/dev/mqueue -/etc/copper -$STATE -$RUN' \
    '--property=PrivateTmp=yes' \
    '--property=PrivateDevices=yes' \
    '--property=PrivateIPC=yes' \
    '--property=ProtectSystem=strict' \
    '--property=ProtectHome=yes' \
    '--property=ProtectKernelTunables=yes' \
    '--property=ProtectKernelModules=yes' \
    '--property=ProtectKernelLogs=yes' \
    '--property=ProtectControlGroups=yes' \
    '--property=ProtectClock=yes' \
    '--property=ProtectHostname=yes' \
    '--property=ProtectProc=invisible' \
    '--property=RestrictNamespaces=yes' \
    '--property=RestrictRealtime=yes' \
    '--property=RestrictSUIDSGID=yes' \
    '--property=LockPersonality=yes' \
    '--property=NoNewPrivileges=yes' \
    '--property=CapabilityBoundingSet= ' \
    '--property=AmbientCapabilities= ' \
    '--property=SystemCallArchitectures=native' \
    '--property=UMask=0077' \
    '--property=LimitCORE=0' \
    '--property=LimitNOFILE=1024' \
    '--property=TasksMax=256' \
    '--property=MemoryMax=1G' \
    '--property=UnsetEnvironment=LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT LD_DEBUG'

_netcase=$(awk '$0 == "    case \"$_lrun_net\" in" {on=1} on {print} on && $0 == "    esac" {exit}' "$CLI")
_net_ok=1
_net_branch() {
    printf '%s\n' "$_netcase" | awk -v w="$1" '
        /^        (none|local|internet|\*)\)/ { cur=$1; sub(/\).*/, "", cur); next }
        cur == w { print }
    '
}
_bn=$(_net_branch none); _bl=$(_net_branch local); _bi=$(_net_branch internet); _bs=$(_net_branch '*')
[ -n "$_bn" ] && [ -n "$_bl" ] && [ -n "$_bi" ] && [ -n "$_bs" ] || _net_ok=0
case "$_bn" in *PrivateNetwork=yes*) ;; *) _net_ok=0 ;; esac
case "$_bn" in *'RestrictAddressFamilies=AF_UNIX \'*) ;; *) _net_ok=0 ;; esac
case "$_bn" in *IPAddressDeny=any*) ;; *) _net_ok=0 ;; esac
case "$_bn" in *AF_INET*|*IPAddressAllow*) _net_ok=0 ;; esac
case "$_bl" in *PrivateNetwork*) _net_ok=0 ;; esac
case "$_bl" in *'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6'*) ;; *) _net_ok=0 ;; esac
case "$_bl" in *IPAddressDeny=any*) ;; *) _net_ok=0 ;; esac
case "$_bl" in *'IPAddressAllow=127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 ::1/128 fc00::/7 fe80::/10'*) ;; *) _net_ok=0 ;; esac
case "$_bi" in *PrivateNetwork*|*IPAddressDeny*|*IPAddressAllow*) _net_ok=0 ;; esac
case "$_bi" in *'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6'*) ;; *) _net_ok=0 ;; esac
case "$_bs" in *'unknown network policy: $_lrun_net'*) ;; *) _net_ok=0 ;; esac
if [ "$_net_ok" = 1 ]; then
    ok "CLI maps none/local/internet precisely and fails closed on unknown policy"
else
    bad "CLI maps none/local/internet precisely and fails closed on unknown policy" "network case block mismatch"
fi

_gv=$(extract_fn "$CLI" gate_validate_file)
_gw=$(extract_fn "$CLI" gate_write_inplace)
if [ -n "$_gv" ] && [ -n "$_gw" ]; then
    printf '%s\n' "$_gv" > "$CAP/gate_validate.txt"
    printf '%s\n' "$_gw" > "$CAP/gate_write.txt"
    req "CLI validates gate files as root:root 0644 regular 1..256 bytes without NUL" "$CAP/gate_validate.txt" \
        '[ ! -L "$_gv_gate" ]' \
        '[ -f "$_gv_gate" ]' \
        '[ "$(stat -c '\''%u:%g'\'' "$_gv_gate")" = "0:0" ]' \
        '[ "$(stat -c '\''%a'\'' "$_gv_gate")" = "644" ]' \
        '[ "$_gv_size" -ge 1 ] && [ "$_gv_size" -le 256 ]' \
        '[ "$(tr -cd '\''\000'\'' < "$_gv_gate" | wc -c | tr -d '\'' '\'')" = "0" ]'
    req "CLI updates gates in place (same inode) and verifies read-back" "$CAP/gate_write.txt" \
        'printf '\''%s\n'\'' "$_gw_content" > "$_gw_gate"' \
        'gate_validate_file "$_gw_gate"' \
        '[ "$_gw_read" = "$_gw_content" ]'
    if grep -qE '(^|[[:space:]])mv([[:space:]]|$)' "$CAP/gate_write.txt"; then
        bad "gate_write_inplace never renames the gate" "found mv in gate_write_inplace"
    else
        ok "gate_write_inplace never renames the gate"
    fi
else
    bad "CLI gate validate/write functions found" "extraction failed"
fi
req "CLI writes gate active/closed/revoked states" "$CLI" \
    'gate_write_inplace "$LEASE_GATE" closed' \
    'gate_write_inplace "$_lr_gate" revoked' \
    '"active $_lg_id $_lg_expires"' \
    '"active $_lrun_id $_lrun_exp"'
if awk '
    /^lease_cmd_run\(\)/ { on=1 }
    on && /^    # Close the lock fd for the child/ && !sr { sr=NR }
    on && /lock_release/ && !sr { pre=NR }
    on && /lock_acquire/ && sr && !post { post=NR }
    on && /^}/ { exit }
    END { exit !(pre && sr && post && pre < sr && sr < post) }
' "$CLI"; then
    ok "lease run releases the state lock around the session invocation and re-locks after"
else
    bad "lease run releases the state lock around the session invocation and re-locks after" "lock ordering differs"
fi

req "CLI ledger uses flock, 1 MiB rotation limit and 11 TSV fields" "$CLI" \
    'flock -x 9' \
    'LEDGER_MAX=1048576' \
    'LEDGER_KEEP=5' \
    'printf '\''%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n'\'''
req "CLI strict policy schema v1 and passwd lookup" "$CLI" \
    'version=1' \
    'owner=[A-Za-z0-9_.-]+' \
    'network=(none|local|internet)' \
    'persistence=(persistent|ephemeral)' \
    'scope=strict' \
    'if (NR != 5 || bad || owner == "" || net == "" || pers == "")' \
    '$1 == u { n++; if (NF != 7) bad = 1; uid = $3; gid = $4 }' \
    'policy file is not root:root' \
    'policy file mode is not 600' \
    'policy file is a symlink' \
    'policy file contains a NUL byte'

_hc=$(extract_fn "$CLI" handoff_cmd)
if [ -n "$_hc" ]; then
    printf '%s\n' "$_hc" > "$CAP/handoff_cmd.txt"
    req "handoff CLI warns, requires --yes, preflights ledger and propagates helper rc" "$CAP/handoff_cmd.txt" \
        'warning: handoff copies raw file bytes; no sanitization, no metadata preservation, no archive extraction' \
        '[ "$_h_yes" = "1" ] || usage_fail "handoff requires --yes"' \
        'check_helper "$LIB/$HANDOFF_HELPER" handoff' \
        'ledger_preflight_unlocked' \
        '_h_out=$("$LIB/$HANDOFF_HELPER" "$_h_from_root" "$_h_to_root" "$_h_name")' \
        'denied "reason=$_h_rc"' \
        'exit "$_h_rc"' \
        'denied "reason=bad-helper-output"' \
        'exit 7' \
        'handoff.copy' \
        'handoff.deny' \
        'from=$_h_from'
    if awk '
        /ledger_preflight_unlocked/ && !pf { pf=NR }
        /_h_out=\$\("\$LIB\/\$HANDOFF_HELPER"/ && !h { h=NR }
        END { exit !(pf && h && pf < h) }
    ' "$CAP/handoff_cmd.txt"; then
        ok "handoff CLI preflights the ledger before running the helper"
    else
        bad "handoff CLI preflights the ledger before running the helper" "preflight is not before helper call"
    fi
else
    bad "handoff_cmd function found in CLI" "extraction returned nothing"
fi
req "CLI vanish/destroy verify tmpfs ephemeral roots and remove only own roots" "$CLI" \
    'mount -t tmpfs -o mode=0711,size=256m,nr_inodes=16384,nosuid,nodev' \
    'is_tmpfs_mount "$_dv_root"' \
    'die "ephemeral domain is not mounted as tmpfs: $_dv_root"' \
    'die "vanish only applies to ephemeral domains"' \
    'die "refusing to remove a mounted non-ephemeral domain root"' \
    'remove_tree "$_dv_root" || die "cannot remove domain root"' \
    'remove_tree "$_dd_root" || die "cannot remove domain root"' \
    'remove_tree "$_rw_ws"' \
    'mount point at or beneath path' \
    'unmounted-and-removed' \
    'domain.vanish' \
    'domain.destroy'
if ! grep -qF 'rm -rf --one-file-system' "$CLI"; then
    ok "CLI does not depend on GNU-only rm --one-file-system (busybox rm compatible)"
else
    bad "CLI does not depend on GNU-only rm --one-file-system (busybox rm compatible)" "GNU-only rm flag still used"
fi
if [ "$(grep -cF 'live lease(s); revoke them first' "$CLI")" -ge 3 ]; then
    ok "CLI refuses set-network, destroy and vanish while live leases exist"
else
    bad "CLI refuses set-network, destroy and vanish while live leases exist" "fewer than 3 live-lease checks"
fi
req "CLI helper check rejects missing, symlink, non-executable, non-root, writable helpers" "$CLI" \
    'helper is a symlink' \
    'not a regular executable' \
    'is not root:root' \
    'is group/other writable' \
    '0$_ch_mode & 0022'

# ---- atomicity invariants: removal preflights and two-pass ledger clear
_rt=$(extract_fn "$CLI" remove_tree)
if printf '%s\n' "$_rt" | awk '
    /path_mount_refusal "\$1"/ && !c { c=NR }
    /rm -rf -- "\$1"/ && !r { r=NR }
    END { exit !(c && r && c < r) }
'; then
    ok "remove_tree checks the mount table before rm -rf and after path validation"
else
    bad "remove_tree checks the mount table before rm -rf and after path validation" "ordering differs"
fi
for _af in domain_cmd_destroy domain_cmd_vanish; do
    _af_body=$(extract_fn "$CLI" "$_af")
    if printf '%s\n' "$_af_body" | awk '
        /workspace_removal_check/ && !c { c=NR }
        /(^|[[:space:]])(umount|remove_tree)[[:space:]]/ && !m { m=NR }
        /ledger_append/ && !l { l=NR }
        END { exit !(c && m && l && c < m && m < l) }
    '; then
        ok "$_af preflights the workspace mount check before unmount/remove and ledger append"
    else
        bad "$_af preflights the workspace mount check before unmount/remove and ledger append" "ordering differs"
    fi
done
_lcc=$(extract_fn "$CLI" ledger_cmd_clear)
if printf '%s\n' "$_lcc" | awk '
    /ledger_file_check/ && !c { c=NR }
    /rm -f --/ && !r { r=NR }
    END { exit !(c && r && c < r) }
'; then
    ok "ledger clear validates ledger paths before removing any file"
else
    bad "ledger clear validates ledger paths before removing any file" "ordering differs"
fi

# ---- compile all helpers exactly as the build does (-Werror)
CCBIN=$(command -v gcc || command -v cc || true)
HELPERS_BUILT=0
if [ -n "$CCBIN" ]; then
    _eb=1
    if "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$STATIC_BIN/copper-veil-exec" "$EXEC_C" >"$OUT" 2>"$ERR"; then
        chmod 0755 "$STATIC_BIN/copper-veil-exec"
        ok "exec helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)"
    else
        _eb=0
        bad "exec helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)" "$(head -c 400 "$ERR" | tr '\n' '|')"
    fi
    if "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$STATIC_BIN/copper-veil-handoff" "$HANDOFF_C" >"$OUT" 2>"$ERR"; then
        chmod 0755 "$STATIC_BIN/copper-veil-handoff"
        ok "handoff helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)"
    else
        _eb=0
        bad "handoff helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)" "$(head -c 400 "$ERR" | tr '\n' '|')"
    fi
    if "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$STATIC_BIN/copper-veil-pty" "$PTY_C" >"$OUT" 2>"$ERR"; then
        chmod 0755 "$STATIC_BIN/copper-veil-pty"
        ok "pty helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)"
    else
        _eb=0
        bad "pty helper compiles clean (-std=c11 -Wall -Wextra -Werror -O2)" "$(head -c 400 "$ERR" | tr '\n' '|')"
    fi
    [ "$_eb" = 1 ] && HELPERS_BUILT=1
else
    skipn "exec helper compiles clean" "no C compiler (gcc/cc) available"
    skipn "handoff helper compiles clean" "no C compiler (gcc/cc) available"
    skipn "pty helper compiles clean" "no C compiler (gcc/cc) available"
fi

if [ "$(id -u)" -ne 0 ]; then
    echo
    skipn "root runtime (layout, leases, sessions, handoff, ledger)" "must run as root (uid $(id -u))"
    echo
    echo "veil gate: $pass passed, $fail failed, $skip skipped"
    [ "$fail" -eq 0 ]
    exit $?
fi

# ================================================================ root runtime
echo
echo "=== root runtime: setup and capabilities"

BASE=$(mktemp -d /var/lib/veil-gate.XXXXXX) || { bad "runtime scratch dir created under /var/lib" "mktemp failed"; echo "veil gate: $pass passed, $fail failed, $skip skipped"; exit 1; }
chmod 711 "$BASE"
mkdir -p "$BASE/state" "$BASE/run" "$BASE/ws" "$BASE/lib"
export COPPER_VEIL_STATE_DIR="$BASE/state"
export COPPER_VEIL_RUN_DIR="$BASE/run"
export COPPER_VEIL_WORKSPACE="$BASE/ws"
export COPPER_VEIL_LIB="$BASE/lib"
S=$COPPER_VEIL_STATE_DIR; R=$COPPER_VEIL_RUN_DIR; W=$COPPER_VEIL_WORKSPACE; L=$COPPER_VEIL_LIB
if [ "$HELPERS_BUILT" = 1 ]; then
    cp "$STATIC_BIN/copper-veil-exec" "$STATIC_BIN/copper-veil-handoff" "$STATIC_BIN/copper-veil-pty" "$L/"
    chown 0:0 "$L/copper-veil-exec" "$L/copper-veil-handoff" "$L/copper-veil-pty"
    chmod 0755 "$L/copper-veil-exec" "$L/copper-veil-handoff" "$L/copper-veil-pty"
else
    skipn "helper-dependent runtime checks" "helpers did not compile"
fi

if command -v dash >/dev/null 2>&1; then CLI_RUN=(dash)
elif command -v busybox >/dev/null 2>&1; then CLI_RUN=(busybox sh)
else CLI_RUN=(sh); fi
run_cli() { run_cap "${CLI_RUN[@]}" "$CLI" "$@"; }
expect_rc() {
    _want=$1; _label=$2; shift 2
    run_cli "$@"
    if [ "$RC" = "$_want" ]; then
        ok "$_label"
    else
        bad "$_label" "want rc=$_want got $RC; out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
}
run_alt() {
    _as=$1; _ar=$2; _aw=$3; _al=$4; shift 4
    run_cap env COPPER_VEIL_STATE_DIR="$_as" COPPER_VEIL_RUN_DIR="$_ar" \
        COPPER_VEIL_WORKSPACE="$_aw" COPPER_VEIL_LIB="$_al" \
        "${CLI_RUN[@]}" "$CLI" "$@"
}
expect_alt_rc() {
    _want=$1; _label=$2; _as=$3; _ar=$4; _aw=$5; _al=$6; shift 6
    run_alt "$_as" "$_ar" "$_aw" "$_al" "$@"
    if [ "$RC" = "$_want" ]; then
        ok "$_label"
    else
        bad "$_label" "want rc=$_want got $RC; out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
}

check_mode() { # label path 'uid:gid octal'
    _got=$(stat -c '%u:%g %a' "$2" 2>/dev/null)
    if [ "$_got" = "$3" ]; then ok "$1"; else bad "$1" "want '$3' got '${_got:-missing}'"; fi
}
last_row() { tail -n 1 -- "$S/ledger/events.log" 2>/dev/null; }
row_ok() { last_row | awk -F'\t' -v want="$1" '
    {
        if (NF != 11) exit 1
        t = $2; for (i = 3; i <= 11; i++) t = t "|" $i
        exit !(($1 ~ /^[0-9]+$/) && t == want)
    }'; }
all_rows_11() { awk -F'\t' 'NF != 11 { bad = 1 } END { exit bad }' "$1"; }
lease_state() { run_cli lease show "$1"; sed -n 's/^state=//p' "$OUT"; }
lease_expiry() { run_cli lease show "$1"; sed -n 's/^expires_at=//p' "$OUT"; }

# ---- capability probes
LANDLOCK_OK=0; LL_ABI=; LL_WHY="exec helper unavailable"
if [ "$HELPERS_BUILT" = 1 ]; then
    run_cap "$L/copper-veil-exec" --check
    _ll_rc=$RC
    _ll_first=$(sed -n '1p' "$OUT")
    _ll_second=$(sed -n '2p' "$OUT")
    _ll_extra=$(sed -n '3p' "$OUT")
    _ll_abi=${_ll_second#landlock_abi=}
    _ll_shape=bad
    if [ "$_ll_first" = "landlock_scopes=abstract-unix-socket,signal" ] \
       && [ -z "$_ll_extra" ]; then
        if [ -z "$_ll_second" ]; then
            _ll_shape=none
        elif [ "$_ll_second" = "landlock_abi=$_ll_abi" ] \
             && case "$_ll_abi" in
                    ''|0*|*[!0-9]*) false ;;
                    *) [ "${#_ll_abi}" -le 12 ] ;;
                esac; then
            _ll_shape=abi
        fi
    fi
    if [ "$_ll_rc" = 0 ] && [ "$_ll_shape" = abi ] && [ "$_ll_abi" -ge 6 ]; then
        LL_ABI=$_ll_abi
        LANDLOCK_OK=1
        ok "Landlock probe: ABI $LL_ABI >= 6, scopes abstract-unix-socket,signal"
    elif [ "$_ll_rc" = 0 ] && [ "$_ll_shape" = abi ] && [ "$_ll_abi" -lt 6 ]; then
        LL_ABI=$_ll_abi
        LL_WHY="Landlock ABI $_ll_abi is below 6 (helper reported success)"
        skipn "Landlock probe: ABI >= 6 and scopes" "$LL_WHY"
    elif [ "$_ll_rc" = 125 ] \
         && { [ "$_ll_shape" = none ] \
              || { [ "$_ll_shape" = abi ] && [ "$_ll_abi" -lt 6 ]; }; }; then
        LL_ABI=$_ll_abi
        LL_WHY="Landlock unavailable (helper rc=125${LL_ABI:+, ABI $LL_ABI below 6})"
        skipn "Landlock probe: ABI >= 6 and scopes" "$LL_WHY"
    else
        LL_ABI=
        LL_WHY="Landlock probe failed unexpectedly: rc=$_ll_rc out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
        bad "Landlock probe: helper reports ABI >= 6 and scopes cleanly" "$LL_WHY"
    fi
fi

SESSIONS_OK=0; SESSIONS_WHY=""
if command -v systemd-run >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1; then
    _probeunit="copper-veil-gate-probe-$$"
    if command -v timeout >/dev/null 2>&1; then
        run_cap timeout 20 env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin systemd-run --system --wait --collect --quiet --expand-environment=no --unit="$_probeunit" /bin/true
    else
        run_cap env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin systemd-run --system --wait --collect --quiet --expand-environment=no --unit="$_probeunit" /bin/true
    fi
    if [ "$RC" = 0 ]; then
        SESSIONS_OK=1
        ok "systemd-run probe: transient system unit starts and waits"
    else
        SESSIONS_WHY="systemd-run probe failed rc=$RC: $(head -c 200 "$ERR" | tr '\n' '|')"
        systemctl reset-failed "$_probeunit" >/dev/null 2>&1 || true
    fi
else
    SESSIONS_WHY="systemd-run/systemctl not installed"
fi

TMPFS_OK=0; TMPFS_WHY=""
if command -v mount >/dev/null 2>&1 && command -v umount >/dev/null 2>&1; then
    _mp="$BASE/mntprobe"
    mkdir -p "$_mp"
    if run_cap mount -t tmpfs -o mode=0711,size=1m,nr_inodes=1024,nosuid,nodev tmpfs "$_mp"; then
        if awk -v mp="$_mp" '$5 == mp { for (i=1;i<=NF;i++) if ($i=="-" && $(i+1)=="tmpfs") f=1 } END{exit !f}' /proc/self/mountinfo; then
            TMPFS_OK=1
            ok "tmpfs mount probe: mount and mountinfo verification work"
        else
            TMPFS_WHY="mountinfo did not report tmpfs"
        fi
        umount "$_mp" 2>/dev/null || true
    else
        TMPFS_WHY="mount -t tmpfs failed rc=$RC: $(head -c 160 "$ERR" | tr '\n' '|')"
    fi
    rmdir "$_mp" 2>/dev/null || rm -rf "$_mp" 2>/dev/null || true
else
    TMPFS_WHY="mount/umount not installed"
fi

NOBODY_ID=$(awk -F: '$1 == "nobody" { print $3 ":" $4 }' /etc/passwd)
HAVE_NOBODY=0
[ "$NOBODY_ID" = "65534:65534" ] && HAVE_NOBODY=1

# ---- non-root behavior
echo
echo "=== non-root: help allowed, everything else refused"
if command -v su >/dev/null 2>&1 && [ "$HAVE_NOBODY" = 1 ]; then
    # The checkout can live under a home directory nobody cannot traverse
    # (GitHub-hosted runners do). Stage a root-owned 0755 copy in the 0711
    # scratch dir so these probes test the CLI's root check, not checkout
    # permissions or whatever mode Windows handed the working tree.
    NONROOT_CLI="$BASE/copper-veil-nonroot"
    cp -- "$CLI" "$NONROOT_CLI" && chown 0:0 "$NONROOT_CLI" && chmod 0755 "$NONROOT_CLI"
    run_cap su -s /bin/sh nobody -c "PATH=/usr/bin:/bin; exec /bin/sh \"$NONROOT_CLI\" help"
    if [ "$RC" = 0 ] && grep -q '^usage: copper-veil' "$OUT"; then
        ok "non-root help exits 0 with usage"
    else
        bad "non-root help exits 0 with usage" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    run_cap su -s /bin/sh nobody -c "PATH=/usr/bin:/bin; exec /bin/sh \"$NONROOT_CLI\" --help"
    if [ "$RC" = 0 ] && grep -q '^usage: copper-veil' "$OUT"; then
        ok "non-root --help exits 0"
    else
        bad "non-root --help exits 0" "rc=$RC"
    fi
    run_cap su -s /bin/sh nobody -c "PATH=/usr/bin:/bin; exec /bin/sh \"$NONROOT_CLI\" status"
    if [ "$RC" = 1 ] && grep -q 'must be run as root' "$ERR"; then
        ok "non-root status is refused before touching state"
    else
        bad "non-root status is refused before touching state" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    run_cap su -s /bin/sh nobody -c "PATH=/usr/bin:/bin; COPPER_VEIL_STATE_DIR=$BASE/nonroot-state COPPER_VEIL_RUN_DIR=$BASE/nonroot-run COPPER_VEIL_WORKSPACE=$BASE/nonroot-ws COPPER_VEIL_LIB=$BASE/nonroot-lib exec /bin/sh \"$NONROOT_CLI\" create d --user nobody --network none --persistence persistent"
    if [ "$RC" = 1 ] && grep -q 'must be run as root' "$ERR" && [ ! -e "$BASE/nonroot-state" ] && [ ! -e "$BASE/nonroot-run" ]; then
        ok "non-root create is refused and creates no state"
    else
        bad "non-root create is refused and creates no state" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
else
    skipn "non-root CLI refusal checks" "su or nobody account unavailable"
fi

# ---- path override validation
echo
echo "=== path overrides: clean, absolute, disjoint, root-owned, non-symlink"
_badpaths=(relative / /tmp /etc /var /home /run /usr "$BASE/state/../x" "$BASE/state/./x" "$BASE/state/" "$BASE/state//x" "$BASE/state bad")
for _bp in "${_badpaths[@]}"; do
    run_cap env COPPER_VEIL_STATE_DIR="$_bp" "${CLI_RUN[@]}" "$CLI" status
    if [ "$RC" = 1 ] && grep -q 'unsafe path override' "$ERR"; then
        ok "reject unsafe path override '$_bp'"
    else
        bad "reject unsafe path override '$_bp'" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
done
for _spec in "COPPER_VEIL_RUN_DIR=$S/run" "COPPER_VEIL_WORKSPACE=$S" "COPPER_VEIL_LIB=$S/lib" "COPPER_VEIL_RUN_DIR=$W" "COPPER_VEIL_WORKSPACE=$R/ws"; do
    _var=${_spec%%=*}; _val=${_spec#*=}
    run_cap env "$_var=$_val" "${CLI_RUN[@]}" "$CLI" status
    if [ "$RC" = 1 ] && grep -q 'paths overlap' "$ERR"; then
        ok "reject overlapping override $_var=$_val"
    else
        bad "reject overlapping override $_var=$_val" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
done
mkdir -p "$BASE/realstate"
ln -s "$BASE/realstate" "$BASE/linkstate"
run_cap env COPPER_VEIL_STATE_DIR="$BASE/linkstate" "${CLI_RUN[@]}" "$CLI" status
if [ "$RC" = 1 ] && grep -q 'refusing symlink directory' "$ERR"; then
    ok "reject symlink state directory"
else
    bad "reject symlink state directory" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
rm -f "$BASE/linkstate"; rmdir "$BASE/realstate"
mkdir -p "$BASE/badown/state"
if [ "$HAVE_NOBODY" = 1 ]; then chown nobody:nogroup "$BASE/badown/state"; fi
run_cap env COPPER_VEIL_STATE_DIR="$BASE/badown/state" "${CLI_RUN[@]}" "$CLI" status
if [ "$RC" = 1 ] && grep -q 'not root:root' "$ERR"; then
    ok "reject non-root-owned state directory"
else
    bad "reject non-root-owned state directory" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
rm -rf "$BASE/badown"

# ---- argument validation (before creating domains)
echo
echo "=== argument validation: usage errors are rc 2, business failures rc 1"
run_cli
if [ "$RC" = 2 ] && grep -q 'usage: copper-veil' "$ERR"; then ok "no arguments prints usage to stderr rc=2"; else bad "no arguments prints usage to stderr rc=2" "rc=$RC"; fi
expect_rc 2 "unknown command is rc 2" frobnicate
run_cli status extra
if [ "$RC" = 2 ]; then ok "status rejects extra arguments rc=2"; else bad "status rejects extra arguments rc=2" "rc=$RC"; fi
run_cli help
if [ "$RC" = 0 ] && grep -q '^  create ' "$OUT" && grep -q '^  lease ' "$OUT" && grep -q '^  handoff ' "$OUT"; then
    ok "help exits 0 and lists create, lease and handoff"
else
    bad "help exits 0 and lists create, lease and handoff" "rc=$RC"
fi
expect_rc 2 "create requires a domain name" create
expect_rc 2 "create rejects uppercase name" create Bad --user nobody --network none --persistence persistent
expect_rc 2 "create rejects name starting with digit" create 1lead --user nobody --network none --persistence persistent
expect_rc 2 "create rejects name starting with dash" create -lead --user nobody --network none --persistence persistent
expect_rc 2 "create rejects underscore name" create a_b --user nobody --network none --persistence persistent
expect_rc 2 "create rejects 33-character name" create aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --user nobody --network none --persistence persistent
expect_rc 2 "create rejects root as owner" create x --user root --network none --persistence persistent
expect_rc 2 "create rejects unknown owner" create x --user nosuchuser --network none --persistence persistent
expect_rc 2 "create rejects tor network" create x --user nobody --network tor --persistence persistent
expect_rc 2 "create rejects volatile persistence" create x --user nobody --network none --persistence volatile
expect_rc 2 "create rejects missing --persistence" create x --user nobody --network none
expect_rc 2 "create rejects missing --network value" create x --user nobody --network
expect_rc 2 "create rejects unknown flag" create x --user nobody --network none --persistence persistent --bad 1
expect_rc 2 "list rejects arguments" list extra
expect_rc 2 "show requires a name" show
expect_rc 2 "show rejects extra arguments" show a b
expect_rc 2 "show rejects invalid name" show Bad
expect_rc 2 "policy requires a name" policy
expect_rc 2 "set-network requires two arguments" set-network
expect_rc 2 "set-network rejects invalid network" set-network x tor
expect_rc 2 "set-network rejects extra argument" set-network x none extra
expect_rc 2 "destroy requires NAME --yes" destroy pty
expect_rc 2 "destroy rejects wrong confirmation" destroy pty --no
expect_rc 2 "destroy rejects extra argument" destroy pty --yes extra
expect_rc 2 "vanish requires NAME --yes" vanish pty
expect_rc 2 "vanish rejects wrong confirmation" vanish pty --no
expect_rc 2 "lease requires a subcommand" lease
expect_rc 2 "lease rejects unknown subcommand" lease bogus
expect_rc 2 "lease list rejects arguments" lease list extra
expect_rc 2 "lease grant requires a domain" lease grant
expect_rc 2 "lease grant rejects invalid domain" lease grant Bad --purpose x --duration 5
expect_rc 2 "lease grant requires --purpose" lease grant pty --duration 5
expect_rc 2 "lease grant requires --duration" lease grant pty --purpose x
expect_rc 2 "lease grant rejects missing --purpose value" lease grant pty --purpose
expect_rc 2 "lease grant rejects missing --duration value" lease grant pty --duration
expect_rc 2 "lease grant rejects unknown flag" lease grant pty --purpose x --duration 5 --bogus
expect_rc 2 "lease grant rejects empty purpose" lease grant pty --purpose "" --duration 5
expect_rc 2 "lease grant rejects 257-byte purpose" lease grant pty --purpose "$(printf 'a%.0s' {1..257})" --duration 5
expect_rc 2 "lease grant rejects tab in purpose" lease grant pty --purpose "$(printf 'a\tb')" --duration 5
expect_rc 2 "lease grant rejects newline in purpose" lease grant pty --purpose "$(printf 'a\nb')" --duration 5
expect_rc 2 "lease grant rejects non-ASCII purpose" lease grant pty --purpose "$(printf 'h\303\251llo')" --duration 5
for _d in 0 00 abc 1d 1h30m 25h 86401 1441m 10000000000; do
    expect_rc 2 "lease grant rejects duration '$_d'" lease grant pty --purpose x --duration "$_d"
done
expect_rc 1 "lease grant nonexistent domain is rc 1" lease grant nosuchdomain --purpose x --duration 5
expect_rc 2 "lease show requires a UUID" lease show
expect_rc 2 "lease show rejects invalid UUID" lease show not-a-uuid
expect_rc 2 "lease show rejects extra argument" lease show 11111111-1111-4111-8111-111111111111 extra
expect_rc 1 "lease show nonexistent lease is rc 1" lease show 11111111-1111-4111-8111-111111111111
expect_rc 2 "lease revoke requires a UUID" lease revoke
expect_rc 2 "lease revoke rejects invalid UUID" lease revoke not-a-uuid
expect_rc 2 "lease revoke rejects extra argument" lease revoke 11111111-1111-4111-8111-111111111111 extra
expect_rc 1 "lease revoke nonexistent lease is rc 1" lease revoke 11111111-1111-4111-8111-111111111111
expect_rc 2 "lease run requires a UUID" lease run
expect_rc 2 "lease run rejects invalid UUID" lease run not-a-uuid -- /bin/true
expect_rc 2 "lease run requires -- before command" lease run 11111111-1111-4111-8111-111111111111 /bin/true
expect_rc 2 "lease run requires a command after --" lease run 11111111-1111-4111-8111-111111111111 --
expect_rc 1 "lease run on nonexistent lease is rc 1" lease run 11111111-1111-4111-8111-111111111111 -- /bin/true
expect_rc 2 "ledger requires a subcommand" ledger
expect_rc 2 "ledger rejects unknown subcommand" ledger bogus
expect_rc 2 "ledger show rejects zero" ledger show 0
expect_rc 2 "ledger show rejects negative" ledger show -1
expect_rc 2 "ledger show rejects text" ledger show nope
expect_rc 2 "ledger show rejects >100000" ledger show 100001
expect_rc 2 "ledger show rejects extra argument" ledger show 1 2
expect_rc 2 "ledger rotate rejects arguments" ledger rotate extra
expect_rc 2 "ledger clear requires --yes" ledger clear
expect_rc 2 "ledger clear rejects wrong confirmation" ledger clear --no
expect_rc 2 "ledger clear rejects extra argument" ledger clear --yes extra
expect_rc 2 "handoff rejects no arguments" handoff
expect_rc 2 "handoff rejects missing destination" handoff --from a --name f --yes
expect_rc 2 "handoff rejects invalid source name" handoff --from Bad --to dst --name f --yes
expect_rc 2 "handoff rejects same source and destination" handoff --from src --to src --name f --yes
expect_rc 2 "handoff rejects path traversal name" handoff --from src --to dst --name '../x' --yes
expect_rc 2 "handoff rejects hidden-dot name" handoff --from src --to dst --name .hidden --yes
expect_rc 2 "handoff rejects name with slash" handoff --from src --to dst --name 'a/b' --yes
expect_rc 2 "handoff rejects unknown argument" handoff --from src --to dst --name f --yes --bogus

# ================================================================ layout/domains
echo
echo "=== layout, persistent domains and strict policy"

OWNER=nobody
OWNER_UID=$(awk -F: -v u="$OWNER" '$1 == u && NF == 7 { print $3 }' /etc/passwd)
OWNER_GID=$(awk -F: -v u="$OWNER" '$1 == u && NF == 7 { print $4 }' /etc/passwd)
case "$OWNER_UID:$OWNER_GID" in
    ''|*[!0-9:]*) OWNER_UID= OWNER_GID= ;;
esac
if [ -z "$OWNER_UID" ] || [ "$OWNER_UID" -lt 1000 ] || [ "$OWNER_UID" -gt 65534 ] \
   || [ "${OWNER_GID:-0}" -lt 1 ] || [ "${OWNER_GID:-0}" -gt 65534 ]; then
    OWNER=$(awk -F: 'NF == 7 && $3 >= 1000 && $3 <= 65534 && $4 >= 1 && $4 <= 65534 { print $1; exit }' /etc/passwd)
    OWNER_UID=$(awk -F: -v u="$OWNER" '$1 == u && NF == 7 { print $3 }' /etc/passwd)
    OWNER_GID=$(awk -F: -v u="$OWNER" '$1 == u && NF == 7 { print $4 }' /etc/passwd)
fi
if [ -z "$OWNER" ] || [ -z "$OWNER_UID" ] || [ -z "$OWNER_GID" ]; then
    bad "eligible owner account exists in /etc/passwd" "no uid 1000..65534 account found"
    echo "veil gate: $pass passed, $fail failed, $skip skipped"
    exit 1
fi
ok "eligible owner account: $OWNER ($OWNER_UID:$OWNER_GID)"
OWNER_ID="$OWNER_UID:$OWNER_GID"

out_eq() { [ "$(cat -- "$OUT")" = "$1" ]; }
ledger_lines() { wc -l < "$S/ledger/events.log" 2>/dev/null | tr -d ' '; }

run_cli list
if [ "$RC" = 0 ] && [ -z "$(cat -- "$OUT")" ]; then
    ok "initial list succeeds and is empty"
else
    bad "initial list succeeds and is empty" "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
check_mode "state dir is root:root 0700" "$S" "0:0 700"
check_mode "state/domains is root:root 0700" "$S/domains" "0:0 700"
check_mode "state/ledger is root:root 0700" "$S/ledger" "0:0 700"
check_mode "run dir is root:root 0700" "$R" "0:0 700"
check_mode "run/leases is root:root 0700" "$R/leases" "0:0 700"
check_mode "run/domains is root:root 0700" "$R/domains" "0:0 700"
check_mode "workspace root is root:root 0711" "$W" "0:0 711"
run_cli ledger show 1
if [ "$RC" = 0 ] && [ -z "$(cat -- "$OUT")" ]; then
    ok "ledger show creates and reads an empty ledger"
else
    bad "ledger show creates and reads an empty ledger" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi
check_mode "ledger events.log is root:root 0600" "$S/ledger/events.log" "0:0 600"
check_mode "state lock file is root:root 0600" "$S/.lock" "0:0 600"

run_cli status
if [ "$LANDLOCK_OK" = 1 ]; then
    if [ "$RC" = 0 ] && grep -qxF "state_dir=$S" "$OUT" \
       && grep -qxF "run_dir=$R" "$OUT" && grep -qxF "workspace=$W" "$OUT" \
       && grep -qxF "lib=$L" "$OUT" && grep -qxF "domains=0" "$OUT" \
       && grep -qxF "leases=0" "$OUT" && grep -qxF "landlock_abi=$LL_ABI" "$OUT" \
       && grep -qxF "landlock_scopes=abstract-unix-socket,signal" "$OUT"; then
        ok "status reports paths, zero domains/leases and Landlock ABI $LL_ABI + scopes"
    else
        bad "status reports paths, zero domains/leases and Landlock ABI $LL_ABI + scopes" "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|')"
    fi
else
    skipn "status reports Landlock ABI >= 6 and scopes" "$LL_WHY"
    if [ "$RC" != 0 ] && grep -q '^landlock=' "$OUT"; then
        ok "status reports Landlock unavailable when helper/ABI is below requirement"
    else
        bad "status reports Landlock unavailable when helper/ABI is below requirement" "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|')"
    fi
fi

run_cli create persist --user "$OWNER" --network none --persistence persistent
PERSIST_ID=$(cat -- "$S/domains/persist/.copper-id" 2>/dev/null)
if [ "$RC" = 0 ] && printf '%s' "$PERSIST_ID" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' \
   && out_eq "name=persist root=$S/domains/persist owner=$OWNER network=none persistence=persistent id=$PERSIST_ID"; then
    ok "create persistent domain persists exact policy and prints summary"
else
    bad "create persistent domain persists exact policy and prints summary" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi
check_mode "persistent domain .copper-id is root:root 0600" "$S/domains/persist/.copper-id" "0:0 600"
if [ -f "$S/domains/persist/.copper-id" ] && [ ! -L "$S/domains/persist/.copper-id" ] \
   && [ "$(wc -c < "$S/domains/persist/.copper-id" | tr -d ' ')" = 37 ] \
   && [ -n "$PERSIST_ID" ] \
   && [ "$(cat -- "$S/domains/persist/.copper-id")" = "$PERSIST_ID" ]; then
    ok "persistent domain identity file is a 37-byte canonical UUID line"
else
    bad "persistent domain identity file is a 37-byte canonical UUID line" "id='$PERSIST_ID' bytes=$(wc -c < "$S/domains/persist/.copper-id" 2>/dev/null | tr -d ' ')"
fi
if row_ok "domain.create|persist|-|none|persistent|-|-|-|ok|owner=$OWNER"; then
    ok "create appends domain.create ledger row with 11 TSV fields"
else
    bad "create appends domain.create ledger row with 11 TSV fields" "last=$(last_row | tr '\t' '|')"
fi
check_mode "persistent domain root is root:root 0711" "$S/domains/persist" "0:0 711"
for _d in home inbox outbox tmp; do
    check_mode "persistent domain $_d is owner $OWNER_ID 0700" "$S/domains/persist/$_d" "$OWNER_ID 700"
done
for _xdg in .config .cache .local .local/share .local/state; do
    check_mode "XDG dir home/$_xdg owned by $OWNER_ID" "$S/domains/persist/home/$_xdg" "$OWNER_ID 700"
done
check_mode "lease placeholder is root:root 0644" "$S/domains/persist/.copper-lease" "0:0 644"
if [ -f "$S/domains/persist/.copper-lease" ] && [ ! -s "$S/domains/persist/.copper-lease" ] && [ ! -L "$S/domains/persist/.copper-lease" ]; then
    ok "lease placeholder is an empty regular file"
else
    bad "lease placeholder is an empty regular file" "not empty regular"
fi
check_mode "per-domain workspace is root:root 0711" "$W/persist" "0:0 711"
check_mode "domain policy is root:root 0600" "$S/domains/persist/policy" "0:0 600"
_pol_expect=$(printf 'version=1\nowner=%s\nnetwork=none\npersistence=persistent\nscope=strict' "$OWNER")
_pol_got=$(cat -- "$S/domains/persist/policy")
if [ "$_pol_got" = "$_pol_expect" ] && [ "$(wc -l < "$S/domains/persist/policy" | tr -d ' ')" = 5 ]; then
    ok "policy file is canonical 5-line schema v1"
else
    bad "policy file is canonical 5-line schema v1" "got=$(printf '%s' "$_pol_got" | tr '\n' '|')"
fi

run_cli show persist
_expect_show=$(printf 'name=persist\nroot=%s\nworkspace=%s\nowner=%s\nnetwork=none\npersistence=persistent\nlive_leases=0\nid=%s' "$S/domains/persist" "$W/persist" "$OWNER" "$PERSIST_ID")
if [ "$RC" = 0 ] && out_eq "$_expect_show"; then
    ok "show reports domain paths, policy and live_leases=0"
else
    bad "show reports domain paths, policy and live_leases=0" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi
run_cli policy persist
if [ "$RC" = 0 ] && [ "$(cat -- "$OUT")" = "$_pol_expect" ]; then
    ok "policy command prints the stored strict policy"
else
    bad "policy command prints the stored strict policy" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi
run_cli list
if [ "$RC" = 0 ] && out_eq "name=persist root=$S/domains/persist owner=$OWNER network=none persistence=persistent id=$PERSIST_ID"; then
    ok "list shows persist with policy fields"
else
    bad "list shows persist with policy fields" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi

_n_before=$(ledger_lines)
run_cli create persist --user "$OWNER" --network local --persistence persistent
if [ "$RC" = 1 ] && grep -q 'domain already exists' "$ERR" && [ "$(ledger_lines)" = "$_n_before" ]; then
    ok "duplicate persistent create is refused without ledger change"
else
    bad "duplicate persistent create is refused without ledger change" "rc=$RC n=$_n_before->$(ledger_lines)"
fi
for _cmd in "show nosuch" "policy nosuch" "set-network nosuch local" "destroy nosuch --yes" "vanish nosuch --yes"; do
    # shellcheck disable=SC2086
    run_cli $_cmd
    if [ "$RC" = 1 ]; then ok "nonexistent domain: $_cmd rc=1"; else bad "nonexistent domain: $_cmd rc=1" "rc=$RC"; fi
done

run_cli create netdev --user "$OWNER" --network none --persistence persistent
if [ "$RC" = 0 ]; then ok "create netdev domain"; else bad "create netdev domain" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
_n_before=$(ledger_lines)
run_cli set-network netdev local
if [ "$RC" = 0 ] && out_eq "name=netdev network=local result=ok" \
   && row_ok "policy.modify|netdev|-|local|persistent|-|-|-|ok|none>local" \
   && [ "$(ledger_lines)" = "$((_n_before + 1))" ] \
   && [ "$(sed -n '3p' "$S/domains/netdev/policy")" = "network=local" ]; then
    ok "set-network rewrites policy and records none>local transition"
else
    bad "set-network rewrites policy and records none>local transition" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
fi
check_mode "policy stays 0600 after set-network" "$S/domains/netdev/policy" "0:0 600"
_n_before=$(ledger_lines); _last_before=$(last_row)
run_cli set-network netdev local
if [ "$RC" = 0 ] && out_eq "name=netdev network=local result=unchanged" \
   && [ "$(ledger_lines)" = "$_n_before" ] && [ "$(last_row)" = "$_last_before" ]; then
    ok "same-network set-network is a no-op with no ledger row"
else
    bad "same-network set-network is a no-op with no ledger row" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') n=$_n_before->$(ledger_lines)"
fi

# ---- live-lease mutation guards on a persistent domain
echo
echo "=== live lease blocks set-network, destroy and vanish; revoke unblocks"
_n_before=$(ledger_lines)
run_cli lease grant persist --purpose "mutation test" --duration 60
_gout=$(cat -- "$OUT")
PID_LEASE=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
PEXP=$(sed -n 's/.* expires_at=\([0-9][0-9]*\) .*/\1/p' "$OUT")
if [ "$RC" = 0 ] && [ -n "$PID_LEASE" ] && [ -n "$PEXP" ] \
   && [ "$_gout" = "id=$PID_LEASE domain=persist network=none persistence=persistent owner=$OWNER state=issued expires_at=$PEXP reusable=no" ]; then
    ok "lease grant prints issued lease fields"
else
    bad "lease grant prints issued lease fields" "rc=$RC out=$_gout"
fi
if row_ok "lease.grant|persist|$PID_LEASE|none|persistent|-|-|-|ok|duration=60 reusable=no expires=$PEXP" \
   && [ "$(ledger_lines)" = "$((_n_before + 1))" ]; then
    ok "lease grant appends ledger row with duration, reusable and expiry"
else
    bad "lease grant appends ledger row with duration, reusable and expiry" "last=$(last_row | tr '\t' '|')"
fi
check_mode "lease file is root:root 0600" "$R/leases/$PID_LEASE" "0:0 600"
check_mode "gate file is root:root 0644" "$R/leases/$PID_LEASE.gate" "0:0 644"
if [ "$(cat -- "$R/leases/$PID_LEASE.gate")" = "active $PID_LEASE $PEXP" ]; then
    ok "gate contains 'active <id> <expiry>'"
else
    bad "gate contains 'active <id> <expiry>'" "got=$(cat -- "$R/leases/$PID_LEASE.gate")"
fi
if ! grep -qF "mutation test" "$S/ledger/events.log"; then
    ok "lease purpose is never written to the ledger"
else
    bad "lease purpose is never written to the ledger" "purpose found in ledger"
fi
run_cli show persist
if [ "$RC" = 0 ] && grep -qxF "live_leases=1" "$OUT"; then
    ok "show reports live_leases=1 with issued lease"
else
    bad "show reports live_leases=1 with issued lease" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi
_n_before=$(ledger_lines); _pol_before=$(cat -- "$S/domains/persist/policy")
run_cli set-network persist local
if [ "$RC" = 1 ] && grep -q 'live lease(s); revoke them first' "$ERR" \
   && [ "$(ledger_lines)" = "$_n_before" ] && [ "$(cat -- "$S/domains/persist/policy")" = "$_pol_before" ]; then
    ok "set-network refuses while a live lease exists and leaves policy untouched"
else
    bad "set-network refuses while a live lease exists and leaves policy untouched" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
run_cli destroy persist --yes
if [ "$RC" = 1 ] && grep -q 'live lease(s); revoke them first' "$ERR" && [ -d "$S/domains/persist" ] && [ "$(ledger_lines)" = "$_n_before" ]; then
    ok "destroy refuses while a live lease exists"
else
    bad "destroy refuses while a live lease exists" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
run_cli vanish persist --yes
if [ "$RC" = 1 ] && grep -q 'vanish only applies to ephemeral domains' "$ERR" && [ -d "$S/domains/persist" ] && [ "$(ledger_lines)" = "$_n_before" ]; then
    ok "vanish refuses persistent domains even when leases exist"
else
    bad "vanish refuses persistent domains even when leases exist" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
run_cli lease revoke "$PID_LEASE"
if [ "$RC" = 0 ] && out_eq "revoked id=$PID_LEASE domain=persist state=revoked" \
   && row_ok "lease.revoke|persist|$PID_LEASE|none|persistent|-|-|-|ok|was=issued" \
   && [ "$(cat -- "$R/leases/$PID_LEASE.gate")" = "revoked" ] \
   && [ "$(lease_state "$PID_LEASE")" = "revoked" ]; then
    ok "lease revoke settles issued lease, rewrites gate in place and logs was=issued"
else
    bad "lease revoke settles issued lease, rewrites gate in place and logs was=issued" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') gate=$(cat -- "$R/leases/$PID_LEASE.gate" 2>/dev/null)"
fi
run_cli set-network persist local
if [ "$RC" = 0 ] && out_eq "name=persist network=local result=ok" \
   && row_ok "policy.modify|persist|-|local|persistent|-|-|-|ok|none>local"; then
    ok "set-network succeeds after the lease is revoked"
else
    bad "set-network succeeds after the lease is revoked" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
fi
run_cli vanish persist --yes
if [ "$RC" = 1 ] && grep -q 'vanish only applies to ephemeral domains' "$ERR"; then
    ok "vanish refuses a persistent domain with no live leases"
else
    bad "vanish refuses a persistent domain with no live leases" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
run_cli destroy netdev --yes
if [ "$RC" = 0 ] && out_eq "destroyed name=netdev persistence=persistent" \
   && row_ok "domain.destroy|netdev|-|local|persistent|-|-|-|ok|removed" \
   && [ ! -e "$S/domains/netdev" ] && [ ! -e "$W/netdev" ]; then
    ok "destroy removes persistent domain root and workspace, logs removed"
else
    bad "destroy removes persistent domain root and workspace, logs removed" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
fi

# ---- lease lifecycle, durations, expiry sweep and revocation idempotence
echo
echo "=== lease file schema, duration parsing, expiry sweep, revoke idempotence"
run_cli create lease --user "$OWNER" --network none --persistence persistent
if [ "$RC" = 0 ]; then ok "create lease domain"; else bad "create lease domain" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
SYM_PURPOSE='p~!@#$%^*()_+-=[]{}|;:,.<>?/ spaces'
run_cli lease grant lease --purpose "$SYM_PURPOSE" --duration 60
LID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
_gout=$(cat -- "$OUT")
if [ "$RC" = 0 ] && [ -n "$LID" ] && printf '%s\n' "$_gout" | grep -qE "^id=$LID domain=lease network=none persistence=persistent owner=$OWNER state=issued expires_at=[0-9]+ reusable=no$"; then
    ok "lease grant accepts printable punctuation and spaces in purpose"
else
    bad "lease grant accepts printable punctuation and spaces in purpose" "rc=$RC out=$_gout"
fi
_gate="$R/leases/$LID.gate"
check_mode "symbols lease file is root:root 0600" "$R/leases/$LID" "0:0 600"
check_mode "symbols lease gate is root:root 0644" "$_gate" "0:0 644"
_lissued=$(sed -n 's/^issued_at=//p' "$R/leases/$LID")
_lexpires=$(sed -n 's/^expires_at=//p' "$R/leases/$LID")
LINES=$(wc -l < "$R/leases/$LID" | tr -d ' ')
if [ "$LINES" = 15 ] && [ $((_lexpires - _lissued)) = 60 ]; then
    ok "lease file has 15 lines and 60s duration"
else
    bad "lease file has 15 lines and 60s duration" "lines=$LINES delta=$((_lexpires - _lissued))"
fi
_fexp=$(printf 'id=%s\ndomain=lease\npurpose=%s\nnetwork=none\npersistence=persistent\nowner=%s\nuid=%s\ngid=%s\nstate=issued\nissued_at=%s\nexpires_at=%s\nreusable=no\nclaimed_at=-\nunit=-\ngate=%s' \
    "$LID" "$SYM_PURPOSE" "$OWNER" "$OWNER_UID" "$OWNER_GID" "$_lissued" "$_lexpires" "$_gate")
if [ "$(cat -- "$R/leases/$LID")" = "$_fexp" ]; then
    ok "lease file matches the 15-field schema exactly"
else
    bad "lease file matches the 15-field schema exactly" "got=$(cat -- "$R/leases/$LID" | tr '\n' '|')"
fi
if [ "$(cat -- "$_gate")" = "active $LID $_lexpires" ]; then
    ok "gate holds active id and expiry"
else
    bad "gate holds active id and expiry" "got=$(cat -- "$_gate")"
fi
run_cli lease show "$LID"
if [ "$RC" = 0 ] && out_eq "$_fexp"; then
    ok "lease show prints the same 15 fields"
else
    bad "lease show prints the same 15 fields" "rc=$RC out=$(cat "$OUT" | tr '\n' '|')"
fi
run_cli lease list
_lline="id=$LID domain=lease state=issued network=none persistence=persistent owner=$OWNER reusable=no expires_at=$_lexpires"
if [ "$RC" = 0 ] && grep -qxF "$_lline" "$OUT"; then
    ok "lease list prints id/domain/state/network/persistence/owner/reusable/expiry"
else
    bad "lease list prints id/domain/state/network/persistence/owner/reusable/expiry" "rc=$RC missing: $_lline"
fi
if row_ok "lease.grant|lease|$LID|none|persistent|-|-|-|ok|duration=60 reusable=no expires=$_lexpires" \
   && ! grep -qF "$SYM_PURPOSE" "$S/ledger/events.log" \
   && ! grep -qF "mutation test" "$S/ledger/events.log"; then
    ok "ledger grant row has no purpose even for punctuation purpose"
else
    bad "ledger grant row has no purpose even for punctuation purpose" "last=$(last_row | tr '\t' '|')"
fi
run_cli lease revoke "$LID"
if [ "$RC" = 0 ] && row_ok "lease.revoke|lease|$LID|none|persistent|-|-|-|ok|was=issued"; then
    ok "revoke of symbols lease logs was=issued"
else
    bad "revoke of symbols lease logs was=issued" "rc=$RC last=$(last_row | tr '\t' '|')"
fi

check_dur() {
    _cd_dur=$1; _cd_want=$2
    run_cli lease grant lease --purpose "duration check" --duration "$_cd_dur"
    _cd_id=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" != 0 ] || [ -z "$_cd_id" ] || [ ! -f "$R/leases/$_cd_id" ]; then
        bad "duration '$_cd_dur' parses to ${_cd_want}s" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|')"
        return
    fi
    _cd_is=$(sed -n 's/^issued_at=//p' "$R/leases/$_cd_id")
    _cd_ex=$(sed -n 's/^expires_at=//p' "$R/leases/$_cd_id")
    if [ $((_cd_ex - _cd_is)) = "$_cd_want" ]; then
        ok "duration '$_cd_dur' parses to ${_cd_want}s"
    else
        bad "duration '$_cd_dur' parses to ${_cd_want}s" "got $((_cd_ex - _cd_is))s"
    fi
    run_cli lease revoke "$_cd_id"
    if [ "$RC" = 0 ] && row_ok "lease.revoke|lease|$_cd_id|none|persistent|-|-|-|ok|was=issued"; then
        ok "revoke duration lease '$_cd_dur'"
    else
        bad "revoke duration lease '$_cd_dur'" "rc=$RC"
    fi
}
check_dur 5 5
check_dur 5s 5
check_dur 24h 86400
check_dur 2m 120
check_dur 1h 3600
check_dur 90 90

run_cli create exp --user "$OWNER" --network none --persistence persistent
if [ "$RC" = 0 ]; then ok "create expiry-test domain"; else bad "create expiry-test domain" "rc=$RC"; fi
run_cli lease grant exp --purpose "expiry sweep" --duration 1
EID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
EEXP=$(sed -n 's/^expires_at=//p' "$R/leases/$EID" 2>/dev/null)
if [ "$RC" = 0 ] && [ -n "$EID" ] && [ -n "$EEXP" ]; then ok "grant 1s lease on exp"; else bad "grant 1s lease on exp" "rc=$RC"; fi
_expwait=0
while [ "$(date +%s)" -lt "$((EEXP + 1))" ] && [ "$_expwait" -lt 100 ]; do
    sleep 0.1
    _expwait=$((_expwait + 1))
done
run_cli lease list
if [ "$RC" = 0 ] && grep -qF "id=$EID domain=exp state=expired network=none persistence=persistent owner=$OWNER " "$OUT" \
   && row_ok "lease.expire|exp|$EID|none|persistent|-|-|-|ok|expired_at=$EEXP" \
   && [ "$(cat -- "$R/leases/$EID.gate")" = "closed" ]; then
    ok "expiry sweep marks issued lease expired, closes gate and logs lease.expire"
else
    bad "expiry sweep marks issued lease expired, closes gate and logs lease.expire" "rc=$RC out=$(grep -F "$EID" "$OUT" 2>/dev/null) last=$(last_row | tr '\t' '|') gate=$(cat -- "$R/leases/$EID.gate" 2>/dev/null)"
fi
if [ "$(lease_state "$EID")" = "expired" ]; then ok "expired lease show state=expired"; else bad "expired lease show state=expired" "state=$(lease_state "$EID")"; fi
if [ "$HELPERS_BUILT" = 1 ]; then
    run_cli lease run "$EID" -- /bin/true
    if [ "$RC" = 1 ] && grep -qE 'expired|not issued' "$ERR"; then
        ok "lease run refuses an expired lease"
    else
        bad "lease run refuses an expired lease" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
else
    skipn "lease run refuses an expired lease" "helpers did not compile"
fi
run_cli destroy exp --yes
if [ "$RC" = 0 ] && row_ok "domain.destroy|exp|-|none|persistent|-|-|-|ok|removed"; then
    ok "destroy removes expired-lease domain and logs removal"
else
    bad "destroy removes expired-lease domain and logs removal" "rc=$RC last=$(last_row | tr '\t' '|')"
fi

run_cli lease grant lease --purpose "revoke idempotence" --duration 60
RID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
_rgate="$R/leases/$RID.gate"
if [ "$RC" = 0 ] && [ -n "$RID" ]; then ok "grant lease for revoke idempotence"; else bad "grant lease for revoke idempotence" "rc=$RC"; fi
_rinode=$(stat -c '%i' "$_rgate" 2>/dev/null)
run_cli lease revoke "$RID"
if [ "$RC" = 0 ] && [ "$(stat -c '%i' "$_rgate" 2>/dev/null)" = "$_rinode" ] \
   && [ "$(cat -- "$_rgate")" = "revoked" ]; then
    ok "revoke rewrites the gate in place, keeping inode"
else
    bad "revoke rewrites the gate in place, keeping inode" "rc=$RC inode=$_rinode->$(stat -c '%i' "$_rgate" 2>/dev/null)"
fi
_n_before=$(ledger_lines); _last_before=$(last_row)
run_cli lease revoke "$RID"
if [ "$RC" = 0 ] && out_eq "revoked id=$RID domain=lease state=revoked" \
   && [ "$(ledger_lines)" = "$_n_before" ] && [ "$(last_row)" = "$_last_before" ] \
   && [ "$(stat -c '%i' "$_rgate" 2>/dev/null)" = "$_rinode" ] \
   && [ "$(lease_state "$RID")" = "revoked" ]; then
    ok "second revoke is an idempotent no-op with no new ledger row"
else
    bad "second revoke is an idempotent no-op with no new ledger row" "rc=$RC n=$_n_before->$(ledger_lines)"
fi

# ---- fail-closed corruption handling: leases and gates
echo
echo "=== corrupted lease/gate entries fail closed and recover only when restored"
run_cli lease grant lease --purpose "corruption tests" --duration 60
C1=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
if [ "$RC" = 0 ] && [ -n "$C1" ]; then ok "grant lease for corruption tests"; else bad "grant lease for corruption tests" "rc=$RC"; fi
cp -p -- "$R/leases/$C1" "$CAP/lease.file" || bad "backup lease file" "cp failed"
cp -p -- "$R/leases/$C1.gate" "$CAP/lease.gate" || bad "backup lease gate" "cp failed"
restore_lease_c1() {
    cp -p -- "$CAP/lease.file" "$R/leases/$C1" || return 1
    chown 0:0 "$R/leases/$C1" && chmod 600 "$R/leases/$C1"
    cp -p -- "$CAP/lease.gate" "$R/leases/$C1.gate" || return 1
    chown 0:0 "$R/leases/$C1.gate" && chmod 644 "$R/leases/$C1.gate"
}
chmod 644 "$R/leases/$C1"
run_cli lease show "$C1"
if [ "$RC" = 1 ] && grep -q 'mode is not 600' "$ERR"; then ok "lease file mode 644 is rejected"; else bad "lease file mode 644 is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
run_cli lease list
if [ "$RC" = 1 ]; then ok "lease list fails on a 644 lease file"; else bad "lease list fails on a 644 lease file" "rc=$RC"; fi
restore_lease_c1
printf 'junk=1\n' >> "$R/leases/$C1"
run_cli lease show "$C1"
if [ "$RC" = 1 ] && grep -q 'schema v1' "$ERR"; then ok "lease file with an extra line is rejected"; else bad "lease file with an extra line is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
restore_lease_c1
printf '\000' >> "$R/leases/$C1"
run_cli lease show "$C1"
if [ "$RC" = 1 ] && grep -q 'NUL byte' "$ERR"; then ok "lease file containing a NUL byte is rejected"; else bad "lease file containing a NUL byte is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
restore_lease_c1
run_cli lease show "$C1"
if [ "$RC" = 0 ] && [ "$(lease_state "$C1")" = "issued" ]; then ok "restored lease loads as issued again"; else bad "restored lease loads as issued again" "rc=$RC"; fi

# missing gate: reads fail closed, revoke recreates the gate in place
mv -- "$R/leases/$C1.gate" "$CAP/lease.gate.moved"
run_cli lease list
if [ "$RC" = 1 ] && grep -q 'gate file missing' "$ERR"; then ok "missing gate fails lease list"; else bad "missing gate fails lease list" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
run_cli lease show "$C1"
if [ "$RC" = 1 ] && grep -q 'gate file missing' "$ERR"; then ok "missing gate fails lease show"; else bad "missing gate fails lease show" "rc=$RC"; fi
run_cli lease revoke "$C1"
if [ "$RC" = 0 ] && [ -f "$R/leases/$C1.gate" ] && [ ! -L "$R/leases/$C1.gate" ] \
   && [ "$(stat -c '%u:%g %a' "$R/leases/$C1.gate")" = "0:0 644" ] \
   && [ "$(cat -- "$R/leases/$C1.gate")" = "revoked" ] && [ "$(lease_state "$C1")" = "revoked" ]; then
    ok "revoke recreates a missing gate as root 0644 revoked and settles lease"
else
    bad "revoke recreates a missing gate as root 0644 revoked and settles lease" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi
rm -f -- "$CAP/lease.gate.moved" "$CAP/lease.gate"

# corrupt gate shapes on a fresh issued lease
run_cli lease grant lease --purpose "gate corruption" --duration 60
C2=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
g2="$R/leases/$C2.gate"
if [ "$RC" = 0 ] && [ -n "$C2" ]; then ok "grant second lease for gate corruption"; else bad "grant second lease for gate corruption" "rc=$RC"; fi
cp -p -- "$g2" "$CAP/gate2.bak" || bad "backup gate2" "cp failed"
restore_g2() { cp -p -- "$CAP/gate2.bak" "$g2" && chown 0:0 "$g2" && chmod 644 "$g2"; }
mv -- "$g2" "$CAP/gate2.real"
ln -s "$CAP/gate2.real" "$g2"
run_cli lease show "$C2"
if [ "$RC" = 1 ] && grep -q 'gate file is a symlink' "$ERR"; then ok "symlink gate fails lease show"; else bad "symlink gate fails lease show" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
run_cli lease revoke "$C2"
if [ "$RC" = 1 ] && [ -L "$g2" ] && [ "$(sed -n 's/^state=//p' "$R/leases/$C2")" = "issued" ]; then
    ok "symlink gate fails revoke without changing lease state"
else
    bad "symlink gate fails revoke without changing lease state" "rc=$RC"
fi
rm -f -- "$g2" "$CAP/gate2.real"; restore_g2
chmod 664 "$g2"
run_cli lease show "$C2"
if [ "$RC" = 1 ] && grep -q 'gate file mode is not 644' "$ERR"; then ok "group-writable gate is rejected by show"; else bad "group-writable gate is rejected by show" "rc=$RC"; fi
restore_g2
chown "$OWNER_ID" "$g2"
run_cli lease show "$C2"
if [ "$RC" = 1 ] && grep -q 'gate file is not root:root' "$ERR"; then ok "non-root-owned gate is rejected by show"; else bad "non-root-owned gate is rejected by show" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
run_cli lease revoke "$C2"
if [ "$RC" = 1 ] && grep -q 'gate is not root:root' "$ERR" \
   && [ "$(sed -n 's/^state=//p' "$R/leases/$C2")" = "issued" ]; then
    ok "revoke refuses a non-root-owned gate and leaves lease issued"
else
    bad "revoke refuses a non-root-owned gate and leaves lease issued" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi
restore_g2
head -c 300 /dev/zero | tr '\0' 'x' > "$g2"
run_cli lease show "$C2"
if [ "$RC" = 1 ] && grep -q 'gate file has an invalid size' "$ERR"; then ok "oversized gate is rejected by show"; else bad "oversized gate is rejected by show" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
restore_g2
run_cli lease show "$C2"
if [ "$RC" = 0 ] && [ "$(lease_state "$C2")" = "issued" ]; then ok "restored gate loads lease as issued"; else bad "restored gate loads lease as issued" "rc=$RC"; fi
chmod 664 "$g2"
run_cli lease revoke "$C2"
if [ "$RC" = 0 ] && [ "$(stat -c '%u:%g %a' "$g2")" = "0:0 644" ] \
   && [ "$(cat -- "$g2")" = "revoked" ] \
   && [ "$(sed -n 's/^state=//p' "$R/leases/$C2")" = "revoked" ] \
   && row_ok "lease.revoke|lease|$C2|none|persistent|-|-|-|ok|was=issued"; then
    ok "revoke rewrites a root-owned mode-664 gate to 644 revoked and logs was=issued"
else
    bad "revoke rewrites a root-owned mode-664 gate to 644 revoked and logs was=issued" "rc=$RC gate=$(stat -c '%u:%g %a' "$g2" 2>/dev/null) out=$(cat "$OUT" | tr '\n' '|')"
fi
run_cli lease grant lease --purpose "oversized gate revoke" --duration 60
C3=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
g3="$R/leases/$C3.gate"
if [ "$RC" = 0 ] && [ -n "$C3" ]; then ok "grant third lease for oversized gate revoke"; else bad "grant third lease for oversized gate revoke" "rc=$RC"; fi
head -c 300 /dev/zero | tr '\0' 'x' > "$g3"
run_cli lease revoke "$C3"
if [ "$RC" = 0 ] && [ "$(stat -c '%u:%g %a' "$g3")" = "0:0 644" ] \
   && [ "$(cat -- "$g3")" = "revoked" ] \
   && [ "$(sed -n 's/^state=//p' "$R/leases/$C3")" = "revoked" ] \
   && row_ok "lease.revoke|lease|$C3|none|persistent|-|-|-|ok|was=issued"; then
    ok "revoke rewrites an oversized root-owned gate to 644 revoked and logs was=issued"
else
    bad "revoke rewrites an oversized root-owned gate to 644 revoked and logs was=issued" "rc=$RC gate=$(stat -c '%u:%g %a' "$g3" 2>/dev/null) gateval=$(cat -- "$g3" 2>/dev/null)"
fi

ORPHAN=22222222-2222-4222-8222-222222222222
printf 'active %s 9999999999\n' "$ORPHAN" > "$R/leases/$ORPHAN.gate"
chown 0:0 "$R/leases/$ORPHAN.gate"; chmod 644 "$R/leases/$ORPHAN.gate"
run_cli lease list
if [ "$RC" = 1 ] && grep -q 'orphan gate file without a lease' "$ERR"; then ok "orphan .gate entry fails lease list"; else bad "orphan .gate entry fails lease list" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
rm -f -- "$R/leases/$ORPHAN.gate"
printf 'x\n' > "$R/leases/not-a-lease"
chown 0:0 "$R/leases/not-a-lease"; chmod 600 "$R/leases/not-a-lease"
run_cli lease list
if [ "$RC" = 1 ] && grep -q 'unexpected entry in lease directory' "$ERR"; then ok "unexpected lease-directory entry fails lease list"; else bad "unexpected lease-directory entry fails lease list" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
rm -f -- "$R/leases/not-a-lease"
run_cli lease list
if [ "$RC" = 0 ]; then ok "lease list succeeds after corruption cleanup"; else bad "lease list succeeds after corruption cleanup" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi

# ---- fail-closed policy corruption handling
echo
echo "=== corrupted or tampered domain policy fails closed"
run_cli create pol --user "$OWNER" --network none --persistence persistent
if [ "$RC" = 0 ]; then ok "create pol domain for corruption tests"; else bad "create pol domain for corruption tests" "rc=$RC"; fi
cp -p -- "$S/domains/pol/policy" "$CAP/pol.bak" || bad "backup pol policy" "cp failed"
restore_policy() {
    rm -f -- "$S/domains/pol/policy" || return 1
    cp -- "$CAP/pol.bak" "$S/domains/pol/policy" || return 1
    chown 0:0 "$S/domains/pol/policy" && chmod 600 "$S/domains/pol/policy"
}
policy_bad() {
    run_cli show pol
    if [ "$RC" = 1 ]; then
        ok "$1"
    else
        bad "$1" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|')"
    fi
    if ! restore_policy; then bad "restore policy after: $1" "copy failed"; fi
}
chmod 644 "$S/domains/pol/policy"
policy_bad "policy with mode 644 is rejected"
printf 'extra=1\n' >> "$S/domains/pol/policy"
policy_bad "policy with an extra line is rejected"
printf '\000' >> "$S/domains/pol/policy"
policy_bad "policy with a NUL byte is rejected"
printf 'version=1\nowner=%s\nnetwork=tor\npersistence=persistent\nscope=strict\n' "$OWNER" > "$S/domains/pol/policy"
run_cli list
if [ "$RC" = 1 ]; then ok "list fails on a policy with network=tor"; else bad "list fails on a policy with network=tor" "rc=$RC"; fi
policy_bad "policy with network=tor is rejected"
printf 'version=1\nowner=%s\nnetwork=none\npersistence=persistent\nscope=weak\n' "$OWNER" > "$S/domains/pol/policy"
policy_bad "policy with scope=weak is rejected"
printf 'version=1\nowner=nosuchuser\nnetwork=none\npersistence=persistent\nscope=strict\n' > "$S/domains/pol/policy"
policy_bad "policy with an unknown owner is rejected"
printf 'owner=%s\nversion=1\nnetwork=none\npersistence=persistent\nscope=strict\n' "$OWNER" > "$S/domains/pol/policy"
policy_bad "policy with swapped line order is rejected"
printf 'version=1\nowner=%s\nnetwork=none\npersistence=persistent\nscope=strict' "$OWNER" > "$S/domains/pol/policy"
policy_bad "policy without trailing newline is rejected"
mv -- "$S/domains/pol/policy" "$CAP/pol.real"
ln -s "$CAP/pol.real" "$S/domains/pol/policy"
run_cli show pol
if [ "$RC" = 1 ] && grep -q 'policy file is a symlink' "$ERR"; then ok "symlink policy is rejected"; else bad "symlink policy is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
restore_policy
rm -f -- "$CAP/pol.real"
run_cli show pol
if [ "$RC" = 0 ]; then ok "policy restored after symlink case"; else bad "policy restored after symlink case" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
chmod 700 "$S/domains/pol"
run_cli show pol
if [ "$RC" = 1 ] && grep -q 'domain root ownership/mode is invalid' "$ERR"; then ok "domain root mode 700 is rejected"; else bad "domain root mode 700 is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
chmod 711 "$S/domains/pol"
chown "$OWNER_ID" "$S/domains/pol"
run_cli show pol
if [ "$RC" = 1 ] && grep -q 'domain root ownership/mode is invalid' "$ERR"; then ok "non-root-owned domain root is rejected"; else bad "non-root-owned domain root is rejected" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
chown 0:0 "$S/domains/pol"; chmod 711 "$S/domains/pol"
run_cli show pol
if [ "$RC" = 0 ] && grep -qxF "name=pol" "$OUT" && grep -qxF "network=none" "$OUT"; then
    ok "show succeeds after restoring policy file and root ownership/mode"
else
    bad "show succeeds after restoring policy file and root ownership/mode" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
run_cli destroy pol --yes
if [ "$RC" = 0 ] && row_ok "domain.destroy|pol|-|none|persistent|-|-|-|ok|removed"; then
    ok "destroy pol logs removal"
else
    bad "destroy pol logs removal" "rc=$RC last=$(last_row | tr '\t' '|')"
fi

# ================================================================ ephemeral
echo
echo "=== ephemeral domains: tmpfs mount, live-lease guard, vanish and destroy"
mount_has_mp() { awk -v mp="$1" '$5 == mp { found = 1 } END { exit(found ? 0 : 1) }' /proc/self/mountinfo; }
mount_is_tmpfs() { awk -v mp="$1" '$5 == mp { for (i=1;i<=NF;i++) if ($i=="-" && $(i+1)=="tmpfs") f=1 } END { exit(f ? 0 : 1) }' /proc/self/mountinfo; }
if [ "$TMPFS_OK" = 1 ]; then
    run_cli create eph --user "$OWNER" --network local --persistence ephemeral
    EPH_ID=$(cat -- "$R/domains/eph/.copper-id" 2>/dev/null)
    if [ "$RC" = 0 ] && out_eq "name=eph root=$R/domains/eph owner=$OWNER network=local persistence=ephemeral id=$EPH_ID" \
       && row_ok "domain.create|eph|-|local|ephemeral|-|-|-|ok|owner=$OWNER"; then
        ok "create ephemeral domain prints root under run dir and logs domain.create"
    else
        bad "create ephemeral domain prints root under run dir and logs domain.create" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    if mount_is_tmpfs "$R/domains/eph"; then
        _mi=$(awk -v mp="$R/domains/eph" '$5 == mp { print }' /proc/self/mountinfo)
        case "$_mi" in
            *mode=711*|*mode=0711*) _mok=1 ;;
            *) _mok=0 ;;
        esac
        case "$_mi" in *nr_inodes=16384*|*nr_inodes=16384,*) ;; *) _mok=0 ;; esac
        case "$_mi" in *size=262144k*|*size=256m*) ;; *) _mok=0 ;; esac
        if [ "$_mok" = 1 ]; then
            ok "ephemeral root is a tmpfs mount with mode/nr_inodes/size limits"
        else
            bad "ephemeral root is a tmpfs mount with mode/nr_inodes/size limits" "mountinfo: $_mi"
        fi
    else
        bad "ephemeral root is a tmpfs mount with mode/nr_inodes/size limits" "not a tmpfs mount"
    fi
    check_mode "ephemeral root is root:root 0711" "$R/domains/eph" "0:0 711"
    check_mode "ephemeral workspace is root:root 0711" "$W/eph" "0:0 711"
    check_mode "ephemeral home is owner 0700" "$R/domains/eph/home" "$OWNER_ID 700"
    check_mode "ephemeral inbox is owner 0700" "$R/domains/eph/inbox" "$OWNER_ID 700"
    check_mode "ephemeral outbox is owner 0700" "$R/domains/eph/outbox" "$OWNER_ID 700"
    check_mode "ephemeral tmp is owner 0700" "$R/domains/eph/tmp" "$OWNER_ID 700"
    check_mode "ephemeral policy is root:root 0600" "$R/domains/eph/policy" "0:0 600"
    check_mode "ephemeral lease placeholder is root:root 0644" "$R/domains/eph/.copper-lease" "0:0 644"
    _n_before=$(ledger_lines)
    run_cli create eph --user "$OWNER" --network none --persistence ephemeral
    if [ "$RC" = 1 ] && grep -q 'domain already exists' "$ERR" && [ "$(ledger_lines)" = "$_n_before" ]; then
        ok "duplicate ephemeral create is refused without ledger change"
    else
        bad "duplicate ephemeral create is refused without ledger change" "rc=$RC n=$_n_before->$(ledger_lines)"
    fi
    run_cli lease grant eph --purpose "live ephemeral lease" --duration 60
    EPH_LID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" = 0 ] && [ -n "$EPH_LID" ]; then ok "grant lease on ephemeral domain"; else bad "grant lease on ephemeral domain" "rc=$RC"; fi
    _n_before=$(ledger_lines)
    run_cli vanish eph --yes
    if [ "$RC" = 1 ] && grep -q 'live lease(s); revoke them first' "$ERR" && mount_has_mp "$R/domains/eph" && [ "$(ledger_lines)" = "$_n_before" ]; then
        ok "vanish refuses while a live lease exists and leaves tmpfs mounted"
    else
        bad "vanish refuses while a live lease exists and leaves tmpfs mounted" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    run_cli destroy eph --yes
    if [ "$RC" = 1 ] && grep -q 'live lease(s); revoke them first' "$ERR" && mount_has_mp "$R/domains/eph"; then
        ok "destroy refuses an ephemeral domain with a live lease"
    else
        bad "destroy refuses an ephemeral domain with a live lease" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    run_cli lease revoke "$EPH_LID"
    if [ "$RC" = 0 ]; then ok "revoke ephemeral lease"; else bad "revoke ephemeral lease" "rc=$RC"; fi
    run_cli vanish eph --yes
    if [ "$RC" = 0 ] && out_eq "vanished name=eph persistence=ephemeral" \
       && row_ok "domain.vanish|eph|-|local|ephemeral|-|-|-|ok|unmounted-and-removed" \
       && [ ! -e "$R/domains/eph" ] && [ ! -e "$W/eph" ] && ! mount_has_mp "$R/domains/eph"; then
        ok "vanish unmounts tmpfs, removes root and workspace, logs domain.vanish"
    else
        bad "vanish unmounts tmpfs, removes root and workspace, logs domain.vanish" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') mounted=$(mount_has_mp "$R/domains/eph" && echo yes || echo no)"
    fi
    run_cli create eph2 --user "$OWNER" --network internet --persistence ephemeral
    if [ "$RC" = 0 ] && mount_is_tmpfs "$R/domains/eph2"; then ok "create second ephemeral domain eph2 on tmpfs"; else bad "create second ephemeral domain eph2 on tmpfs" "rc=$RC"; fi
    run_cli destroy eph2 --yes
    if [ "$RC" = 0 ] && out_eq "destroyed name=eph2 persistence=ephemeral" \
       && row_ok "domain.destroy|eph2|-|internet|ephemeral|-|-|-|ok|removed" \
       && [ ! -e "$R/domains/eph2" ] && [ ! -e "$W/eph2" ] && ! mount_has_mp "$R/domains/eph2"; then
        ok "destroy unmounts ephemeral tmpfs, removes root and workspace, logs domain.destroy"
    else
        bad "destroy unmounts ephemeral tmpfs, removes root and workspace, logs domain.destroy" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
else
    skipn "ephemeral domain create/vanish/destroy checks" "$TMPFS_WHY"
fi

# ================================================================ sessions
echo
echo "=== lease sessions: isolation, exit codes, reuse, injection, timeout, revoke"
SESS_OK=0
if [ "$HELPERS_BUILT" = 1 ] && [ "$LANDLOCK_OK" = 1 ] && [ "$SESSIONS_OK" = 1 ]; then
    SESS_OK=1
else
    skipn "session isolation, env, exit, reuse, injection, timeout, revoke" \
        "requires compiled helpers (HELPERS_BUILT=$HELPERS_BUILT), Landlock ABI>=6 (LANDLOCK_OK=$LANDLOCK_OK), working systemd-run (SESSIONS_OK=$SESSIONS_OK)"
fi
if [ "$SESS_OK" = 1 ]; then
    OUTSIDE_DIR="/var/lib/veil-gate-out.$$"
    mkdir -m 0755 -- "$OUTSIDE_DIR" || bad "create outside test dir" "mkdir failed"
    printf 'outside-secret-value\n' > "$OUTSIDE_DIR/secret"
    chmod 0644 "$OUTSIDE_DIR/secret"
    run_cli create sess --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create session test domain sess"; else bad "create session test domain sess" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    ln -s "$OUTSIDE_DIR/secret" "$S/domains/sess/home/escape"

    grant_sess() { # purpose [duration] [--reusable]
        _gs_purpose=$1; _gs_dur=${2:-60}; _gs_reuse=${3:-}
        if [ "$_gs_reuse" = "--reusable" ]; then
            run_cli lease grant sess --purpose "$_gs_purpose" --duration "$_gs_dur" --reusable
        else
            run_cli lease grant sess --purpose "$_gs_purpose" --duration "$_gs_dur"
        fi
        SID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
        SEXP=$(sed -n 's/^expires_at=//p' "$R/leases/$SID" 2>/dev/null)
        if [ "$RC" != 0 ] || [ -z "$SID" ]; then
            bad "grant session lease ($_gs_purpose)" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
            return 1
        fi
        return 0
    }

    # ---- baseline: identity, env whitelist, gate visibility
    grant_sess "baseline session"
    _base_script='
printf "home=%s\n" "$HOME"
printf "pwd=%s\n" "$PWD"
printf "uid=%s\n" "$(id -u)"
printf "user=%s\n" "$USER"
printf "domain=%s\n" "$COPPER_VEIL_DOMAIN"
printf "inbox=%s\n" "$COPPER_VEIL_INBOX"
printf "outbox=%s\n" "$COPPER_VEIL_OUTBOX"
printf "tmpdir=%s\n" "$TMPDIR"
printf "xdg_config=%s\n" "$XDG_CONFIG_HOME"
printf "xdg_cache=%s\n" "$XDG_CACHE_HOME"
printf "xdg_data=%s\n" "$XDG_DATA_HOME"
printf "xdg_state=%s\n" "$XDG_STATE_HOME"
printf "lang=%s\n" "$LANG"
printf "term=%s\n" "$TERM"
printf "extra=%s\n" "${EXTRA_LEAK-unset}"
printf "secret=%s\n" "${SECRET_TOKEN-unset}"
printf "ldlib=%s\n" "${LD_LIBRARY_PATH-unset}"
printf "gate=%s\n" "$(cat "$HOME/../.copper-lease")"
'
    run_cap env EXTRA_LEAK=leak-value SECRET_TOKEN=secret-value LD_LIBRARY_PATH=/evil TERM=dumb \
        "${CLI_RUN[@]}" "$CLI" lease run "$SID" -- /bin/sh -c "$_base_script"
    _bok=1
    for _want in \
        "home=$W/sess/home" "pwd=$W/sess/home" "uid=$OWNER_UID" \
        "user=$OWNER" "domain=sess" "inbox=$W/sess/inbox" "outbox=$W/sess/outbox" \
        "tmpdir=$W/sess/tmp" "xdg_config=$W/sess/home/.config" \
        "xdg_cache=$W/sess/home/.cache" "xdg_data=$W/sess/home/.local/share" \
        "xdg_state=$W/sess/home/.local/state" "lang=C.UTF-8" "term=dumb" \
        "extra=unset" "secret=unset" "ldlib=unset" \
        "gate=active $SID $SEXP"; do
        grep -qxF -- "$_want" "$OUT" || { _bok=0; _bmiss="${_bmiss:-} [$_want]"; }
    done
    if [ "$RC" = 0 ] && [ "$_bok" = 1 ]; then
        ok "session runs as owner with exact whitelist env, gate visible, leaks stripped"
    else
        bad "session runs as owner with exact whitelist env, gate visible, leaks stripped" \
            "rc=$RC missing:${_bmiss:-none} out=$(cat -- "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi
    if row_ok "lease.run|sess|$SID|none|persistent|-|-|-|ok|rc=0" \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ] \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "used" ]; then
        ok "successful session closes gate, marks lease used and logs ok rc=0"
    else
        bad "successful session closes gate, marks lease used and logs ok rc=0" \
            "last=$(last_row | tr '\t' '|') gate=$(cat -- "$R/leases/$SID.gate" 2>/dev/null) state=$(sed -n 's/^state=//p' "$R/leases/$SID" 2>/dev/null)"
    fi
    _n_before=$(ledger_lines)
    run_cli lease run "$SID" -- /bin/sh -c 'echo SHOULD_NOT_RUN'
    if [ "$RC" = 1 ] && ! grep -q 'SHOULD_NOT_RUN' "$OUT" && [ "$(ledger_lines)" = "$_n_before" ]; then
        ok "non-reusable lease cannot run a second time"
    else
        bad "non-reusable lease cannot run a second time" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') n=$_n_before->$(ledger_lines)"
    fi
    run_cli lease revoke "$SID"
    if [ "$RC" = 0 ] && row_ok "lease.revoke|sess|$SID|none|persistent|-|-|-|ok|was=used"; then
        ok "revoke of used session lease logs was=used"
    else
        bad "revoke of used session lease logs was=used" "rc=$RC last=$(last_row | tr '\t' '|')"
    fi

    # ---- workspace writes and confinement
    grant_sess "workspace operations"
    _ws_script='
set -u
cd "$HOME" || exit 20
printf "hello\n" > file.txt || exit 21
cat file.txt > "$COPPER_VEIL_OUTBOX/out.txt" || exit 22
if mkdir "$HOME/../rootdir" 2>/dev/null; then exit 28; fi
mkdir "$HOME/subdir" || exit 23
ln -s "$HOME/file.txt" "$HOME/link" || exit 24
truncate -s 3 file.txt || exit 25
rm "$HOME/link" || exit 26
printf "wrote" >> file.txt || exit 27
printf "WORKSPACE_OK\n"
'
    run_cli lease run "$SID" -- /bin/sh -c "$_ws_script"
    if [ "$RC" = 0 ] && grep -qxF "WORKSPACE_OK" "$OUT" \
       && [ "$(cat -- "$S/domains/sess/outbox/out.txt" 2>/dev/null)" = "hello" ] \
       && [ "$(cat -- "$S/domains/sess/home/file.txt" 2>/dev/null)" = "helwrote" ] \
       && [ -d "$S/domains/sess/home/subdir" ] && [ ! -e "$S/domains/sess/rootdir" ] \
       && [ ! -e "$S/domains/sess/home/link" ]; then
        ok "workspace allows writes, mkdir, symlink, truncate, unlink and outbox writes, not domain-root mkdir"
    else
        bad "workspace allows writes, mkdir, symlink, truncate, unlink and outbox writes" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi
    check_mode "file created in session is owned by owner 0600" "$S/domains/sess/outbox/out.txt" "$OWNER_ID 600"
    run_cli lease revoke "$SID"

    grant_sess "confinement checks"
    _conf_script='
set -u
if cat "$1" 2>/dev/null; then exit 30; fi
if cat "$HOME/escape" 2>/dev/null; then exit 31; fi
cat /etc/passwd >/dev/null 2>&1 || exit 32
if cat /tmp/veil-nonexistent 2>/dev/null; then exit 33; fi
if ( : > /tmp/veil-canary ) 2>/dev/null; then exit 34; fi
if ( : > /etc/veil-canary ) 2>/dev/null; then exit 35; fi
if cat "$HOME/../policy" 2>/dev/null; then exit 36; fi
if ( : > "$HOME/../policy" ) 2>/dev/null; then exit 37; fi
printf "CONFINED_OK\n"
'
    run_cli lease run "$SID" -- /bin/sh -c "$_conf_script" sh "$OUTSIDE_DIR/secret"
    if [ "$RC" = 0 ] && grep -qxF "CONFINED_OK" "$OUT" \
       && [ ! -e /etc/veil-canary ] && [ ! -e /tmp/veil-canary ]; then
        ok "session cannot read outside dir or via workspace symlink, /tmp write or policy, but reads /etc"
    else
        bad "session cannot read outside dir or via workspace symlink, /tmp write or policy, but reads /etc" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi
    run_cli lease revoke "$SID"

    # ---- non-zero exit propagation
    grant_sess "exit propagation"
    run_cli lease run "$SID" -- /bin/sh -c 'exit 7'
    if [ "$RC" = 7 ] && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|failed|rc=7" \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ] \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "used" ]; then
        ok "non-zero command exit 7 propagates, lease is used, gate closed, ledger failed rc=7"
    else
        bad "non-zero command exit 7 propagates, lease is used, gate closed, ledger failed rc=7" \
            "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
    run_cli lease revoke "$SID"
    if [ "$RC" = 0 ] && row_ok "lease.revoke|sess|$SID|none|persistent|-|-|-|ok|was=used"; then
        ok "revoke after failed run logs was=used"
    else
        bad "revoke after failed run logs was=used" "rc=$RC last=$(last_row | tr '\t' '|')"
    fi

    # ---- reusable lease returns to issued
    grant_sess "reusable lease" 60 --reusable
    run_cli lease run "$SID" -- /bin/sh -c 'exit 3'
    if [ "$RC" = 3 ] && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|failed|rc=3" \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "issued" ] \
       && [ "$(sed -n 's/^claimed_at=//p' "$R/leases/$SID")" = "-" ] \
       && [ "$(sed -n 's/^unit=//p' "$R/leases/$SID")" = "-" ] \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ]; then
        ok "reusable lease returns to issued with claim cleared after failed rc=3 run"
    else
        bad "reusable lease returns to issued with claim cleared after failed rc=3 run" \
            "rc=$RC state=$(sed -n 's/^state=//p' "$R/leases/$SID" 2>/dev/null) last=$(last_row | tr '\t' '|')"
    fi
    run_cli lease run "$SID" -- /bin/sh -c 'printf "reusable-ok\n"'
    if [ "$RC" = 0 ] && grep -qxF "reusable-ok" "$OUT" \
       && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|ok|rc=0" \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "issued" ] \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ]; then
        ok "reusable lease can run again and returns to issued"
    else
        bad "reusable lease can run again and returns to issued" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
    run_cli lease revoke "$SID"
    if [ "$RC" = 0 ] && row_ok "lease.revoke|sess|$SID|none|persistent|-|-|-|ok|was=issued"; then
        ok "revoke of reusable lease logs was=issued"
    else
        bad "revoke of reusable lease logs was=issued" "rc=$RC last=$(last_row | tr '\t' '|')"
    fi

    # ---- command arguments are never re-parsed or expanded
    grant_sess "argument injection"
    _inj_script='printf "args=<%s>|<%s>|<%s>|<%s>|<%s>|<%s>|<%s>\n" "$1" "$2" "$3" "$4" "$5" "$6" "$7"'
    run_cli lease run "$SID" -- /bin/sh -c "$_inj_script" sh \
        '--property=User=0' 'a b' '; echo pwn' '$HOME' '${HOME}' '%n' '$$HOME'
    _inj_expect='args=<--property=User=0>|<a b>|<; echo pwn>|<$HOME>|<${HOME}>|<%n>|<$$HOME>'
    if [ "$RC" = 0 ] && out_eq "$_inj_expect" \
       && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|ok|rc=0"; then
        ok "command args with --property, spaces, shell metacharacters, \$VAR, %n and \$\$ survive verbatim"
    else
        bad "command args with --property, spaces, shell metacharacters, \$VAR, %n and \$\$ survive verbatim" \
            "rc=$RC out=$(cat "$OUT" | tr '\n' '|') want=$_inj_expect"
    fi
    run_cli lease revoke "$SID"

    # ---- RuntimeMaxSec timeout is bounded and classified
    grant_sess "timeout test" 2
    _t0=$(date +%s)
    run_cap timeout 20 "${CLI_RUN[@]}" "$CLI" lease run "$SID" -- /bin/sh -c 'sleep 8; printf "done\n"'
    _t1=$(date +%s); _elapsed=$((_t1 - _t0))
    if [ "$RC" = 1 ] && [ "$_elapsed" -le 6 ] && ! grep -q '^done$' "$OUT" \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "expired" ] \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ] \
       && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|timeout|rc=1"; then
        ok "2s lease timeout stops an 8s command within 6s, marks expired, closes gate, logs timeout rc=1"
    else
        bad "2s lease timeout stops an 8s command within 6s, marks expired, closes gate, logs timeout rc=1" \
            "rc=$RC elapsed=${_elapsed}s state=$(sed -n 's/^state=//p' "$R/leases/$SID" 2>/dev/null) gate=$(cat -- "$R/leases/$SID.gate" 2>/dev/null) last=$(last_row | tr '\t' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    # ---- revoke while a session is running in a transient unit
    grant_sess "revoke during run" 60
    _rmarker="$S/domains/sess/outbox/started"
    _rlate="$S/domains/sess/outbox/late"
    rm -f -- "$_rmarker" "$_rlate"
    _rvo="$CAP/revoke-run.out"; _rve="$CAP/revoke-run.err"
    "${CLI_RUN[@]}" "$CLI" lease run "$SID" -- /bin/sh -c \
        'printf "started\n" > "$HOME/../outbox/started"; sleep 30; printf "done\n" > "$HOME/../outbox/late"' \
        >"$_rvo" 2>"$_rve" &
    _rvpid=$!
    _loop=0
    while [ ! -e "$_rmarker" ] && [ "$_loop" -lt 100 ]; do sleep 0.1; _loop=$((_loop + 1)); done
    _rstate=
    _loop=0
    while [ "$_loop" -lt 100 ]; do
        _rstate=$(sed -n 's/^state=//p' "$R/leases/$SID" 2>/dev/null)
        [ "$_rstate" = active ] && break
        sleep 0.1; _loop=$((_loop + 1))
    done
    if [ -e "$_rmarker" ] && [ "$_rstate" = active ]; then
        ok "background session starts, writes marker and lease is active"
    else
        bad "background session starts, writes marker and lease is active" "started=$([ -e "$_rmarker" ] && echo yes || echo no) state=$_rstate"
    fi
    run_cli lease revoke "$SID"
    _rr_rc=$RC; _rr_out=$(cat -- "$OUT"); _rr_err=$(head -c 200 "$ERR" | tr '\n' '|')
    if [ "$_rr_rc" = 0 ] && [ "$_rr_out" = "revoked id=$SID domain=sess state=revoked" ] \
       && [ "$(cat -- "$R/leases/$SID.gate")" = "revoked" ] \
       && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "revoked" ]; then
        ok "revoke during active run stops the unit, settles revoked and writes revoked gate"
    else
        bad "revoke during active run stops the unit, settles revoked and writes revoked gate" \
            "rc=$_rr_rc out=$_rr_out state=$(sed -n 's/^state=//p' "$R/leases/$SID" 2>/dev/null) gate=$(cat -- "$R/leases/$SID.gate" 2>/dev/null) err=$_rr_err"
    fi
    _gone=0
    while kill -0 "$_rvpid" 2>/dev/null && [ "$_gone" -lt 150 ]; do sleep 0.1; _gone=$((_gone + 1)); done
    if kill -0 "$_rvpid" 2>/dev/null; then
        kill -KILL "$_rvpid" 2>/dev/null || true
        _bg_alive=1
    else
        _bg_alive=0
    fi
    wait "$_rvpid" 2>/dev/null; _bg_rc=$?
    _rows=$(tail -n 6 "$S/ledger/events.log" 2>/dev/null)
    _hrev=$(printf '%s\n' "$_rows" | awk -F'\t' -v id="$SID" \
        '$2 == "lease.revoke" && $3 == "sess" && $4 == id && $10 == "ok" && $11 == "was=active" { n++ } END { print n + 0 }')
    _hrun=$(printf '%s\n' "$_rows" | awk -F'\t' -v id="$SID" -v rc="rc=$_bg_rc" \
        '$2 == "lease.run" && $3 == "sess" && $4 == id && $10 == "revoked" && $11 == rc { n++ } END { print n + 0 }')
    if [ "$_bg_alive" = 0 ] && [ "$_bg_rc" -ne 0 ] \
       && ! grep -q '^done$' "$_rvo" && [ ! -e "$_rlate" ] \
       && [ "$_hrev" = 1 ] && [ "$_hrun" = 1 ] \
       && ! systemctl is-active --quiet "copper-veil-$SID" 2>/dev/null; then
        ok "revoked run terminates (rc=$_bg_rc), writes no late output, unit inactive, ledger logs revoke and run revoked"
    else
        bad "revoked run terminates (rc=$_bg_rc), writes no late output, unit inactive, ledger logs revoke and run revoked" \
            "alive=$_bg_alive rc=$_bg_rc late=$([ -e "$_rlate" ] && echo yes || echo no) hrev=$_hrev hrun=$_hrun rows=$(printf '%s' "$_rows" | tr '\t\n' '||')"
    fi
    rm -f -- "$_rvo" "$_rve" "$_rmarker"

    # ---- PTY sessions use the copper-veil-pty proxy and propagate exit status
    if command -v script >/dev/null 2>&1; then
        grant_sess "pty session"
        _pty_script='if [ -t 0 ] && [ -t 1 ]; then printf "tty-yes\n"; exit 4; fi; printf "tty-no\n"; exit 5'
        _shbin=$(command -v dash 2>/dev/null || command -v sh)
        _ptycmd="COPPER_VEIL_STATE_DIR=$S COPPER_VEIL_RUN_DIR=$R COPPER_VEIL_WORKSPACE=$W COPPER_VEIL_LIB=$L TERM=dumb $_shbin $CLI lease run $SID -- /bin/sh -c '$_pty_script'"
        # Run under a fresh pseudo-terminal with stdin closed; the proxy must
        # still capture the unit's output and exit status without hanging.
        pty_run() { "$@" </dev/null >"$OUT" 2>"$ERR"; RC=$?; }
        if command -v timeout >/dev/null 2>&1; then
            pty_run timeout 30 script -qec "$_ptycmd" /dev/null
        else
            pty_run script -qec "$_ptycmd" /dev/null
        fi
        unset -f pty_run
        if [ "$RC" = 4 ] && grep -q 'tty-yes' "$OUT" \
           && row_ok "lease.run|sess|$SID|none|persistent|-|-|-|failed|rc=4" \
           && [ "$(sed -n 's/^state=//p' "$R/leases/$SID")" = "used" ] \
           && [ "$(cat -- "$R/leases/$SID.gate")" = "closed" ]; then
            ok "PTY session sees a tty via copper-veil-pty, exits 4 and logs failed rc=4"
        else
            bad "PTY session sees a tty via copper-veil-pty, exits 4 and logs failed rc=4" \
                "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
        fi
        run_cli lease revoke "$SID"
        if [ "$RC" = 0 ] && row_ok "lease.revoke|sess|$SID|none|persistent|-|-|-|ok|was=used"; then
            ok "revoke of PTY session lease logs was=used"
        else
            bad "revoke of PTY session lease logs was=used" "rc=$RC last=$(last_row | tr '\t' '|')"
        fi
    else
        skipn "PTY session uses copper-veil-pty and propagates exit code" "script utility not installed"
    fi

    # ---- ephemeral data retained across leases, removed on destroy
    if [ "$TMPFS_OK" = 1 ]; then
        run_cli create ephs --user "$OWNER" --network none --persistence ephemeral
        if [ "$RC" = 0 ]; then ok "create ephemeral ephs domain"; else bad "create ephemeral ephs domain" "rc=$RC"; fi
        run_cli lease grant ephs --purpose "retention one" --duration 60
        _e1=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
        if [ "$RC" = 0 ] && [ -n "$_e1" ]; then ok "grant first retention lease"; else bad "grant first retention lease" "rc=$RC"; fi
        run_cli lease run "$_e1" -- /bin/sh -c 'printf "kept\n" > "$COPPER_VEIL_OUTBOX/keep"'
        if [ "$RC" = 0 ] && [ "$(cat -- "$R/domains/ephs/outbox/keep" 2>/dev/null)" = "kept" ]; then
            ok "first ephemeral lease writes outbox file"
        else
            bad "first ephemeral lease writes outbox file" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
        run_cli lease revoke "$_e1"
        run_cli lease grant ephs --purpose "retention two" --duration 60
        _e2=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
        if [ "$RC" = 0 ] && [ -n "$_e2" ]; then ok "grant second retention lease"; else bad "grant second retention lease" "rc=$RC"; fi
        run_cli lease run "$_e2" -- /bin/sh -c 'cat "$COPPER_VEIL_OUTBOX/keep"'
        if [ "$RC" = 0 ] && grep -qxF "kept" "$OUT"; then
            ok "second ephemeral lease reads data written by the first"
        else
            bad "second ephemeral lease reads data written by the first" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
        run_cli lease revoke "$_e2"
        run_cli destroy ephs --yes
        if [ "$RC" = 0 ] && row_ok "domain.destroy|ephs|-|none|ephemeral|-|-|-|ok|removed" \
           && [ ! -e "$R/domains/ephs" ] && [ ! -e "$W/ephs" ] && ! mount_has_mp "$R/domains/ephs"; then
            ok "destroy removes ephemeral data and tmpfs after retention leases"
        else
            bad "destroy removes ephemeral data and tmpfs after retention leases" "rc=$RC last=$(last_row | tr '\t' '|') mounted=$(mount_has_mp "$R/domains/ephs" && echo yes || echo no)"
        fi
    else
        skipn "ephemeral data retained across sequential leases" "$TMPFS_WHY"
    fi

fi

# ================================================================ direct exec helper
echo
echo "=== direct exec-helper: Landlock confinement, env whitelist, gate checks, exit codes"
if [ "$HELPERS_BUILT" = 1 ] && [ "$LANDLOCK_OK" = 1 ]; then
    HX="$BASE/helper-test"
    HXO="$BASE/helper-outside"
    rm -rf -- "$HX" "$HXO" "$BASE/helper-ws-file" "$BASE/helper-ws-link"
    mkdir -p "$HX/home" "$HX/tmp" "$HX/inbox" "$HX/outbox" "$HX/from" "$HX/to" "$HXO"
    chmod 0711 "$HX" "$HXO"
    printf 'inside-data\n' > "$HX/file"
    printf 'outside-secret\n' > "$HXO/secret"
    printf 'root-sibling-secret\n' > "$BASE/helper-secret"
    chmod 0644 "$BASE/helper-secret" "$HXO/secret" "$HX/file"
    ln -s "$HXO/secret" "$HX/escape"
    printf 'ws is a file\n' > "$BASE/helper-ws-file"
    ln -s "$HX" "$BASE/helper-ws-link"
    HID=11111111-2222-4333-8444-555555555555
    HGATE="$BASE/helper-gate"
    HEXP=$(( $(date +%s) + 600 ))
    printf 'active %s %s\n' "$HID" "$HEXP" > "$HGATE"
    chown 0:0 "$HGATE"; chmod 0644 "$HGATE"
    HPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    HENV=(HOME="$HX/home" PATH="$HPATH" TMPDIR="$HX/tmp" USER="$OWNER" LOGNAME="$OWNER" LANG=C.UTF-8 TERM=dumb \
          COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox")
    hexec() { run_cap env -i "${HENV[@]}" "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease "$HID" -- "$@"; }

    hexec /bin/sh -c '
set -e
cd "$1"
cat file >/dev/null
printf "new\n" > created
truncate -s 2 created
printf "x" >> created
mkdir -p sub/deep
ln -s ../file sub/link
cat sub/link >/dev/null
printf "moved\n" > from/a
mv from/a to/b
grep -qx moved to/b
rm to/b
rmdir to
rm created
rm sub/link
rmdir sub/deep sub
printf "WS_OPS_OK\n"
' sh "$HX"
    if [ "$RC" = 0 ] && grep -qxF "WS_OPS_OK" "$OUT" && [ ! -e "$HX/created" ] \
       && [ ! -e "$HX/sub" ] && [ -d "$HX/from" ] && [ ! -e "$HX/to" ]; then
        ok "workspace allows read/write/truncate/mkdir/symlink/rename/unlink/rmdir"
    else
        bad "workspace allows read/write/truncate/mkdir/symlink/rename/unlink/rmdir" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi

    hexec /bin/sh -c '
set -u
cd "$3" || exit 30
if cat "$1" 2>/dev/null; then exit 31; fi
if cat "$2" 2>/dev/null; then exit 32; fi
if cat escape 2>/dev/null; then exit 33; fi
if ( : > "$1/canary" ) 2>/dev/null; then exit 34; fi
if ( : > "../helper-write-canary" ) 2>/dev/null; then exit 35; fi
if ( : > /etc/veil-exec-canary ) 2>/dev/null; then exit 36; fi
if ( : > /tmp/veil-exec-canary ) 2>/dev/null; then exit 37; fi
if ( : > /root/veil-exec-canary ) 2>/dev/null; then exit 38; fi
if cat /etc/passwd >/dev/null 2>&1; then :; else exit 39; fi
if cat /proc/self/status >/dev/null 2>&1; then :; else exit 40; fi
printf "ALLOW_OK\n" > /dev/null || exit 41
head -c 1 /dev/zero > /dev/null 2>&1 || exit 42
printf "CONFINE_OK\n"
' sh "$HXO/secret" "$BASE/helper-secret" "$HX"
    if [ "$RC" = 0 ] && grep -qxF "CONFINE_OK" "$OUT" \
       && [ ! -e "$HXO/canary" ] && [ ! -e "$BASE/helper-write-canary" ] \
       && [ ! -e /etc/veil-exec-canary ] && [ ! -e /tmp/veil-exec-canary ] && [ ! -e /root/veil-exec-canary ]; then
        ok "outside/root-sibling reads, symlink escape, /tmp and /etc writes denied; /etc, /proc, /dev usable"
    else
        bad "outside/root-sibling reads, symlink escape, /tmp and /etc writes denied; /etc, /proc, /dev usable" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi

    run_cap env -i "${HENV[@]}" EXTRA_LEAK=leak-value SECRET_TOKEN=secret-value LD_PRELOAD=/evil.so LD_LIBRARY_PATH=/evil \
        "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease "$HID" -- /usr/bin/env
    _badnames=$(cut -d= -f1 -- "$OUT" | grep -vxE 'HOME|PATH|TMPDIR|USER|LOGNAME|LANG|TERM|XDG_CONFIG_HOME|XDG_CACHE_HOME|XDG_DATA_HOME|XDG_STATE_HOME|COPPER_VEIL_DOMAIN|COPPER_VEIL_INBOX|COPPER_VEIL_OUTBOX' || true)
    if [ "$RC" = 0 ] && [ -z "$_badnames" ] \
       && grep -qxF "HOME=$HX/home" "$OUT" && grep -qxF "TMPDIR=$HX/tmp" "$OUT" \
       && grep -qxF "COPPER_VEIL_DOMAIN=hx" "$OUT" && grep -qxF "USER=$OWNER" "$OUT" \
       && ! grep -qE '^(EXTRA_LEAK|SECRET_TOKEN|LD_PRELOAD|LD_LIBRARY_PATH)=' "$OUT"; then
        ok "exec helper keeps only the whitelisted environment, strips extra and leak variables"
    else
        bad "exec helper keeps only the whitelisted environment, strips extra and leak variables" \
            "rc=$RC badnames=${_badnames:-none} out=$(head -c 300 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    run_cap env -i "${HENV[@]}" LANG= "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease "$HID" -- /usr/bin/env
    if [ "$RC" = 0 ] && ! grep -q '^LANG=' "$OUT"; then
        ok "empty optional environment variable is dropped, not passed"
    else
        bad "empty optional environment variable is dropped, not passed" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|')"
    fi

    hx_env_fail() { # label expected_err env assignments...
        _hef_label=$1; _hef_err=$2; shift 2
        run_cap env -i "$@" "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease "$HID" -- /bin/true
        if [ "$RC" = 125 ] && grep -qF -- "$_hef_err" "$ERR"; then
            ok "$_hef_label"
        else
            bad "$_hef_label" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    }
    hx_env_fail "missing HOME fails setup rc=125" "required environment HOME is missing" \
        PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "missing PATH fails setup rc=125" "required environment PATH is missing" \
        HOME="$HX/home" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "missing TMPDIR fails setup rc=125" "required environment TMPDIR is missing" \
        HOME="$HX/home" PATH="$HPATH" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "missing COPPER_VEIL_DOMAIN fails setup rc=125" "required environment COPPER_VEIL_DOMAIN is missing" \
        HOME="$HX/home" PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "missing COPPER_VEIL_INBOX fails setup rc=125" "required environment COPPER_VEIL_INBOX is missing" \
        HOME="$HX/home" PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "missing COPPER_VEIL_OUTBOX fails setup rc=125" "required environment COPPER_VEIL_OUTBOX is missing" \
        HOME="$HX/home" PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox"
    hx_env_fail "empty HOME fails setup rc=125" "required environment HOME is empty" \
        HOME= PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "relative HOME fails setup rc=125" "environment HOME must be absolute" \
        HOME=relative PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "relative PATH fails setup rc=125" "environment PATH must be absolute" \
        HOME="$HX/home" PATH=bin TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "relative TMPDIR fails setup rc=125" "environment TMPDIR must be absolute" \
        HOME="$HX/home" PATH="$HPATH" TMPDIR=tmp COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX="$HX/inbox" COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "relative COPPER_VEIL_INBOX fails setup rc=125" "environment COPPER_VEIL_INBOX must be absolute" \
        HOME="$HX/home" PATH="$HPATH" TMPDIR="$HX/tmp" COPPER_VEIL_DOMAIN=hx COPPER_VEIL_INBOX=inbox COPPER_VEIL_OUTBOX="$HX/outbox"
    hx_env_fail "relative XDG_CONFIG_HOME fails setup rc=125" "environment XDG_CONFIG_HOME must be absolute" \
        "${HENV[@]}" XDG_CONFIG_HOME=relative/xdg

    HGB="$CAP/helper-gates"
    mkdir -p "$HGB"
    mkrootgate() { printf '%s' "$2" > "$1"; chown 0:0 "$1"; chmod 0644 "$1"; }
    gate_case() { # label want_rc err_substr gate_path
        _gc_label=$1; _gc_rc=$2; _gc_err=$3; _gc_gate=$4
        rm -f -- "$HX/ran"
        run_cap env -i "${HENV[@]}" "$L/copper-veil-exec" --workspace "$HX" --gate "$_gc_gate" --lease "$HID" -- /bin/sh -c "printf ran > '$HX/ran'"
        if [ "$RC" = "$_gc_rc" ] && [ ! -e "$HX/ran" ] && { [ -z "$_gc_err" ] || grep -qF -- "$_gc_err" "$ERR"; }; then
            ok "$_gc_label"
        else
            bad "$_gc_label" "rc=$RC ran=$([ -e "$HX/ran" ] && echo yes || echo no) err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    }
    gate_case "missing gate is refused rc=126 before running the command" 126 "gate refused" "$HGB/missing"
    mkdir -p "$HGB/dir"
    gate_case "directory gate is refused rc=126" 126 "not a regular file" "$HGB/dir"
    ln -s "$HGATE" "$HGB/link"
    gate_case "symlink gate is refused rc=126" 126 "gate refused" "$HGB/link"
    mkrootgate "$HGB/owner" "active $HID $HEXP"; chown "$OWNER_ID" "$HGB/owner"
    gate_case "non-root-owned gate is refused rc=126" 126 "not owned by root" "$HGB/owner"
    mkrootgate "$HGB/groupw" "active $HID $HEXP"; chmod 0664 "$HGB/groupw"
    gate_case "group-writable gate is refused rc=126" 126 "group or other writable" "$HGB/groupw"
    mkrootgate "$HGB/otherw" "active $HID $HEXP"; chmod 0646 "$HGB/otherw"
    gate_case "other-writable gate is refused rc=126" 126 "group or other writable" "$HGB/otherw"
    : > "$HGB/empty"; chown 0:0 "$HGB/empty"; chmod 0644 "$HGB/empty"
    gate_case "empty gate is refused rc=126" 126 "bad size" "$HGB/empty"
    head -c 300 /dev/zero | tr '\0' 'x' > "$HGB/big"; chown 0:0 "$HGB/big"; chmod 0644 "$HGB/big"
    gate_case "gate larger than 256 bytes is refused rc=126" 126 "bad size" "$HGB/big"
    mkrootgate "$HGB/closed" "closed"
    gate_case "closed gate is refused rc=126" 126 "lease not active" "$HGB/closed"
    mkrootgate "$HGB/revoked" "revoked"
    gate_case "revoked gate is refused rc=126" 126 "lease not active" "$HGB/revoked"
    mkrootgate "$HGB/wrongid" "active 22222222-2222-4222-8222-222222222222 $HEXP"
    gate_case "gate with another lease id is refused rc=126" 126 "lease id mismatch" "$HGB/wrongid"
    mkrootgate "$HGB/upper" "active AAAAAAAA-2222-4333-8444-555555555555 $HEXP"
    gate_case "gate with non-canonical uppercase id is refused rc=126" 126 "lease id mismatch" "$HGB/upper"
    mkrootgate "$HGB/expired" "active $HID 1000000000"
    gate_case "expired gate is refused rc=126" 126 "lease expired" "$HGB/expired"
    mkrootgate "$HGB/nowexp" "active $HID $(date +%s)"
    gate_case "gate expiring at the current second is refused rc=126" 126 "lease expired" "$HGB/nowexp"
    mkrootgate "$HGB/badexp" "active $HID soon"
    gate_case "gate with non-numeric expiry is refused rc=126" 126 "bad expiry" "$HGB/badexp"
    mkrootgate "$HGB/longexp" "active $HID 12345678901234567890"
    gate_case "gate with overlong expiry is refused rc=126" 126 "bad expiry" "$HGB/longexp"
    mkrootgate "$HGB/trail" "active $HID $HEXP extra"
    gate_case "gate with trailing data is refused rc=126" 126 "trailing data" "$HGB/trail"
    { printf 'active %s %s' "$HID" "$HEXP"; printf '\0'; } > "$HGB/nul"
    chown 0:0 "$HGB/nul"; chmod 0644 "$HGB/nul"
    gate_case "gate containing a NUL byte is refused rc=126" 126 "NUL in content" "$HGB/nul"

    printf '  active\t%s\t%s\r\n' "$HID" "$HEXP" > "$HGB/white"
    chown 0:0 "$HGB/white"; chmod 0644 "$HGB/white"
    rm -f -- "$HX/ran"
    run_cap env -i "${HENV[@]}" "$L/copper-veil-exec" --workspace "$HX" --gate "$HGB/white" --lease "$HID" -- /bin/sh -c "printf ran > '$HX/ran'"
    if [ "$RC" = 0 ] && [ -f "$HX/ran" ]; then
        ok "gate parser accepts leading/trailing whitespace and CRLF around active fields"
    else
        bad "gate parser accepts leading/trailing whitespace and CRLF around active fields" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    usage_case() { # label args...
        _uc_label=$1; shift
        run_cap "$L/copper-veil-exec" "$@"
        if [ "$RC" = 2 ] && grep -qF 'usage: copper-veil-exec' "$ERR"; then
            ok "$_uc_label"
        else
            bad "$_uc_label" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    }
    usage_case "exec helper no arguments is usage error rc=2"
    usage_case "exec helper --check rejects extra argument rc=2" --check extra
    usage_case "exec helper missing -- separator is usage rc=2" --workspace "$HX" --gate "$HGATE" --lease "$HID"
    usage_case "exec helper missing command after -- is usage rc=2" --workspace "$HX" --gate "$HGATE" --lease "$HID" --
    usage_case "exec helper unknown option is usage rc=2" --bogus x --workspace "$HX" --gate "$HGATE" --lease "$HID" -- /bin/true
    usage_case "exec helper duplicate --workspace is usage rc=2" --workspace "$HX" --workspace "$HX" --gate "$HGATE" --lease "$HID" -- /bin/true
    usage_case "exec helper option missing value is usage rc=2" --workspace "$HX" --gate "$HGATE" --lease
    usage_case "exec helper missing --gate is usage rc=2" --workspace "$HX" --lease "$HID" -- /bin/true

    run_cap "$L/copper-veil-exec" --workspace relative --gate "$HGATE" --lease "$HID" -- /bin/true
    if [ "$RC" = 2 ] && grep -qF 'must be absolute' "$ERR"; then ok "exec helper relative workspace is rc=2"; else bad "exec helper relative workspace is rc=2" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    run_cap "$L/copper-veil-exec" --workspace "$HX" --gate relative/gate --lease "$HID" -- /bin/true
    if [ "$RC" = 2 ] && grep -qF 'must be absolute' "$ERR"; then ok "exec helper relative gate path is rc=2"; else bad "exec helper relative gate path is rc=2" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    run_cap "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease not-a-uuid -- /bin/true
    if [ "$RC" = 2 ] && grep -qF 'not a canonical lowercase UUID' "$ERR"; then ok "exec helper non-UUID lease is rc=2"; else bad "exec helper non-UUID lease is rc=2" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    run_cap "$L/copper-veil-exec" --workspace "$HX" --gate "$HGATE" --lease AAAAAAAA-2222-4333-8444-555555555555 -- /bin/true
    if [ "$RC" = 2 ] && grep -qF 'not a canonical lowercase UUID' "$ERR"; then ok "exec helper uppercase UUID lease is rc=2"; else bad "exec helper uppercase UUID lease is rc=2" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi

    hexec /bin/true
    if [ "$RC" = 0 ]; then ok "exec helper runs /bin/true with rc=0"; else bad "exec helper runs /bin/true with rc=0" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    hexec /bin/sh -c 'exit 42'
    if [ "$RC" = 42 ]; then ok "exec helper propagates command exit status 42"; else bad "exec helper propagates command exit status 42" "rc=$RC"; fi
    hexec /nonexistent/veil-exec-no-such-command
    if [ "$RC" = 127 ] && grep -qF 'exec /nonexistent/veil-exec-no-such-command failed' "$ERR"; then
        ok "exec helper missing command fails rc=127 with exec error"
    else
        bad "exec helper missing command fails rc=127 with exec error" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    for _wsl in missing file symlink; do
        case "$_wsl" in
            missing) _wsp="$BASE/helper-no-workspace" ;;
            file) _wsp="$BASE/helper-ws-file" ;;
            symlink) _wsp="$BASE/helper-ws-link" ;;
        esac
        run_cap env -i "${HENV[@]}" "$L/copper-veil-exec" --workspace "$_wsp" --gate "$HGATE" --lease "$HID" -- /bin/true
        if [ "$RC" = 125 ] && grep -qF 'cannot open Landlock path' "$ERR"; then
            ok "exec helper rejects $_wsl workspace as setup failure rc=125"
        else
            bad "exec helper rejects $_wsl workspace as setup failure rc=125" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    done
else
    skipn "direct exec-helper Landlock/env/gate/exit-code tests" \
        "requires compiled helpers (HELPERS_BUILT=$HELPERS_BUILT) and Landlock ABI >= 6 (LANDLOCK_OK=$LANDLOCK_OK)"
fi

# ================================================================ network policy
echo
echo "=== network policy in sessions: none blocks AF_INET, local allows LAN only, internet allows all"
NET_OK=0
NET_WHY=""
if [ "$SESS_OK" != 1 ]; then
    NET_WHY="requires compiled helpers, Landlock ABI>=6 and working systemd-run"
elif ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 \
     || ! command -v ip >/dev/null 2>&1; then
    NET_WHY="python3, curl and ip are required"
else
    _cbin=$(command -v curl); _pbin=$(command -v python3)
    case "$_cbin:$_pbin" in
        /usr/*:/usr/*) ;;
        *) _cbin= ;;
    esac
    if [ -z "$_cbin" ]; then
        NET_WHY="curl and python3 must live under /usr to execute inside the sandbox"
    else
        NET_ADDR=198.51.100.1
        _syn_ok=0
        if ip -4 addr show dev lo 2>/dev/null | grep -qF "$NET_ADDR/32"; then
            _syn_ok=1
        elif ip addr add "$NET_ADDR/32" dev lo >/dev/null 2>&1; then
            SYN_ADDED=1
            _syn_ok=1
        fi
        if [ "$_syn_ok" != 1 ]; then
            NET_WHY="cannot add synthetic $NET_ADDR/32 to loopback"
        else
            _www="$BASE/www"
            rm -rf -- "$_www"
            mkdir -p "$_www"
            printf 'veil-www-ok\n' > "$_www/index.txt"
            chmod 0755 "$_www"; chmod 0644 "$_www/index.txt"
            _srvlog="$CAP/httpd.log"
            "$_pbin" -u -m http.server 0 --bind 0.0.0.0 --directory "$_www" >"$_srvlog" 2>&1 &
            SRV_PID=$!
            _port=
            _try=0
            while [ -z "$_port" ] && [ "$_try" -lt 100 ]; do
                _port=$(sed -n 's/.* port \([0-9][0-9]*\).*/\1/p' "$_srvlog" | head -n 1)
                if [ -z "$_port" ]; then
                    kill -0 "$SRV_PID" 2>/dev/null || break
                    sleep 0.05
                    _try=$((_try + 1))
                fi
            done
            _pre1=0; _pre2=0
            if [ -n "$_port" ] \
               && env -i PATH="$HPATH" "$_cbin" --noproxy '*' -fsS --max-time 5 \
                    "http://127.0.0.1:$_port/index.txt" 2>/dev/null | grep -qxF 'veil-www-ok'; then
                _pre1=1
            fi
            if [ "$_pre1" = 1 ] \
               && env -i PATH="$HPATH" "$_cbin" --noproxy '*' -fsS --max-time 5 \
                    "http://$NET_ADDR:$_port/index.txt" 2>/dev/null | grep -qxF 'veil-www-ok'; then
                _pre2=1
            fi
            if [ "$_pre1" = 1 ] && [ "$_pre2" = 1 ]; then
                NET_OK=1
                ok "HTTP test server on loopback and $NET_ADDR (port $_port) is reachable from the host"
            else
                NET_WHY="test HTTP server preflight failed (port=${_port:-none} loopback=$_pre1 synthetic=$_pre2)"
            fi
        fi
    fi
fi
if [ "$NET_OK" = 1 ]; then
    run_cli create netnone --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create netnone domain (network=none)"; else bad "create netnone domain" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    run_cli create netlocal --user "$OWNER" --network local --persistence persistent
    if [ "$RC" = 0 ]; then ok "create netlocal domain (network=local)"; else bad "create netlocal domain" "rc=$RC"; fi
    run_cli create netinet --user "$OWNER" --network internet --persistence persistent
    if [ "$RC" = 0 ]; then ok "create netinet domain (network=internet)"; else bad "create netinet domain" "rc=$RC"; fi

    run_cli lease grant netnone --purpose "net none" --duration 120 --reusable
    NLID_NONE=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" = 0 ] && [ -n "$NLID_NONE" ]; then ok "grant reusable lease on netnone"; else bad "grant reusable lease on netnone" "rc=$RC"; fi
    run_cli lease grant netlocal --purpose "net local" --duration 120 --reusable
    NLID_LOCAL=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" = 0 ] && [ -n "$NLID_LOCAL" ]; then ok "grant reusable lease on netlocal"; else bad "grant reusable lease on netlocal" "rc=$RC"; fi
    run_cli lease grant netinet --purpose "net internet" --duration 120 --reusable
    NLID_INET=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" = 0 ] && [ -n "$NLID_INET" ]; then ok "grant reusable lease on netinet"; else bad "grant reusable lease on netinet" "rc=$RC"; fi

    _py_sock='
import os, socket
try:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
except OSError:
    print("af_inet=denied")
else:
    s.close()
    print("af_inet=allowed")
try:
    u = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    u.bind(os.path.join(os.environ["HOME"], "veil-net-none.sock"))
    u.close()
except OSError:
    print("af_unix=denied")
else:
    print("af_unix=allowed")
'
    run_cli lease run "$NLID_NONE" -- "$_pbin" -B -c "$_py_sock"
    if [ "$RC" = 0 ] && grep -qxF 'af_inet=denied' "$OUT" && grep -qxF 'af_unix=allowed' "$OUT" \
       && [ -S "$S/domains/netnone/home/veil-net-none.sock" ]; then
        ok "network=none denies AF_INET socket creation and allows a pathname AF_UNIX socket in HOME"
    else
        bad "network=none denies AF_INET socket creation and allows a pathname AF_UNIX socket in HOME" \
            "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi

    net_curl() { # label allow|deny lease url
        _nc_label=$1; _nc_want=$2; _nc_lid=$3; _nc_url=$4
        run_cli lease run "$_nc_lid" -- "$_cbin" --noproxy '*' -fsS --max-time 5 "$_nc_url"
        if [ "$_nc_want" = allow ]; then
            if [ "$RC" = 0 ] && grep -qxF 'veil-www-ok' "$OUT"; then ok "$_nc_label"; else bad "$_nc_label" "want allowed; rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
        else
            if [ "$RC" != 0 ] && ! grep -qF 'veil-www-ok' "$OUT"; then ok "$_nc_label"; else bad "$_nc_label" "want blocked; rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|')"; fi
        fi
    }
    net_curl "network=none blocks curl to 127.0.0.1" deny "$NLID_NONE" "http://127.0.0.1:$_port/index.txt"
    net_curl "network=none blocks curl to $NET_ADDR" deny "$NLID_NONE" "http://$NET_ADDR:$_port/index.txt"
    net_curl "network=local allows curl to 127.0.0.1" allow "$NLID_LOCAL" "http://127.0.0.1:$_port/index.txt"
    net_curl "network=local denies curl to $NET_ADDR" deny "$NLID_LOCAL" "http://$NET_ADDR:$_port/index.txt"
    net_curl "network=internet allows curl to 127.0.0.1" allow "$NLID_INET" "http://127.0.0.1:$_port/index.txt"
    net_curl "network=internet allows curl to $NET_ADDR" allow "$NLID_INET" "http://$NET_ADDR:$_port/index.txt"

    for _nd in netnone netlocal netinet; do
        case "$_nd" in
            netnone) _nlid=$NLID_NONE ;;
            netlocal) _nlid=$NLID_LOCAL ;;
            netinet) _nlid=$NLID_INET ;;
        esac
        if [ -n "$_nlid" ]; then
            run_cli lease revoke "$_nlid"
            if [ "$RC" = 0 ] && [ "$(sed -n 's/^state=//p' "$R/leases/$_nlid")" = revoked ] \
               && [ "$(cat -- "$R/leases/$_nlid.gate")" = revoked ]; then
                ok "revoke reusable lease on $_nd settles revoked and rewrites gate"
            else
                bad "revoke reusable lease on $_nd settles revoked and rewrites gate" "rc=$RC"
            fi
        else
            bad "revoke reusable lease on $_nd" "no lease was granted"
        fi
        run_cli destroy "$_nd" --yes
        if [ "$RC" = 0 ] && [ ! -e "$S/domains/$_nd" ] && [ ! -e "$W/$_nd" ]; then
            ok "destroy $_nd after network policy checks"
        else
            bad "destroy $_nd after network policy checks" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
        fi
    done
else
    skipn "network policy enforcement in sessions (none/local/internet)" "$NET_WHY"
fi
if [ -n "${SRV_PID:-}" ]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
    SRV_PID=
fi
if [ "$SYN_ADDED" = 1 ] && command -v ip >/dev/null 2>&1; then
    if ip addr del "$NET_ADDR/32" dev lo >/dev/null 2>&1; then
        SYN_ADDED=0
    fi
fi

# ================================================================ busybox sh
echo
echo "=== busybox sh: full CLI runtime cycle"
if command -v busybox >/dev/null 2>&1; then
    bbx_cli() { run_cap busybox sh "$CLI" "$@"; }
    bbx_cli help
    if [ "$RC" = 0 ] && grep -q '^usage: copper-veil' "$OUT" && grep -q '^  lease run ' "$OUT"; then
        ok "busybox sh CLI help exits 0 and prints commands"
    else
        bad "busybox sh CLI help exits 0 and prints commands" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi
    bbx_cli status
    if [ "$LANDLOCK_OK" = 1 ]; then
        if [ "$RC" = 0 ] && grep -qxF "state_dir=$S" "$OUT" && grep -qxF "landlock_abi=$LL_ABI" "$OUT" \
           && grep -qxF "landlock_scopes=abstract-unix-socket,signal" "$OUT"; then
            ok "busybox sh CLI status reports paths, Landlock ABI and scopes"
        else
            bad "busybox sh CLI status reports paths, Landlock ABI and scopes" "rc=$RC out=$(head -c 300 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        if [ "$RC" = 1 ] && grep -qxF "state_dir=$S" "$OUT" && grep -qxF "landlock=unavailable" "$OUT"; then
            ok "busybox sh CLI status reports Landlock unavailable with rc=1"
        else
            bad "busybox sh CLI status reports Landlock unavailable with rc=1" "rc=$RC out=$(head -c 300 "$OUT" | tr '\n' '|')"
        fi
    fi
    bbx_cli create bbx --user "$OWNER" --network none --persistence persistent
    BBX_ID=$(cat -- "$S/domains/bbx/.copper-id" 2>/dev/null)
    if [ "$RC" = 0 ] && out_eq "name=bbx root=$S/domains/bbx owner=$OWNER network=none persistence=persistent id=$BBX_ID" \
       && row_ok "domain.create|bbx|-|none|persistent|-|-|-|ok|owner=$OWNER"; then
        ok "busybox sh CLI create persists domain and logs domain.create"
    else
        bad "busybox sh CLI create persists domain and logs domain.create" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
    bbx_cli lease grant bbx --purpose "busybox sh cycle" --duration 60
    BID=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    BEXP=$(sed -n 's/^expires_at=//p' "$R/leases/$BID" 2>/dev/null)
    if [ "$RC" = 0 ] && [ -n "$BID" ] && [ -n "$BEXP" ] \
       && [ "$(wc -l < "$R/leases/$BID" | tr -d ' ')" = 15 ] \
       && row_ok "lease.grant|bbx|$BID|none|persistent|-|-|-|ok|duration=60 reusable=no expires=$BEXP" \
       && [ "$(cat -- "$R/leases/$BID.gate")" = "active $BID $BEXP" ]; then
        ok "busybox sh CLI lease grant writes 15-line lease, gate and ledger row"
    else
        bad "busybox sh CLI lease grant writes 15-line lease, gate and ledger row" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
    BBX_WAS=issued
    if [ "$SESS_OK" = 1 ]; then
        bbx_cli lease run "$BID" -- /bin/sh -c 'printf "busybox-run-ok\n"'
        if [ "$RC" = 0 ] && grep -qxF 'busybox-run-ok' "$OUT" \
           && [ "$(sed -n 's/^state=//p' "$R/leases/$BID")" = used ] \
           && [ "$(cat -- "$R/leases/$BID.gate")" = closed ] \
           && row_ok "lease.run|bbx|$BID|none|persistent|-|-|-|ok|rc=0"; then
            ok "busybox sh CLI lease run executes a confined session, marks used and logs ok rc=0"
        else
            bad "busybox sh CLI lease run executes a confined session, marks used and logs ok rc=0" \
                "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
        fi
        BBX_WAS=used
    else
        skipn "busybox sh CLI lease run" "requires compiled helpers, Landlock ABI>=6 and working systemd-run"
    fi
    bbx_cli lease revoke "$BID"
    if [ "$RC" = 0 ] && out_eq "revoked id=$BID domain=bbx state=revoked" \
       && row_ok "lease.revoke|bbx|$BID|none|persistent|-|-|-|ok|was=$BBX_WAS" \
       && [ "$(cat -- "$R/leases/$BID.gate")" = revoked ]; then
        ok "busybox sh CLI lease revoke settles lease and logs was=$BBX_WAS"
    else
        bad "busybox sh CLI lease revoke settles lease and logs was=$BBX_WAS" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|') last=$(last_row | tr '\t' '|')"
    fi
    bbx_cli destroy bbx --yes
    if [ "$RC" = 0 ] && out_eq "destroyed name=bbx persistence=persistent" \
       && row_ok "domain.destroy|bbx|-|none|persistent|-|-|-|ok|removed" \
       && [ ! -e "$S/domains/bbx" ] && [ ! -e "$W/bbx" ]; then
        ok "busybox sh CLI destroy removes domain and logs removed"
    else
        bad "busybox sh CLI destroy removes domain and logs removed" "rc=$RC out=$(cat "$OUT" | tr '\n' '|') err=$(head -c 300 "$ERR" | tr '\n' '|')"
    fi
    bbx_cli create Bad --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 2 ]; then ok "busybox sh CLI rejects invalid domain name rc=2"; else bad "busybox sh CLI rejects invalid domain name rc=2" "rc=$RC"; fi
    bbx_cli frobnicate
    if [ "$RC" = 2 ]; then ok "busybox sh CLI rejects unknown command rc=2"; else bad "busybox sh CLI rejects unknown command rc=2" "rc=$RC"; fi
    bbx_cli lease show not-a-uuid
    if [ "$RC" = 2 ]; then ok "busybox sh CLI rejects invalid lease UUID rc=2"; else bad "busybox sh CLI rejects invalid lease UUID rc=2" "rc=$RC"; fi
    unset -f bbx_cli
else
    skipn "busybox sh CLI runtime cycle" "busybox not installed"
fi

# ================================================================ handoff CLI
echo
echo "=== handoff CLI: warning, --yes, copies, denials, sessions, fake helpers"

no_handoff_temps() {
    for _nht_d in "$@"; do
        for _nht_f in "$_nht_d"/.copper-handoff-*; do
            if [ -e "$_nht_f" ] || [ -L "$_nht_f" ]; then
                return 1
            fi
        done
    done
    return 0
}

if [ "$HELPERS_BUILT" = 1 ]; then
    run_cli create hsrc --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create handoff source domain hsrc"; else bad "create handoff source domain hsrc" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    run_cli create hdst --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create handoff destination domain hdst"; else bad "create handoff destination domain hdst" "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"; fi
    HSRC="$S/domains/hsrc"; HDST="$S/domains/hdst"
    HSRC_OB="$HSRC/outbox"; HDST_IN="$HDST/inbox"

    hcli_run() {
        if command -v timeout >/dev/null 2>&1; then
            run_cap timeout 20 "${CLI_RUN[@]}" "$CLI" "$@"
        else
            run_cli "$@"
        fi
    }

    HCLI_CONTENT='HANDOFF-CONTENT-XYZZY-42'
    printf '%s\n' "$HCLI_CONTENT" > "$HSRC_OB/msg.txt"
    chown "$OWNER_ID" "$HSRC_OB/msg.txt"
    chmod 0644 "$HSRC_OB/msg.txt"
    HCLI_SIZE=$(wc -c < "$HSRC_OB/msg.txt" | tr -d ' ')
    HCLI_SHA=$(sha256sum "$HSRC_OB/msg.txt" | awk '{print $1}')

    _hcli_n=$(ledger_lines)
    hcli_run handoff --from hsrc --to hdst --name msg.txt
    if [ "$RC" = 2 ] \
       && grep -qF "warning: handoff copies raw file bytes; no sanitization, no metadata preservation, no archive extraction" "$ERR" \
       && grep -qF "handoff requires --yes" "$ERR" \
       && [ ! -e "$HDST_IN/msg.txt" ] && [ "$(ledger_lines)" = "$_hcli_n" ]; then
        ok "handoff warns about raw bytes, requires --yes and copies nothing without it"
    else
        bad "handoff warns about raw bytes, requires --yes and copies nothing without it" \
            "rc=$RC dest=$([ -e "$HDST_IN/msg.txt" ] && echo present || echo absent) lines=$_hcli_n->$(ledger_lines) err=$(head -c 240 "$ERR" | tr '\n' '|')"
    fi

    _hcli_n=$(ledger_lines)
    hcli_run handoff --from hsrc --to hdst --name msg.txt --yes
    if [ "$RC" = 0 ] \
       && out_eq "ok name=msg.txt from=hsrc to=hdst size=$HCLI_SIZE sha256=$HCLI_SHA" \
       && grep -qF "warning: handoff copies raw file bytes; no sanitization, no metadata preservation, no archive extraction" "$ERR" \
       && [ -f "$HDST_IN/msg.txt" ] && [ ! -L "$HDST_IN/msg.txt" ] \
       && cmp -s "$HSRC_OB/msg.txt" "$HDST_IN/msg.txt" \
       && [ "$(stat -c '%u:%g %a' "$HDST_IN/msg.txt")" = "$OWNER_ID 600" ] \
       && [ "$(sha256sum "$HDST_IN/msg.txt" | awk '{print $1}')" = "$HCLI_SHA" ] \
       && row_ok "handoff.copy|hdst|-|none|persistent|msg.txt|$HCLI_SIZE|$HCLI_SHA|ok|from=hsrc" \
       && [ "$(ledger_lines)" = "$((_hcli_n + 1))" ] \
       && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
        ok "handoff copies file to destination inbox 0600 owner, prints digest and logs handoff.copy"
    else
        bad "handoff copies file to destination inbox 0600 owner, prints digest and logs handoff.copy" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') stat=$(stat -c '%u:%g %a' "$HDST_IN/msg.txt" 2>/dev/null) err=$(head -c 240 "$ERR" | tr '\n' '|')"
    fi

    _hcli_n=$(ledger_lines)
    hcli_run handoff --from hsrc --to hdst --name msg.txt --yes
    if [ "$RC" = 6 ] && [ ! -s "$OUT" ] \
       && grep -qF "handoff failed with status 6" "$ERR" \
       && cmp -s "$HSRC_OB/msg.txt" "$HDST_IN/msg.txt" \
       && [ "$(stat -c '%u:%g %a' "$HDST_IN/msg.txt")" = "$OWNER_ID 600" ] \
       && row_ok "handoff.deny|hdst|-|none|persistent|msg.txt|-|-|denied|reason=6" \
       && [ "$(ledger_lines)" = "$((_hcli_n + 1))" ] \
       && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
        ok "handoff collision exits 6, preserves destination and logs handoff.deny reason=6"
    else
        bad "handoff collision exits 6, preserves destination and logs handoff.deny reason=6" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 240 "$ERR" | tr '\n' '|')"
    fi

    hcli_deny() { # label name want_rc
        _hd_label=$1; _hd_name=$2; _hd_rc=$3
        _hd_n=$(ledger_lines)
        hcli_run handoff --from hsrc --to hdst --name "$_hd_name" --yes
        if [ "$RC" = "$_hd_rc" ] && [ ! -e "$HDST_IN/$_hd_name" ] \
           && grep -qF "handoff failed with status $_hd_rc" "$ERR" \
           && grep -qF "warning: handoff copies raw file bytes; no sanitization, no metadata preservation, no archive extraction" "$ERR" \
           && [ "$(ledger_lines)" = "$((_hd_n + 1))" ] \
           && row_ok "handoff.deny|hdst|-|none|persistent|$_hd_name|-|-|denied|reason=$_hd_rc" \
           && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
            ok "$_hd_label"
        else
            bad "$_hd_label" \
                "rc=$RC lines=$_hd_n->$(ledger_lines) dest=$([ -e "$HDST_IN/$_hd_name" ] && echo present || echo absent) last=$(last_row | tr '\t' '|') err=$(head -c 260 "$ERR" | tr '\n' '|')"
        fi
    }

    printf 'outside-handoff-secret\n' > "$BASE/outside-handoff-secret"
    chmod 0644 "$BASE/outside-handoff-secret"
    ln -s "$BASE/outside-handoff-secret" "$HSRC_OB/escape.txt"
    hcli_deny "handoff CLI rejects symlink escaping the outbox rc=5" escape.txt 5
    mkdir -- "$HSRC_OB/srcdir"
    hcli_deny "handoff CLI rejects directory source rc=5" srcdir 5
    hcli_deny "handoff CLI rejects missing source rc=5" missing.txt 5
    if command -v timeout >/dev/null 2>&1; then
        mkfifo -- "$HSRC_OB/fifo.src"
        hcli_deny "handoff CLI rejects FIFO source rc=5" fifo.src 5
    else
        skipn "handoff CLI rejects FIFO source rc=5" "timeout utility unavailable"
    fi
    if command -v truncate >/dev/null 2>&1; then
        truncate -s 268435457 "$HSRC_OB/huge.src"
        hcli_deny "handoff CLI rejects sparse source over 256 MiB rc=5" huge.src 5
        rm -f -- "$HSRC_OB/huge.src"
    else
        skipn "handoff CLI rejects sparse source over 256 MiB rc=5" "truncate utility unavailable"
    fi

    printf 'to-missing-inbox\n' > "$HSRC_OB/inbox-missing.txt"
    chown "$OWNER_ID" "$HSRC_OB/inbox-missing.txt"
    _him_n=$(ledger_lines)
    if mv -- "$HDST_IN" "$HDST_IN.saved"; then
        hcli_run handoff --from hsrc --to hdst --name inbox-missing.txt --yes
        _him_rc=$RC
        _him_after=$(ledger_lines)
        _him_movedback=0
        if mv -- "$HDST_IN.saved" "$HDST_IN"; then _him_movedback=1; fi
        if [ "$_him_rc" = 9 ] && [ "$_him_movedback" = 1 ] \
           && [ ! -e "$HDST_IN/inbox-missing.txt" ] \
           && grep -qF "handoff failed with status 9" "$ERR" \
           && [ "$_him_after" = "$((_him_n + 1))" ] \
           && row_ok "handoff.deny|hdst|-|none|persistent|inbox-missing.txt|-|-|denied|reason=9"; then
            ok "handoff missing destination inbox exits 9, logs reason=9 and restores"
        else
            bad "handoff missing destination inbox exits 9, logs reason=9 and restores" \
                "rc=$_him_rc movedback=$_him_movedback lines=$_him_n->$_him_after last=$(last_row | tr '\t' '|') err=$(head -c 240 "$ERR" | tr '\n' '|')"
        fi
    else
        bad "handoff missing destination inbox exits 9, logs reason=9 and restores" "could not move destination inbox aside"
    fi

    run_cli lease grant hsrc --purpose 'TOP-SECRET-PURPOSE-XYZZY' --duration 60
    _hpurp_id=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
    if [ "$RC" = 0 ] && [ -n "$_hpurp_id" ]; then
        run_cli lease revoke "$_hpurp_id"
        if [ "$RC" = 0 ] && ! grep -qF 'TOP-SECRET-PURPOSE-XYZZY' "$S/ledger/events.log"; then
            ok "lease grant never writes its purpose to the ledger (secret purpose check)"
        else
            bad "lease grant never writes its purpose to the ledger (secret purpose check)" "rc=$RC purpose-in-ledger=$(grep -cF 'TOP-SECRET-PURPOSE-XYZZY' "$S/ledger/events.log")"
        fi
    else
        bad "lease grant never writes its purpose to the ledger (secret purpose check)" "grant rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    if [ "$SESS_OK" = 1 ]; then
        run_cli lease grant hsrc --purpose "handoff session producer" --duration 60
        _hs_id=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
        if [ "$RC" = 0 ] && [ -n "$_hs_id" ]; then
            _hs_script='printf "%s\n" "HANDOFF-CONTENT-XYZZY-42" > "$COPPER_VEIL_OUTBOX/from-session.txt"; : CMD-MARKER-XYZZY-77'
            run_cli lease run "$_hs_id" -- /bin/sh -c "$_hs_script"
            if [ "$RC" = 0 ] && [ -f "$HSRC_OB/from-session.txt" ] && [ ! -L "$HSRC_OB/from-session.txt" ] \
               && [ "$(cat -- "$HSRC_OB/from-session.txt")" = 'HANDOFF-CONTENT-XYZZY-42' ]; then
                run_cli lease revoke "$_hs_id" >/dev/null 2>&1 || true
                _hs_size=$(wc -c < "$HSRC_OB/from-session.txt" | tr -d ' ')
                _hs_sha=$(sha256sum "$HSRC_OB/from-session.txt" | awk '{print $1}')
                _hs_n=$(ledger_lines)
                hcli_run handoff --from hsrc --to hdst --name from-session.txt --yes
                if [ "$RC" = 0 ] \
                   && out_eq "ok name=from-session.txt from=hsrc to=hdst size=$_hs_size sha256=$_hs_sha" \
                   && cmp -s "$HSRC_OB/from-session.txt" "$HDST_IN/from-session.txt" \
                   && [ "$(stat -c '%u:%g %a' "$HDST_IN/from-session.txt")" = "$OWNER_ID 600" ] \
                   && row_ok "handoff.copy|hdst|-|none|persistent|from-session.txt|$_hs_size|$_hs_sha|ok|from=hsrc" \
                   && [ "$(ledger_lines)" = "$((_hs_n + 1))" ] \
                   && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
                    ok "session-produced outbox file is handed off by the root CLI"
                else
                    bad "session-produced outbox file is handed off by the root CLI" \
                        "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 240 "$ERR" | tr '\n' '|')"
                fi
            else
                run_cli lease revoke "$_hs_id" >/dev/null 2>&1 || true
                bad "session-produced outbox file is handed off by the root CLI" \
                    "session rc=$RC file=$([ -f "$HSRC_OB/from-session.txt" ] && echo yes || echo no) err=$(head -c 240 "$ERR" | tr '\n' '|')"
            fi
        else
            bad "session-produced outbox file is handed off by the root CLI" "grant rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        skipn "session-produced outbox file is handed off by the root CLI" \
            "sessions unavailable (requires compiled helpers, Landlock ABI>=6 and working systemd-run)"
    fi

    # ---- fake handoff helpers: malformed success output is rc 7; nonzero rc propagates
    FAKELIB="$BASE/fakelib"
    mkdir -p -- "$FAKELIB"
    chown 0:0 "$FAKELIB"
    chmod 0755 "$FAKELIB"
    printf 'fake-source\n' > "$HSRC_OB/fake.txt"
    chown "$OWNER_ID" "$HSRC_OB/fake.txt"
    fake_write() {
        cat > "$FAKELIB/copper-veil-handoff"
        chown 0:0 "$FAKELIB/copper-veil-handoff" || return 1
        chmod 0755 "$FAKELIB/copper-veil-handoff" || return 1
        return 0
    }
    fake_case() { # label want_rc want_detail (fake script on stdin)
        _fc_label=$1; _fc_rc=$2; _fc_detail=$3
        if ! fake_write; then bad "$_fc_label" "cannot write fake helper"; return; fi
        _fc_n=$(ledger_lines)
        run_alt "$S" "$R" "$W" "$FAKELIB" handoff --from hsrc --to hdst --name fake.txt --yes
        if [ "$RC" = "$_fc_rc" ] && [ "$(ledger_lines)" = "$((_fc_n + 1))" ] \
           && [ ! -e "$HDST_IN/fake.txt" ] && [ ! -L "$HDST_IN/fake.txt" ] \
           && row_ok "handoff.deny|hdst|-|none|persistent|fake.txt|-|-|denied|$_fc_detail" \
           && grep -qF "warning: handoff copies raw file bytes" "$ERR" \
           && no_handoff_temps "$HDST_IN"; then
            ok "$_fc_label"
        else
            bad "$_fc_label" \
                "rc=$RC lines=$_fc_n->$(ledger_lines) last=$(last_row | tr '\t' '|') out=$(head -c 100 "$OUT" | tr '\n' '|') err=$(head -c 260 "$ERR" | tr '\n' '|')"
        fi
    }

    fake_case "handoff CLI rejects malformed helper output rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'garbage\n'
EOF
    fake_case "handoff CLI rejects helper output naming another file rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'ok name=other.txt size=3 sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n'
EOF
    fake_case "handoff CLI rejects helper output with nonnumeric size rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'ok name=%s size=12x sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n' "$3"
EOF
    fake_case "handoff CLI rejects helper output with non-hex SHA-256 rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'ok name=%s size=3 sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdeg\n' "$3"
EOF
    fake_case "handoff CLI rejects helper output with an extra field rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'ok name=%s size=3 sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef extra\n' "$3"
EOF
    fake_case "handoff CLI rejects oversized helper output rc=7" 7 "reason=bad-helper-output" <<'EOF'
#!/bin/sh
printf 'ok name=%s size=3 sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef ' "$3"
dd if=/dev/zero bs=1024 count=128 2>/dev/null | tr '\000' 'a'
printf '\n'
EOF
    fake_case "handoff CLI propagates a nonzero helper status and logs reason=5" 5 "reason=5" <<'EOF'
#!/bin/sh
printf 'ok name=%s size=3 sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n' "$3"
exit 5
EOF
else
    skipn "handoff CLI warning, --yes, copy/deny ledger rows and session handoff" "helpers did not compile"
    skipn "handoff CLI fake-helper malformed output and rc propagation" "helpers did not compile"
fi

# ================================================================ handoff helper
echo
echo "=== handoff helper: direct valid copies, refusals and cleanup"

if [ "$HELPERS_BUILT" = 1 ]; then
    HT="$BASE/handoff-test"
    mkdir -p "$HT/src/outbox" "$HT/src/inbox" "$HT/dst/outbox" "$HT/dst/inbox"
    chown "$OWNER_ID" "$HT/dst/inbox"
    chmod 0700 "$HT/dst/inbox"
    chmod 0755 "$HT" "$HT/src" "$HT/src/outbox" "$HT/src/inbox" "$HT/dst" "$HT/dst/outbox"
    HTS_ROOT="$HT/src"; HTD_ROOT="$HT/dst"
    HTS_OUT="$HTS_ROOT/outbox"; HTD_IN="$HTD_ROOT/inbox"
    if command -v timeout >/dev/null 2>&1; then HT_TIMEOUT=1; else HT_TIMEOUT=0; fi

    htest() {
        if [ "$HT_TIMEOUT" = 1 ]; then
            run_cap timeout 30 "$L/copper-veil-handoff" "$@"
        else
            run_cap "$L/copper-veil-handoff" "$@"
        fi
    }
    htemp_none() {
        [ -z "$(find "$HT" -name '.copper-handoff-*' -print -quit 2>/dev/null)" ]
    }
    htree_snap() {
        find "$HT" -mindepth 1 -print 2>/dev/null | LC_ALL=C sort
    }

    hvalid() { # label name src_file
        _hv_label=$1; _hv_name=$2; _hv_src=$3
        _hv_size=$(wc -c < "$_hv_src" | tr -d ' ')
        _hv_sha=$(sha256sum "$_hv_src" | awk '{print $1}')
        htest "$HTS_ROOT" "$HTD_ROOT" "$_hv_name"
        if [ "$RC" = 0 ] && [ ! -s "$ERR" ] \
           && out_eq "ok name=$_hv_name size=$_hv_size sha256=$_hv_sha" \
           && [ -f "$HTD_IN/$_hv_name" ] && [ ! -L "$HTD_IN/$_hv_name" ] \
           && cmp -s "$_hv_src" "$HTD_IN/$_hv_name" \
           && [ "$(stat -c '%u:%g %a' "$HTD_IN/$_hv_name")" = "$OWNER_ID 600" ] \
           && [ "$(sha256sum "$HTD_IN/$_hv_name" | awk '{print $1}')" = "$_hv_sha" ] \
           && htemp_none; then
            ok "$_hv_label"
        else
            bad "$_hv_label" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|') dest=$(stat -c '%u:%g %a' "$HTD_IN/$_hv_name" 2>/dev/null)"
        fi
    }

    : > "$HTS_OUT/empty.bin"
    hvalid "handoff helper copies an empty file, digest of empty input, owner 0600" empty.bin "$HTS_OUT/empty.bin"

    dd if=/dev/urandom of="$HTS_OUT/blob.bin" bs=1024 count=48 2>/dev/null
    hvalid "handoff helper copies binary data with NUL bytes, owner 0600" blob.bin "$HTS_OUT/blob.bin"

    dd if=/dev/zero of="$HTS_OUT/large.bin" bs=1048576 count=2 2>/dev/null
    hvalid "handoff helper copies a 2 MiB file with verified SHA-256" large.bin "$HTS_OUT/large.bin"

    printf 'mixed-name\n' > "$HTS_OUT/Az09-b_c.1"
    hvalid "handoff helper accepts mixed-case alnum dot underscore dash name" "Az09-b_c.1" "$HTS_OUT/Az09-b_c.1"

    HT_LONGNAME=$(head -c 128 /dev/zero | tr '\0' 'a')
    printf 'boundary-128\n' > "$HTS_OUT/$HT_LONGNAME"
    hvalid "handoff helper accepts the 128-character boundary name" "$HT_LONGNAME" "$HTS_OUT/$HT_LONGNAME"

    husage() { # label args...
        _hu_label=$1; shift
        htest "$@"
        if [ "$RC" = 2 ] && [ ! -s "$OUT" ] \
           && grep -qF 'usage: copper-veil-handoff <from_root> <to_root> <name>' "$ERR" \
           && htemp_none; then
            ok "$_hu_label"
        else
            bad "$_hu_label" "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    }
    husage "handoff helper with 0 arguments exits 2 with usage"
    husage "handoff helper with 1 argument exits 2 with usage" "$HTS_ROOT"
    husage "handoff helper with 2 arguments exits 2 with usage" "$HTS_ROOT" "$HTD_ROOT"
    husage "handoff helper with 4 arguments exits 2 with usage" "$HTS_ROOT" "$HTD_ROOT" "extra-name" "extra-arg"

    hfail() { # label want_rc stderr_substr from to name
        _hf_label=$1; _hf_rc=$2; _hf_msg=$3; _hf_from=$4; _hf_to=$5; _hf_name=$6
        _hf_snap=$(htree_snap)
        htest "$_hf_from" "$_hf_to" "$_hf_name"
        if [ "$RC" = "$_hf_rc" ] && [ ! -s "$OUT" ] \
           && grep -qF -- "$_hf_msg" "$ERR" \
           && [ "$(htree_snap)" = "$_hf_snap" ] && htemp_none; then
            ok "$_hf_label"
        else
            bad "$_hf_label" "want rc=$_hf_rc msg=[$_hf_msg] got rc=$RC tree_changed=$([ "$(htree_snap)" = "$_hf_snap" ] && echo no || echo yes) out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 240 "$ERR" | tr '\n' '|')"
        fi
    }

    hfail "handoff helper rejects empty name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" ""
    hfail "handoff helper rejects leading dot name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" ".a"
    hfail "handoff helper rejects leading dash name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "-a"
    hfail "handoff helper rejects slash in name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "a/b"
    hfail "handoff helper rejects parent segment name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "../up"
    hfail "handoff helper rejects space in name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "a b"
    hfail "handoff helper rejects newline in name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "$(printf 'a\nb')"
    _hn129=$(head -c 129 /dev/zero | tr '\0' 'a')
    hfail "handoff helper rejects 129-character name rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "$_hn129"
    _hn1025="/$(head -c 1024 /dev/zero | tr '\0' 'a')"
    hfail "handoff helper rejects names over 128 characters rc=3" 3 "invalid handoff file name" "$HTS_ROOT" "$HTD_ROOT" "$_hn1025"

    hfail "handoff helper rejects relative source root rc=4" 4 "roots must be clean absolute paths" "handoff-test/src" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects relative destination root rc=4" 4 "roots must be clean absolute paths" "$HTS_ROOT" "handoff-test/dst" "x.bin"
    hfail "handoff helper rejects / root rc=4" 4 "roots must be clean absolute paths" "/" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects trailing slash source root rc=4" 4 "roots must be clean absolute paths" "$HTS_ROOT/" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects trailing slash destination root rc=4" 4 "roots must be clean absolute paths" "$HTS_ROOT" "$HTD_ROOT/" "x.bin"
    hfail "handoff helper rejects double slash root rc=4" 4 "roots must be clean absolute paths" "$HT//src" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects /./ segment root rc=4" 4 "roots must be clean absolute paths" "$HT/./src" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects /../ segment root rc=4" 4 "roots must be clean absolute paths" "$HT/../handoff-test/src" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects trailing /. root rc=4" 4 "roots must be clean absolute paths" "$HTS_ROOT/." "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects trailing /.. root rc=4" 4 "roots must be clean absolute paths" "$HTS_ROOT/.." "$HTD_ROOT" "x.bin"
    _hr1025="/$(head -c 1024 /dev/zero | tr '\0' 'a')"
    hfail "handoff helper rejects roots over 1024 characters rc=4" 4 "roots must be clean absolute paths" "$_hr1025" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects missing source root rc=4" 4 "copper-veil-handoff: root $HT/missing-root:" "$HT/missing-root" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects missing destination root rc=4" 4 "copper-veil-handoff: root $HT/missing-root:" "$HTS_ROOT" "$HT/missing-root" "x.bin"
    printf 'not-a-directory\n' > "$HT/plainfile"
    hfail "handoff helper rejects regular file as root rc=4" 4 "is not a real directory" "$HT/plainfile" "$HTD_ROOT" "x.bin"
    ln -s "$HTS_ROOT" "$HT/srclink"
    hfail "handoff helper rejects symlink root rc=4" 4 "is not a real directory" "$HT/srclink" "$HTD_ROOT" "x.bin"
    hfail "handoff helper rejects identical source and destination roots rc=4" 4 "source and destination domains are the same" "$HTS_ROOT" "$HTS_ROOT" "x.bin"

    printf 'outside-handoff-secret\n' > "$HT/outside-secret"
    ln -s "$HT/outside-secret" "$HTS_OUT/link-out"
    ln -s "$HTS_OUT/empty.bin" "$HTS_OUT/link-in"
    mkdir -- "$HTS_OUT/adir"
    hfail "handoff helper rejects missing source rc=5" 5 "source outbox/missing.bin rejected" "$HTS_ROOT" "$HTD_ROOT" "missing.bin"
    hfail "handoff helper rejects source symlink outside outbox rc=5" 5 "source outbox/link-out rejected" "$HTS_ROOT" "$HTD_ROOT" "link-out"
    hfail "handoff helper rejects source symlink inside outbox rc=5" 5 "source outbox/link-in rejected" "$HTS_ROOT" "$HTD_ROOT" "link-in"
    hfail "handoff helper rejects directory source rc=5" 5 "source is not a regular file" "$HTS_ROOT" "$HTD_ROOT" "adir"
    if [ "$HT_TIMEOUT" = 1 ]; then
        mkfifo -- "$HTS_OUT/afifo"
        hfail "handoff helper rejects FIFO source rc=5" 5 "source is not a regular file" "$HTS_ROOT" "$HTD_ROOT" "afifo"
        rm -f -- "$HTS_OUT/afifo"
    else
        skipn "handoff helper rejects FIFO source rc=5" "requires timeout wrapper to guarantee no hang"
    fi
    if command -v truncate >/dev/null 2>&1; then
        truncate -s 268435457 "$HTS_OUT/huge.bin"
        hfail "handoff helper rejects sparse source over 256 MiB rc=5" 5 "source exceeds the 256 MiB handoff limit" "$HTS_ROOT" "$HTD_ROOT" "huge.bin"
        rm -f -- "$HTS_OUT/huge.bin"
    else
        skipn "handoff helper rejects sparse source over 256 MiB rc=5" "truncate utility unavailable"
    fi
    mkdir -p -- "$HT/noout/inbox"
    hfail "handoff helper rejects missing source outbox rc=5" 5 "source outbox is missing or not a directory" "$HT/noout" "$HTD_ROOT" "x.bin"
    mkdir -p -- "$HT/fileout"
    printf 'not-a-dir\n' > "$HT/fileout/outbox"
    hfail "handoff helper rejects regular file source outbox rc=5" 5 "source outbox is missing or not a directory" "$HT/fileout" "$HTD_ROOT" "x.bin"
    mkdir -p -- "$HT/linkout" "$HT/realout"
    ln -s "$HT/realout" "$HT/linkout/outbox"
    hfail "handoff helper rejects symlink source outbox rc=5" 5 "source outbox is missing or not a directory" "$HT/linkout" "$HTD_ROOT" "x.bin"

    printf 'KEEP-REGULAR\n' > "$HTD_IN/exists.reg"
    chown "$OWNER_ID" "$HTD_IN/exists.reg"
    chmod 0600 "$HTD_IN/exists.reg"
    printf 'NEW-REGULAR-DATA\n' > "$HTS_OUT/exists.reg"
    _h6_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HTD_ROOT" "exists.reg"
    if [ "$RC" = 6 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox/exists.reg already exists' "$ERR" \
       && [ "$(cat -- "$HTD_IN/exists.reg")" = "KEEP-REGULAR" ] \
       && [ "$(stat -c '%u:%g %a' "$HTD_IN/exists.reg")" = "$OWNER_ID 600" ] \
       && [ "$(htree_snap)" = "$_h6_snap" ] && htemp_none; then
        ok "handoff helper refuses existing regular destination rc=6 and preserves content"
    else
        bad "handoff helper refuses existing regular destination rc=6 and preserves content" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') content=$(cat -- "$HTD_IN/exists.reg" 2>/dev/null | tr '\n' '|')"
    fi

    printf 'VICTIM-UNCHANGED\n' > "$HT/victim"
    ln -s "$HT/victim" "$HTD_IN/exists.link"
    printf 'LINK-SOURCE-DATA\n' > "$HTS_OUT/exists.link"
    _h6_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HTD_ROOT" "exists.link"
    if [ "$RC" = 6 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox/exists.link already exists' "$ERR" \
       && [ -L "$HTD_IN/exists.link" ] \
       && [ "$(readlink "$HTD_IN/exists.link")" = "$HT/victim" ] \
       && [ "$(cat -- "$HT/victim")" = "VICTIM-UNCHANGED" ] \
       && [ "$(htree_snap)" = "$_h6_snap" ] && htemp_none; then
        ok "handoff helper refuses existing destination symlink rc=6 and leaves link and target untouched"
    else
        bad "handoff helper refuses existing destination symlink rc=6 and leaves link and target untouched" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') islink=$([ -L "$HTD_IN/exists.link" ] && echo yes || echo no) victim=$(cat -- "$HT/victim" 2>/dev/null | tr '\n' '|')"
    fi

    mkdir -- "$HTD_IN/exists.dir"
    printf 'DIR-SOURCE\n' > "$HTS_OUT/exists.dir"
    _h6_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HTD_ROOT" "exists.dir"
    if [ "$RC" = 6 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox/exists.dir already exists' "$ERR" \
       && [ -d "$HTD_IN/exists.dir" ] && [ ! -L "$HTD_IN/exists.dir" ] \
       && [ "$(htree_snap)" = "$_h6_snap" ] && htemp_none; then
        ok "handoff helper refuses existing destination directory rc=6"
    else
        bad "handoff helper refuses existing destination directory rc=6" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') isdir=$([ -d "$HTD_IN/exists.dir" ] && echo yes || echo no)"
    fi

    if [ "$HT_TIMEOUT" = 1 ]; then
        mkfifo -- "$HTD_IN/exists.fifo"
        printf 'FIFO-SOURCE\n' > "$HTS_OUT/exists.fifo"
        _h6_snap=$(htree_snap)
        htest "$HTS_ROOT" "$HTD_ROOT" "exists.fifo"
        if [ "$RC" = 6 ] && [ ! -s "$OUT" ] \
           && grep -qF 'destination inbox/exists.fifo already exists' "$ERR" \
           && [ -p "$HTD_IN/exists.fifo" ] && [ ! -L "$HTD_IN/exists.fifo" ] \
           && [ "$(htree_snap)" = "$_h6_snap" ] && htemp_none; then
            ok "handoff helper refuses existing destination FIFO rc=6"
        else
            bad "handoff helper refuses existing destination FIFO rc=6" \
                "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') isfifo=$([ -p "$HTD_IN/exists.fifo" ] && echo yes || echo no)"
        fi
    else
        skipn "handoff helper refuses existing destination FIFO rc=6" "requires timeout wrapper to guarantee no hang"
    fi

    printf 'rc9-payload\n' > "$HTS_OUT/rc9.txt"
    mkdir -p -- "$HT/dstmiss/outbox"
    _h9_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HT/dstmiss" "rc9.txt"
    if [ "$RC" = 9 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox is missing or not a directory' "$ERR" \
       && [ "$(htree_snap)" = "$_h9_snap" ] && htemp_none; then
        ok "handoff helper refuses missing destination inbox rc=9 and writes nothing"
    else
        bad "handoff helper refuses missing destination inbox rc=9 and writes nothing" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    mkdir -p -- "$HT/dstfile/outbox"
    printf 'not-a-directory\n' > "$HT/dstfile/inbox"
    _h9_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HT/dstfile" "rc9.txt"
    if [ "$RC" = 9 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox is missing or not a directory' "$ERR" \
       && [ -f "$HT/dstfile/inbox" ] && [ ! -L "$HT/dstfile/inbox" ] \
       && [ "$(htree_snap)" = "$_h9_snap" ] && htemp_none; then
        ok "handoff helper refuses regular file destination inbox rc=9"
    else
        bad "handoff helper refuses regular file destination inbox rc=9" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    mkdir -p -- "$HT/dstlink/outbox"
    ln -s "$HTD_IN" "$HT/dstlink/inbox"
    _h9_snap=$(htree_snap)
    htest "$HTS_ROOT" "$HT/dstlink" "rc9.txt"
    if [ "$RC" = 9 ] && [ ! -s "$OUT" ] \
       && grep -qF 'destination inbox is missing or not a directory' "$ERR" \
       && [ -L "$HT/dstlink/inbox" ] && [ ! -e "$HTD_IN/rc9.txt" ] \
       && [ "$(htree_snap)" = "$_h9_snap" ] && htemp_none; then
        ok "handoff helper refuses symlink destination inbox rc=9 and never copies into its target"
    else
        bad "handoff helper refuses symlink destination inbox rc=9 and never copies into its target" \
            "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') target_got=$([ -e "$HTD_IN/rc9.txt" ] && echo yes || echo no)"
    fi

    if [ "$HT_TIMEOUT" = 1 ]; then
        mkdir -p -- "$HT/dstfifo/outbox"
        mkfifo -- "$HT/dstfifo/inbox"
        _h9_snap=$(htree_snap)
        htest "$HTS_ROOT" "$HT/dstfifo" "rc9.txt"
        if [ "$RC" = 9 ] && [ ! -s "$OUT" ] \
           && grep -qF 'destination inbox is missing or not a directory' "$ERR" \
           && [ -p "$HT/dstfifo/inbox" ] \
           && [ "$(htree_snap)" = "$_h9_snap" ] && htemp_none; then
            ok "handoff helper refuses FIFO destination inbox rc=9"
        else
            bad "handoff helper refuses FIFO destination inbox rc=9" \
                "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        skipn "handoff helper refuses FIFO destination inbox rc=9" "requires timeout wrapper to guarantee no hang"
    fi
else
    skipn "handoff helper valid copies, usage/name/root/source/destination refusals" "helpers did not compile"
fi

# ================================================================ seccomp faults
echo
echo "=== seccomp fault injection: handoff helper rc mapping and temp cleanup"

SECCOMP_OK=0
skip_seccomp() {
    for _ss_l in \
        "seccomp fault: openat2 ENOSYS returns rc=8, no destination, no temp" \
        "seccomp fault: renameat2 ENOSYS returns rc=8 and cleans temp" \
        "seccomp fault: renameat2 EINVAL returns rc=8 and cleans temp" \
        "seccomp fault: getrandom ENOSYS returns rc=8" \
        "seccomp fault: fsync EIO returns rc=7 and cleans temp" \
        "seccomp fault: fchown EPERM returns rc=9 and cleans temp"; do
        skipn "$_ss_l" "$1"
    done
}
if [ "$HELPERS_BUILT" != 1 ]; then
    skip_seccomp "helpers did not compile"
elif [ "$(uname -m)" != "x86_64" ]; then
    skip_seccomp "requires x86_64 syscall numbers (uname -m=$(uname -m))"
elif [ -z "$CCBIN" ]; then
    skip_seccomp "no C compiler for the seccomp fault launcher"
else
    FAULT_DIR="$BASE/seccomp-fault"
    mkdir -p -- "$FAULT_DIR"
    chmod 0700 "$FAULT_DIR"
    cat > "$FAULT_DIR/seccomp-fault.c" <<'EOF'
#define _GNU_SOURCE
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    struct sock_filter filter[4];
    struct sock_fprog prog;
    char *end = NULL;
    long nr, er;

    if (argc < 4) {
        fprintf(stderr, "usage: seccomp-fault <nr> <errno> <command> [args...]\n");
        return 2;
    }
    nr = strtol(argv[1], &end, 10);
    if (end == argv[1] || *end != '\0' || nr < 0 || nr > 0x7fffffffL) {
        fprintf(stderr, "seccomp-fault: invalid syscall number\n");
        return 2;
    }
    er = strtol(argv[2], &end, 10);
    if (end == argv[2] || *end != '\0' || er < 1 || er > 4095) {
        fprintf(stderr, "seccomp-fault: invalid errno\n");
        return 2;
    }
    filter[0] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
        (unsigned int)offsetof(struct seccomp_data, nr));
    filter[1] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
        (unsigned int)nr, 0, 1);
    filter[2] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K,
        (unsigned int)(SECCOMP_RET_ERRNO | ((unsigned int)er & SECCOMP_RET_DATA)));
    filter[3] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
    prog.len = (unsigned short)(sizeof(filter) / sizeof(filter[0]));
    prog.filter = filter;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
        perror("prctl(PR_SET_NO_NEW_PRIVS)");
        return 125;
    }
    if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) != 0) {
        perror("prctl(PR_SET_SECCOMP)");
        return 125;
    }
    execvp(argv[3], &argv[3]);
    perror("execvp");
    return 127;
}
EOF
    cat > "$FAULT_DIR/seccomp-probe.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    char *end = NULL;
    long want;
    long r;

    if (argc != 2 || argv[1][0] == '\0')
        return 2;
    errno = 0;
    want = strtol(argv[1], &end, 10);
    if (end == argv[1] || *end != '\0' || want < 1 || want > 4095)
        return 2;
    errno = 0;
    r = syscall(SYS_getuid);
    if (r == -1 && errno == (int)want)
        return 0;
    return 1;
}
EOF
    if ! "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$FAULT_DIR/seccomp-fault" \
         "$FAULT_DIR/seccomp-fault.c" >"$OUT" 2>"$ERR"; then
        bad "seccomp fault launcher compiles clean" "$(head -c 300 "$ERR" | tr '\n' '|')"
        skip_seccomp "fault launcher did not compile"
    elif ! "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$FAULT_DIR/seccomp-probe" \
         "$FAULT_DIR/seccomp-probe.c" >"$OUT" 2>"$ERR"; then
        bad "seccomp probe compiles clean" "$(head -c 300 "$ERR" | tr '\n' '|')"
        skip_seccomp "fault probe did not compile"
    else
        ok "seccomp fault launcher and probe compile clean"
        run_cap "$FAULT_DIR/seccomp-fault" 102 38 "$FAULT_DIR/seccomp-probe" 38
        if [ "$RC" = 0 ]; then
            ok "seccomp filter probe injects ENOSYS into a real syscall"
            SECCOMP_OK=1
        else
            bad "seccomp filter probe injects ENOSYS into a real syscall" \
                "probe did not observe ENOSYS: rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
            skip_seccomp "seccomp injection probe failed unexpectedly (rc=$RC)"
        fi
    fi
fi

if [ "$SECCOMP_OK" = 1 ]; then
    FS="$HT/fault-src"; FD="$HT/fault-dst"
    mkdir -p "$FS/outbox" "$FS/inbox" "$FD/outbox" "$FD/inbox"
    chown "$OWNER_ID" "$FD/inbox"
    chmod 0700 "$FD/inbox"
    printf 'seccomp-fault-payload-XYZZY\n' > "$FS/outbox/payload.bin"
    chown "$OWNER_ID" "$FS/outbox/payload.bin"
    _ff_size=$(wc -c < "$FS/outbox/payload.bin" | tr -d ' ')
    _ff_sha=$(sha256sum "$FS/outbox/payload.bin" | awk '{print $1}')

    fd_reset() {
        rm -rf -- "$FD/inbox" || return 1
        mkdir -- "$FD/inbox" || return 1
        chown "$OWNER_ID" "$FD/inbox" || return 1
        chmod 0700 "$FD/inbox" || return 1
    }
    ftest() { # syscall_nr errno
        if [ "$HT_TIMEOUT" = 1 ]; then
            run_cap timeout 30 "$FAULT_DIR/seccomp-fault" "$1" "$2" "$L/copper-veil-handoff" "$FS" "$FD" payload.bin
        else
            run_cap "$FAULT_DIR/seccomp-fault" "$1" "$2" "$L/copper-veil-handoff" "$FS" "$FD" payload.bin
        fi
    }
    ftemp_none() {
        [ -z "$(find "$HT" -name '.copper-handoff-*' -print -quit 2>/dev/null)" ]
    }
    ffail_case() { # label nr errno want_rc stderr_substr
        _fc_label=$1; _fc_nr=$2; _fc_err=$3; _fc_rc=$4; _fc_msg=$5
        if ! fd_reset; then
            bad "$_fc_label" "cannot reset destination inbox"
            return
        fi
        _fc_snap=$(find "$FS" -mindepth 1 -print | LC_ALL=C sort)
        ftest "$_fc_nr" "$_fc_err"
        _fc_dst_entries=$(ls -A "$FD/inbox" 2>/dev/null | tr '\n' '|')
        if [ "$RC" = "$_fc_rc" ] && [ ! -s "$OUT" ] \
           && grep -qF -- "$_fc_msg" "$ERR" \
           && [ -z "$_fc_dst_entries" ] \
           && [ ! -e "$FD/inbox/payload.bin" ] && [ ! -L "$FD/inbox/payload.bin" ] \
           && [ "$(find "$FS" -mindepth 1 -print | LC_ALL=C sort)" = "$_fc_snap" ] \
           && [ "$(sha256sum "$FS/outbox/payload.bin" | awk '{print $1}')" = "$_ff_sha" ] \
           && [ "$(wc -c < "$FS/outbox/payload.bin" | tr -d ' ')" = "$_ff_size" ] \
           && ftemp_none; then
            ok "$_fc_label"
        else
            bad "$_fc_label" "want rc=$_fc_rc msg=[$_fc_msg] got rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 240 "$ERR" | tr '\n' '|') dest=[$_fc_dst_entries] temps=$(find "$HT" -name '.copper-handoff-*' -print -quit 2>/dev/null)"
        fi
    }

    ffail_case "seccomp fault: openat2 ENOSYS returns rc=8, no destination, no temp" \
        437 38 8 "openat2 is unavailable; refusing unsafe fallback"
    ffail_case "seccomp fault: renameat2 ENOSYS returns rc=8 and cleans temp" \
        316 38 8 "renameat2(RENAME_NOREPLACE) unavailable"
    ffail_case "seccomp fault: renameat2 EINVAL returns rc=8 and cleans temp" \
        316 22 8 "renameat2(RENAME_NOREPLACE) unavailable"
    ffail_case "seccomp fault: getrandom ENOSYS returns rc=8" \
        318 38 8 "getrandom failed"
    ffail_case "seccomp fault: fsync EIO returns rc=7 and cleans temp" \
        74 5 7 "fsync temporary file failed"
    ffail_case "seccomp fault: fchown EPERM returns rc=9 and cleans temp" \
        93 1 9 "cannot set temporary file owner"
fi

# ================================================================ mount refusal
echo
echo "=== mount refusal: destroy/vanish preflight and tree removal"

MOUNT_OK=0
MOUNT_WHY=""
_mprobe="$BASE/mount-probe"
if command -v mount >/dev/null 2>&1 && command -v umount >/dev/null 2>&1; then
    mkdir -p -- "$_mprobe/a" "$_mprobe/b"
    if mount --bind "$_mprobe/a" "$_mprobe/b" 2>/dev/null; then
        if mount_has_mp "$_mprobe/b"; then MOUNT_OK=1; fi
        umount "$_mprobe/b" 2>/dev/null || true
        if mount_has_mp "$_mprobe/b"; then
            MOUNT_OK=0
            MOUNT_WHY="bind-mount probe could not be unmounted"
        fi
    else
        MOUNT_WHY="mount --bind unavailable in this environment"
    fi
    rm -rf -- "$_mprobe"
else
    MOUNT_WHY="mount/umount not installed"
fi
if [ "$MOUNT_OK" = 1 ]; then
    ok "bind-mount probe: mount --bind visible in mountinfo and unmounted"
else
    skipn "bind-mount probe" "$MOUNT_WHY"
fi

MR_SRC="$CAP/mount-src"
mkdir -p -- "$MR_SRC"
printf 'mounted-sentinel\n' > "$MR_SRC/sentinel"

if [ "$MOUNT_OK" = 1 ]; then
    run_cli create mntroot --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create persistent domain mntroot"; else bad "create persistent domain mntroot" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
    mkdir -p -- "$S/domains/mntroot/home/sub"
    if mount --bind "$MR_SRC" "$S/domains/mntroot/home/sub" 2>/dev/null && mount_has_mp "$S/domains/mntroot/home/sub"; then
        _n_before=$(ledger_lines)
        run_cli destroy mntroot --yes
        if [ "$RC" = 1 ] && grep -qF 'mount point at or beneath path' "$ERR" \
           && [ -d "$S/domains/mntroot" ] && [ ! -L "$S/domains/mntroot" ] \
           && [ -f "$S/domains/mntroot/policy" ] && [ -d "$W/mntroot" ] \
           && mount_has_mp "$S/domains/mntroot/home/sub" \
           && [ "$(cat -- "$MR_SRC/sentinel")" = "mounted-sentinel" ] \
           && [ "$(ledger_lines)" = "$_n_before" ]; then
            ok "destroy refuses persistent domain with a mount inside its root, preserving files, mount and ledger"
        else
            bad "destroy refuses persistent domain with a mount inside its root, preserving files, mount and ledger" \
                "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') root=$([ -d "$S/domains/mntroot" ] && echo yes || echo no) policy=$([ -f "$S/domains/mntroot/policy" ] && echo yes || echo no) ws=$([ -d "$W/mntroot" ] && echo yes || echo no) nested=$(mount_has_mp "$S/domains/mntroot/home/sub" && echo yes || echo no) lines=$_n_before->$(ledger_lines)"
        fi
        umount "$S/domains/mntroot/home/sub" || bad "unmount mntroot nested bind mount" "umount failed"
        run_cli destroy mntroot --yes
        if [ "$RC" = 0 ] && out_eq "destroyed name=mntroot persistence=persistent" \
           && row_ok "domain.destroy|mntroot|-|none|persistent|-|-|-|ok|removed" \
           && [ ! -e "$S/domains/mntroot" ] && [ ! -e "$W/mntroot" ]; then
            ok "destroy succeeds after the nested root mount is unmounted and logs domain.destroy"
        else
            bad "destroy succeeds after the nested root mount is unmounted and logs domain.destroy" \
                "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        skipn "destroy refuses persistent domain with a mount inside its root, preserving files, mount and ledger" "mount --bind failed for nested root of mntroot"
        skipn "destroy succeeds after the nested root mount is unmounted and logs domain.destroy" "mount --bind failed for nested root of mntroot"
        run_cli destroy mntroot --yes >/dev/null 2>&1 || true
    fi

    run_cli create mntws --user "$OWNER" --network none --persistence persistent
    if [ "$RC" = 0 ]; then ok "create persistent domain mntws"; else bad "create persistent domain mntws" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
    mkdir -p -- "$W/mntws/sub"
    if mount --bind "$MR_SRC" "$W/mntws/sub" 2>/dev/null && mount_has_mp "$W/mntws/sub"; then
        _n_before=$(ledger_lines)
        run_cli destroy mntws --yes
        if [ "$RC" = 1 ] && grep -qF 'mount point at or beneath path' "$ERR" \
           && [ -d "$S/domains/mntws" ] && [ ! -L "$S/domains/mntws" ] \
           && [ -f "$S/domains/mntws/policy" ] \
           && [ -d "$W/mntws" ] && mount_has_mp "$W/mntws/sub" \
           && [ "$(ledger_lines)" = "$_n_before" ]; then
            ok "destroy preflight refuses workspace with nested mount before removing the domain root or logging"
        else
            bad "destroy preflight refuses workspace with nested mount before removing the domain root or logging" \
                "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') root=$([ -d "$S/domains/mntws" ] && echo yes || echo no) policy=$([ -f "$S/domains/mntws/policy" ] && echo yes || echo no) ws=$([ -d "$W/mntws" ] && echo yes || echo no) nested=$(mount_has_mp "$W/mntws/sub" && echo yes || echo no) lines=$_n_before->$(ledger_lines)"
        fi
        umount "$W/mntws/sub" || bad "unmount mntws nested bind mount" "umount failed"
        run_cli destroy mntws --yes
        if [ "$RC" = 0 ] && out_eq "destroyed name=mntws persistence=persistent" \
           && row_ok "domain.destroy|mntws|-|none|persistent|-|-|-|ok|removed" \
           && [ ! -e "$S/domains/mntws" ] && [ ! -e "$W/mntws" ]; then
            ok "destroy succeeds after the workspace mount is unmounted and logs domain.destroy"
        else
            bad "destroy succeeds after the workspace mount is unmounted and logs domain.destroy" \
                "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        skipn "destroy preflight refuses workspace with nested mount before removing the domain root or logging" "mount --bind failed for nested workspace of mntws"
        skipn "destroy succeeds after the workspace mount is unmounted and logs domain.destroy" "mount --bind failed for nested workspace of mntws"
        run_cli destroy mntws --yes >/dev/null 2>&1 || true
    fi

    if [ "$TMPFS_OK" = 1 ]; then
        run_cli create mntv --user "$OWNER" --network none --persistence ephemeral
        if [ "$RC" = 0 ]; then ok "create ephemeral domain mntv"; else bad "create ephemeral domain mntv" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
        mkdir -p -- "$W/mntv/sub"
        if mount --bind "$MR_SRC" "$W/mntv/sub" 2>/dev/null && mount_has_mp "$W/mntv/sub"; then
            _n_before=$(ledger_lines)
            run_cli vanish mntv --yes
            if [ "$RC" = 1 ] && grep -qF 'mount point at or beneath path' "$ERR" \
               && mount_has_mp "$R/domains/mntv" \
               && [ -d "$R/domains/mntv" ] && [ -f "$R/domains/mntv/policy" ] \
               && [ -d "$W/mntv" ] && mount_has_mp "$W/mntv/sub" \
               && [ "$(ledger_lines)" = "$_n_before" ]; then
                ok "vanish preflight refuses workspace with nested mount before unmounting tmpfs or logging"
            else
                bad "vanish preflight refuses workspace with nested mount before unmounting tmpfs or logging" \
                    "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') tmpfs=$(mount_has_mp "$R/domains/mntv" && echo yes || echo no) root=$([ -d "$R/domains/mntv" ] && echo yes || echo no) ws=$([ -d "$W/mntv" ] && echo yes || echo no) nested=$(mount_has_mp "$W/mntv/sub" && echo yes || echo no) lines=$_n_before->$(ledger_lines)"
            fi
            umount "$W/mntv/sub" || bad "unmount mntv nested bind mount" "umount failed"
            run_cli vanish mntv --yes
            if [ "$RC" = 0 ] && out_eq "vanished name=mntv persistence=ephemeral" \
               && row_ok "domain.vanish|mntv|-|none|ephemeral|-|-|-|ok|unmounted-and-removed" \
               && [ ! -e "$R/domains/mntv" ] && [ ! -e "$W/mntv" ] && ! mount_has_mp "$R/domains/mntv"; then
                ok "vanish succeeds after the workspace mount is unmounted and logs domain.vanish"
            else
                bad "vanish succeeds after the workspace mount is unmounted and logs domain.vanish" \
                    "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
            fi
        else
            skipn "vanish preflight refuses workspace with nested mount before unmounting tmpfs or logging" "mount --bind failed for nested workspace of mntv"
            skipn "vanish succeeds after the workspace mount is unmounted and logs domain.vanish" "mount --bind failed for nested workspace of mntv"
            run_cli vanish mntv --yes >/dev/null 2>&1 || true
        fi

        run_cli create mntn --user "$OWNER" --network none --persistence ephemeral
        if [ "$RC" = 0 ]; then ok "create ephemeral domain mntn"; else bad "create ephemeral domain mntn" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"; fi
        mkdir -p -- "$R/domains/mntn/home/sub"
        if mount --bind "$MR_SRC" "$R/domains/mntn/home/sub" 2>/dev/null && mount_has_mp "$R/domains/mntn/home/sub"; then
            _n_before=$(ledger_lines)
            run_cli vanish mntn --yes
            if [ "$RC" = 1 ] && grep -qF 'cannot unmount ephemeral domain root' "$ERR" \
               && mount_has_mp "$R/domains/mntn" && mount_has_mp "$R/domains/mntn/home/sub" \
               && [ -d "$R/domains/mntn" ] && [ -f "$R/domains/mntn/policy" ] \
               && [ -d "$W/mntn" ] && [ "$(ledger_lines)" = "$_n_before" ]; then
                ok "vanish fails closed when a nested mount keeps the ephemeral tmpfs busy, leaving root and ledger intact"
            else
                bad "vanish fails closed when a nested mount keeps the ephemeral tmpfs busy, leaving root and ledger intact" \
                    "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') tmpfs=$(mount_has_mp "$R/domains/mntn" && echo yes || echo no) nested=$(mount_has_mp "$R/domains/mntn/home/sub" && echo yes || echo no) root=$([ -d "$R/domains/mntn" ] && echo yes || echo no) ws=$([ -d "$W/mntn" ] && echo yes || echo no) lines=$_n_before->$(ledger_lines)"
            fi
            umount "$R/domains/mntn/home/sub" || bad "unmount mntn nested bind mount" "umount failed"
            run_cli vanish mntn --yes
            if [ "$RC" = 0 ] && out_eq "vanished name=mntn persistence=ephemeral" \
               && row_ok "domain.vanish|mntn|-|none|ephemeral|-|-|-|ok|unmounted-and-removed" \
               && [ ! -e "$R/domains/mntn" ] && [ ! -e "$W/mntn" ] && ! mount_has_mp "$R/domains/mntn"; then
                ok "vanish succeeds once the nested mount is gone and logs domain.vanish"
            else
                bad "vanish succeeds once the nested mount is gone and logs domain.vanish" \
                    "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') last=$(last_row | tr '\t' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
            fi
        else
            skipn "vanish fails closed when a nested mount keeps the ephemeral tmpfs busy, leaving root and ledger intact" "mount --bind failed for nested tmpfs mount of mntn"
            skipn "vanish succeeds once the nested mount is gone and logs domain.vanish" "mount --bind failed for nested tmpfs mount of mntn"
            run_cli vanish mntn --yes >/dev/null 2>&1 || true
        fi
    else
        skipn "vanish preflight refuses workspace with nested mount before unmounting tmpfs or logging" "$TMPFS_WHY"
        skipn "vanish succeeds after the workspace mount is unmounted and logs domain.vanish" "$TMPFS_WHY"
        skipn "vanish fails closed when a nested mount keeps the ephemeral tmpfs busy, leaving root and ledger intact" "$TMPFS_WHY"
        skipn "vanish succeeds once the nested mount is gone and logs domain.vanish" "$TMPFS_WHY"
    fi
else
    for _msl in \
        "destroy refuses persistent domain with a mount inside its root, preserving files, mount and ledger" \
        "destroy succeeds after the nested root mount is unmounted and logs domain.destroy" \
        "destroy preflight refuses workspace with nested mount before removing the domain root or logging" \
        "destroy succeeds after the workspace mount is unmounted and logs domain.destroy" \
        "vanish preflight refuses workspace with nested mount before unmounting tmpfs or logging" \
        "vanish succeeds after the workspace mount is unmounted and logs domain.vanish" \
        "vanish fails closed when a nested mount keeps the ephemeral tmpfs busy, leaving root and ledger intact" \
        "vanish succeeds once the nested mount is gone and logs domain.vanish"; do
        skipn "$_msl" "$MOUNT_WHY"
    done
fi

# ================================================================ ledger
echo
echo "=== ledger: show bounds, corruption fail-closed, preflight rotation, schema validation"

pad_ledger() { # state_dir want_bytes
    _pl_s=$1; _pl_want=$2
    _pl_log="$_pl_s/ledger/events.log"
    [ -f "$_pl_log" ] || return 1
    _pl_cur=$(wc -c < "$_pl_log" | tr -d ' ')
    case "$_pl_cur" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$_pl_cur" -lt "$_pl_want" ]; then
        _pl_need=$(( (_pl_want - _pl_cur + 64) / 65 + 1 ))
        awk -v n="$_pl_need" 'BEGIN { for (i = 0; i < n; i++) printf "1797700000\tdomain.create\tpadpad\t-\tnone\tpersistent\t-\t-\t-\tok\tpad=1\n" }' >> "$_pl_log" || return 1
    fi
    _pl_after=$(wc -c < "$_pl_log" | tr -d ' ')
    [ "$_pl_after" -ge "$_pl_want" ]
}

ledger_check_all() { # label state_dir
    _lca_label=$1; _lca_dir=$2
    _lca_err=""
    _lca_n=0
    for _lca_f in "$_lca_dir/ledger/events.log" \
                  "$_lca_dir/ledger/events.log.1" "$_lca_dir/ledger/events.log.2" \
                  "$_lca_dir/ledger/events.log.3" "$_lca_dir/ledger/events.log.4" \
                  "$_lca_dir/ledger/events.log.5"; do
        if [ ! -e "$_lca_f" ] && [ ! -L "$_lca_f" ]; then
            continue
        fi
        _lca_n=$((_lca_n + 1))
        if [ -L "$_lca_f" ] || [ ! -f "$_lca_f" ] \
           || [ "$(stat -c '%u:%g' "$_lca_f")" != "0:0" ] \
           || [ "$(stat -c '%a' "$_lca_f")" != "600" ]; then
            _lca_err="$_lca_err [bad file ${_lca_f##*/}: $(stat -c '%F %u:%g %a' "$_lca_f" 2>/dev/null)]"
            continue
        fi
        if ! awk -F'\t' '
            BEGIN {
                ok_event["domain.create"] = 1; ok_event["domain.destroy"] = 1
                ok_event["domain.vanish"] = 1; ok_event["policy.modify"] = 1
                ok_event["lease.grant"] = 1; ok_event["lease.run"] = 1
                ok_event["lease.revoke"] = 1; ok_event["lease.expire"] = 1
                ok_event["handoff.copy"] = 1; ok_event["handoff.deny"] = 1
                ok_result["ok"] = 1; ok_result["failed"] = 1
                ok_result["denied"] = 1; ok_result["timeout"] = 1
                ok_result["revoked"] = 1
                ok_net["none"] = 1; ok_net["local"] = 1; ok_net["internet"] = 1
                ok_pers["persistent"] = 1; ok_pers["ephemeral"] = 1
                bad = 0
            }
            {
                if (NF != 11) bad = 1
                if ($1 !~ /^[0-9]+$/ || length($1) < 10 || $1 < 1700000000) bad = 1
                if (!($2 in ok_event)) bad = 1
                if (length($3) < 1 || length($3) > 32 || $3 !~ /^[a-z][a-z0-9-]*$/) bad = 1
                if ($4 != "-" && !(length($4) == 36 && $4 ~ /^[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+$/)) bad = 1
                if (!($5 in ok_net)) bad = 1
                if (!($6 in ok_pers)) bad = 1
                if (!($10 in ok_result)) bad = 1
                if ($2 == "handoff.copy") {
                    if (length($7) < 1 || length($7) > 128 || $7 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) bad = 1
                    if ($8 !~ /^[0-9]+$/) bad = 1
                    if (length($9) != 64 || $9 !~ /^[0-9a-f]+$/) bad = 1
                    if ($10 != "ok") bad = 1
                    if ($11 !~ /^from=/) bad = 1
                }
                if ($2 == "handoff.deny") {
                    if (length($7) < 1 || length($7) > 128 || $7 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) bad = 1
                    if ($10 != "denied") bad = 1
                    if ($11 !~ /^reason=/) bad = 1
                }
            }
            END { exit bad }
        ' "$_lca_f"; then
            _lca_err="$_lca_err [invalid rows in ${_lca_f##*/}]"
        fi
        if grep -qE 'TOP-SECRET-PURPOSE-XYZZY|HANDOFF-CONTENT-XYZZY-42|CMD-MARKER-XYZZY-77' "$_lca_f"; then
            _lca_err="$_lca_err [secret token in ${_lca_f##*/}]"
        fi
    done
    if [ "$_lca_n" -lt 1 ]; then
        _lca_err="$_lca_err [no active ledger]"
    fi
    if [ -z "$_lca_err" ]; then
        ok "$_lca_label"
    else
        bad "$_lca_label" "found:$_lca_err"
    fi
}

run_cli ledger show
if [ "$RC" = 0 ] && out_eq "$(tail -n 50 -- "$S/ledger/events.log")"; then
    ok "ledger show with no count prints the last 50 rows"
else
    bad "ledger show with no count prints the last 50 rows" "rc=$RC out_lines=$(wc -l < "$OUT" | tr -d ' ') log_lines=$(ledger_lines)"
fi
run_cli ledger show 2
if [ "$RC" = 0 ] && out_eq "$(tail -n 2 -- "$S/ledger/events.log")"; then
    ok "ledger show 2 prints exactly the last 2 rows"
else
    bad "ledger show 2 prints exactly the last 2 rows" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|')"
fi

_leases_before=$(ls -A "$R/leases" | wc -l | tr -d ' ')
_lines_before=$(ledger_lines)
chmod 0644 "$S/ledger/events.log"
run_cli lease grant hsrc --purpose "ledger mode corruption" --duration 60
_leases_after=$(ls -A "$R/leases" | wc -l | tr -d ' ')
if [ "$RC" = 1 ] && grep -qF 'ledger file mode is not 600' "$ERR" \
   && [ "$_leases_after" = "$_leases_before" ] && [ "$(ledger_lines)" = "$_lines_before" ]; then
    ok "lease grant fails closed on a 0644 ledger and removes its new lease and gate"
else
    bad "lease grant fails closed on a 0644 ledger and removes its new lease and gate" \
        "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') lease_entries=$_leases_before->$_leases_after lines=$_lines_before->$(ledger_lines)"
fi
chmod 0600 "$S/ledger/events.log"

mv -- "$S/ledger/events.log" "$S/ledger/events.log.saved"
ln -s "$S/ledger/events.log.saved" "$S/ledger/events.log"
run_cli lease grant hsrc --purpose "ledger symlink corruption" --duration 60
_leases_after=$(ls -A "$R/leases" | wc -l | tr -d ' ')
if [ "$RC" = 1 ] && grep -qF 'ledger path is a symlink' "$ERR" \
   && [ "$_leases_after" = "$_leases_before" ] \
   && [ -L "$S/ledger/events.log" ] \
   && [ -f "$S/ledger/events.log.saved" ] \
   && [ "$(wc -l < "$S/ledger/events.log.saved" | tr -d ' ')" = "$_lines_before" ]; then
    ok "lease grant fails closed on a symlinked ledger and removes its new lease and gate"
else
    bad "lease grant fails closed on a symlinked ledger and removes its new lease and gate" \
        "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') lease_entries=$_leases_before->$_leases_after saved_lines=$(wc -l < "$S/ledger/events.log.saved" 2>/dev/null | tr -d ' ')"
fi
rm -f -- "$S/ledger/events.log"
mv -- "$S/ledger/events.log.saved" "$S/ledger/events.log"
chown 0:0 "$S/ledger/events.log"
chmod 0600 "$S/ledger/events.log"

_ltgt="$CAP/ledger-symlink-target"
printf 'LEDGER-ARCHIVE-TARGET-UNTOUCHED\n' > "$_ltgt"
chmod 0600 "$_ltgt"
ln -s "$_ltgt" "$S/ledger/events.log.1"
_led_bytes=$(wc -c < "$S/ledger/events.log" | tr -d ' ')
_led_sum=$(sha256sum "$S/ledger/events.log" | awk '{print $1}')
run_cli ledger rotate
if [ "$RC" = 1 ] && grep -qF 'ledger path is a symlink' "$ERR" \
   && [ -L "$S/ledger/events.log.1" ] \
   && [ "$(wc -c < "$S/ledger/events.log" | tr -d ' ')" = "$_led_bytes" ] \
   && [ "$(sha256sum "$S/ledger/events.log" | awk '{print $1}')" = "$_led_sum" ] \
   && [ ! -e "$S/ledger/events.log.2" ] && [ ! -L "$S/ledger/events.log.2" ] \
   && [ "$(cat -- "$_ltgt")" = "LEDGER-ARCHIVE-TARGET-UNTOUCHED" ]; then
    ok "ledger rotate refuses a symlinked archive and leaves the active log and target untouched"
else
    bad "ledger rotate refuses a symlinked archive and leaves the active log and target untouched" \
        "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') link=$([ -L "$S/ledger/events.log.1" ] && echo yes || echo no) active_bytes=$_led_bytes->$(wc -c < "$S/ledger/events.log" | tr -d ' ') .2=$([ -e "$S/ledger/events.log.2" ] || [ -L "$S/ledger/events.log.2" ] && echo present || echo absent)"
fi
run_cli ledger clear --yes
if [ "$RC" = 1 ] && grep -qF 'ledger path is a symlink' "$ERR" \
   && [ -f "$S/ledger/events.log" ] && [ ! -L "$S/ledger/events.log" ] \
   && [ "$(wc -c < "$S/ledger/events.log" | tr -d ' ')" = "$_led_bytes" ] \
   && [ "$(sha256sum "$S/ledger/events.log" | awk '{print $1}')" = "$_led_sum" ] \
   && [ -L "$S/ledger/events.log.1" ] \
   && [ "$(readlink "$S/ledger/events.log.1")" = "$_ltgt" ] \
   && [ "$(cat -- "$_ltgt")" = "LEDGER-ARCHIVE-TARGET-UNTOUCHED" ] \
   && [ ! -e "$S/ledger/events.log.2" ] && [ ! -L "$S/ledger/events.log.2" ]; then
    ok "ledger clear validates every archive before removal: symlinked .1 fails closed leaving active log and target intact"
else
    bad "ledger clear validates every archive before removal: symlinked .1 fails closed leaving active log and target intact" \
        "rc=$RC err=$(head -c 220 "$ERR" | tr '\n' '|') active=$([ -f "$S/ledger/events.log" ] && echo yes || echo no) link=$([ -L "$S/ledger/events.log.1" ] && echo yes || echo no) target=$(cat -- "$_ltgt" 2>/dev/null | tr '\n' '|') .2=$([ -e "$S/ledger/events.log.2" ] || [ -L "$S/ledger/events.log.2" ] && echo present || echo absent)"
fi

if [ "$HELPERS_BUILT" = 1 ]; then
    if pad_ledger "$S" 1048576; then
        ok "pad main active ledger past 1 MiB with valid TSV rows"
    else
        bad "pad main active ledger past 1 MiB with valid TSV rows" "size=$(wc -c < "$S/ledger/events.log" 2>/dev/null | tr -d ' ')"
    fi
    printf 'preflight-payload-XYZZY\n' > "$HSRC_OB/preflight.txt"
    chown "$OWNER_ID" "$HSRC_OB/preflight.txt"
    chmod 0644 "$HSRC_OB/preflight.txt"
    _pf_size=$(wc -c < "$HSRC_OB/preflight.txt" | tr -d ' ')
    _pf_sha=$(sha256sum "$HSRC_OB/preflight.txt" | awk '{print $1}')
    _led_bytes=$(wc -c < "$S/ledger/events.log" | tr -d ' ')
    _led_sum=$(sha256sum "$S/ledger/events.log" | awk '{print $1}')
    hcli_run handoff --from hsrc --to hdst --name preflight.txt --yes
    if [ "$RC" = 1 ] && grep -qF 'ledger preflight failed' "$ERR" \
       && [ ! -e "$HDST_IN/preflight.txt" ] && [ ! -L "$HDST_IN/preflight.txt" ] \
       && [ "$(wc -c < "$S/ledger/events.log" | tr -d ' ')" = "$_led_bytes" ] \
       && [ "$(sha256sum "$S/ledger/events.log" | awk '{print $1}')" = "$_led_sum" ] \
       && [ -L "$S/ledger/events.log.1" ] \
       && [ "$(readlink "$S/ledger/events.log.1")" = "$_ltgt" ] \
       && [ "$(cat -- "$_ltgt")" = "LEDGER-ARCHIVE-TARGET-UNTOUCHED" ] \
       && [ ! -e "$S/ledger/events.log.2" ] \
       && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
        ok "handoff preflight fails closed when rotation meets a symlinked archive: nothing copied, log and target unchanged"
    else
        bad "handoff preflight fails closed when rotation meets a symlinked archive: nothing copied, log and target unchanged" \
            "rc=$RC err=$(head -c 240 "$ERR" | tr '\n' '|') dest=$([ -e "$HDST_IN/preflight.txt" ] && echo present || echo absent) log_bytes=$_led_bytes->$(wc -c < "$S/ledger/events.log" | tr -d ' ') link=$([ -L "$S/ledger/events.log.1" ] && echo yes || echo no)"
    fi

    rm -f -- "$S/ledger/events.log.1"
    hcli_run handoff --from hsrc --to hdst --name preflight.txt --yes
    if [ "$RC" = 0 ] \
       && out_eq "ok name=preflight.txt from=hsrc to=hdst size=$_pf_size sha256=$_pf_sha" \
       && [ -f "$HDST_IN/preflight.txt" ] && [ ! -L "$HDST_IN/preflight.txt" ] \
       && cmp -s "$HSRC_OB/preflight.txt" "$HDST_IN/preflight.txt" \
       && [ "$(stat -c '%u:%g %a' "$HDST_IN/preflight.txt")" = "$OWNER_ID 600" ] \
       && [ "$(sha256sum "$HDST_IN/preflight.txt" | awk '{print $1}')" = "$_pf_sha" ] \
       && [ -f "$S/ledger/events.log.1" ] && [ ! -L "$S/ledger/events.log.1" ] \
       && [ "$(stat -c '%u:%g %a' "$S/ledger/events.log.1")" = "0:0 600" ] \
       && [ "$(wc -c < "$S/ledger/events.log.1" | tr -d ' ')" -ge 1048576 ] \
       && [ "$(wc -c < "$S/ledger/events.log" | tr -d ' ')" -gt 0 ] \
       && [ "$(ledger_lines)" = 1 ] \
       && row_ok "handoff.copy|hdst|-|none|persistent|preflight.txt|$_pf_size|$_pf_sha|ok|from=hsrc" \
       && all_rows_11 "$S/ledger/events.log" && all_rows_11 "$S/ledger/events.log.1" \
       && ! grep -qF 'pad=1' "$S/ledger/events.log" \
       && grep -qF 'pad=1' "$S/ledger/events.log.1" \
       && [ ! -e "$S/ledger/events.log.2" ] \
       && no_handoff_temps "$HSRC_OB" "$HDST_IN"; then
        ok "handoff preflight rotates the oversized ledger to .1, creates a fresh active log and appends handoff.copy"
    else
        bad "handoff preflight rotates the oversized ledger to .1, creates a fresh active log and appends handoff.copy" \
            "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 220 "$ERR" | tr '\n' '|') .1=$([ -f "$S/ledger/events.log.1" ] && stat -c '%u:%g %a %s' "$S/ledger/events.log.1" || echo missing) active_lines=$(ledger_lines) last=$(last_row | tr '\t' '|') dest_stat=$(stat -c '%u:%g %a' "$HDST_IN/preflight.txt" 2>/dev/null)"
    fi
else
    skipn "pad main active ledger past 1 MiB with valid TSV rows" "helpers did not compile"
    skipn "handoff preflight fails closed when rotation meets a symlinked archive: nothing copied, log and target unchanged" "helpers did not compile"
    skipn "handoff preflight rotates the oversized ledger to .1, creates a fresh active log and appends handoff.copy" "helpers did not compile"
    rm -f -- "$S/ledger/events.log.1"
fi

ledger_check_all "main ledger: active and archives are root:root 0600, schema-valid 11-field TSV and contain no secret tokens" "$S"

# ================================================================ ledger rotation
echo
echo "=== ledger rotation: 1 MiB auto-rotate, five archives, oldest dropped, clear"

ROT_BASE="$BASE/rot"
ROT_S="$ROT_BASE/state"; ROT_R="$ROT_BASE/run"; ROT_W="$ROT_BASE/ws"; ROT_L="$ROT_BASE/lib"
mkdir -p -- "$ROT_BASE" "$ROT_S" "$ROT_R" "$ROT_W" "$ROT_L"
chmod 711 "$ROT_BASE"
run_rot() { run_alt "$ROT_S" "$ROT_R" "$ROT_W" "$ROT_L" "$@"; }
rot_lines() { wc -l < "$ROT_S/ledger/events.log" 2>/dev/null | tr -d ' '; }
rot_row_ok() { tail -n 1 -- "$ROT_S/ledger/events.log" 2>/dev/null | awk -F'\t' -v want="$1" '
    {
        if (NF != 11) exit 1
        t = $2; for (i = 3; i <= 11; i++) t = t "|" $i
        exit !(($1 ~ /^[0-9]+$/) && t == want)
    }'; }
rot_archives_absent() {
    for _raa_i in "$@"; do
        if [ -e "$ROT_S/ledger/events.log.$_raa_i" ] || [ -L "$ROT_S/ledger/events.log.$_raa_i" ]; then
            return 1
        fi
    done
    return 0
}
rot_row_mark() {
    printf '1797700101\tdomain.create\tmark%s\t-\tnone\tpersistent\t-\t-\t-\tok\tmarker' "$1"
}
check_rot_archive_exact() { # label suffix expected
    _cra_label=$1; _cra_suf=$2; _cra_want=$3
    _cra_f="$ROT_S/ledger/events.log.$_cra_suf"
    if [ -f "$_cra_f" ] && [ ! -L "$_cra_f" ] \
       && [ "$(stat -c '%u:%g %a' "$_cra_f")" = "0:0 600" ] \
       && [ "$(cat -- "$_cra_f")" = "$_cra_want" ]; then
        ok "$_cra_label"
    else
        bad "$_cra_label" "file=events.log.$_cra_suf stat=$(stat -c '%u:%g %a' "$_cra_f" 2>/dev/null) content=$(head -c 200 "$_cra_f" 2>/dev/null | tr '\n' '|')"
    fi
}

run_rot ledger show
if [ "$RC" = 0 ] && [ ! -s "$OUT" ] \
   && [ -f "$ROT_S/ledger/events.log" ] && [ ! -L "$ROT_S/ledger/events.log" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log")" = "0:0 600" ] \
   && rot_archives_absent 1 2 3 4 5 6; then
    ok "ledger show in a fresh state creates an empty root:root 0600 active log and no archives"
else
    bad "ledger show in a fresh state creates an empty root:root 0600 active log and no archives" \
        "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|') mode=$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log" 2>/dev/null)"
fi

run_rot ledger rotate
if [ "$RC" = 0 ] && out_eq "ledger is empty; nothing rotated" \
   && [ ! -s "$ROT_S/ledger/events.log" ] && rot_archives_absent 1 2 3 4 5 6; then
    ok "ledger rotate on an empty ledger prints nothing rotated and creates no archive"
else
    bad "ledger rotate on an empty ledger prints nothing rotated and creates no archive" \
        "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

run_rot create rot --user "$OWNER" --network none --persistence persistent
ROT_ID=$(cat -- "$ROT_S/domains/rot/.copper-id" 2>/dev/null)
if [ "$RC" = 0 ] \
   && out_eq "name=rot root=$ROT_S/domains/rot owner=$OWNER network=none persistence=persistent id=$ROT_ID"; then
    ok "create dedicated rotation-test domain rot"
else
    bad "create dedicated rotation-test domain rot" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

if pad_ledger "$ROT_S" 1048576; then
    ok "pad rot ledger past 1 MiB with valid TSV rows"
else
    bad "pad rot ledger past 1 MiB with valid TSV rows" "size=$(wc -c < "$ROT_S/ledger/events.log" 2>/dev/null | tr -d ' ')"
fi

run_rot set-network rot local
if [ "$RC" = 0 ] && out_eq "name=rot network=local result=ok" \
   && [ -f "$ROT_S/ledger/events.log.1" ] && [ ! -L "$ROT_S/ledger/events.log.1" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log.1")" = "0:0 600" ] \
   && [ "$(wc -c < "$ROT_S/ledger/events.log.1" | tr -d ' ')" -ge 1048576 ] \
   && [ -f "$ROT_S/ledger/events.log" ] && [ ! -L "$ROT_S/ledger/events.log" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log")" = "0:0 600" ] \
   && [ "$(rot_lines)" = 1 ] \
   && rot_row_ok "policy.modify|rot|-|local|persistent|-|-|-|ok|none>local" \
   && rot_archives_absent 2 3 4 5 6; then
    ok "set-network auto-rotates a ledger over 1 MiB to root:root 0600 .1 and logs policy.modify in a fresh active log"
else
    bad "set-network auto-rotates a ledger over 1 MiB to root:root 0600 .1 and logs policy.modify in a fresh active log" \
        "rc=$RC out=$(head -c 140 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') .1=$(stat -c '%u:%g %a %s' "$ROT_S/ledger/events.log.1" 2>/dev/null) active=$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log" 2>/dev/null) lines=$(rot_lines) last=$(tail -n 1 -- "$ROT_S/ledger/events.log" 2>/dev/null | tr '\t' '|')"
fi

for _ri in 1 2 3 4 5; do
    if printf '1797700101\tdomain.create\tmark%s\t-\tnone\tpersistent\t-\t-\t-\tok\tmarker\n' "$_ri" >> "$ROT_S/ledger/events.log"; then
        run_rot ledger rotate
        if [ "$RC" = 0 ] && out_eq "ledger rotated"; then
            ok "rot ledger rotate $_ri exits 0 and prints ledger rotated"
        else
            bad "rot ledger rotate $_ri exits 0 and prints ledger rotated" \
                "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        bad "rot ledger rotate $_ri exits 0 and prints ledger rotated" "cannot append marker row $_ri"
    fi
done

check_rot_archive_exact "rot archive .1 holds only mark5 after five rotations" 1 "$(rot_row_mark 5)"
check_rot_archive_exact "rot archive .2 holds only mark4" 2 "$(rot_row_mark 4)"
check_rot_archive_exact "rot archive .3 holds only mark3" 3 "$(rot_row_mark 3)"
check_rot_archive_exact "rot archive .4 holds only mark2" 4 "$(rot_row_mark 2)"

if [ -f "$ROT_S/ledger/events.log.5" ] && [ ! -L "$ROT_S/ledger/events.log.5" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log.5")" = "0:0 600" ] \
   && [ "$(awk -F'\t' 'END { print NR }' "$ROT_S/ledger/events.log.5")" = 2 ] \
   && awk -F'\t' '
        $2 == "policy.modify" && $3 == "rot" && $4 == "-" && $5 == "local" && $6 == "persistent" && $7 == "-" && $8 == "-" && $9 == "-" && $10 == "ok" && $11 == "none>local" { f = 1 }
        $2 == "domain.create" && $3 == "mark1" && $4 == "-" && $5 == "none" && $6 == "persistent" && $7 == "-" && $8 == "-" && $9 == "-" && $10 == "ok" && $11 == "marker" { m = 1 }
        END { exit !(f && m) }
      ' "$ROT_S/ledger/events.log.5" \
   && ! grep -qF 'pad=1' "$ROT_S/ledger/events.log.5" \
   && rot_archives_absent 6; then
    ok "rot archive .5 shifts to policy.modify plus mark1, drops the 1 MiB padding and no .6 exists"
else
    bad "rot archive .5 shifts to policy.modify plus mark1, drops the 1 MiB padding and no .6 exists" \
        "stat=$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log.5" 2>/dev/null) lines=$(awk -F'\t' 'END{print NR}' "$ROT_S/ledger/events.log.5" 2>/dev/null) content=$(head -c 240 "$ROT_S/ledger/events.log.5" 2>/dev/null | tr '\n' '|') .6=$([ -e "$ROT_S/ledger/events.log.6" ] || [ -L "$ROT_S/ledger/events.log.6" ] && echo present || echo absent)"
fi

if [ -f "$ROT_S/ledger/events.log" ] && [ ! -L "$ROT_S/ledger/events.log" ] \
   && [ ! -s "$ROT_S/ledger/events.log" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log")" = "0:0 600" ]; then
    ok "rot active log is empty root:root 0600 after the fifth rotation"
else
    bad "rot active log is empty root:root 0600 after the fifth rotation" \
        "stat=$(stat -c '%u:%g %a %s' "$ROT_S/ledger/events.log" 2>/dev/null)"
fi

ledger_check_all "rot archives .1-.5: root:root 0600, schema-valid 11-field TSV rows" "$ROT_S"

run_rot ledger clear --yes
if [ "$RC" = 0 ] && out_eq "ledger cleared" \
   && [ -f "$ROT_S/ledger/events.log" ] && [ ! -L "$ROT_S/ledger/events.log" ] \
   && [ ! -s "$ROT_S/ledger/events.log" ] \
   && [ "$(stat -c '%u:%g %a' "$ROT_S/ledger/events.log")" = "0:0 600" ] \
   && rot_archives_absent 1 2 3 4 5 6; then
    ok "ledger clear removes active and .1-.5 archives, recreates an empty root:root 0600 log and writes no event"
else
    bad "ledger clear removes active and .1-.5 archives, recreates an empty root:root 0600 log and writes no event" \
        "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') active=$(stat -c '%u:%g %a %s' "$ROT_S/ledger/events.log" 2>/dev/null) .1=$([ -e "$ROT_S/ledger/events.log.1" ] || [ -L "$ROT_S/ledger/events.log.1" ] && echo present || echo absent)"
fi

run_rot ledger show
if [ "$RC" = 0 ] && [ ! -s "$OUT" ]; then
    ok "ledger show after clear returns no rows"
else
    bad "ledger show after clear returns no rows" "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

# ================================================================ snapshot
echo
echo "=== snapshot: validated read-only report, degraded mode, fail-closed corruption"

SN_BASE="$BASE/snapshot"
mkdir -p -- "$SN_BASE/lib"
chown 0:0 "$SN_BASE" "$SN_BASE/lib"
chmod 711 "$SN_BASE"
chmod 755 "$SN_BASE/lib"
SN_S="$SN_BASE/state"; SN_R="$SN_BASE/run"; SN_W="$SN_BASE/ws"; SN_L="$SN_BASE/lib"
run_snap() { run_alt "$SN_S" "$SN_R" "$SN_W" "$SN_L" "$@"; }
snap_tmp_count() { find "$1/state" -maxdepth 1 -name '.snapshot.tmp.*' -print 2>/dev/null | wc -l | tr -d ' '; }
snap_section() { awk -v s="$2" '$0 == s { on = 1; next } on && /^@/ { exit } on { print }' "$1"; }

snap_expect_usage() {
    _seu_label=$1; shift
    run_snap snapshot "$@"
    if [ "$RC" = 2 ] && [ ! -s "$OUT" ]; then
        ok "$_seu_label"
    else
        bad "$_seu_label" "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
}
snap_expect_usage "snapshot 0 is a usage error (rc 2, empty stdout)" 0
snap_expect_usage "snapshot 100001 is a usage error (rc 2, empty stdout)" 100001
snap_expect_usage "snapshot abc is a usage error (rc 2, empty stdout)" abc
snap_expect_usage "snapshot -1 is a usage error (rc 2, empty stdout)" -1
snap_expect_usage "snapshot with two counts is a usage error (rc 2, empty stdout)" 50 60

printf 'snapshot=1\n@status\nstate_dir=%s\nrun_dir=%s\nworkspace=%s\nlib=%s\ndomains=0\nleases=0\nledger_bytes=0\nledger_events=0\nledger_pending=0\nlandlock=unavailable\nlandlock_scopes=unavailable\n@domains\n@leases\n@ledger\n' \
    "$SN_S" "$SN_R" "$SN_W" "$SN_L" > "$CAP/snap-fresh-expect.txt"
run_snap snapshot
if [ "$RC" = 1 ] && [ ! -s "$ERR" ] && cmp -s "$OUT" "$CAP/snap-fresh-expect.txt" \
   && [ ! -e "$SN_S/ledger/events.log" ] && [ "$(snap_tmp_count "$SN_BASE")" = 0 ]; then
    ok "snapshot with missing helper emits the complete degraded report rc 1, creates no ledger and leaves no staging file"
else
    bad "snapshot with missing helper emits the complete degraded report rc 1, creates no ledger and leaves no staging file" \
        "rc=$RC err=$(head -c 200 "$ERR" | tr '\n' '|') out=$(head -c 400 "$OUT" | tr '\n' '|') ledger=$([ -e "$SN_S/ledger/events.log" ] && echo present || echo absent) temp=$(snap_tmp_count "$SN_BASE")"
fi

SN_FAKE="$SN_BASE/lib-abi5"
mkdir -p -- "$SN_FAKE"
cat > "$SN_FAKE/copper-veil-exec" <<'SNAP_FAKE_EOF'
#!/bin/sh
if [ "${1:-}" = "--check" ]; then
    printf 'landlock_abi=5\nlandlock_scopes=abstract-unix-socket,signal\n'
    exit 125
fi
exit 125
SNAP_FAKE_EOF
chown 0:0 "$SN_FAKE" "$SN_FAKE/copper-veil-exec"
chmod 755 "$SN_FAKE"
chmod 755 "$SN_FAKE/copper-veil-exec"
run_alt "$SN_S" "$SN_R" "$SN_W" "$SN_FAKE" snapshot 50
if [ "$RC" = 1 ] && [ "$(sed -n '1p' "$OUT")" = "snapshot=1" ] \
   && grep -qxF 'landlock=unavailable' "$OUT" \
   && grep -qxF 'landlock_scopes=abstract-unix-socket,signal' "$OUT" \
   && ! grep -q '^landlock_abi=' "$OUT" \
   && grep -qxF '@ledger' "$OUT" && [ "$(snap_tmp_count "$SN_BASE")" = 0 ]; then
    ok "snapshot with a helper reporting ABI 5 emits landlock=unavailable with scopes and exits 1"
else
    bad "snapshot with a helper reporting ABI 5 emits landlock=unavailable with scopes and exits 1" \
        "rc=$RC out=$(head -c 400 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi

run_snap create alpha --user "$OWNER" --network none --persistence persistent
if [ "$RC" = 0 ]; then
    ok "snapshot fixture: create persistent domain alpha"
else
    bad "snapshot fixture: create persistent domain alpha" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
if [ "$TMPFS_OK" = 1 ]; then
    run_snap create beta --user "$OWNER" --network local --persistence ephemeral
    if [ "$RC" = 0 ]; then
        ok "snapshot fixture: create ephemeral domain beta"
    else
        bad "snapshot fixture: create ephemeral domain beta" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
else
    mkdir -p -- "$SN_R/domains/beta" "$SN_W/beta"
    chown 0:0 "$SN_R/domains/beta" "$SN_W/beta"
    chmod 711 "$SN_R/domains/beta" "$SN_W/beta"
    printf 'version=1\nowner=%s\nnetwork=local\npersistence=ephemeral\nscope=strict\n' "$OWNER" > "$SN_R/domains/beta/policy"
    chown 0:0 "$SN_R/domains/beta/policy"
    chmod 600 "$SN_R/domains/beta/policy"
    cat /proc/sys/kernel/random/uuid > "$SN_R/domains/beta/.copper-id"
    chown 0:0 "$SN_R/domains/beta/.copper-id"
    chmod 600 "$SN_R/domains/beta/.copper-id"
    ok "snapshot fixture: staged root-owned ephemeral domain beta (tmpfs mount unavailable)"
fi

run_snap lease grant alpha --purpose "snapshot probe" --duration 10m
SN_L1=$(sed -n 's/^id=//p' "$OUT" | head -n 1 | awk '{print $1}')
if [ "$RC" = 0 ] && printf '%s' "$SN_L1" | grep -qE '^[0-9a-f-]{36}$'; then
    ok "snapshot fixture: grant issued lease on alpha"
else
    bad "snapshot fixture: grant issued lease on alpha" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|')"
fi
run_snap lease grant beta --purpose "reusable handoff" --duration 5m --reusable
SN_L2=$(sed -n 's/^id=//p' "$OUT" | head -n 1 | awk '{print $1}')
if [ "$RC" = 0 ] && printf '%s' "$SN_L2" | grep -qE '^[0-9a-f-]{36}$' \
   && printf 'closed\n' > "$SN_R/leases/$SN_L2.gate"; then
    chown 0:0 "$SN_R/leases/$SN_L2.gate"
    chmod 644 "$SN_R/leases/$SN_L2.gate"
    ok "snapshot fixture: grant reusable lease on beta and close its gate while issued"
else
    bad "snapshot fixture: grant reusable lease on beta and close its gate while issued" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|')"
fi

run_snap snapshot
cp -f -- "$OUT" "$CAP/snap-full.txt"
_sn_rc_full=$RC
run_snap list; _sn_list_rc=$RC; cp -f -- "$OUT" "$CAP/snap-list.txt"
run_snap lease list; _sn_ll_rc=$RC; cp -f -- "$OUT" "$CAP/snap-leases.txt"
run_snap ledger show 50; _sn_lg_rc=$RC; cp -f -- "$OUT" "$CAP/snap-ledger50.txt"
snap_section "$CAP/snap-full.txt" @domains > "$CAP/snap-sec-domains.txt"
snap_section "$CAP/snap-full.txt" @leases > "$CAP/snap-sec-leases.txt"
snap_section "$CAP/snap-full.txt" @ledger > "$CAP/snap-sec-ledger.txt"
_sn_bytes=$(wc -c < "$SN_S/ledger/events.log" | tr -d ' ')
_sn_events=$(wc -l < "$SN_S/ledger/events.log" | tr -d ' ')

if [ "$_sn_rc_full" = 1 ] && [ "$(snap_tmp_count "$SN_BASE")" = 0 ] \
   && awk '
        NR == 1 && $0 != "snapshot=1" { bad = 1 }
        NR == 2 && $0 != "@status" { bad = 1 }
        NR == 3 && index($0, "state_dir=") != 1 { bad = 1 }
        NR == 4 && index($0, "run_dir=") != 1 { bad = 1 }
        NR == 5 && index($0, "workspace=") != 1 { bad = 1 }
        NR == 6 && index($0, "lib=") != 1 { bad = 1 }
        NR == 7 && index($0, "domains=") != 1 { bad = 1 }
        NR == 8 && index($0, "leases=") != 1 { bad = 1 }
        NR == 9 && index($0, "ledger_bytes=") != 1 { bad = 1 }
        NR == 10 && index($0, "ledger_events=") != 1 { bad = 1 }
        NR == 11 && $0 != "ledger_pending=0" { bad = 1 }
        NR == 12 && $0 != "landlock=unavailable" { bad = 1 }
        NR == 13 && $0 != "landlock_scopes=unavailable" { bad = 1 }
        NR == 14 && $0 != "@domains" { bad = 1 }
        END { exit bad }
      ' "$CAP/snap-full.txt" \
   && grep -qF "id=$SN_L2 domain=beta state=issued network=local persistence=ephemeral owner=$OWNER reusable=yes expires_at=" "$CAP/snap-sec-leases.txt"; then
    ok "snapshot validates two domains, two leases (including issued+closed reusable) and emits a full degraded report rc 1"
else
    bad "snapshot validates two domains, two leases (including issued+closed reusable) and emits a full degraded report rc 1" \
        "rc=$_sn_rc_full out=$(head -c 500 "$CAP/snap-full.txt" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi

if [ "$_sn_list_rc" = 0 ] && cmp -s "$CAP/snap-sec-domains.txt" "$CAP/snap-list.txt"; then
    ok "snapshot @domains rows match copper-veil list byte-for-byte"
else
    bad "snapshot @domains rows match copper-veil list byte-for-byte" \
        "list_rc=$_sn_list_rc snapshot=$(head -c 240 "$CAP/snap-sec-domains.txt" | tr '\n' '|') list=$(head -c 240 "$CAP/snap-list.txt" | tr '\n' '|')"
fi
if [ "$_sn_ll_rc" = 0 ] && cmp -s "$CAP/snap-sec-leases.txt" "$CAP/snap-leases.txt"; then
    ok "snapshot @leases rows match copper-veil lease list byte-for-byte"
else
    bad "snapshot @leases rows match copper-veil lease list byte-for-byte" \
        "lease_list_rc=$_sn_ll_rc snapshot=$(head -c 240 "$CAP/snap-sec-leases.txt" | tr '\n' '|') list=$(head -c 240 "$CAP/snap-leases.txt" | tr '\n' '|')"
fi
if [ "$_sn_lg_rc" = 0 ] && cmp -s "$CAP/snap-sec-ledger.txt" "$CAP/snap-ledger50.txt"; then
    ok "snapshot @ledger rows match copper-veil ledger show 50 byte-for-byte"
else
    bad "snapshot @ledger rows match copper-veil ledger show 50 byte-for-byte" \
        "ledger_rc=$_sn_lg_rc snapshot=$(head -c 240 "$CAP/snap-sec-ledger.txt" | tr '\n' '|') ledger=$(head -c 240 "$CAP/snap-ledger50.txt" | tr '\n' '|')"
fi
if [ "$(sed -n 's/^domains=//p' "$CAP/snap-full.txt")" = 2 ] \
   && [ "$(sed -n 's/^leases=//p' "$CAP/snap-full.txt")" = 2 ] \
   && [ "$(sed -n 's/^ledger_bytes=//p' "$CAP/snap-full.txt")" = "$_sn_bytes" ] \
   && [ "$(sed -n 's/^ledger_events=//p' "$CAP/snap-full.txt")" = "$_sn_events" ] \
   && [ "$(sed -n 's/^ledger_pending=//p' "$CAP/snap-full.txt")" = 0 ] \
   && [ "$(wc -l < "$CAP/snap-sec-domains.txt" | tr -d ' ')" = 2 ] \
   && [ "$(wc -l < "$CAP/snap-sec-leases.txt" | tr -d ' ')" = 2 ] \
   && [ "$(wc -l < "$CAP/snap-sec-ledger.txt" | tr -d ' ')" = "$_sn_events" ] \
   && [ "$(wc -l < "$CAP/snap-full.txt" | tr -d ' ')" = $((16 + 2 + 2 + _sn_events)) ]; then
    ok "snapshot @status counts, ledger bytes/events, pending=0 and total line count match validated state"
else
    bad "snapshot @status counts, ledger bytes/events, pending=0 and total line count match validated state" \
        "domains=$(sed -n 's/^domains=//p' "$CAP/snap-full.txt") leases=$(sed -n 's/^leases=//p' "$CAP/snap-full.txt") bytes=$(sed -n 's/^ledger_bytes=//p' "$CAP/snap-full.txt")/$_sn_bytes events=$(sed -n 's/^ledger_events=//p' "$CAP/snap-full.txt")/$_sn_events pending=$(sed -n 's/^ledger_pending=//p' "$CAP/snap-full.txt") lines=$(wc -l < "$CAP/snap-full.txt" | tr -d ' ')"
fi

run_snap snapshot 2
cp -f -- "$OUT" "$CAP/snap-2.txt"; _sn_rc2=$RC
snap_section "$CAP/snap-2.txt" @ledger > "$CAP/snap-sec-ledger2.txt"
snap_section "$CAP/snap-2.txt" @domains > "$CAP/snap-sec-domains2.txt"
run_snap ledger show 2; _sn_lg2_rc=$RC; cp -f -- "$OUT" "$CAP/snap-ledger2.txt"
if [ "$_sn_rc2" = 1 ] && [ "$_sn_lg2_rc" = 0 ] \
   && cmp -s "$CAP/snap-sec-ledger2.txt" "$CAP/snap-ledger2.txt" \
   && [ "$(wc -l < "$CAP/snap-sec-ledger2.txt" | tr -d ' ')" = 2 ] \
   && cmp -s "$CAP/snap-sec-domains2.txt" "$CAP/snap-sec-domains.txt"; then
    ok "snapshot 2 tails exactly the last two ledger rows while still reporting the full domain list"
else
    bad "snapshot 2 tails exactly the last two ledger rows while still reporting the full domain list" \
        "rc=$_sn_rc2 ledger_show_rc=$_sn_lg2_rc rows=$(wc -l < "$CAP/snap-sec-ledger2.txt" | tr -d ' ') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

run_snap snapshot 1
cp -f -- "$OUT" "$CAP/snap-1.txt"; _sn_rc1=$RC
snap_section "$CAP/snap-1.txt" @ledger > "$CAP/snap-sec-ledger1.txt"
run_snap ledger show 1; _sn_lg1_rc=$RC; cp -f -- "$OUT" "$CAP/snap-ledger1.txt"
if [ "$_sn_rc1" = 1 ] && [ "$_sn_lg1_rc" = 0 ] \
   && cmp -s "$CAP/snap-sec-ledger1.txt" "$CAP/snap-ledger1.txt" \
   && [ "$(wc -l < "$CAP/snap-sec-ledger1.txt" | tr -d ' ')" = 1 ]; then
    ok "snapshot 1 tails exactly the last ledger row"
else
    bad "snapshot 1 tails exactly the last ledger row" \
        "rc=$_sn_rc1 ledger_show_rc=$_sn_lg1_rc rows=$(wc -l < "$CAP/snap-sec-ledger1.txt" | tr -d ' ')"
fi

if [ "$HELPERS_BUILT" = 1 ]; then
    SN_REAL="$SN_BASE/lib-real"
    mkdir -p -- "$SN_REAL"
    cp -- "$STATIC_BIN/copper-veil-exec" "$SN_REAL/copper-veil-exec"
    chown 0:0 "$SN_REAL" "$SN_REAL/copper-veil-exec"
    chmod 755 "$SN_REAL" "$SN_REAL/copper-veil-exec"
    run_alt "$SN_S" "$SN_R" "$SN_W" "$SN_REAL" snapshot 3
    cp -f -- "$OUT" "$CAP/snap-real.txt"; _sn_real_rc=$RC
    if [ "$LANDLOCK_OK" = 1 ]; then
        snap_section "$CAP/snap-real.txt" @ledger > "$CAP/snap-sec-ledger-real.txt"
        if [ "$_sn_real_rc" = 0 ] \
           && grep -qxF "landlock_abi=$LL_ABI" "$CAP/snap-real.txt" \
           && grep -qxF 'landlock_scopes=abstract-unix-socket,signal' "$CAP/snap-real.txt" \
           && ! grep -q '^landlock=' "$CAP/snap-real.txt" \
           && [ "$(wc -l < "$CAP/snap-sec-ledger-real.txt" | tr -d ' ')" = 3 ] \
           && [ "$(snap_tmp_count "$SN_BASE")" = 0 ]; then
            ok "snapshot with the real exec helper reports Landlock ABI $LL_ABI and scopes, tails 3 rows and exits 0"
        else
            bad "snapshot with the real exec helper reports Landlock ABI $LL_ABI and scopes, tails 3 rows and exits 0" \
                "rc=$_sn_real_rc out=$(head -c 400 "$CAP/snap-real.txt" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
        fi
    else
        if [ "$_sn_real_rc" = 1 ] && grep -qxF 'landlock=unavailable' "$CAP/snap-real.txt" \
           && grep -qxF '@ledger' "$CAP/snap-real.txt" && [ "$(snap_tmp_count "$SN_BASE")" = 0 ]; then
            ok "snapshot with the real exec helper below ABI 6 emits a complete degraded report rc 1"
        else
            bad "snapshot with the real exec helper below ABI 6 emits a complete degraded report rc 1" \
                "rc=$_sn_real_rc out=$(head -c 320 "$CAP/snap-real.txt" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
        fi
        skipn "snapshot with the real exec helper reports available Landlock and exits 0" \
            "Landlock ABI ${LL_ABI:-unavailable} is below 6 or helper --check failed"
    fi
else
    skipn "snapshot with the real exec helper below ABI 6 emits a complete degraded report rc 1" "helpers did not compile"
    skipn "snapshot with the real exec helper reports available Landlock and exits 0" "helpers did not compile"
fi

run_snap lease grant alpha --purpose "expires during snapshot" --duration 1s
SN_L3=$(sed -n 's/^id=//p' "$OUT" | head -n 1 | awk '{print $1}')
if [ "$RC" = 0 ] && printf '%s' "$SN_L3" | grep -qE '^[0-9a-f-]{36}$'; then
    sleep 2
    run_snap snapshot 50
    cp -f -- "$OUT" "$CAP/snap-expired.txt"; _sn_exp_rc=$RC
    snap_section "$CAP/snap-expired.txt" @leases > "$CAP/snap-exp-leases.txt"
    snap_section "$CAP/snap-expired.txt" @ledger > "$CAP/snap-exp-ledger.txt"
    run_snap lease show "$SN_L3"; cp -f -- "$OUT" "$CAP/snap-exp-show.txt"; _sn_exp_show_rc=$RC
    if [ "$_sn_exp_rc" = 1 ] && [ "$_sn_exp_show_rc" = 0 ] \
       && grep -qxF 'state=expired' "$CAP/snap-exp-show.txt" \
       && [ "$(cat -- "$SN_R/leases/$SN_L3.gate" 2>/dev/null)" = "closed" ] \
       && grep -qF "id=$SN_L3 domain=alpha state=expired " "$CAP/snap-exp-leases.txt" \
       && awk -F'\t' -v id="$SN_L3" '$2 == "lease.expire" && $4 == id && $10 == "ok" { f = 1 } END { exit !f }' "$SN_S/ledger/events.log" \
       && [ "$(tail -n 1 -- "$CAP/snap-exp-ledger.txt" | awk -F'\t' -v id="$SN_L3" '$2 == "lease.expire" && $4 == id { f = 1 } END { print f + 0 }')" = 1 ]; then
        ok "snapshot expiry sweep closes the gate, writes lease.expire to the ledger, and reports state=expired"
    else
        bad "snapshot expiry sweep closes the gate, writes lease.expire to the ledger, and reports state=expired" \
            "rc=$_sn_exp_rc show_rc=$_sn_exp_show_rc state=$(sed -n 's/^state=//p' "$CAP/snap-exp-show.txt" | tr '\n' '|') gate=$(cat "$SN_R/leases/$SN_L3.gate" 2>/dev/null) lease_row=$(grep -F "$SN_L3" "$CAP/snap-exp-leases.txt" | tr '\n' '|') last=$(tail -n 1 "$SN_S/ledger/events.log" | tr '\t' '|')"
    fi
else
    bad "snapshot fixture: grant 1s lease for expiry sweep" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

snap_fixture() {
    _sfx=$1
    rm -rf -- "$_sfx"
    mkdir -p -- "$_sfx/state/domains" "$_sfx/state/ledger/pending" \
        "$_sfx/run/leases" "$_sfx/run/domains" "$_sfx/ws" "$_sfx/lib"
    chown 0:0 "$_sfx" "$_sfx/state" "$_sfx/state/domains" \
        "$_sfx/state/ledger" "$_sfx/state/ledger/pending" \
        "$_sfx/run" "$_sfx/run/leases" "$_sfx/run/domains" "$_sfx/ws" "$_sfx/lib"
    chmod 711 "$_sfx" "$_sfx/ws"
    chmod 700 "$_sfx/state" "$_sfx/state/domains" \
        "$_sfx/state/ledger" "$_sfx/state/ledger/pending" \
        "$_sfx/run" "$_sfx/run/leases" "$_sfx/run/domains"
    chmod 755 "$_sfx/lib"
}
snap_fix_domain() { # dir area name persistence [network]
    _sfd_dir=$1; _sfd_area=$2; _sfd_name=$3; _sfd_pers=$4; _sfd_net=${5:-none}
    _sfd_root="$_sfd_dir/$_sfd_area/domains/$_sfd_name"
    mkdir -p -- "$_sfd_root"
    chown 0:0 "$_sfd_root"
    chmod 711 "$_sfd_root"
    printf 'version=1\nowner=%s\nnetwork=%s\npersistence=%s\nscope=strict\n' \
        "$OWNER" "$_sfd_net" "$_sfd_pers" > "$_sfd_root/policy"
    chown 0:0 "$_sfd_root/policy"
    chmod 600 "$_sfd_root/policy"
    cat /proc/sys/kernel/random/uuid > "$_sfd_root/.copper-id"
    chown 0:0 "$_sfd_root/.copper-id"
    chmod 600 "$_sfd_root/.copper-id"
}
snap_fix_lease() { # dir uuid [state]
    _sfl_dir=$1; _sfl_id=$2; _sfl_state=${3:-issued}
    _sfl_now=$(date +%s)
    _sfl_exp=$((_sfl_now + 3600))
    if [ "$_sfl_state" = "active" ] || [ "$_sfl_state" = "revoking" ]; then
        _sfl_claimed=$_sfl_now
        _sfl_unit="copper-veil-$_sfl_id"
    else
        _sfl_claimed="-"
        _sfl_unit="-"
    fi
    _sfl_file="$_sfl_dir/run/leases/$_sfl_id"
    printf 'id=%s\ndomain=keep\npurpose=fixture\nnetwork=none\npersistence=persistent\nowner=%s\nuid=65534\ngid=65534\nstate=%s\nissued_at=%s\nexpires_at=%s\nreusable=no\nclaimed_at=%s\nunit=%s\ngate=%s.gate\n' \
        "$_sfl_id" "$OWNER" "$_sfl_state" "$_sfl_now" "$_sfl_exp" \
        "$_sfl_claimed" "$_sfl_unit" "$_sfl_file" > "$_sfl_file"
    chown 0:0 "$_sfl_file"
    chmod 600 "$_sfl_file"
    case "$_sfl_state" in
        active)
            printf 'active %s %s\n' "$_sfl_id" "$_sfl_exp" > "$_sfl_file.gate" ;;
        revoking|revoked)
            printf 'revoked\n' > "$_sfl_file.gate" ;;
        *)
            printf 'closed\n' > "$_sfl_file.gate" ;;
    esac
    chown 0:0 "$_sfl_file.gate"
    chmod 644 "$_sfl_file.gate"
}
snap_valid_row() {
    printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\towner=fixture\n'
}
snap_fix_ledger() { # dir
    _sfg_dir=$1
    mkdir -p -- "$_sfg_dir/state/ledger"
    snap_valid_row > "$_sfg_dir/state/ledger/events.log"
    chown 0:0 "$_sfg_dir/state/ledger/events.log"
    chmod 600 "$_sfg_dir/state/ledger/events.log"
}
snap_expect_reject() { # label dir
    _ser_label=$1; _ser_dir=$2
    run_alt "$_ser_dir/state" "$_ser_dir/run" "$_ser_dir/ws" "$_ser_dir/lib" snapshot 50
    if [ "$RC" = 1 ] && [ ! -s "$OUT" ] && [ -s "$ERR" ] && [ "$(snap_tmp_count "$_ser_dir")" = 0 ]; then
        ok "$_ser_label"
    else
        bad "$_ser_label" "rc=$RC stdout_bytes=$(wc -c < "$OUT" | tr -d ' ') stderr=$(head -c 160 "$ERR" | tr '\n' '|') temp=$(snap_tmp_count "$_ser_dir")"
    fi
}

_C="$BASE/snap-bad-policy"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent
printf 'version=1\nowner=%s\nnetwork=bogus\npersistence=persistent\nscope=strict\n' "$OWNER" > "$_C/state/domains/keep/policy"
snap_expect_reject "snapshot rejects invalid domain policy contents with rc 1 and empty stdout" "$_C"

_C="$BASE/snap-bad-policy-mode"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent
chmod 644 "$_C/state/domains/keep/policy"
snap_expect_reject "snapshot rejects a domain policy with mode 0644" "$_C"

_C="$BASE/snap-bad-domain-name"
snap_fixture "$_C"; snap_fix_domain "$_C" state Bad_Name persistent
snap_expect_reject "snapshot rejects an invalid domain directory name" "$_C"

_C="$BASE/snap-domain-symlink"
snap_fixture "$_C"; snap_fix_domain "$_C" state real persistent
ln -s "$_C/state/domains/real" "$_C/state/domains/link"
snap_expect_reject "snapshot rejects a symlinked domain entry" "$_C"

_C="$BASE/snap-duplicate-root"
snap_fixture "$_C"
snap_fix_domain "$_C" state dup persistent
snap_fix_domain "$_C" run dup ephemeral
snap_expect_reject "snapshot rejects a domain present in both persistent and ephemeral roots" "$_C"

_C="$BASE/snap-persistence-mismatch"
snap_fixture "$_C"; snap_fix_domain "$_C" state mis ephemeral
snap_expect_reject "snapshot rejects policy persistence that disagrees with the physical root" "$_C"

_LID="11111111-1111-4111-8111-111111111111"
_C="$BASE/snap-gate-missing"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
rm -f -- "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a missing lease gate" "$_C"

_C="$BASE/snap-gate-malformed"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
printf 'bogus\n' > "$_C/run/leases/$_LID.gate"
chown 0:0 "$_C/run/leases/$_LID.gate"; chmod 644 "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a malformed lease gate line" "$_C"

_C="$BASE/snap-gate-multiline"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
printf 'closed\nextra\n' > "$_C/run/leases/$_LID.gate"
chown 0:0 "$_C/run/leases/$_LID.gate"; chmod 644 "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a multi-line lease gate" "$_C"

_C="$BASE/snap-gate-mismatch"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
printf 'revoked\n' > "$_C/run/leases/$_LID.gate"
chown 0:0 "$_C/run/leases/$_LID.gate"; chmod 644 "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a lease gate that contradicts the lease state" "$_C"

_C="$BASE/snap-gate-mode"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
chmod 600 "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a lease gate with mode 0600 instead of 0644" "$_C"

_C="$BASE/snap-gate-symlink"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent; snap_fix_lease "$_C" "$_LID"
mv -- "$_C/run/leases/$_LID.gate" "$_C/gate-target"
ln -s "$_C/gate-target" "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects a symlinked lease gate" "$_C"

_C="$BASE/snap-orphan-gate"
snap_fixture "$_C"; snap_fix_domain "$_C" state keep persistent
printf 'closed\n' > "$_C/run/leases/$_LID.gate"
chown 0:0 "$_C/run/leases/$_LID.gate"; chmod 644 "$_C/run/leases/$_LID.gate"
snap_expect_reject "snapshot rejects an orphan gate without a lease file" "$_C"

_C="$BASE/snap-ledger-invalid-row"
snap_fixture "$_C"; snap_fix_ledger "$_C"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tbogus\towner=fixture\n' > "$_C/state/ledger/events.log"
chmod 600 "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a ledger row with an invalid result field" "$_C"

_C="$BASE/snap-ledger-mode"
snap_fixture "$_C"; snap_fix_ledger "$_C"
chmod 644 "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a ledger file with mode 0644" "$_C"

_C="$BASE/snap-ledger-symlink"
snap_fixture "$_C"
snap_valid_row > "$_C/ledger-target"
chown 0:0 "$_C/ledger-target"; chmod 600 "$_C/ledger-target"
ln -s "$_C/ledger-target" "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a symlinked ledger file" "$_C"

_C="$BASE/snap-ledger-cr"
snap_fixture "$_C"; snap_fix_ledger "$_C"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\tfixture\r\n' > "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a ledger row containing a CR byte" "$_C"

_C="$BASE/snap-ledger-nul"
snap_fixture "$_C"; snap_fix_ledger "$_C"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\tfixture\000x\n' > "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a ledger row containing a NUL byte" "$_C"

_C="$BASE/snap-ledger-no-lf"
snap_fixture "$_C"; snap_fix_ledger "$_C"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\tfixture' > "$_C/state/ledger/events.log"
snap_expect_reject "snapshot rejects a ledger file without a trailing newline" "$_C"

_C="$BASE/snap-ledger-archive-bad"
snap_fixture "$_C"; snap_fix_ledger "$_C"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\n' > "$_C/state/ledger/events.log.1"
chown 0:0 "$_C/state/ledger/events.log.1"; chmod 600 "$_C/state/ledger/events.log.1"
snap_expect_reject "snapshot rejects an invalid row in rotation archive .1" "$_C"

_C="$BASE/snap-ledger-archive-mode"
snap_fixture "$_C"; snap_fix_ledger "$_C"
snap_valid_row > "$_C/state/ledger/events.log.1"
chown 0:0 "$_C/state/ledger/events.log.1"; chmod 644 "$_C/state/ledger/events.log.1"
snap_expect_reject "snapshot rejects a rotation archive .1 with mode 0644" "$_C"

# ================================================================ landlock probe
echo
echo "=== landlock_probe: exact helper reply, degraded reporting and output bounds"

tree_sig() { # dir
    (
        cd "$1" 2>/dev/null || exit 1
        find . -printf '%y %m %U:%G %p %l\n' | LC_ALL=C sort
        find . -type f -exec sha256sum -- {} + | LC_ALL=C sort
    )
}

ll_install_exec() { # dir body
    _lie_dir=$1
    _lie_body=$2
    printf '#!/bin/sh\n%s\n' "$_lie_body" > "$_lie_dir/lib/copper-veil-exec" || return 1
    chown 0:0 "$_lie_dir/lib/copper-veil-exec" || return 1
    chmod 0755 "$_lie_dir/lib/copper-veil-exec" || return 1
    return 0
}

ll_check() { # label dir want_rc abi_line scopes_line
    _lck_label=$1; _lck_dir=$2; _lck_want_rc=$3; _lck_abi=$4; _lck_scopes=$5
    _lck_want_status=$(printf 'state_dir=%s\nrun_dir=%s\nworkspace=%s\nlib=%s\ndomains=0\nleases=0\nledger_bytes=0\nledger_events=0\n%s\n%s' \
        "$_lck_dir/state" "$_lck_dir/run" "$_lck_dir/ws" "$_lck_dir/lib" \
        "$_lck_abi" "$_lck_scopes")
    _lck_want_snap=$(printf 'snapshot=1\n@status\nstate_dir=%s\nrun_dir=%s\nworkspace=%s\nlib=%s\ndomains=0\nleases=0\nledger_bytes=0\nledger_events=0\nledger_pending=0\n%s\n%s\n@domains\n@leases\n@ledger' \
        "$_lck_dir/state" "$_lck_dir/run" "$_lck_dir/ws" "$_lck_dir/lib" \
        "$_lck_abi" "$_lck_scopes")
    run_alt "$_lck_dir/state" "$_lck_dir/run" "$_lck_dir/ws" "$_lck_dir/lib" status
    _lck_src=$RC; _lck_sout=$(cat -- "$OUT"); _lck_serr=$(head -c 160 "$ERR" | tr '\n' '|')
    run_alt "$_lck_dir/state" "$_lck_dir/run" "$_lck_dir/ws" "$_lck_dir/lib" snapshot 50
    _lck_nrc=$RC; _lck_nout=$(cat -- "$OUT"); _lck_ntmp=$(snap_tmp_count "$_lck_dir")
    if [ "$_lck_src" = "$_lck_want_rc" ] && [ "$_lck_sout" = "$_lck_want_status" ] \
       && [ "$_lck_nrc" = "$_lck_want_rc" ] && [ "$_lck_nout" = "$_lck_want_snap" ] \
       && [ "$_lck_ntmp" = 0 ]; then
        ok "$_lck_label"
    else
        bad "$_lck_label" \
            "status_rc=$_lck_src/$_lck_want_rc snap_rc=$_lck_nrc/$_lck_want_rc status=$(printf '%s' "$_lck_sout" | tr '\n' '|') snap=$(printf '%s' "$_lck_nout" | tr '\n' '|') tmp=$_lck_ntmp err=$_lck_serr"
    fi
}

_LL="$BASE/ll-valid"
snap_fixture "$_LL"
if ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=6\\n'"; then
    ll_check "landlock_probe accepts exact rc0 reply ABI 6 in status and snapshot" \
        "$_LL" 0 "landlock_abi=6" "landlock_scopes=abstract-unix-socket,signal"
else
    bad "landlock_probe accepts exact rc0 reply ABI 6 in status and snapshot" "cannot install fake exec helper"
fi

_LL="$BASE/ll-crash"
snap_fixture "$_LL"
ll_install_exec "$_LL" 'kill -KILL $$'
ll_check "landlock_probe treats a crashed helper as degraded without echoing scopes" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=unavailable"

_LL="$BASE/ll-reversed"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_abi=6\\nlandlock_scopes=abstract-unix-socket,signal\\n'"
ll_check "landlock_probe rejects reversed helper line order as degraded" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-extra"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=6\\nextra\\n'"
ll_check "landlock_probe rejects an extra helper output line as degraded" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-abi5"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=5\\n'"
ll_check "landlock_probe treats ABI 5 below requirement as degraded" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-abi-leading-zero"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=06\\n'"
ll_check "landlock_probe rejects non-canonical ABI spelling with leading zero" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-abi-13-digits"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=1234567890123\\n'"
ll_check "landlock_probe rejects a 13-digit ABI number as degraded" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-rc1-valid-lines"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=6\\n'; exit 1"
ll_check "landlock_probe treats exact valid lines with rc1 as degraded" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-degraded-safe"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock=unavailable\\nlandlock_scopes=abstract-unix-socket,signal\\n'; exit 1"
ll_check "landlock_probe echoes bounded safe scopes from a degraded helper" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=abstract-unix-socket,signal"

_LL="$BASE/ll-unsafe-scopes"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=bad;rm\\n'; exit 1"
ll_check "landlock_probe replaces unsafe scopes containing ';' and 'rm' with unavailable" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=unavailable"

_LL="$BASE/ll-space-scopes"
snap_fixture "$_LL"
ll_install_exec "$_LL" "printf 'landlock_scopes=has space\\n'; exit 1"
ll_check "landlock_probe replaces scopes containing spaces with unavailable" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=unavailable"

_LL="$BASE/ll-long-scopes"
snap_fixture "$_LL"
_LL_LONG=$(printf 'a%.0s' {1..257})
ll_install_exec "$_LL" "printf 'landlock_scopes=%s\\n' '$_LL_LONG'; exit 1"
ll_check "landlock_probe replaces scopes longer than 256 bytes with unavailable" \
    "$_LL" 1 "landlock=unavailable" "landlock_scopes=unavailable"

# ================================================================ pending journal
echo
echo "=== ledger reconcile and pending journal: verification, archival, clear and corruption"

pend_id() { printf '00000000-0000-4000-8000-0000000000%02x' "$1"; }
pend_domid() { printf '10000000-0000-4000-8000-0000000000%02x' "$1"; }

pend_add() { # dir id phase event domain network persistence name size sha detail domain_id root workspace target uid gid boot
    _pa_dir=$1
    _pa_id=$2
    shift 2
    _pa_file="$_pa_dir/state/ledger/pending/$_pa_id"
    printf 'version=1\nid=%s\nphase=%s\nevent=%s\ndomain=%s\nnetwork=%s\npersistence=%s\nname=%s\nsize=%s\nsha256=%s\nresult=ok\ndetail=%s\ndomain_id=%s\nroot=%s\nworkspace=%s\ntarget=%s\nuid=%s\ngid=%s\nboot_id=%s\n' \
        "$_pa_id" "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" \
        "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" "${16}" > "$_pa_file" || return 1
    chown 0:0 "$_pa_file" || return 1
    chmod 600 "$_pa_file" || return 1
    return 0
}

pend_fix_root() { # root id
    _pfr_root=$1
    _pfr_id=$2
    mkdir -p -- "$_pfr_root/inbox" || return 1
    chown 0:0 "$_pfr_root" || return 1
    chmod 711 "$_pfr_root" || return 1
    printf '%s\n' "$_pfr_id" > "$_pfr_root/.copper-id" || return 1
    chown 0:0 "$_pfr_root/.copper-id" || return 1
    chmod 600 "$_pfr_root/.copper-id" || return 1
    chown "$OWNER_ID" "$_pfr_root/inbox" || return 1
    chmod 700 "$_pfr_root/inbox" || return 1
    return 0
}

pend_row_sig() { # ledger_file
    awk -F'\t' 'NF == 11 { s = $2; for (i = 3; i <= 11; i++) s = s "|" $i; print s }' "$1" \
        | LC_ALL=C sort
}

P_R="$BASE/pend-rich"
snap_fixture "$P_R"
ll_install_exec "$P_R" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=6\\n'"
P_BOOT=$(cat /proc/sys/kernel/random/boot_id)
P_OTHER_BOOT=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
if [ "$P_BOOT" = "$P_OTHER_BOOT" ]; then
    P_OTHER_BOOT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb
fi
P_ZERO_SHA=$(printf '0%.0s' {1..64})

# 001: handoff intent, target absent, destination identity matches -> uncommitted
_p_root="$P_R/pdata/domains/hs001"
pend_fix_root "$_p_root" "$(pend_domid 1)"
pend_add "$P_R" "$(pend_id 1)" intent handoff.copy hs001 none persistent \
    note001.txt - - from=src001 "$(pend_domid 1)" "$_p_root" - \
    "$_p_root/inbox/note001.txt" "$OWNER_UID" "$OWNER_GID" -

# 002: handoff intent, target present -> unverifiable
_p_root="$P_R/pdata/domains/hs002"
pend_fix_root "$_p_root" "$(pend_domid 2)"
printf 'present target 002\n' > "$_p_root/inbox/note002.txt"
chown "$OWNER_ID" "$_p_root/inbox/note002.txt"; chmod 600 "$_p_root/inbox/note002.txt"
pend_add "$P_R" "$(pend_id 2)" intent handoff.copy hs002 none persistent \
    note002.txt - - from=src002 "$(pend_domid 2)" "$_p_root" - \
    "$_p_root/inbox/note002.txt" "$OWNER_UID" "$OWNER_GID" -

# 003: handoff published, verified target -> committed, appended
_p_root="$P_R/pdata/domains/hs003"
pend_fix_root "$_p_root" "$(pend_domid 3)"
_p_tgt="$_p_root/inbox/note003.txt"
printf 'handoff committed content 003\n' > "$_p_tgt"
chown "$OWNER_ID" "$_p_tgt"; chmod 600 "$_p_tgt"
P_SIZE3=$(wc -c < "$_p_tgt" | tr -d ' ')
P_SHA3=$(sha256sum -- "$_p_tgt" | awk '{print $1}')
pend_add "$P_R" "$(pend_id 3)" published handoff.copy hs003 none persistent \
    note003.txt "$P_SIZE3" "$P_SHA3" from=src003 "$(pend_domid 3)" "$_p_root" - \
    "$_p_tgt" "$OWNER_UID" "$OWNER_GID" -

# 004: handoff published, row already in archive .1 -> committed, duplicate
_p_root="$P_R/pdata/domains/hs004"
pend_fix_root "$_p_root" "$(pend_domid 4)"
_p_tgt="$_p_root/inbox/note004.txt"
printf 'handoff duplicate archive 004\n' > "$_p_tgt"
chown "$OWNER_ID" "$_p_tgt"; chmod 600 "$_p_tgt"
P_SIZE4=$(wc -c < "$_p_tgt" | tr -d ' ')
P_SHA4=$(sha256sum -- "$_p_tgt" | awk '{print $1}')
pend_add "$P_R" "$(pend_id 4)" published handoff.copy hs004 none persistent \
    note004.txt "$P_SIZE4" "$P_SHA4" from=src004 "$(pend_domid 4)" "$_p_root" - \
    "$_p_tgt" "$OWNER_UID" "$OWNER_GID" -

# 005: handoff published, target digest does not match -> unverifiable
_p_root="$P_R/pdata/domains/hs005"
pend_fix_root "$_p_root" "$(pend_domid 5)"
_p_tgt="$_p_root/inbox/note005.txt"
printf 'handoff wrong sha 005\n' > "$_p_tgt"
chown "$OWNER_ID" "$_p_tgt"; chmod 600 "$_p_tgt"
P_SIZE5=$(wc -c < "$_p_tgt" | tr -d ' ')
pend_add "$P_R" "$(pend_id 5)" published handoff.copy hs005 none persistent \
    note005.txt "$P_SIZE5" "$P_ZERO_SHA" from=src005 "$(pend_domid 5)" "$_p_root" - \
    "$_p_tgt" "$OWNER_UID" "$OWNER_GID" -

# 006: destroy intent, original root identity still present -> uncommitted
_p_root="$P_R/pdata/domains/ds006"
_p_ws="$P_R/pws/ds006"
pend_fix_root "$_p_root" "$(pend_domid 6)"
mkdir -p -- "$_p_ws"; chown 0:0 "$_p_ws"; chmod 711 "$_p_ws"
pend_add "$P_R" "$(pend_id 6)" intent domain.destroy ds006 none persistent \
    - - - removed "$(pend_domid 6)" "$_p_root" "$_p_ws" - - - -

# 007: destroy intent, root and workspace absent -> committed, appended
_p_root="$P_R/pdata/domains/ds007"
_p_ws="$P_R/pws/ds007"
pend_add "$P_R" "$(pend_id 7)" intent domain.destroy ds007 none persistent \
    - - - removed "$(pend_domid 7)" "$_p_root" "$_p_ws" - - - -

# 008: destroy intent, matching row already in active log -> committed, duplicate
_p_root="$P_R/pdata/domains/deldup"
_p_ws="$P_R/pws/deldup"
pend_add "$P_R" "$(pend_id 8)" intent domain.destroy deldup none persistent \
    - - - removed "$(pend_domid 8)" "$_p_root" "$_p_ws" - - - -

# 009: destroy intent, root replaced with a different valid identity -> committed, appended
_p_root="$P_R/pdata/domains/ds009"
_p_ws="$P_R/pws/ds009"
pend_fix_root "$_p_root" "$(pend_domid 15)"
pend_add "$P_R" "$(pend_id 9)" intent domain.destroy ds009 none persistent \
    - - - removed "$(pend_domid 9)" "$_p_root" "$_p_ws" - - - -

# 00a: destroy intent, root absent but workspace remains -> unverifiable
_p_root="$P_R/pdata/domains/dsws"
_p_ws="$P_R/pws/dsws"
mkdir -p -- "$_p_ws"; chown 0:0 "$_p_ws"; chmod 711 "$_p_ws"
pend_add "$P_R" "$(pend_id 10)" intent domain.destroy dsws none persistent \
    - - - removed "$(pend_domid 10)" "$_p_root" "$_p_ws" - - - -

# 00b: vanish intent, current boot, root and workspace absent -> committed, appended
_p_root="$P_R/pdata/edomains/vn001"
_p_ws="$P_R/pws/vn001"
pend_add "$P_R" "$(pend_id 11)" intent domain.vanish vn001 none ephemeral \
    - - - unmounted-and-removed "$(pend_domid 11)" "$_p_root" "$_p_ws" - - - "$P_BOOT"

# 00c: vanish intent, original ephemeral root identity still present -> uncommitted
_p_root="$P_R/pdata/edomains/vn002"
_p_ws="$P_R/pws/vn002"
pend_fix_root "$_p_root" "$(pend_domid 12)"
mkdir -p -- "$_p_ws"; chown 0:0 "$_p_ws"; chmod 711 "$_p_ws"
pend_add "$P_R" "$(pend_id 12)" intent domain.vanish vn002 none ephemeral \
    - - - unmounted-and-removed "$(pend_domid 12)" "$_p_root" "$_p_ws" - - - "$P_BOOT"

# 00d: vanish intent from an earlier boot -> unverifiable
_p_root="$P_R/pdata/edomains/vn003"
_p_ws="$P_R/pws/vn003"
pend_add "$P_R" "$(pend_id 13)" intent domain.vanish vn003 none ephemeral \
    - - - unmounted-and-removed "$(pend_domid 13)" "$_p_root" "$_p_ws" - - - "$P_OTHER_BOOT"

# 00e: vanish intent, row already in archive .1 -> committed, duplicate
_p_root="$P_R/pdata/edomains/vdup"
_p_ws="$P_R/pws/vdup"
pend_add "$P_R" "$(pend_id 14)" intent domain.vanish vdup none ephemeral \
    - - - unmounted-and-removed "$(pend_domid 14)" "$_p_root" "$_p_ws" - - - "$P_BOOT"

printf '1797700000\tdomain.destroy\tdeldup\t-\tnone\tpersistent\t-\t-\t-\tok\tremoved\n' \
    > "$P_R/state/ledger/events.log"
printf '1797700001\thandoff.copy\ths004\t-\tnone\tpersistent\tnote004.txt\t%s\t%s\tok\tfrom=src004\n1797700002\tdomain.vanish\tvdup\t-\tnone\tephemeral\t-\t-\t-\tok\tunmounted-and-removed\n' \
    "$P_SIZE4" "$P_SHA4" > "$P_R/state/ledger/events.log.1"
chown 0:0 "$P_R/state/ledger/events.log" "$P_R/state/ledger/events.log.1"
chmod 600 "$P_R/state/ledger/events.log" "$P_R/state/ledger/events.log.1"

run_alt "$P_R/state" "$P_R/run" "$P_R/ws" "$P_R/lib" snapshot 50
if [ "$RC" = 0 ] && grep -qxF 'ledger_pending=14' "$OUT" \
   && grep -qxF 'ledger_events=1' "$OUT" && [ "$(snap_tmp_count "$P_R")" = 0 ]; then
    ok "snapshot validates and counts 14 pending journal entries"
else
    bad "snapshot validates and counts 14 pending journal entries" \
        "rc=$RC pending=$(grep '^ledger_pending=' "$OUT" | tr '\n' '|') events=$(grep '^ledger_events=' "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') tmp=$(snap_tmp_count "$P_R")"
fi

P_ARCH_EVENTS=$(sed -n '1,5p' "$P_R/state/ledger/events.log")
P_ARCH_SHA=$(sha256sum -- "$P_R/state/ledger/events.log.1" | awk '{print $1}')

run_alt "$P_R/state" "$P_R/run" "$P_R/ws" "$P_R/lib" ledger reconcile
P_REC1_RC=$RC
P_REC1_OUT=$(cat -- "$OUT")
P_REC1_ERR=$(head -c 200 "$ERR" | tr '\n' '|')
if [ "$P_REC1_RC" = 0 ] \
   && [ "$P_REC1_OUT" = "reconcile pending=14 committed=7 uncommitted=3 unverifiable=4 appended=4 duplicate=3" ] \
   && [ -z "$P_REC1_ERR" ]; then
    ok "first ledger reconcile reports exact counts for 14 pending entries"
else
    bad "first ledger reconcile reports exact counts for 14 pending entries" \
        "rc=$P_REC1_RC out=$(printf '%s' "$P_REC1_OUT" | tr '\n' '|') err=$P_REC1_ERR"
fi

_p_want_remain=$(printf '%s\n' "$(pend_id 2)" "$(pend_id 5)" "$(pend_id 10)" "$(pend_id 13)" \
    | LC_ALL=C sort | tr '\n' ' ')
_p_got_remain=$(find "$P_R/state/ledger/pending" -mindepth 1 -maxdepth 1 -printf '%f\n' \
    | LC_ALL=C sort | tr '\n' ' ')
if [ "$_p_got_remain" = "$_p_want_remain" ]; then
    ok "reconcile removes committed and uncommitted entries and leaves only the four unverifiable ids"
else
    bad "reconcile removes committed and uncommitted entries and leaves only the four unverifiable ids" \
        "got='$_p_got_remain' want='$_p_want_remain'"
fi

_p_expect_sig=$(printf '%s\n' \
    'domain.destroy|deldup|-|none|persistent|-|-|-|ok|removed' \
    "handoff.copy|hs003|-|none|persistent|note003.txt|$P_SIZE3|$P_SHA3|ok|from=src003" \
    'domain.destroy|ds007|-|none|persistent|-|-|-|ok|removed' \
    'domain.destroy|ds009|-|none|persistent|-|-|-|ok|removed' \
    'domain.vanish|vn001|-|none|ephemeral|-|-|-|ok|unmounted-and-removed' \
    | LC_ALL=C sort)
_p_got_sig=$(pend_row_sig "$P_R/state/ledger/events.log")
if [ "$(wc -l < "$P_R/state/ledger/events.log" | tr -d ' ')" = 5 ] \
   && [ "$_p_got_sig" = "$_p_expect_sig" ] \
   && [ "$(sha256sum -- "$P_R/state/ledger/events.log.1" | awk '{print $1}')" = "$P_ARCH_SHA" ] \
   && [ "$(wc -l < "$P_R/state/ledger/events.log.1" | tr -d ' ')" = 2 ] \
   && [ "$(find "$P_R/state/ledger" -maxdepth 1 -name '.pending.tmp.*' -print | wc -l | tr -d ' ')" = 0 ]; then
    ok "reconcile appends exactly the four missing rows, preserves archive .1 and removes pending entries"
else
    bad "reconcile appends exactly the four missing rows, preserves archive .1 and removes pending entries" \
        "lines=$(wc -l < "$P_R/state/ledger/events.log" | tr -d ' ') sig=$(printf '%s\n' "$_p_got_sig" | tr '\n' ';') arch_same=$([ "$(sha256sum -- "$P_R/state/ledger/events.log.1" | awk '{print $1}')" = "$P_ARCH_SHA" ] && echo yes || echo no)"
fi

run_alt "$P_R/state" "$P_R/run" "$P_R/ws" "$P_R/lib" ledger reconcile
P_REC2_RC=$RC
P_REC2_OUT=$(cat -- "$OUT")
_p_got_remain2=$(find "$P_R/state/ledger/pending" -mindepth 1 -maxdepth 1 -printf '%f\n' \
    | LC_ALL=C sort | tr '\n' ' ')
if [ "$P_REC2_RC" = 0 ] \
   && [ "$P_REC2_OUT" = "reconcile pending=4 committed=0 uncommitted=0 unverifiable=4 appended=0 duplicate=0" ] \
   && [ "$_p_got_remain2" = "$_p_want_remain" ] \
   && [ "$(wc -l < "$P_R/state/ledger/events.log" | tr -d ' ')" = 5 ] \
   && [ "$(pend_row_sig "$P_R/state/ledger/events.log")" = "$_p_expect_sig" ]; then
    ok "second reconcile is idempotent: four unverifiable entries remain and no rows are added"
else
    bad "second reconcile is idempotent: four unverifiable entries remain and no rows are added" \
        "rc=$P_REC2_RC out=$(printf '%s' "$P_REC2_OUT" | tr '\n' '|') remain='$_p_got_remain2' lines=$(wc -l < "$P_R/state/ledger/events.log" | tr -d ' ')"
fi

run_alt "$P_R/state" "$P_R/run" "$P_R/ws" "$P_R/lib" ledger clear --yes
if [ "$RC" = 0 ] && out_eq "ledger cleared" \
   && [ -d "$P_R/state/ledger/pending" ] && [ ! -L "$P_R/state/ledger/pending" ] \
   && [ "$(stat -c '%u:%g %a' "$P_R/state/ledger/pending")" = "0:0 700" ] \
   && [ "$(find "$P_R/state/ledger/pending" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')" = 0 ] \
   && [ -f "$P_R/state/ledger/events.log" ] && [ ! -L "$P_R/state/ledger/events.log" ] \
   && [ ! -s "$P_R/state/ledger/events.log" ] \
   && [ "$(stat -c '%u:%g %a' "$P_R/state/ledger/events.log")" = "0:0 600" ] \
   && [ ! -e "$P_R/state/ledger/events.log.1" ] && [ ! -L "$P_R/state/ledger/events.log.1" ] \
   && [ "$(find "$P_R/state/ledger" -maxdepth 1 -name '.pending.tmp.*' -print | wc -l | tr -d ' ')" = 0 ]; then
    ok "ledger clear removes archives and pending entries and recreates an empty root:root 0600 log"
else
    bad "ledger clear removes archives and pending entries and recreates an empty root:root 0600 log" \
        "rc=$RC out=$(head -c 120 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') pending=$(find "$P_R/state/ledger/pending" -mindepth 1 -maxdepth 1 -print 2>/dev/null | wc -l | tr -d ' ') log=$(stat -c '%u:%g %a %s' "$P_R/state/ledger/events.log" 2>/dev/null) .1=$([ -e "$P_R/state/ledger/events.log.1" ] || [ -L "$P_R/state/ledger/events.log.1" ] && echo present || echo absent)"
fi

pend_corrupt_base() { # dir root
    _pcb_dir=$1
    snap_fixture "$_pcb_dir"
    printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\towner=fixture\n' \
        > "$_pcb_dir/state/ledger/events.log"
    chown 0:0 "$_pcb_dir/state/ledger/events.log"
    chmod 600 "$_pcb_dir/state/ledger/events.log"
    pend_fix_root "$_pcb_dir/pkeep" "$(pend_domid 1)" || return 1
    pend_add "$_pcb_dir" "$(pend_id 1)" intent domain.destroy keep none persistent \
        - - - removed "$(pend_domid 1)" "$_pcb_dir/pkeep" "$_pcb_dir/ws/keep" - - - - || return 1
    return 0
}

expect_corrupt_reject() { # label dir
    _ecr_label=$1
    _ecr_dir=$2
    _ecr_before=$(tree_sig "$_ecr_dir/state/ledger")
    _ecr_ok=1
    _ecr_why=
    for _ecr_cmd in reconcile clear snapshot; do
        case "$_ecr_cmd" in
            reconcile) run_alt "$_ecr_dir/state" "$_ecr_dir/run" "$_ecr_dir/ws" "$_ecr_dir/lib" ledger reconcile ;;
            clear) run_alt "$_ecr_dir/state" "$_ecr_dir/run" "$_ecr_dir/ws" "$_ecr_dir/lib" ledger clear --yes ;;
            snapshot) run_alt "$_ecr_dir/state" "$_ecr_dir/run" "$_ecr_dir/ws" "$_ecr_dir/lib" snapshot 50 ;;
        esac
        _ecr_rc=$RC
        _ecr_out=$(wc -c < "$OUT" | tr -d ' ')
        _ecr_err=$(wc -c < "$ERR" | tr -d ' ')
        _ecr_tmp=$(find "$_ecr_dir/state" -maxdepth 1 \
            \( -name '.snapshot.tmp.*' -o -name '.pending.tmp.*' \) -print | wc -l | tr -d ' ')
        if [ "$_ecr_rc" != 1 ] || [ "$_ecr_out" != 0 ] || [ "$_ecr_err" = 0 ] \
           || [ "$_ecr_tmp" != 0 ]; then
            _ecr_ok=0
            _ecr_why="$_ecr_why $_ecr_cmd(rc=$_ecr_rc out_bytes=$_ecr_out err_bytes=$_ecr_err tmp=$_ecr_tmp)"
        fi
    done
    _ecr_after=$(tree_sig "$_ecr_dir/state/ledger")
    if [ "$_ecr_before" != "$_ecr_after" ]; then
        _ecr_ok=0
        _ecr_why="$_ecr_why ledger-tree-changed"
    fi
    if [ "$_ecr_ok" = 1 ]; then
        ok "$_ecr_label"
    else
        bad "$_ecr_label" "$_ecr_why"
    fi
}

_pc="$BASE/pend-corrupt-mode"
pend_corrupt_base "$_pc"
chmod 644 "$_pc/state/ledger/pending/$(pend_id 1)"
expect_corrupt_reject "pending mode 0644 fails reconcile, clear and snapshot closed without side effects" "$_pc"

_pc="$BASE/pend-corrupt-extra-line"
pend_corrupt_base "$_pc"
printf 'extra=1\n' >> "$_pc/state/ledger/pending/$(pend_id 1)"
expect_corrupt_reject "pending entry with an extra 20th line fails reconcile, clear and snapshot closed" "$_pc"

_pc="$BASE/pend-corrupt-symlink"
pend_corrupt_base "$_pc"
mv -- "$_pc/state/ledger/pending/$(pend_id 1)" "$_pc/pending-real"
chown 0:0 "$_pc/pending-real"; chmod 600 "$_pc/pending-real"
ln -s "$_pc/pending-real" "$_pc/state/ledger/pending/$(pend_id 1)"
expect_corrupt_reject "symlinked pending entry fails reconcile, clear and snapshot closed" "$_pc"

_pc="$BASE/pend-corrupt-name"
pend_corrupt_base "$_pc"
mv -- "$_pc/state/ledger/pending/$(pend_id 1)" "$_pc/state/ledger/pending/not-a-uuid"
expect_corrupt_reject "pending entry with a non-UUID filename fails reconcile, clear and snapshot closed" "$_pc"

_pc="$BASE/pend-corrupt-ledger-archive"
snap_fixture "$_pc"
printf '1797700000\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tok\towner=fixture\n' \
    > "$_pc/state/ledger/events.log"
printf '1797700001\tdomain.create\tkeep\t-\tnone\tpersistent\t-\t-\t-\tbogus\towner=fixture\n' \
    > "$_pc/state/ledger/events.log.1"
chown 0:0 "$_pc/state/ledger/events.log" "$_pc/state/ledger/events.log.1"
chmod 600 "$_pc/state/ledger/events.log" "$_pc/state/ledger/events.log.1"
expect_corrupt_reject "invalid row in archive .1 fails reconcile, clear and snapshot closed" "$_pc"

# ================================================================ domain identity
echo
echo "=== domain identity: immutable UUID files, optional ID checks and strict identity failures"

ID_DIR="$BASE/identity"
snap_fixture "$ID_DIR"
ll_install_exec "$ID_DIR" "printf 'landlock_scopes=abstract-unix-socket,signal\\nlandlock_abi=6\\n'"
ID_CALLS="$ID_DIR/handoff.calls"
: > "$ID_CALLS"
chown 0:0 "$ID_CALLS"
chmod 600 "$ID_CALLS"
{
    cat <<'ID_HANDOFF_EOF'
#!/bin/sh
id_dir='@ID_DIR@'
log="$id_dir/handoff.calls"
printf '%s\n' "$*" >> "$log" || exit 2
[ "$#" -eq 3 ] || exit 2
from=$1
to=$2
name=$3
[ -f "$from/outbox/$name" ] || exit 3
[ -d "$to/inbox" ] || exit 4
cp -- "$from/outbox/$name" "$to/inbox/$name" || exit 5
chown '@OWNER_ID@' "$to/inbox/$name" || exit 6
chmod 600 "$to/inbox/$name" || exit 7
size=$(wc -c < "$to/inbox/$name" | tr -d ' ') || exit 8
sha=$(sha256sum -- "$to/inbox/$name" | awk '{print $1}') || exit 9
printf 'ok name=%s size=%s sha256=%s\n' "$name" "$size" "$sha"
ID_HANDOFF_EOF
} | sed -e "s|@ID_DIR@|$ID_DIR|g" -e "s|@OWNER_ID@|$OWNER_ID|g" \
    > "$ID_DIR/lib/copper-veil-handoff"
chown 0:0 "$ID_DIR/lib/copper-veil-handoff"
chmod 0755 "$ID_DIR/lib/copper-veil-handoff"

run_id() {
    run_alt "$ID_DIR/state" "$ID_DIR/run" "$ID_DIR/ws" "$ID_DIR/lib" "$@"
}
id_pending_count() {
    find "$ID_DIR/state/ledger/pending" -mindepth 1 -maxdepth 1 -print 2>/dev/null \
        | wc -l | tr -d ' '
}
id_row_ok() {
    tail -n 1 -- "$ID_DIR/state/ledger/events.log" 2>/dev/null | awk -F'\t' -v want="$1" '
        {
            if (NF != 11) exit 1
            t = $2
            for (i = 3; i <= 11; i++) t = t "|" $i
            exit !(($1 ~ /^[0-9]+$/) && t == want)
        }'
}
check_id_file() { # label path id
    if [ -f "$2" ] && [ ! -L "$2" ] \
       && [ "$(stat -c '%u:%g %a' "$2" 2>/dev/null)" = "0:0 600" ] \
       && [ "$(wc -c < "$2" | tr -d ' ')" = 37 ] \
       && [ "$(tail -c 1 -- "$2" | od -An -tx1 | tr -d ' \n')" = 0a ] \
       && printf '%s' "$3" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' \
       && [ "$(cat -- "$2")" = "$3" ]; then
        ok "$1"
    else
        bad "$1" "path=$2 mode=$(stat -c '%u:%g %a' "$2" 2>/dev/null) bytes=$(wc -c < "$2" 2>/dev/null | tr -d ' ') id='$3'"
    fi
}
id_expect_usage() { # label args...
    _ieu_label=$1; shift
    run_id "$@"
    if [ "$RC" = 2 ] && [ ! -s "$OUT" ] && [ -s "$ERR" ]; then
        ok "$_ieu_label"
    else
        bad "$_ieu_label" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
}
id_expect_mismatch() { # label expected_stderr args...
    _iem_label=$1; _iem_err=$2; shift 2
    _iem_before=$(tree_sig "$ID_DIR")
    run_id "$@"
    _iem_after=$(tree_sig "$ID_DIR")
    if [ "$RC" = 1 ] && [ ! -s "$OUT" ] \
       && [ "$(tail -n 1 -- "$ERR")" = "$_iem_err" ] \
       && [ "$_iem_before" = "$_iem_after" ] \
       && [ "$(id_pending_count)" = 0 ] && [ ! -s "$ID_CALLS" ]; then
        ok "$_iem_label"
    else
        bad "$_iem_label" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') tree_same=$([ "$_iem_before" = "$_iem_after" ] && echo yes || echo no) pending=$(id_pending_count) calls=$(wc -c < "$ID_CALLS" | tr -d ' ')"
    fi
}

run_id create idsrc --user "$OWNER" --network none --persistence persistent
ID_SRC_ID=$(cat -- "$ID_DIR/state/domains/idsrc/.copper-id" 2>/dev/null)
if [ "$RC" = 0 ] && [ -n "$ID_SRC_ID" ] \
   && out_eq "name=idsrc root=$ID_DIR/state/domains/idsrc owner=$OWNER network=none persistence=persistent id=$ID_SRC_ID"; then
    ok "create idsrc prints summary including the new domain id"
else
    bad "create idsrc prints summary including the new domain id" "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
check_id_file "idsrc .copper-id is root:root 0600, 37 bytes, canonical lowercase UUID + LF" \
    "$ID_DIR/state/domains/idsrc/.copper-id" "$ID_SRC_ID"

run_id create iddst --user "$OWNER" --network none --persistence persistent
ID_DST_ID=$(cat -- "$ID_DIR/state/domains/iddst/.copper-id" 2>/dev/null)
if [ "$RC" = 0 ] && [ -n "$ID_DST_ID" ] \
   && out_eq "name=iddst root=$ID_DIR/state/domains/iddst owner=$OWNER network=none persistence=persistent id=$ID_DST_ID"; then
    ok "create iddst prints summary including the new domain id"
else
    bad "create iddst prints summary including the new domain id" "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi
check_id_file "iddst .copper-id is root:root 0600, 37 bytes, canonical lowercase UUID + LF" \
    "$ID_DIR/state/domains/iddst/.copper-id" "$ID_DST_ID"
if [ -n "$ID_SRC_ID" ] && [ -n "$ID_DST_ID" ] && [ "$ID_SRC_ID" != "$ID_DST_ID" ]; then
    ok "freshly created domains receive distinct UUID identities"
else
    bad "freshly created domains receive distinct UUID identities" "src='$ID_SRC_ID' dst='$ID_DST_ID'"
fi

ID_EPH_ID=
if [ "$TMPFS_OK" = 1 ]; then
    run_id create ideph --user "$OWNER" --network none --persistence ephemeral
    ID_EPH_ID=$(cat -- "$ID_DIR/run/domains/ideph/.copper-id" 2>/dev/null)
    if [ "$RC" = 0 ] && [ -n "$ID_EPH_ID" ] \
       && out_eq "name=ideph root=$ID_DIR/run/domains/ideph owner=$OWNER network=none persistence=ephemeral id=$ID_EPH_ID"; then
        ok "create ephemeral ideph prints summary including the new domain id"
    else
        bad "create ephemeral ideph prints summary including the new domain id" "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
    check_id_file "ideph .copper-id is root:root 0600, 37 bytes, canonical lowercase UUID + LF" \
        "$ID_DIR/run/domains/ideph/.copper-id" "$ID_EPH_ID"
fi

run_id list
_id_list_ok=1
grep -qxF "name=idsrc root=$ID_DIR/state/domains/idsrc owner=$OWNER network=none persistence=persistent id=$ID_SRC_ID" "$OUT" || _id_list_ok=0
grep -qxF "name=iddst root=$ID_DIR/state/domains/iddst owner=$OWNER network=none persistence=persistent id=$ID_DST_ID" "$OUT" || _id_list_ok=0
if [ "$TMPFS_OK" = 1 ]; then
    grep -qxF "name=ideph root=$ID_DIR/run/domains/ideph owner=$OWNER network=none persistence=ephemeral id=$ID_EPH_ID" "$OUT" || _id_list_ok=0
fi
if [ "$RC" = 0 ] && [ "$_id_list_ok" = 1 ]; then
    ok "list appends the immutable domain id to every row"
else
    bad "list appends the immutable domain id to every row" "rc=$RC out=$(head -c 400 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

run_id show idsrc
_id_show=$(printf 'name=idsrc\nroot=%s\nworkspace=%s\nowner=%s\nnetwork=none\npersistence=persistent\nlive_leases=0\nid=%s' \
    "$ID_DIR/state/domains/idsrc" "$ID_DIR/ws/idsrc" "$OWNER" "$ID_SRC_ID")
if [ "$RC" = 0 ] && [ "$(cat -- "$OUT")" = "$_id_show" ]; then
    ok "show appends id=<uuid> last after the policy and lease fields"
else
    bad "show appends id=<uuid> last after the policy and lease fields" "rc=$RC out=$(head -c 320 "$OUT" | tr '\n' '|')"
fi

run_id snapshot 50
cp -f -- "$OUT" "$CAP/id-snap.txt"; _id_snap_rc=$RC
run_id list; cp -f -- "$OUT" "$CAP/id-list.txt"; _id_list_rc=$RC
snap_section "$CAP/id-snap.txt" @domains > "$CAP/id-snap-domains.txt"
if [ "$_id_snap_rc" = 0 ] && [ "$_id_list_rc" = 0 ] \
   && grep -qxF 'ledger_pending=0' "$CAP/id-snap.txt" \
   && cmp -s "$CAP/id-snap-domains.txt" "$CAP/id-list.txt" \
   && grep -qF "id=$ID_SRC_ID" "$CAP/id-snap-domains.txt" \
   && grep -qF "id=$ID_DST_ID" "$CAP/id-snap-domains.txt"; then
    ok "snapshot validates identities, emits snapshot @domains rows with ids and ledger_pending=0"
else
    bad "snapshot validates identities, emits snapshot @domains rows with ids and ledger_pending=0" \
        "snap_rc=$_id_snap_rc list_rc=$_id_list_rc pending=$(grep '^ledger_pending=' "$CAP/id-snap.txt" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|')"
fi

# Optional identity flags: usage errors (rc 2) for missing, duplicate and invalid UUIDs.
id_expect_usage "set-network rejects --id without a value" set-network idsrc local --id
id_expect_usage "set-network rejects duplicate --id" set-network idsrc local --id "$ID_SRC_ID" --id "$ID_SRC_ID"
id_expect_usage "set-network rejects an invalid --id UUID" set-network idsrc local --id not-a-uuid
id_expect_usage "destroy rejects --id without a value" destroy idsrc --yes --id
id_expect_usage "destroy rejects duplicate --id" destroy idsrc --yes --id "$ID_SRC_ID" --id "$ID_SRC_ID"
id_expect_usage "destroy rejects an invalid --id UUID" destroy idsrc --yes --id not-a-uuid
id_expect_usage "vanish rejects --id without a value" vanish ideph --yes --id
id_expect_usage "vanish rejects duplicate --id" vanish ideph --yes --id "$ID_SRC_ID" --id "$ID_SRC_ID"
id_expect_usage "vanish rejects an invalid --id UUID" vanish ideph --yes --id not-a-uuid
id_expect_usage "lease grant rejects --id without a value" lease grant idsrc --purpose idtest --duration 60 --id
id_expect_usage "lease grant rejects duplicate --id" lease grant idsrc --purpose idtest --duration 60 --id "$ID_SRC_ID" --id "$ID_SRC_ID"
id_expect_usage "lease grant rejects an invalid --id UUID" lease grant idsrc --purpose idtest --duration 60 --id not-a-uuid
id_expect_usage "handoff rejects --from-id without a value" handoff --from idsrc --to iddst --name id.txt --yes --from-id
id_expect_usage "handoff rejects duplicate --from-id" handoff --from idsrc --to iddst --name id.txt --yes --from-id "$ID_SRC_ID" --from-id "$ID_SRC_ID"
id_expect_usage "handoff rejects an invalid --from-id UUID" handoff --from idsrc --to iddst --name id.txt --yes --from-id not-a-uuid
id_expect_usage "handoff rejects --to-id without a value" handoff --from idsrc --to iddst --name id.txt --yes --to-id
id_expect_usage "handoff rejects duplicate --to-id" handoff --from idsrc --to iddst --name id.txt --yes --to-id "$ID_DST_ID" --to-id "$ID_DST_ID"
id_expect_usage "handoff rejects an invalid --to-id UUID" handoff --from idsrc --to iddst --name id.txt --yes --to-id not-a-uuid

# Mismatched identity flags fail with rc 1 and no side effects, ledger rows or helper calls.
ID_WRONG=11111111-1111-4111-8111-111111111111
id_expect_mismatch "set-network rejects a mismatched --id without side effects" \
    "copper-veil: domain idsrc identity mismatch" \
    set-network idsrc local --id "$ID_WRONG"
id_expect_mismatch "destroy rejects a mismatched --id without side effects" \
    "copper-veil: domain idsrc identity mismatch" \
    destroy idsrc --yes --id "$ID_WRONG"
if [ "$TMPFS_OK" = 1 ]; then
    id_expect_mismatch "vanish rejects a mismatched --id without side effects" \
        "copper-veil: domain ideph identity mismatch" \
        vanish ideph --yes --id "$ID_WRONG"
else
    skipn "vanish rejects a mismatched --id without side effects" "tmpfs mount unavailable"
fi
id_expect_mismatch "lease grant rejects a mismatched --id without side effects" \
    "copper-veil: domain idsrc identity mismatch" \
    lease grant idsrc --purpose mismatch --duration 60 --id "$ID_WRONG"
id_expect_mismatch "handoff rejects a mismatched --from-id without side effects" \
    "copper-veil: source domain idsrc identity mismatch" \
    handoff --from idsrc --to iddst --name note.txt --yes \
    --from-id "$ID_WRONG" --to-id "$ID_DST_ID"
id_expect_mismatch "handoff rejects a mismatched --to-id without side effects" \
    "copper-veil: destination domain iddst identity mismatch" \
    handoff --from idsrc --to iddst --name note.txt --yes \
    --from-id "$ID_SRC_ID" --to-id "$ID_WRONG"

# Matching identity flags allow each mutation to proceed and record the expected row.
run_id set-network idsrc local --id "$ID_SRC_ID"
if [ "$RC" = 0 ] && out_eq "name=idsrc network=local result=ok" \
   && id_row_ok "policy.modify|idsrc|-|local|persistent|-|-|-|ok|none>local" \
   && [ "$(sed -n '3p' "$ID_DIR/state/domains/idsrc/policy")" = "network=local" ] \
   && [ "$(id_pending_count)" = 0 ]; then
    ok "matching --id allows set-network and records policy.modify"
else
    bad "matching --id allows set-network and records policy.modify" \
        "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi

run_id lease grant idsrc --purpose "identity grant" --duration 300 --id "$ID_SRC_ID"
ID_LEASE=$(sed -n 's/^id=\([^ ]*\) .*/\1/p' "$OUT")
ID_LEASE_EXP=$(sed -n 's/^expires_at=//p' "$ID_DIR/run/leases/$ID_LEASE" 2>/dev/null)
if [ "$RC" = 0 ] && [ -n "$ID_LEASE" ] && [ -n "$ID_LEASE_EXP" ] \
   && out_eq "id=$ID_LEASE domain=idsrc network=local persistence=persistent owner=$OWNER state=issued expires_at=$ID_LEASE_EXP reusable=no" \
   && id_row_ok "lease.grant|idsrc|$ID_LEASE|local|persistent|-|-|-|ok|duration=300 reusable=no expires=$ID_LEASE_EXP" \
   && [ "$(id_pending_count)" = 0 ]; then
    ok "matching --id allows lease grant and records lease.grant"
else
    bad "matching --id allows lease grant and records lease.grant" \
        "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi
if [ -n "$ID_LEASE" ]; then
    run_id lease revoke "$ID_LEASE"
else
    RC=1
fi
if [ "$RC" = 0 ] && out_eq "revoked id=$ID_LEASE domain=idsrc state=revoked" \
   && id_row_ok "lease.revoke|idsrc|$ID_LEASE|local|persistent|-|-|-|ok|was=issued" \
   && [ "$(cat -- "$ID_DIR/run/leases/$ID_LEASE.gate" 2>/dev/null)" = "revoked" ] \
   && [ "$(id_pending_count)" = 0 ]; then
    ok "lease revoke after matching --id grant settles the lease and records lease.revoke"
else
    bad "lease revoke after matching --id grant settles the lease and records lease.revoke" \
        "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|')"
fi

ID_NOTE="$ID_DIR/state/domains/idsrc/outbox/note.txt"
printf 'identity handoff payload\n' > "$ID_NOTE"
chown "$OWNER_ID" "$ID_NOTE"
chmod 600 "$ID_NOTE"
ID_NOTE_SIZE=$(wc -c < "$ID_NOTE" | tr -d ' ')
ID_NOTE_SHA=$(sha256sum -- "$ID_NOTE" | awk '{print $1}')
run_id handoff --from idsrc --to iddst --name note.txt --yes \
    --from-id "$ID_SRC_ID" --to-id "$ID_DST_ID"
ID_TARGET="$ID_DIR/state/domains/iddst/inbox/note.txt"
if [ "$RC" = 0 ] \
   && out_eq "ok name=note.txt from=idsrc to=iddst size=$ID_NOTE_SIZE sha256=$ID_NOTE_SHA" \
   && id_row_ok "handoff.copy|iddst|-|none|persistent|note.txt|$ID_NOTE_SIZE|$ID_NOTE_SHA|ok|from=idsrc" \
   && [ -f "$ID_TARGET" ] && [ ! -L "$ID_TARGET" ] \
   && [ "$(stat -c '%u:%g %a' "$ID_TARGET" 2>/dev/null)" = "$OWNER_ID 600" ] \
   && [ "$(wc -c < "$ID_TARGET" | tr -d ' ')" = "$ID_NOTE_SIZE" ] \
   && [ "$(sha256sum -- "$ID_TARGET" | awk '{print $1}')" = "$ID_NOTE_SHA" ] \
   && [ "$(wc -l < "$ID_CALLS" | tr -d ' ')" = 1 ] \
   && [ "$(id_pending_count)" = 0 ]; then
    ok "matching --from-id/--to-id handoff copies exact bytes, sets owner 0600, logs handoff.copy and calls the helper once"
else
    bad "matching --from-id/--to-id handoff copies exact bytes, sets owner 0600, logs handoff.copy and calls the helper once" \
        "rc=$RC out=$(head -c 240 "$OUT" | tr '\n' '|') err=$(head -c 240 "$ERR" | tr '\n' '|') target=$(stat -c '%F %u:%g %a' "$ID_TARGET" 2>/dev/null) calls=$(wc -l < "$ID_CALLS" | tr -d ' ') pending=$(id_pending_count)"
fi

run_id destroy idsrc --yes --id "$ID_SRC_ID"
if [ "$RC" = 0 ] && out_eq "destroyed name=idsrc persistence=persistent" \
   && id_row_ok "domain.destroy|idsrc|-|local|persistent|-|-|-|ok|removed" \
   && [ ! -e "$ID_DIR/state/domains/idsrc" ] && [ ! -L "$ID_DIR/state/domains/idsrc" ] \
   && [ ! -e "$ID_DIR/ws/idsrc" ] && [ ! -L "$ID_DIR/ws/idsrc" ] \
   && [ "$(id_pending_count)" = 0 ]; then
    ok "matching --id allows destroy, removes root/workspace and records domain.destroy"
else
    bad "matching --id allows destroy, removes root/workspace and records domain.destroy" \
        "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') pending=$(id_pending_count)"
fi

if [ "$TMPFS_OK" = 1 ]; then
    run_id vanish ideph --yes --id "$ID_EPH_ID"
    if [ "$RC" = 0 ] && out_eq "vanished name=ideph persistence=ephemeral" \
       && id_row_ok "domain.vanish|ideph|-|none|ephemeral|-|-|-|ok|unmounted-and-removed" \
       && [ ! -e "$ID_DIR/run/domains/ideph" ] && [ ! -L "$ID_DIR/run/domains/ideph" ] \
       && [ ! -e "$ID_DIR/ws/ideph" ] && [ ! -L "$ID_DIR/ws/ideph" ] \
       && [ "$(id_pending_count)" = 0 ]; then
        ok "matching --id allows vanish, removes root/workspace and records domain.vanish"
    else
        bad "matching --id allows vanish, removes root/workspace and records domain.vanish" \
            "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') pending=$(id_pending_count)"
    fi
else
    skipn "matching --id allows vanish, removes root/workspace and records domain.vanish" "tmpfs mount unavailable"
fi

# Malformed identity files and invalid policy owners make list and snapshot fail closed.
id_expect_reject() { # label dir expected_stderr
    _ier_label=$1; _ier_dir=$2; _ier_want=$3
    _ier_ok=1; _ier_why=
    run_alt "$_ier_dir/state" "$_ier_dir/run" "$_ier_dir/ws" "$_ier_dir/lib" list
    _ier_lrc=$RC; _ier_lbytes=$(wc -c < "$OUT" | tr -d ' ')
    if [ "$_ier_lrc" != 1 ] || [ "$_ier_lbytes" != 0 ] \
       || [ "$(cat -- "$ERR")" != "$_ier_want" ]; then
        _ier_ok=0
        _ier_why="list(rc=$_ier_lrc out=$_ier_lbytes err=$(head -c 160 "$ERR" | tr '\n' '|'))"
    fi
    run_alt "$_ier_dir/state" "$_ier_dir/run" "$_ier_dir/ws" "$_ier_dir/lib" snapshot 50
    _ier_src=$RC; _ier_sbytes=$(wc -c < "$OUT" | tr -d ' ')
    _ier_tmp=$(snap_tmp_count "$_ier_dir")
    if [ "$_ier_src" != 1 ] || [ "$_ier_sbytes" != 0 ] \
       || [ "$(cat -- "$ERR")" != "$_ier_want" ] || [ "$_ier_tmp" != 0 ]; then
        _ier_ok=0
        _ier_why="$_ier_why snapshot(rc=$_ier_src out=$_ier_sbytes tmp=$_ier_tmp err=$(head -c 160 "$ERR" | tr '\n' '|'))"
    fi
    if [ "$_ier_ok" = 1 ]; then
        ok "$_ier_label"
    else
        bad "$_ier_label" "$_ier_why"
    fi
}

_id_err="copper-veil: domain keep: domain identity file is missing or invalid"
_id_bad="$BASE/id-missing"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
rm -f -- "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject a missing .copper-id" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-mode"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
chmod 644 "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject a .copper-id with mode 0644" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-symlink"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
cp -p -- "$_id_bad/state/domains/keep/.copper-id" "$_id_bad/external-id"
chown 0:0 "$_id_bad/external-id"; chmod 600 "$_id_bad/external-id"
rm -f -- "$_id_bad/state/domains/keep/.copper-id"
ln -s "$_id_bad/external-id" "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject a .copper-id symlink to a valid external identity" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-uppercase"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
_id_orig=$(cat -- "$_id_bad/state/domains/keep/.copper-id")
_id_upper=$(printf '%s' "$_id_orig" | tr 'abcdef' 'ABCDEF')
printf '%s\n' "$_id_upper" > "$_id_bad/state/domains/keep/.copper-id"
chown 0:0 "$_id_bad/state/domains/keep/.copper-id"; chmod 600 "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject an uppercase .copper-id UUID" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-no-lf"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
_id_orig=$(cat -- "$_id_bad/state/domains/keep/.copper-id")
printf '%s' "$_id_orig" > "$_id_bad/state/domains/keep/.copper-id"
chown 0:0 "$_id_bad/state/domains/keep/.copper-id"; chmod 600 "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject a 36-byte .copper-id without a trailing LF" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-owner"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
chown "$OWNER_ID" "$_id_bad/state/domains/keep/.copper-id"
chmod 600 "$_id_bad/state/domains/keep/.copper-id"
id_expect_reject "list and snapshot reject a non-root-owned .copper-id" "$_id_bad" "$_id_err"

_id_bad="$BASE/id-bad-policy-owner"
snap_fixture "$_id_bad"; snap_fix_domain "$_id_bad" state keep persistent
printf 'version=1\nowner=bad;owner\nnetwork=none\npersistence=persistent\nscope=strict\n' \
    > "$_id_bad/state/domains/keep/policy"
chown 0:0 "$_id_bad/state/domains/keep/policy"
chmod 600 "$_id_bad/state/domains/keep/policy"
id_expect_reject "list and snapshot reject policy owner=bad;owner as schema v1 violation" \
    "$_id_bad" "copper-veil: domain keep: policy file does not match schema v1"

# ================================================================ revocation
echo
echo "=== lease revocation: confirmation, failure recording, retry and unit state machine"

RV_DIR="$BASE/revoke"
RV_S="$RV_DIR/state"; RV_R="$RV_DIR/run"; RV_W="$RV_DIR/ws"; RV_L="$RV_DIR/lib"
RV_LID=22222222-2222-4222-8222-222222222222
RV_CLI="$RV_DIR/copper-veil"
RV_BIN="$RV_DIR/fakebin"
RV_CTL="$RV_DIR/ctl"
RV_CALLS="$RV_DIR/calls"

rv_ctl() {
    printf 'query=%s\nstop=%s\nkill=%s\n' "$1" "$2" "$3" > "$RV_CTL" || return 1
    chown 0:0 "$RV_CTL" || return 1
    chmod 600 "$RV_CTL" || return 1
    return 0
}
rv_counts() {
    awk '
        $1 == "show" { s++ }
        $1 == "stop" { p++ }
        $1 == "kill" { k++ }
        END { printf "show=%d stop=%d kill=%d", s + 0, p + 0, k + 0 }
    ' "$RV_CALLS" 2>/dev/null
}
rv_prepare() { # lease_state query stop kill
    snap_fixture "$RV_DIR"
    snap_fix_lease "$RV_DIR" "$RV_LID" "$1"
    mkdir -p -- "$RV_BIN" || return 1
    {
        printf '#!/bin/sh\nrv=%s\n' "'$RV_DIR'"
        cat <<'RV_FAKE_EOF'
printf '%s\n' "$*" >> "$rv/calls" || exit 1
qmode=$(sed -n 's/^query=//p' "$rv/ctl")
smode=$(sed -n 's/^stop=//p' "$rv/ctl")
kmode=$(sed -n 's/^kill=//p' "$rv/ctl")
set_query() {
    while IFS= read -r _line; do
        case "$_line" in
            query=*) printf 'query=%s\n' "$1" ;;
            *) printf '%s\n' "$_line" ;;
        esac
    done < "$rv/ctl" > "$rv/ctl.tmp.$$" || exit 1
    mv -- "$rv/ctl.tmp.$$" "$rv/ctl" || exit 1
}
case "${1:-}" in
    show)
        case "$qmode" in
            active) printf 'LoadState=loaded\nActiveState=active\n' ;;
            inactive) printf 'LoadState=loaded\nActiveState=inactive\n' ;;
            missing) printf 'LoadState=not-found\nActiveState=inactive\n' ;;
            rc1-inactive)
                printf 'LoadState=loaded\nActiveState=inactive\n'
                exit 1 ;;
            badline) printf 'LoadState=loaded\n' ;;
            *) exit 1 ;;
        esac
        ;;
    stop)
        case "$smode" in
            fail) exit 1 ;;
            stay-active) exit 0 ;;
            to-stopped) set_query inactive ;;
            to-missing) set_query missing ;;
            *) exit 1 ;;
        esac
        ;;
    kill)
        case "$kmode" in
            fail) exit 1 ;;
            stay-active) exit 0 ;;
            to-stopped) set_query inactive ;;
            to-missing) set_query missing ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
RV_FAKE_EOF
    } > "$RV_BIN/systemctl"
    chown 0:0 "$RV_BIN" "$RV_BIN/systemctl" || return 1
    chmod 755 "$RV_BIN" "$RV_BIN/systemctl" || return 1
    awk -v bin="$RV_BIN" '
        NR == 11 && index($0, "PATH=") == 1 { $0 = "PATH=" bin ":" substr($0, 6) }
        { print }
    ' "$CLI" > "$RV_CLI" || return 1
    chown 0:0 "$RV_CLI" || return 1
    chmod 755 "$RV_CLI" || return 1
    rv_ctl "$2" "$3" "$4" || return 1
    : > "$RV_CALLS" || return 1
    chown 0:0 "$RV_CALLS" || return 1
    chmod 600 "$RV_CALLS" || return 1
    return 0
}
run_rv() {
    run_cap env COPPER_VEIL_STATE_DIR="$RV_S" COPPER_VEIL_RUN_DIR="$RV_R" \
        COPPER_VEIL_WORKSPACE="$RV_W" COPPER_VEIL_LIB="$RV_L" \
        "${CLI_RUN[@]}" "$RV_CLI" "$@"
}
rv_last_row_ok() {
    tail -n 1 -- "$RV_S/ledger/events.log" 2>/dev/null | awk -F'\t' -v want="$1" '
        {
            if (NF != 11) exit 1
            t = $2
            for (i = 3; i <= 11; i++) t = t "|" $i
            exit !(($1 ~ /^[0-9]+$/) && t == want)
        }'
}
rv_field() { # field
    sed -n "s/^$1=//p" "$RV_R/leases/$RV_LID" 2>/dev/null
}
rv_expect_fail() { # label query stop kill detail want_show want_stop want_kill
    _ref_label=$1; _ref_q=$2; _ref_s=$3; _ref_k=$4; _ref_detail=$5
    _ref_show=$6; _ref_stop=$7; _ref_kill=$8
    if ! rv_prepare active "$_ref_q" "$_ref_s" "$_ref_k"; then
        bad "$_ref_label" "rv_prepare failed"
        return
    fi
    run_rv lease revoke "$RV_LID"
    _ref_counts=$(rv_counts)
    _ref_want_counts="show=$_ref_show stop=$_ref_stop kill=$_ref_kill"
    _ref_claimed=$(rv_field claimed_at)
    _ref_state=$(rv_field state)
    _ref_unit=$(rv_field unit)
    _ref_gate=$(cat -- "$RV_R/leases/$RV_LID.gate" 2>/dev/null)
    _ref_claimed_ok=0
    case "$_ref_claimed" in
        ''|*[!0-9]*) ;;
        *) _ref_claimed_ok=1 ;;
    esac
    _ref_want_err="copper-veil: lease $RV_LID revocation is not confirmed: $_ref_detail"
    _ref_want_row="lease.revoke|keep|$RV_LID|none|persistent|-|-|-|failed|was=active $_ref_detail"
    if [ "$RC" = 1 ] && [ ! -s "$OUT" ] \
       && [ "$(cat -- "$ERR")" = "$_ref_want_err" ] \
       && [ "$_ref_counts" = "$_ref_want_counts" ] \
       && [ "$_ref_state" = "revoking" ] && [ "$_ref_claimed_ok" = 1 ] \
       && [ "$_ref_unit" = "copper-veil-$RV_LID" ] \
       && [ "$_ref_gate" = "revoked" ] \
       && rv_last_row_ok "$_ref_want_row"; then
        ok "$_ref_label"
    else
        bad "$_ref_label" "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 220 "$ERR" | tr '\n' '|') counts=$_ref_counts want=$_ref_want_counts state=$_ref_state unit=$_ref_unit claimed=$_ref_claimed gate=$_ref_gate row=$(tail -n 1 "$RV_S/ledger/events.log" 2>/dev/null | tr '\t' '|')"
    fi
}
rv_expect_retry() { # label query stop kill want_show want_stop want_kill
    _rer_label=$1; _rer_q=$2; _rer_s=$3; _rer_k=$4
    _rer_show=$5; _rer_stop=$6; _rer_kill=$7
    if ! rv_prepare revoking "$_rer_q" "$_rer_s" "$_rer_k"; then
        bad "$_rer_label" "rv_prepare failed"
        return
    fi
    run_rv lease revoke "$RV_LID"
    _rer_counts=$(rv_counts)
    _rer_want_counts="show=$_rer_show stop=$_rer_stop kill=$_rer_kill"
    _rer_state=$(rv_field state)
    _rer_claimed=$(rv_field claimed_at)
    _rer_unit=$(rv_field unit)
    _rer_gate=$(cat -- "$RV_R/leases/$RV_LID.gate" 2>/dev/null)
    _rer_want_row="lease.revoke|keep|$RV_LID|none|persistent|-|-|-|ok|was=revoking"
    if [ "$RC" = 0 ] \
       && out_eq "revoked id=$RV_LID domain=keep state=revoked" \
       && [ ! -s "$ERR" ] && [ "$_rer_counts" = "$_rer_want_counts" ] \
       && [ "$_rer_state" = "revoked" ] && [ "$_rer_claimed" = "-" ] \
       && [ "$_rer_unit" = "-" ] && [ "$_rer_gate" = "revoked" ] \
       && rv_last_row_ok "$_rer_want_row"; then
        ok "$_rer_label"
    else
        bad "$_rer_label" "rc=$RC out=$(head -c 200 "$OUT" | tr '\n' '|') err=$(head -c 220 "$ERR" | tr '\n' '|') counts=$_rer_counts want=$_rer_want_counts state=$_rer_state unit=$_rer_unit claimed=$_rer_claimed gate=$_rer_gate row=$(tail -n 1 "$RV_S/ledger/events.log" 2>/dev/null | tr '\t' '|')"
    fi
}

rv_expect_fail "revocation fails closed when the initial state query exits nonzero" \
    rc1-inactive stay-active stay-active query-failed 1 0 0
rv_expect_fail "revocation fails closed on malformed state query output" \
    badline stay-active stay-active query-failed 1 0 0
rv_expect_fail "revocation fails closed and records stop-failed when stop fails" \
    active fail stay-active stop-failed 1 1 0
rv_expect_fail "revocation fails closed and records kill-failed when kill fails after ten active polls" \
    active stay-active fail kill-failed 11 1 1
rv_expect_fail "revocation fails closed and records still-active when stop and kill leave the unit active" \
    active stay-active stay-active still-active 21 1 1

rv_expect_retry "revoking lease retries to revoked when the unit is already inactive" \
    inactive stay-active stay-active 2 0 0
rv_expect_retry "revoking lease retries to revoked when stop transitions the unit to inactive" \
    active to-stopped stay-active 3 1 0
rv_expect_retry "revoking lease retries to revoked when kill transitions the unit to inactive" \
    active stay-active to-stopped 13 1 1

# ================================================================ pty helper proxy
echo
echo "=== pty helper: fixed stdio properties and --pty/--pipe rejection"

if [ "$HELPERS_BUILT" = 1 ]; then
    PTY_BIN="$BASE/fake-run-bin"
    PTY_LOG="$BASE/fake-run.log"
    mkdir -p -- "$PTY_BIN"
    cat > "$PTY_BIN/systemd-run" <<'PTY_FAKE_EOF'
#!/bin/sh
{
    printf 'argc=%s\n' "$#"
    i=1
    for a in "$@"; do
        printf 'arg%s=%s\n' "$i" "$a"
        i=$((i + 1))
    done
    printf 'rc=0\n'
} >> "$FAKE_RUN_LOG"
exit 0
PTY_FAKE_EOF
    chown 0:0 "$PTY_BIN" "$PTY_BIN/systemd-run"
    chmod 755 "$PTY_BIN" "$PTY_BIN/systemd-run"
    pty_run() {
        rm -f -- "$PTY_LOG"
        run_cap env PATH="$PTY_BIN:/usr/bin:/bin" FAKE_RUN_LOG="$PTY_LOG" \
            "$L/copper-veil-pty" "$@"
    }

    pty_run -- --wait --unit=pty1 -- /bin/tool --pty
    if [ "$RC" = 0 ] && [ ! -s "$OUT" ] && [ ! -s "$ERR" ] \
       && [ -f "$PTY_LOG" ] && [ "$(wc -l < "$PTY_LOG" | tr -d ' ')" = 11 ] \
       && [ "$(sed -n '1p' "$PTY_LOG")" = "argc=9" ] \
       && [ "$(sed -n '2p' "$PTY_LOG")" = "arg1=--property=StandardInput=tty" ] \
       && [ "$(sed -n '3p' "$PTY_LOG")" = "arg2=--property=StandardOutput=tty" ] \
       && [ "$(sed -n '4p' "$PTY_LOG")" = "arg3=--property=StandardError=tty" ] \
       && printf '%s\n' "$(sed -n '5p' "$PTY_LOG")" | grep -qE '^arg4=--property=TTYPath=/dev/pts/[0-9]+$' \
       && [ "$(sed -n '6p' "$PTY_LOG")" = "arg5=--wait" ] \
       && [ "$(sed -n '7p' "$PTY_LOG")" = "arg6=--unit=pty1" ] \
       && [ "$(sed -n '8p' "$PTY_LOG")" = "arg7=--" ] \
       && [ "$(sed -n '9p' "$PTY_LOG")" = "arg8=/bin/tool" ] \
       && [ "$(sed -n '10p' "$PTY_LOG")" = "arg9=--pty" ] \
       && [ "$(sed -n '11p' "$PTY_LOG")" = "rc=0" ]; then
        ok "pty helper prepends four fixed stdio/TTYPath properties and preserves args after '--' including --pty"
    else
        bad "pty helper prepends four fixed stdio/TTYPath properties and preserves args after '--' including --pty" \
            "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|') log=$(head -c 500 "$PTY_LOG" 2>/dev/null | tr '\n' '|')"
    fi

    pty_run -- --system --wait --unit=pipe1 -- /bin/tool --pipe --pty
    if [ "$RC" = 0 ] && [ ! -s "$OUT" ] && [ ! -s "$ERR" ] \
       && [ -f "$PTY_LOG" ] && [ "$(wc -l < "$PTY_LOG" | tr -d ' ')" = 13 ] \
       && [ "$(sed -n '1p' "$PTY_LOG")" = "argc=11" ] \
       && [ "$(sed -n '2p' "$PTY_LOG")" = "arg1=--property=StandardInput=tty" ] \
       && [ "$(sed -n '3p' "$PTY_LOG")" = "arg2=--property=StandardOutput=tty" ] \
       && [ "$(sed -n '4p' "$PTY_LOG")" = "arg3=--property=StandardError=tty" ] \
       && printf '%s\n' "$(sed -n '5p' "$PTY_LOG")" | grep -qE '^arg4=--property=TTYPath=/dev/pts/[0-9]+$' \
       && [ "$(sed -n '6p' "$PTY_LOG")" = "arg5=--system" ] \
       && [ "$(sed -n '7p' "$PTY_LOG")" = "arg6=--wait" ] \
       && [ "$(sed -n '8p' "$PTY_LOG")" = "arg7=--unit=pipe1" ] \
       && [ "$(sed -n '9p' "$PTY_LOG")" = "arg8=--" ] \
       && [ "$(sed -n '10p' "$PTY_LOG")" = "arg9=/bin/tool" ] \
       && [ "$(sed -n '11p' "$PTY_LOG")" = "arg10=--pipe" ] \
       && [ "$(sed -n '12p' "$PTY_LOG")" = "arg11=--pty" ] \
       && [ "$(sed -n '13p' "$PTY_LOG")" = "rc=0" ]; then
        ok "pty helper preserves --system, --wait, unit flags and both --pipe/--pty after the command delimiter"
    else
        bad "pty helper preserves --system, --wait, unit flags and both --pipe/--pty after the command delimiter" \
            "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 160 "$ERR" | tr '\n' '|') log=$(head -c 600 "$PTY_LOG" 2>/dev/null | tr '\n' '|')"
    fi

    pty_run -- --wait --pty -- /bin/tool
    if [ "$RC" = 2 ] && [ ! -s "$OUT" ] \
       && [ "$(cat -- "$ERR")" = "copper-veil-pty: --pty/--pipe must not be passed to the proxy" ] \
       && [ ! -e "$PTY_LOG" ]; then
        ok "pty helper rejects --pty before the delimiter rc 2 with no systemd-run invocation"
    else
        bad "pty helper rejects --pty before the delimiter rc 2 with no systemd-run invocation" \
            "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') log_exists=$([ -e "$PTY_LOG" ] && echo yes || echo no)"
    fi

    pty_run -- --pipe
    if [ "$RC" = 2 ] && [ ! -s "$OUT" ] \
       && [ "$(cat -- "$ERR")" = "copper-veil-pty: --pty/--pipe must not be passed to the proxy" ] \
       && [ ! -e "$PTY_LOG" ]; then
        ok "pty helper rejects a bare --pipe rc 2 with no systemd-run invocation"
    else
        bad "pty helper rejects a bare --pipe rc 2 with no systemd-run invocation" \
            "rc=$RC out=$(head -c 160 "$OUT" | tr '\n' '|') err=$(head -c 200 "$ERR" | tr '\n' '|') log_exists=$([ -e "$PTY_LOG" ] && echo yes || echo no)"
    fi
else
    skipn "pty helper prepends four fixed stdio/TTYPath properties and preserves args after '--' including --pty" \
        "helpers did not compile"
    skipn "pty helper preserves --system, --wait, unit flags and both --pipe/--pty after the command delimiter" \
        "helpers did not compile"
    skipn "pty helper rejects --pty before the delimiter rc 2 with no systemd-run invocation" \
        "helpers did not compile"
    skipn "pty helper rejects a bare --pipe rc 2 with no systemd-run invocation" \
        "helpers did not compile"
fi

echo
echo "veil gate: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
