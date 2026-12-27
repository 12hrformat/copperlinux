#!/usr/bin/env bash
# fetch-gate.sh -- prove build.sh fetch() authenticates every archive and
# bounds every attempt. Rootless and network-free: wget/timeout/sleep are stubs
# and the real fetch/fetch_sha256 functions are extracted from iso/build.sh.
# Run: bash tests/fetch-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$REPO/iso/build.sh"
# build.sh's ROOT is its own directory (iso/), and fetch_sha256 reads the
# Hyprland runtime lock from there. The extracted functions run here too.
ROOT="$REPO/iso"
[ -f "$BUILD" ] || { echo "FAIL missing $BUILD" >&2; exit 1; }

pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail + 1)); }

TMP=$(mktemp -d) || { echo "FAIL could not create temp dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# ---- extract the shipped functions ---------------------------------------
FUNCS=$(sed -n '/^fetch_sha256() {/,/^unpack() {/p' "$BUILD" | sed '$d')
FETCH_FN=$(sed -n '/^fetch() {/,/^}/p' "$BUILD")
TIMEOUT_LINE=$(grep -m1 '^FETCH_TIMEOUT=' "$BUILD" || :)
[ -n "$FUNCS" ] && [ -n "$FETCH_FN" ] || {
    echo "FAIL could not extract fetch/fetch_sha256 from $BUILD" >&2; exit 1;
}

# Static: no third-party GitHub fallbacks remain in fetch, and the archive is
# only published after checking the pin.
case "$FETCH_FN" in
    *github.com*) bad "fetch has no GitHub fallback" "found github.com in fetch()" ;;
    *) ok "fetch has no GitHub fallback" ;;
esac
case "$FETCH_FN" in
    *ifduyue*|*kraj*|*mirror/busybox*)
        bad "fetch has no third-party fallback names" ;;
    *) ok "fetch has no third-party fallback names" ;;
esac
if printf '%s\n' "$FETCH_FN" | grep -qF -- '--kill-after=10' \
   && printf '%s\n' "$FETCH_FN" | grep -qF 'timeout --kill-after=10'; then
    ok "fetch bounds each wget attempt with timeout --kill-after"
else
    bad "fetch bounds each wget attempt with timeout --kill-after"
fi
if printf '%s\n' "$FETCH_FN" | grep -qF 'https://mirrors.kernel.org/gnu/' \
   && printf '%s\n' "$FETCH_FN" | grep -qF 'https://ftp.gnu.org/gnu/' \
   && printf '%s\n' "$FETCH_FN" | grep -qF 'https://ftpmirror.gnu.org/'; then
    ok "GNU archives fall back only to ftp.gnu.org and ftpmirror.gnu.org"
else
    bad "GNU archives fall back only to ftp.gnu.org and ftpmirror.gnu.org"
fi
if grep -qE '(^|[^A-Za-z_])(fetch|build_gnu[[:space:]][A-Za-z0-9_-]+)[[:space:]]+"http://' "$BUILD"; then
    bad "every fetch URL in build.sh is HTTPS" "found a literal http:// fetch/build_gnu URL"
elif grep -qE '(^|[^A-Za-z_])fetch[[:space:]]+"https://' "$BUILD"; then
    ok "every fetch URL in build.sh is HTTPS"
else
    bad "every fetch URL in build.sh is HTTPS" "no literal HTTPS fetch URLs found"
fi

# Evaluate the real pin table and fetch() before substituting any test pin.
unset FETCH_TIMEOUT
eval "$FUNCS"

expected_pins='
musl-1.2.5.tar.gz a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4
busybox-1.36.1.tar.bz2 b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314
sudo-1.9.15p5.tar.gz 558d10b9a1991fb3b9fa7fa7b07ec4405b7aefb5b3cb0b0871dbc81e3a88e558
coreutils-9.5.tar.xz cd328edeac92f6a665de9f323c93b712af1858bc2e0d88f3f7100469470a1b8a
grep-3.11.tar.xz 1db2aedde89d0dea42b16d9528f894c8d15dae4e190b59aecc78f5a951276eab
sed-4.9.tar.xz 6e226b732e1cd739464ad6862bd1a1aba42d7982922da7a53519631d24975181
findutils-4.9.0.tar.xz a2bfb8c09d436770edc59f50fa483e785b161a3b7b9d547573cb08065fd462fe
diffutils-3.10.tar.xz 90e5e93cc724e4ebe12ede80df1634063c7a855692685919bfe60b556c9bd09e
tar-1.35.tar.xz 4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16
gzip-1.13.tar.xz 7454eb6935db17c6655576c2e1b0fabefd38b4d0936e0f87f48cd062ce91a057
xz-5.4.6.tar.xz b92d4e3a438affcf13362a1305cd9d94ed47ddda22e456a42791e630a5644f5c
firefox-153.9.0esr.tar.xz 59d3245692ab4522bac50a8fe06d55e5783f95fe0bae9416bc93b113d3d8bc99
'
pins_ok=1
pins_total=0
while IFS=' ' read -r name want; do
    [ -n "$name" ] || continue
    name=${name%$'\r'}; want=${want%$'\r'}
    pins_total=$((pins_total + 1))
    got=$(fetch_sha256 "$name") || got=
    if [ "$got" != "$want" ]; then
        bad "pin for $name matches the reviewed SHA-256" "got '$got'"
        pins_ok=0
    fi
done <<EOF
$expected_pins
EOF
[ "$pins_ok" -eq 1 ] && ok "all $pins_total core pinned archive SHA-256 values match the reviewed hashes"
if ! fetch_sha256 not-an-archive.tar.gz >/dev/null 2>&1; then
    ok "an unknown archive name has no pin"
else
    bad "an unknown archive name has no pin"
fi

# The kernel version is resolved from kernel.org (see kernel-release-gate.sh),
# never hardcoded in build.sh or its pin table.
if ! grep -qE 'KREL=\$\{KREL:-[0-9]+\.' "$BUILD" \
   && ! grep -qE 'linux-[0-9]+\.[0-9]+(\.[0-9]+)?\.tar\.xz\)' "$BUILD" \
   && grep -qF 'linux-*' "$BUILD" \
   && grep -qF 'iso/kernel.lock' "$BUILD"; then
    ok "build.sh has no hardcoded kernel version or static kernel pin"
else
    bad "build.sh has no hardcoded kernel version or static kernel pin"
fi

KREL=6.99.1
KERNEL_SHA256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
if [ "$(fetch_sha256 linux-6.99.1.tar.xz)" = "$KERNEL_SHA256" ] \
   && ! fetch_sha256 linux-6.99.2.tar.xz >/dev/null 2>&1; then
    ok "fetch_sha256 authorizes only the resolved kernel tarball"
else
    bad "fetch_sha256 authorizes only the resolved kernel tarball"
fi
if ( KERNEL_SHA256=not-a-sha256; fetch_sha256 linux-6.99.1.tar.xz ) >/dev/null 2>&1; then
    bad "an unresolved kernel digest cannot authorize a tarball"
else
    ok "an unresolved kernel digest cannot authorize a tarball"
fi

# The runtime and desktop app locks are the pin tables for the archives that
# Ingot and build_iso stage. Verify every row of both names one HTTPS archive
# matching its URL basename and that fetch_sha256 returns exactly the reviewed
# digest.
declare -A lock_seen=()
lock_files="hyprland-runtime.lock desktop-apps.lock"
for lock_name in $lock_files; do
    lock="$ROOT/$lock_name"
    if [ ! -r "$lock" ]; then
        bad "$lock_name exists and is readable" "missing $lock"
        continue
    fi
    lock_ok=1
    lock_n=0
    while read -r l_archive l_digest l_url l_extra; do
        case "$l_archive" in ''|'#'*) continue ;; esac
        lock_n=$((lock_n + 1))
        if [ -n "${l_extra:-}" ] || [[ ! "$l_archive" =~ ^[A-Za-z0-9._+-]+$ ]] \
           || [[ ! "$l_digest" =~ ^[0-9a-f]{64}$ ]] \
           || [[ ! "$l_url" =~ ^https:// ]]; then
            bad "$lock_name row $lock_n is a well-formed HTTPS archive pin" \
                "row: '$l_archive $l_digest $l_url $l_extra'"
            lock_ok=0
            continue
        fi
        if [ "${l_url##*/}" != "$l_archive" ]; then
            bad "$lock_name archive $l_archive matches its URL basename" "url: $l_url"
            lock_ok=0
        fi
        if [ -n "${lock_seen[$l_archive]:-}" ]; then
            bad "$lock_name names $l_archive once across both lock files" \
                "duplicate row (already in ${lock_seen[$l_archive]})"
            lock_ok=0
        fi
        lock_seen[$l_archive]=$lock_name
        got=$(fetch_sha256 "$l_archive") || got=
        if [ "$got" != "$l_digest" ]; then
            bad "$lock_name pin for $l_archive matches the reviewed SHA-256" "got '$got'"
            lock_ok=0
        fi
    done < "$lock"
    if [ "$lock_ok" -eq 1 ] && [ "$lock_n" -gt 0 ]; then
        ok "all $lock_n $lock_name pins are HTTPS archives with matching SHA-256 values"
    else
        bad "$lock_name has verified archive pins" "rows=$lock_n ok=$lock_ok"
    fi
done
for absent_name in hyprland-runtime.lock desktop-apps.lock; do
    probe=hyprland-0.57.2-1ppa3.tar.gz
    [ "$absent_name" = desktop-apps.lock ] && probe=cmatrix-2.0-6.tar.gz
    if ( ROOT="$TMP/no-such-root"; fetch_sha256 "$probe" ) >/dev/null 2>&1; then
        bad "an absent $absent_name cannot authorize a payload" "lookup succeeded"
    else
        ok "an absent $absent_name cannot authorize a payload"
    fi
done

# Every literal URL passed to fetch/build_gnu must resolve to a shipped pin.
missing_pin=0
while IFS= read -r url; do
    [ -n "$url" ] || continue
    base=${url##*/}
    case "$base" in *'$'*) continue ;; esac
    if ! fetch_sha256 "$base" >/dev/null 2>&1; then
        bad "fetched archive $base has a pinned SHA-256" "no pin for $url"
        missing_pin=1
    fi
done < <(
    grep -oE 'fetch "https://[^"]+"' "$BUILD" | sed 's/^fetch "//; s/"$//'
    sed -n 's/^[[:space:]]*build_gnu[[:space:]][A-Za-z0-9_-]*[[:space:]]*"\(https:\/\/[^"]*\)".*/\1/p' "$BUILD"
)
[ "$missing_pin" -eq 0 ] && ok "every archive URL in build.sh has a pinned SHA-256"

# ---- runtime harness -----------------------------------------------------
STUB="$TMP/bin"
FIXDIR="$TMP/fixtures"
DL="$TMP/dl"
mkdir -p "$STUB" "$FIXDIR" "$DL" || { echo "FAIL could not create fixtures" >&2; exit 1; }
for name in linux-6.99.1.tar.xz musl-1.2.5.tar.gz busybox-1.36.1.tar.bz2 sudo-1.9.15p5.tar.gz; do
    printf 'pinned fixture archive bytes\n' > "$FIXDIR/$name"
done
FIX_HASH=$(sha256sum "$FIXDIR/musl-1.2.5.tar.gz" | cut -d' ' -f1)
[ -n "$FIX_HASH" ] || { echo "FAIL no fixture hash" >&2; exit 1; }

WGET_URLS="$TMP/wget.urls"
WGET_OUTS="$TMP/wget.outs"
TIMEOUT_LOG="$TMP/timeout.log"
TIMEOUT_PARAMS="$TMP/timeout.params"
SLEEP_LOG="$TMP/sleep.log"
export WGET_URLS WGET_OUTS TIMEOUT_LOG TIMEOUT_PARAMS SLEEP_LOG FIXDIR FIX_HASH
WGET_RULES=
WGET_DEFAULT=fail
TIMEOUT_FORCE_RC=
export WGET_RULES WGET_DEFAULT TIMEOUT_FORCE_RC

cat > "$STUB/wget" <<'EOF'
#!/bin/sh
out= url=
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out=$2; shift 2 ;;
        -t|-T) shift 2 ;;
        --connect-timeout=*) shift ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
printf '%s\n' "$url" >> "$WGET_URLS"
[ -z "$out" ] || printf '%s\n' "$out" >> "$WGET_OUTS"
action=${WGET_DEFAULT:-fail}
if [ -n "${WGET_RULES:-}" ] && [ -f "$WGET_RULES" ]; then
    while IFS='|' read -r pat act; do
        [ -n "$pat" ] || continue
        case "$url" in
            *"$pat"*) action=$act; break ;;
        esac
    done < "$WGET_RULES"
fi
base=${url##*/}
case "$action" in
    ok)      cp "$FIXDIR/$base" "$out" || exit 3; exit 0 ;;
    mismatch) printf 'substituted archive bytes\n' > "$out"; exit 0 ;;
    empty)   : > "$out"; exit 0 ;;
    partial) printf 'partial bytes\n' > "$out"; exit 0 ;;
    fail)    exit 1 ;;
    *)       exit 4 ;;
esac
EOF
cat > "$STUB/timeout" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$TIMEOUT_LOG"
killopt=${1:-}
limit=${2:-}
printf '%s\n' "kill=$killopt limit=$limit cmd=${3:-}" >> "$TIMEOUT_PARAMS"
shift 2 2>/dev/null || exit 1
"$@"
rc=$?
if [ -n "${TIMEOUT_FORCE_RC:-}" ]; then exit "$TIMEOUT_FORCE_RC"; fi
exit "$rc"
EOF
cat > "$STUB/sleep" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SLEEP_LOG"
exit 0
EOF
chmod +x "$STUB/wget" "$STUB/timeout" "$STUB/sleep" || exit 1
ORIG_PATH=$PATH
PATH="$STUB:$PATH"
export PATH

reset_logs() {
    : > "$WGET_URLS"; : > "$WGET_OUTS"
    : > "$TIMEOUT_LOG"; : > "$TIMEOUT_PARAMS"; : > "$SLEEP_LOG"
    unset WGET_RULES WGET_DEFAULT TIMEOUT_FORCE_RC
    WGET_DEFAULT=fail
    export WGET_RULES WGET_DEFAULT TIMEOUT_FORCE_RC
}
new_dl() {
    DL="$TMP/$1"
    rm -rf "$DL"; mkdir -p "$DL"
}
count_lines() { wc -l < "$1" | tr -d ' '; }
no_partials() {
    [ -z "$(find "$DL" -name '*.part.*' -print 2>/dev/null)" ]
}

# Substitute a test pin for the fixture bytes; the real pin table was verified above.
fetch_sha256() {
    case "$1" in
        linux-6.99.1.tar.xz|musl-1.2.5.tar.gz|busybox-1.36.1.tar.bz2|sudo-1.9.15p5.tar.gz)
            printf '%s\n' "$FIX_HASH" ;;
        *) return 1 ;;
    esac
}

# ---- dynamic kernel pin is enforced just like a static pin ----------------
new_dl dl-kernel; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
rc=0
( fetch "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.99.1.tar.xz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/linux-6.99.1.tar.xz" ] \
   && cmp -s "$DL/linux-6.99.1.tar.xz" "$FIXDIR/linux-6.99.1.tar.xz"; then
    ok "the resolved kernel tarball downloads and verifies against its signed digest"
else
    bad "the resolved kernel tarball downloads and verifies against its signed digest" \
        "rc=$rc $(cat "$TMP/err")"
fi

new_dl dl-kernel-bad; reset_logs; WGET_DEFAULT=mismatch; export WGET_DEFAULT
rc=0
( fetch "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.99.1.tar.xz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$DL/linux-6.99.1.tar.xz" ] && no_partials \
   && [ "$(grep -c 'do not match the pinned SHA-256' "$TMP/err")" -eq 3 ]; then
    ok "a substituted kernel tarball is rejected just like any other archive"
else
    bad "a substituted kernel tarball is rejected just like any other archive" \
        "rc=$rc $(cat "$TMP/err")"
fi

# ---- HTTPS-only and pinned-only policy -----------------------------------
new_dl dl-http; reset_logs
rc=0
( fetch "http://example.invalid/musl-1.2.5.tar.gz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'refusing a non-HTTPS URL' "$TMP/err" \
   && [ "$(count_lines "$WGET_URLS")" -eq 0 ] && [ "$(count_lines "$TIMEOUT_LOG")" -eq 0 ] \
   && [ ! -e "$DL/musl-1.2.5.tar.gz" ]; then
    ok "a non-HTTPS URL is refused before any download"
else
    bad "a non-HTTPS URL is refused before any download" "rc=$rc $(cat "$TMP/err")"
fi

new_dl dl-unpinned; reset_logs
rc=0
( fetch "https://example.invalid/unknown-1.0.tar.gz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q "no pinned SHA-256 for 'unknown-1.0.tar.gz'" "$TMP/err" \
   && [ "$(count_lines "$WGET_URLS")" -eq 0 ] && [ "$(count_lines "$TIMEOUT_LOG")" -eq 0 ]; then
    ok "an archive with no pin is refused before any download"
else
    bad "an archive with no pin is refused before any download" "rc=$rc $(cat "$TMP/err")"
fi

# ---- primary success, atomic naming, timeout arguments -------------------
# A non-musl archive exercises the generic policy: 900s timeout, three attempts.
new_dl dl-primary; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
unset FETCH_TIMEOUT; eval "$TIMEOUT_LINE"
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/busybox-1.36.1.tar.bz2" ] \
   && cmp -s "$DL/busybox-1.36.1.tar.bz2" "$FIXDIR/busybox-1.36.1.tar.bz2" \
   && [ "$(count_lines "$WGET_URLS")" -eq 1 ] \
   && [ "$(cat "$WGET_URLS")" = "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ] \
   && no_partials; then
    ok "a pinned primary archive downloads to a side name and publishes atomically"
else
    bad "a pinned primary archive downloads to a side name and publishes atomically" \
        "rc=$rc out=$(cat "$TMP/out") err=$(cat "$TMP/err")"
fi
part=$(sed -n '1p' "$WGET_OUTS")
case "$part" in
    "$DL/busybox-1.36.1.tar.bz2.part."*) ok "wget writes to a .part.$$ side file, never the cache name" ;;
    *) bad "wget writes to a .part.$$ side file, never the cache name" "got '$part'" ;;
esac
if grep -qFx -- 'kill=--kill-after=10 limit=900 cmd=wget' "$TIMEOUT_PARAMS"; then
    ok "default FETCH_TIMEOUT is 900s with --kill-after=10"
else
    bad "default FETCH_TIMEOUT is 900s with --kill-after=10" "$(cat "$TIMEOUT_PARAMS")"
fi
if [ "$(count_lines "$TIMEOUT_LOG")" -eq 1 ] && grep -q -- 'wget -t 1 -T 60 --connect-timeout=20' "$TIMEOUT_LOG" \
   && [ "$(count_lines "$SLEEP_LOG")" -eq 0 ]; then
    ok "successful attempts do not retry or sleep"
else
    bad "successful attempts do not retry or sleep" "$(cat "$TIMEOUT_LOG")"
fi

# The pinned musl archive deliberately has a shorter 20s timeout and one
# attempt per mirror, so an unreachable source cannot stall all fallbacks.
new_dl dl-musl-primary; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
unset FETCH_TIMEOUT; eval "$TIMEOUT_LINE"
rc=0
( fetch "https://musl.libc.org/releases/musl-1.2.5.tar.gz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/musl-1.2.5.tar.gz" ] \
   && cmp -s "$DL/musl-1.2.5.tar.gz" "$FIXDIR/musl-1.2.5.tar.gz" \
   && [ "$(count_lines "$WGET_URLS")" -eq 1 ] \
   && grep -qFx -- 'kill=--kill-after=10 limit=20 cmd=wget' "$TIMEOUT_PARAMS"; then
    ok "musl uses the 20s bounded attempt timeout"
else
    bad "musl uses the 20s bounded attempt timeout" \
        "rc=$rc out=$(cat "$TMP/out") err=$(cat "$TMP/err") params=$(cat "$TIMEOUT_PARAMS")"
fi

new_dl dl-musl-fail; reset_logs; WGET_DEFAULT=fail; export WGET_DEFAULT
rc=0
( fetch "https://musl.libc.org/releases/musl-1.2.5.tar.gz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ "$(count_lines "$WGET_URLS")" -eq 3 ] \
   && [ "$(sed -n '1p' "$WGET_URLS")" = "https://musl.libc.org/releases/musl-1.2.5.tar.gz" ] \
   && [ "$(sed -n '2p' "$WGET_URLS")" = "https://sources.voidlinux.org/musl-1.2.5/musl-1.2.5.tar.gz" ] \
   && [ "$(sed -n '3p' "$WGET_URLS")" = "https://deb.debian.org/debian/pool/main/m/musl/musl_1.2.5.orig.tar.gz" ] \
   && [ "$(count_lines "$TIMEOUT_PARAMS")" -eq 3 ] \
   && [ "$(grep -c '^kill=--kill-after=10 limit=20 cmd=wget$' "$TIMEOUT_PARAMS")" -eq 3 ] \
   && [ "$(count_lines "$SLEEP_LOG")" -eq 0 ]; then
    ok "musl tries each independent HTTPS source once with a 20s timeout and no retry sleeps"
else
    bad "musl tries each independent HTTPS source once with a 20s timeout and no retry sleeps" \
        "rc=$rc urls=$(cat "$WGET_URLS" | tr '\n' ' ') params=$(cat "$TIMEOUT_PARAMS" | tr '\n' '|') sleeps=$(count_lines "$SLEEP_LOG")"
fi

# Custom FETCH_TIMEOUT is honored by generic archives; musl keeps its 20s cap.
new_dl dl-timeout-arg; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
FETCH_TIMEOUT=7; eval "$TIMEOUT_LINE"; export FETCH_TIMEOUT
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && grep -qFx -- 'kill=--kill-after=10 limit=7 cmd=wget' "$TIMEOUT_PARAMS"; then
    ok "a custom FETCH_TIMEOUT is passed to timeout"
else
    bad "a custom FETCH_TIMEOUT is passed to timeout" "rc=$rc $(cat "$TIMEOUT_PARAMS")"
fi
unset FETCH_TIMEOUT; eval "$TIMEOUT_LINE"; export FETCH_TIMEOUT

# ---- cache hit, cache corruption -----------------------------------------
new_dl dl-cache; reset_logs; WGET_DEFAULT=fail; export WGET_DEFAULT
cp "$FIXDIR/busybox-1.36.1.tar.bz2" "$DL/busybox-1.36.1.tar.bz2"
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/busybox-1.36.1.tar.bz2" ] \
   && [ "$(count_lines "$WGET_URLS")" -eq 0 ] && [ "$(count_lines "$TIMEOUT_LOG")" -eq 0 ]; then
    ok "a cache hit with the pinned digest returns without downloading"
else
    bad "a cache hit with the pinned digest returns without downloading" "rc=$rc $(cat "$TMP/err")"
fi

new_dl dl-cache-bad; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
printf 'corrupted cache bytes\n' > "$DL/busybox-1.36.1.tar.bz2"
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'cached busybox-1.36.1.tar.bz2 does not match the pinned SHA-256; discarding it' "$TMP/err" \
   && [ "$(count_lines "$WGET_URLS")" -eq 1 ] \
   && cmp -s "$DL/busybox-1.36.1.tar.bz2" "$FIXDIR/busybox-1.36.1.tar.bz2" && no_partials; then
    ok "a cache file with the wrong digest is discarded and refetched"
else
    bad "a cache file with the wrong digest is discarded and refetched" "rc=$rc $(cat "$TMP/err")"
fi

# ---- mismatch: retries, no visible partial, diagnostic -------------------
new_dl dl-mismatch; reset_logs; WGET_DEFAULT=mismatch; export WGET_DEFAULT
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$TMP/out" ] && [ ! -e "$DL/busybox-1.36.1.tar.bz2" ] && no_partials \
   && [ "$(count_lines "$WGET_URLS")" -eq 3 ] && [ "$(count_lines "$SLEEP_LOG")" -eq 2 ] \
   && [ "$(grep -c 'do not match the pinned SHA-256' "$TMP/err")" -eq 3 ] \
   && grep -q 'fetch failed: busybox-1.36.1.tar.bz2' "$TMP/err"; then
    ok "mismatched bytes retry three times, leave no partial, and fail"
else
    bad "mismatched bytes retry three times, leave no partial, and fail" \
        "rc=$rc attempts=$(count_lines "$WGET_URLS") err=$(cat "$TMP/err")"
fi
if grep -q "^$DL/busybox-1.36.1.tar.bz2$" "$WGET_OUTS"; then
    bad "a rejected download never writes the cache path directly"
else
    ok "a rejected download never writes the cache path directly"
fi

# ---- timeout rc 124 -------------------------------------------------------
new_dl dl-timeout; reset_logs
WGET_DEFAULT=partial; TIMEOUT_FORCE_RC=124; export WGET_DEFAULT TIMEOUT_FORCE_RC
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$TMP/out" ] && [ ! -e "$DL/busybox-1.36.1.tar.bz2" ] && no_partials \
   && [ "$(count_lines "$TIMEOUT_LOG")" -eq 3 ] \
   && [ "$(grep -c 'timed out after 900s: https://downloads.example.invalid/busybox-1.36.1.tar.bz2' "$TMP/err")" -eq 3 ]; then
    ok "a timed-out attempt removes its partial and fails after retries"
else
    bad "a timed-out attempt removes its partial and fails after retries" \
        "rc=$rc timeouts=$(count_lines "$TIMEOUT_LOG") err=$(cat "$TMP/err")"
fi

# ---- empty response and wget failure diagnostics -------------------------
new_dl dl-empty; reset_logs; WGET_DEFAULT=empty; export WGET_DEFAULT
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ "$(count_lines "$WGET_URLS")" -eq 3 ] \
   && [ "$(grep -c 'returned an empty response (wget exit 0)' "$TMP/err")" -eq 3 ] \
   && ! grep -q 'do not match the pinned SHA-256' "$TMP/err" \
   && [ ! -e "$DL/busybox-1.36.1.tar.bz2" ] && no_partials; then
    ok "an empty 200 response is rejected and reported"
else
    bad "an empty 200 response is rejected and reported" "rc=$rc err=$(cat "$TMP/err")"
fi

new_dl dl-wget-fail; reset_logs; WGET_DEFAULT=fail; export WGET_DEFAULT
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ "$(count_lines "$WGET_URLS")" -eq 3 ] \
   && grep -q 'failed (wget exit 1)' "$TMP/err" \
   && [ ! -e "$DL/busybox-1.36.1.tar.bz2" ] && no_partials; then
    ok "a failing wget is retried three times and leaves no cache file"
else
    bad "a failing wget is retried three times and leaves no cache file" "rc=$rc err=$(cat "$TMP/err")"
fi

# ---- GNU mirrors only, no GitHub fallback --------------------------------
new_dl dl-gnu; reset_logs
WGET_RULES="$TMP/rules-gnu"
printf '%s\n' \
    'mirrors.kernel.org|fail' \
    'ftp.gnu.org|fail' \
    'ftpmirror.gnu.org|ok' > "$WGET_RULES"
export WGET_RULES
rc=0
( fetch "https://mirrors.kernel.org/gnu/sudo/sudo-1.9.15p5.tar.gz" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/sudo-1.9.15p5.tar.gz" ] \
   && [ "$(count_lines "$WGET_URLS")" -eq 7 ] \
   && [ "$(sed -n '1p' "$WGET_URLS")" = "https://mirrors.kernel.org/gnu/sudo/sudo-1.9.15p5.tar.gz" ] \
   && [ "$(sed -n '4p' "$WGET_URLS")" = "https://ftp.gnu.org/gnu/sudo/sudo-1.9.15p5.tar.gz" ] \
   && [ "$(sed -n '7p' "$WGET_URLS")" = "https://ftpmirror.gnu.org/gnu/sudo/sudo-1.9.15p5.tar.gz" ] \
   && [ "$(grep -c '^  < https://' "$TMP/err")" -eq 3 ] \
   && ! grep -qi 'github' "$TMP/err" "$WGET_URLS"; then
    ok "a GNU archive falls back through ftp.gnu.org and ftpmirror.gnu.org only"
else
    bad "a GNU archive falls back through ftp.gnu.org and ftpmirror.gnu.org only" \
        "rc=$rc urls=$(cat "$WGET_URLS" | tr '\n' ' ') err=$(cat "$TMP/err")"
fi

new_dl dl-nongnu; reset_logs; WGET_DEFAULT=fail; export WGET_DEFAULT
rc=0
( fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -ne 0 ] && [ "$(count_lines "$WGET_URLS")" -eq 3 ] \
   && [ "$(sort -u "$WGET_URLS")" = "https://downloads.example.invalid/busybox-1.36.1.tar.bz2" ] \
   && grep -q 'fetch failed: busybox-1.36.1.tar.bz2' "$TMP/err"; then
    ok "a non-GNU archive retries only its own HTTPS URL"
else
    bad "a non-GNU archive retries only its own HTTPS URL" \
        "rc=$rc urls=$(cat "$WGET_URLS" | tr '\n' ' ')"
fi

# ---- timeout(1) absent fallback ------------------------------------------
NT="$TMP/no-timeout-bin"
mkdir -p "$NT"
for tool in sha256sum cut rm mv cp; do
    p=$(command -v "$tool" 2>/dev/null) || { echo "FAIL missing host $tool" >&2; exit 1; }
    ln -s "$p" "$NT/$tool"
done
ln -s "$STUB/wget" "$NT/wget"
ln -s "$STUB/sleep" "$NT/sleep"
new_dl dl-notimeout; reset_logs; WGET_DEFAULT=ok; export WGET_DEFAULT
rc=0
(
    PATH="$NT"; export PATH
    hash -r 2>/dev/null || :
    fetch "https://downloads.example.invalid/busybox-1.36.1.tar.bz2"
) >"$TMP/out" 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$TMP/out")" = "$DL/busybox-1.36.1.tar.bz2" ] \
   && grep -q 'timeout(1) is unavailable; wget per-read limit only' "$TMP/err" \
   && [ "$(count_lines "$TIMEOUT_LOG")" -eq 0 ] \
   && cmp -s "$DL/busybox-1.36.1.tar.bz2" "$FIXDIR/busybox-1.36.1.tar.bz2"; then
    ok "without timeout(1) fetch warns and still verifies the pinned digest"
else
    bad "without timeout(1) fetch warns and still verifies the pinned digest" \
        "rc=$rc err=$(cat "$TMP/err")"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "fetch gate: all checks passed ($pass checks)"
    exit 0
fi
echo "fetch gate: $fail check(s) failed"
exit 1
