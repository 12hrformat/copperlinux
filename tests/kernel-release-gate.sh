#!/usr/bin/env bash
# kernel-release-gate.sh -- prove the kernel version is resolved automatically
# from kernel.org and authenticated against kernel.org's signed checksums,
# with no hardcoded version in build.sh or CI; the selected channel is stable.
#
# Rootless and network-free: wget/gpgv are stubbed with fixtures so every
# branch (EOL filtering, wrong key, bad signature, missing digest, lock
# corruption) is exercised deterministically. Run: bash tests/kernel-release-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
RESOLVER="$REPO/iso/kernel-release.sh"
BUILD="$REPO/iso/build.sh"
KEYRING="$REPO/iso/kernel-autosigner.gpg"
LOCK="$REPO/iso/kernel.lock"
BUMP="$REPO/.github/workflows/kernel-bump.yml"
FPR="B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1"

pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail + 1)); }

TMP=$(mktemp -d) || { echo "FAIL could not create temp dir" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

for f in "$RESOLVER" "$BUILD" "$KEYRING" "$LOCK" "$BUMP"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

# ---- static properties of the shipped code --------------------------------
if ! grep -qE 'KREL=\$\{KREL:-[0-9]+\.' "$BUILD" \
   && ! grep -qE 'linux-[0-9]+\.[0-9]+(\.[0-9]+)?\.tar\.xz\)' "$BUILD" \
   && grep -qF 'kernel-release.sh' "$BUILD" \
   && grep -qF 'iso/kernel.lock' "$BUILD"; then
    ok "build.sh resolves the kernel instead of hardcoding a version"
else
    bad "build.sh resolves the kernel instead of hardcoding a version"
fi
if grep -qE 'KREL=\$\{KREL:-[0-9]+\.' "$BUMP" \
   || grep -qE '[0-9]+\.[0-9]+\.[0-9]+' "$BUMP"; then
    bad "the auto-bump workflow hardcodes no kernel version"
else
    ok "the auto-bump workflow hardcodes no kernel version"
fi
if grep -qE '^  schedule:' "$BUMP" \
   && grep -qE '^  workflow_dispatch:' "$BUMP" \
   && ! grep -qE 'pull_request:|pull_request_target|workflow_run' "$BUMP" \
   && grep -qF 'iso/kernel-release.sh --update-lock' "$BUMP" \
   && grep -q 'contents: write' "$BUMP" \
   && grep -q 'actions: write' "$BUMP" \
   && grep -qF 'persist-credentials: true' "$BUMP" \
   && grep -qF 'gh workflow run publish-latest-iso.yml --ref main' "$BUMP" \
   && grep -qF "github.ref == 'refs/heads/main'" "$BUMP"; then
    ok "a scheduled workflow bumps iso/kernel.lock and dispatches the ISO publish"
else
    bad "a scheduled workflow bumps iso/kernel.lock and dispatches the ISO publish"
fi
if grep -cF "'iso/kernel.lock'" "$REPO/.github/workflows/build-iso.yml" | grep -qx 2; then
    ok "CI cache keys hash iso/kernel.lock so a bump forces a kernel rebuild"
else
    bad "CI cache keys hash iso/kernel.lock so a bump forces a kernel rebuild"
fi
if [ "$(grep -cF '"$WORK/kernel.stamp"' "$BUILD")" -eq 2 ] \
   && [ "$(grep -cF '"$WORK/initramfs.stamp"' "$BUILD")" -eq 2 ] \
   && [ "$(grep -cF '"$ROOT/kernel.lock"' "$BUILD")" -ge 4 ] \
   && [ "$(grep -cF '"$WORK/kernel.resolved"' "$BUILD")" -ge 4 ]; then
    ok "kernel and initramfs stamps both include the resolved kernel inputs"
else
    bad "kernel and initramfs stamps both include the resolved kernel inputs"
fi
if real_fpr=$(gpg --batch --show-keys --with-colons "$KEYRING" 2>/dev/null \
              | awk -F: '$1 == "fpr" { print $10; exit }') && [ -n "$real_fpr" ]; then
    [ "$real_fpr" = "$FPR" ] && ok "the shipped keyring is the pinned kernel.org autosigner" \
        || bad "the shipped keyring is the pinned kernel.org autosigner" "got $real_fpr"
else
    bad "the shipped keyring is the pinned kernel.org autosigner" "gpg could not read it"
fi

# ---- offline harness ------------------------------------------------------
ISO="$TMP/iso"
mkdir -p "$ISO" "$TMP/bin"
cp "$RESOLVER" "$ISO/kernel-release.sh"
cp "$KEYRING" "$ISO/kernel-autosigner.gpg"
cp "$LOCK" "$ISO/kernel.lock"

cat > "$TMP/releases.json" <<'EOF'
{
  "releases": [
    {"moniker": "mainline", "version": "7.4", "iseol": false,
     "released": {"isodate": "2026-12-20"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz"},
    {"moniker": "stable", "version": "7.3.11", "iseol": false,
     "released": {"isodate": "2026-12-23"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.11.tar.xz"},
    {"moniker": "stable", "version": "7.3.10", "iseol": false,
     "released": {"isodate": "2026-12-19"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.10.tar.xz"},
    {"moniker": "longterm", "version": "6.18.71", "iseol": false,
     "released": {"isodate": "2026-12-23"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.71.tar.xz"},
    {"moniker": "longterm", "version": "6.18.70", "iseol": false,
     "released": {"isodate": "2026-12-16"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.70.tar.xz"},
    {"moniker": "longterm", "version": "6.12.123", "iseol": false,
     "released": {"isodate": "2026-12-19"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.123.tar.xz"},
    {"moniker": "longterm", "version": "5.15.227", "iseol": true,
     "released": {"isodate": "2026-12-01"},
     "source": "https://cdn.kernel.org/pub/linux/kernel/v5.x/linux-5.15.227.tar.xz"},
    {"moniker": "linux-next", "version": "next-20261221", "iseol": false,
     "released": {"isodate": "2026-12-21"}, "source": null}
  ]
}
EOF
cat > "$TMP/releases-bad.json" <<'EOF'
{
  "releases": [
    {"moniker": "stable", "version": "7.5.1", "iseol": false,
     "released": {"isodate": "2026-12-24"},
     "source": "https://evil.example/linux-6.19.1.tar.xz"}
  ]
}
EOF
cat > "$TMP/manifest.txt" <<'EOF'
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  ChangeLog-7.3
8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e  linux-7.3.11.tar.xz
3333333333333333333333333333333333333333333333333333333333333333  linux-7.3.10.tar.xz
2222222222222222222222222222222222222222222222222222222222222222  linux-6.12.123.tar.xz
1111111111111111111111111111111111111111111111111111111111111111  linux-6.18.71.tar.xz
4444444444444444444444444444444444444444444444444444444444444444  linux-6.18.70.tar.xz
EOF
cat > "$TMP/manifest-missing.txt" <<'EOF'
3333333333333333333333333333333333333333333333333333333333333333  linux-7.3.10.tar.xz
EOF
export RELEASES_JSON="$TMP/releases.json" SIG_TEXT="$TMP/manifest.txt"
export WGET_URLS="$TMP/wget.urls" GPGV_STATUS="$TMP/gpgv.status" GPGV_MODE=valid

cat > "$TMP/bin/wget" <<'EOF'
#!/bin/sh
out=
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out=$2; shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
printf '%s\n' "$url" >> "$WGET_URLS"
case "$url" in
    */releases.json) cp "$RELEASES_JSON" "$out" ;;
    */sha256sums.asc) cp "$SIG_TEXT" "$out" ;;
    *) exit 1 ;;
esac
EOF
cat > "$TMP/bin/gpgv" <<'EOF'
#!/bin/sh
output= status=
while [ $# -gt 0 ]; do
    case "$1" in
        --output) output=$2; shift 2 ;;
        --status-fd) status=$2; shift 2 ;;
        *) shift ;;
    esac
done
[ -n "$output" ] || exit 2
[ -n "$status" ] || exit 2
case "$GPGV_MODE" in
    valid)
        cp "$SIG_TEXT" "$output"
        printf '[GNUPG:] GOODSIG 632D3A06589DA6B1 Kernel.org checksum autosigner\n' >&"$status"
        printf '[GNUPG:] VALIDSIG B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1 2026-12-23 0 4 0 1 8\n' >&"$status"
        exit 0 ;;
    wrong_key)
        cp "$SIG_TEXT" "$output"
        printf '[GNUPG:] VALIDSIG DEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEF 2026-12-23\n' >&"$status"
        exit 0 ;;
    goodsig_only)
        cp "$SIG_TEXT" "$output"
        printf '[GNUPG:] GOODSIG 632D3A06589DA6B1 Kernel.org checksum autosigner\n' >&"$status"
        exit 0 ;;
    bad)
        echo "gpgv: BAD signature" >&2
        exit 1 ;;
    *) exit 3 ;;
esac
EOF
chmod +x "$TMP/bin/wget" "$TMP/bin/gpgv"
ORIG_PATH=$PATH
PATH="$TMP/bin:$PATH"
export PATH
RESOLVER="$ISO/kernel-release.sh"

reset() {
    GPGV_MODE=valid; export GPGV_MODE
    RELEASES_JSON="$TMP/releases.json"; export RELEASES_JSON
    SIG_TEXT="$TMP/manifest.txt"; export SIG_TEXT
    : > "$WGET_URLS"
    cp "$LOCK" "$ISO/kernel.lock"
}

# ---- live resolution policy ------------------------------------------------
reset
out=$(bash "$RESOLVER" 2>"$TMP/err") && rc=0 || rc=$?
want='7.3.11 https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.11.tar.xz 8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e 2026-12-23'
if [ "$rc" -eq 0 ] && [ "$out" = "$want" ] \
   && grep -qFx 'https://www.kernel.org/releases.json' "$WGET_URLS" \
   && grep -qFx 'https://cdn.kernel.org/pub/linux/kernel/v7.x/sha256sums.asc' "$WGET_URLS"; then
    ok "selects the highest non-EOL stable release and verifies its signed digest"
else
    bad "selects the highest non-EOL stable release and verifies its signed digest" \
        "rc=$rc out='$out' err='$(cat "$TMP/err")'"
fi

reset
if [ "$(bash "$RESOLVER" --series 7.3)" = "$want" ]; then
    ok "--series restricts resolution to one stable branch"
else
    bad "--series restricts resolution to one stable branch"
fi

reset
if [ "$(bash "$RESOLVER" --version 6.18.70)" = \
     '6.18.70 https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.70.tar.xz 4444444444444444444444444444444444444444444444444444444444444444 2026-12-16' ]; then
    ok "--version resolves a specific active release from the signed manifest"
else
    bad "--version resolves a specific active release from the signed manifest"
fi

reset
if bash "$RESOLVER" --version 9.99.99 >/dev/null 2>&1; then
    bad "an unknown --version fails closed"
else
    ok "an unknown --version fails closed"
fi

# ---- signature and manifest enforcement ----------------------------------
for mode in bad wrong_key goodsig_only; do
    reset; GPGV_MODE=$mode; export GPGV_MODE
    before=$(cat "$ISO/kernel.lock")
    if bash "$RESOLVER" --update-lock >/dev/null 2>&1; then
        bad "a $mode signature is rejected"
    elif [ "$(cat "$ISO/kernel.lock")" = "$before" ]; then
        ok "a $mode signature is rejected"
    else
        bad "a $mode signature is rejected" "lock was modified"
    fi
done

reset; SIG_TEXT="$TMP/manifest-missing.txt"; export SIG_TEXT
if bash "$RESOLVER" --update-lock >/dev/null 2>&1; then
    bad "a signed manifest without the requested digest fails closed"
else
    ok "a signed manifest without the requested digest fails closed"
fi

reset; RELEASES_JSON="$TMP/releases-bad.json"; export RELEASES_JSON
if bash "$RESOLVER" >/dev/null 2>&1; then
    bad "a non-canonical source URL in releases.json is rejected"
else
    ok "a non-canonical source URL in releases.json is rejected"
fi

# ---- lock file contract ---------------------------------------------------
reset
shipped_fields=$(grep -vE '^[[:space:]]*(#|$)' "$LOCK")
if [ "$(bash "$RESOLVER" --from-lock)" = "$shipped_fields" ]; then
    ok "--from-lock returns the reviewed resolution"
else
    bad "--from-lock returns the reviewed resolution"
fi

reset
printf '%s\n' "$want" > "$ISO/kernel.lock"
if bash "$RESOLVER" --update-lock >"$TMP/upd.out" 2>"$TMP/upd.err" \
   && [ "$(cat "$TMP/upd.out")" = "$want" ] \
   && ! grep -q 'kernel bumped to' "$TMP/upd.err"; then
    ok "--update-lock is idempotent when upstream has not bumped"
else
    bad "--update-lock is idempotent when upstream has not bumped" "$(cat "$TMP/upd.err")"
fi

reset
printf '%s\n' '6.18.71 https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.71.tar.xz deadbeef 2026-12-23' > "$ISO/kernel.lock"
if bash "$RESOLVER" --from-lock >/dev/null 2>&1; then
    bad "a lock with a bad SHA-256 is rejected"
else
    ok "a lock with a bad SHA-256 is rejected"
fi
printf '%s\n' '6.18.71 https://evil.example/linux-6.18.71.tar.xz 1111111111111111111111111111111111111111111111111111111111111111 2026-12-23' > "$ISO/kernel.lock"
if bash "$RESOLVER" --from-lock >/dev/null 2>&1; then
    bad "a lock with a non-kernel.org URL is rejected"
else
    ok "a lock with a non-kernel.org URL is rejected"
fi

# The actual shipped lock must satisfy the same parser.
if ( PATH="$ORIG_PATH"; bash "$REPO/iso/kernel-release.sh" --from-lock >/dev/null 2>&1 ); then
    ok "the shipped iso/kernel.lock is well-formed"
else
    bad "the shipped iso/kernel.lock is well-formed"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "kernel release gate: all checks passed ($pass checks)"
    exit 0
fi
echo "kernel release gate: $fail check(s) failed"
exit 1
