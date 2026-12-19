#!/usr/bin/env bash
# Regression gate for the stability/security findings in BUGS.md:
# C-01 shared files, H-01 root-check bypass, H-02 record traversal,
# H-03 manifest commits, H-04 pretty-printed dependencies, H-05 tar modes,
# M-01 JSON parsing, M-02 damaged records and failed unpacks.
# Runs the REAL shipped ingot against a scratch repo and scratch INGOT_ROOT.
# Needs python3, wget, tar and sha256sum; no root, no writes outside $WORK.

set -u
# Keep an inherited insecure-HTTP override from weakening this gate.
unset INGOT_ALLOW_INSECURE_HTTP

REPO=$(cd "$(dirname "$0")/.." && pwd)
INGOT="$REPO/iso/rootfs-overlay/usr/bin/ingot"
[ -f "$INGOT" ] || { echo "security gate: $INGOT missing" >&2; exit 1; }

WORK=$(mktemp -d)
PORT=$(( 24000 + ($$ % 10000) ))
REPO_ROOT="$WORK/repo"
ROOT="$WORK/root"
MAN="$ROOT/var/lib/ingot"

pass=0; fail=0
note_ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
note_bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
check()    { if "$@"; then note_ok "$1"; else note_bad "$1"; fi; }

SRV=
cleanup() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT INT TERM

mkdir -p "$REPO_ROOT/iso/copper/pkg/test" "$REPO_ROOT/payloads" "$ROOT"

command -v openssl >/dev/null 2>&1 || { echo "security gate: openssl is required" >&2; exit 1; }
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/testkey.pem" 2>/dev/null || exit 1
openssl pkey -in "$WORK/testkey.pem" -pubout -out "$WORK/testpub.pem" 2>/dev/null || exit 1
export INGOT_TEST_PUBKEY="$WORK/testpub.pem"
sign_file() { openssl dgst -sha256 -sign "$WORK/testkey.pem" -out "$1.sig" "$1" 2>/dev/null || exit 1; }

# Make a payload from a staging directory and publish its JSON page.
publish() { # publish <name> <stage-dir> [extra-json]
  local name=$1 stage=$2 extra=${3:-}
  tar -czf "$REPO_ROOT/payloads/$name.tar.gz" -C "$stage" usr
  local sha size
  sha=$(sha256sum "$REPO_ROOT/payloads/$name.tar.gz" | awk '{print $1}')
  size=$(wc -c < "$REPO_ROOT/payloads/$name.tar.gz")
  cat > "$REPO_ROOT/iso/copper/pkg/test/$name" <<EOF
{
  "name": "$name",
  "version": "1.0",
  "category": "test",
  "url": "http://127.0.0.1:$PORT/payloads/$name.tar.gz",
  "size": $size,
  "sha256": "$sha"
$extra
}
EOF
  sign_file "$REPO_ROOT/iso/copper/pkg/test/$name"
}

# --- shared payloads: both packages ship the same file ---------------------
mkdir -p "$WORK/shared/usr/share/shared"
printf 'shared data\n' > "$WORK/shared/usr/share/shared/data.txt"
publish shareda "$WORK/shared"
publish sharedb "$WORK/shared"

# --- dependency payloads ---------------------------------------------------
mkdir -p "$WORK/dep/usr/lib"
printf 'a dep\n' > "$WORK/dep/usr/lib/libdep.so"
publish pretty-dep "$WORK/dep"
mkdir -p "$WORK/parent/usr/bin"
printf 'parent\n' > "$WORK/parent/usr/bin/pretty"
publish pretty-parent "$WORK/parent" ',
  "depends": [
    "pretty-dep"
  ]'

# --- mode payloads ---------------------------------------------------------
mkdir -p "$WORK/modes/usr/bin"
printf 'exec\n' > "$WORK/modes/usr/bin/runme"
chmod 0755 "$WORK/modes/usr/bin/runme"
printf 'plain\n' > "$WORK/modes/usr/bin/plain"
ln -s runme "$WORK/modes/usr/bin/runme-link"
publish modes-ok "$WORK/modes"
chmod 0777 "$WORK/modes/usr/bin/plain"
publish modes-bad "$WORK/modes"
chmod 4755 "$WORK/modes/usr/bin/runme"
publish modes-suid "$WORK/modes"
chmod 0755 "$WORK/modes/usr/bin/runme" "$WORK/modes/usr/bin/plain"

# --- corrupt payload with an honest sha256 ---------------------------------
printf 'not a tarball\n' > "$WORK/corrupt.tar.gz"
cp "$WORK/corrupt.tar.gz" "$REPO_ROOT/payloads/corrupt.tar.gz"
sha=$(sha256sum "$REPO_ROOT/payloads/corrupt.tar.gz" | awk '{print $1}')
size=$(wc -c < "$REPO_ROOT/payloads/corrupt.tar.gz")
cat > "$REPO_ROOT/iso/copper/pkg/test/corrupt" <<EOF
{"name":"corrupt","version":"1.0","category":"test","url":"http://127.0.0.1:$PORT/payloads/corrupt.tar.gz","size":$size,"sha256":"$sha"}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/test/corrupt"

# Compact one-line JSON with '}' and ',' inside a string value.
cat > "$REPO_ROOT/iso/copper/pkg/test/compact" <<'EOF'
{"name":"compact","version":"1.0","category":"test","url":"http://127.0.0.1:$PORT/payloads/compact.tar.gz","size":1,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}tail"}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/test/compact"

cat > "$REPO_ROOT/iso/copper/pkg/index.json" <<EOF
{
  "shareda": "test", "sharedb": "test",
  "pretty-dep": "test", "pretty-parent": "test",
  "modes-ok": "test", "modes-bad": "test", "modes-suid": "test",
  "corrupt": "test", "compact": "test"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/index.json"

( cd "$REPO_ROOT" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
SRV=$!
up=
for i in $(seq 1 50); do
  wget -q -O /dev/null "http://127.0.0.1:$PORT/iso/copper/pkg/index.json" 2>/dev/null && { up=1; break; }
  sleep 0.2
done
if [ -z "$up" ]; then
  echo "security gate: fake repo never came up (need python3)" >&2
  exit 1
fi

export INGOT_REPO="http://127.0.0.1:$PORT"
export INGOT_ROOT="$ROOT"

# --- C-01: shared files survive until the last owner is removed ------------
if sh "$INGOT" install shareda sharedb >/dev/null 2>&1; then
  note_ok "C-01 two packages sharing a file install"
else
  note_bad "C-01 shared installs failed"
fi
if sh "$INGOT" remove shareda >/dev/null 2>&1; then
  note_ok "C-01 removing one shared owner succeeds"
else
  note_bad "C-01 removing one shared owner failed"
fi
[ -f "$ROOT/usr/share/shared/data.txt" ] \
  && note_ok "C-01 shared file survives the first removal" \
  || note_bad "C-01 shared file was deleted by the first removal"
if sh "$INGOT" remove sharedb >/dev/null 2>&1; then
  [ ! -e "$ROOT/usr/share/shared/data.txt" ] \
    && note_ok "C-01 shared file removed with the last owner" \
    || note_bad "C-01 shared file lingers after the last removal"
else
  note_bad "C-01 removing the last owner failed"
fi

# --- H-02: a traversal line in a record cannot delete outside ROOT ---------
printf 'outside\n' > "$WORK/outside.txt"
cat > "$MAN/traveller.installed" <<EOF
traveller|1.0|http://example.invalid|x
../outside.txt
EOF
out=$(sh "$INGOT" remove traveller 2>&1) || :
printf '%s' "$out" | grep -q "damaged record" \
  && note_ok "H-02 traversal record is refused" \
  || note_bad "H-02 traversal record was accepted: $out"
[ -f "$WORK/outside.txt" ] \
  && note_ok "H-02 file outside ROOT survives" \
  || note_bad "H-02 ingot deleted a file outside ROOT"
rm -f "$MAN/traveller.installed"

# --- base-image paths are never deleted by ingot --------------------------
mkdir -p "$MAN"
printf 'usr/share/shared/data.txt\n' > "$MAN/base.paths"
if sh "$INGOT" install shareda >/dev/null 2>&1; then
  note_ok "base path package installs"
else
  note_bad "base path package failed to install"
fi
if sh "$INGOT" remove shareda >/dev/null 2>&1; then
  [ -f "$ROOT/usr/share/shared/data.txt" ] \
    && note_ok "base-owned file survives removal" \
    || note_bad "base-owned file was deleted"
else
  note_bad "base path package failed to remove"
fi
rm -f "$MAN/base.paths"

# --- H-04 / M-01: multi-line depends and compact JSON are parsed -----------
if out=$(sh "$INGOT" install pretty-parent 2>&1); then
  printf '%s' "$out" | grep -q "resolving dependencies for pretty-parent" \
    && note_ok "H-04 multi-line depends array is honoured" \
    || note_bad "H-04 dependency array ignored: $out"
else
  note_bad "H-04 pretty-parent install failed: $out"
fi
[ -f "$ROOT/usr/lib/libdep.so" ] \
  && note_ok "H-04 pretty-printed dependency landed" \
  || note_bad "H-04 pretty-printed dependency missing"
out=$(sh "$INGOT" info compact 2>&1) || :
printf '%s' "$out" | grep -q 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}tail' \
  && note_ok "M-01 compact JSON with a brace in a string parses" \
  || note_bad "M-01 compact JSON parsed badly: $out"
sh "$INGOT" remove pretty-parent pretty-dep >/dev/null 2>&1 || :

# --- H-05: unsafe archive modes are normalised (not installed as-is) --------
if out=$(sh "$INGOT" install modes-bad 2>&1); then
  mode=$(stat -c '%a' "$ROOT/etc/badmode.conf" 2>/dev/null)
  case "$mode" in
    *2|*3|*6|*7) note_bad "H-05 world-writable payload mode kept: $mode" ;;
    *) note_ok "H-05 world-writable payload mode normalised" ;;
  esac
else
  note_bad "H-05 world-writable payload rejected: $out"
fi
if out=$(sh "$INGOT" install modes-suid 2>&1); then
  mode=$(stat -c '%a' "$ROOT/usr/bin/suidbin" 2>/dev/null)
  case "$mode" in
    4755|2755|6755|4000|2000|6000) note_bad "H-05 setuid payload mode kept: $mode" ;;
    *) note_ok "H-05 setuid/setgid payload mode normalised" ;;
  esac
else
  note_bad "H-05 setuid payload rejected: $out"
fi
if sh "$INGOT" install modes-ok >/dev/null 2>&1; then
  mode=$(stat -c '%a' "$ROOT/usr/bin/plain" 2>/dev/null)
  [ "$mode" = 644 ] && note_ok "H-05 non-executable file is 0644" || note_bad "H-05 plain mode is $mode"
  mode=$(stat -c '%a' "$ROOT/usr/bin/runme" 2>/dev/null)
  [ "$mode" = 755 ] && note_ok "H-05 executable file is 0755" || note_bad "H-05 exec mode is $mode"
  [ -L "$ROOT/usr/bin/runme-link" ] \
    && note_ok "H-05 symlink payload entry is allowed" \
    || note_bad "H-05 symlink was rejected or lost"
else
  note_bad "H-05 safe payload failed to install"
fi
sh "$INGOT" remove modes-ok >/dev/null 2>&1 || :

# --- M-02: a corrupt payload never leaves a staging tree or a record -------
if out=$(sh "$INGOT" install corrupt 2>&1); then
  note_bad "M-02 corrupt payload installed"
else
  note_ok "M-02 corrupt payload refused"
fi
[ -z "$(find "$ROOT" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ] \
  && note_ok "M-02 failed unpack leaves no staging tree" \
  || note_bad "M-02 staging tree left behind"
[ ! -e "$MAN/corrupt.installed" ] \
  && note_ok "M-02 failed unpack writes no record" \
  || note_bad "M-02 failed unpack wrote a record"

# --- H-03: no fixed manifest temp file survives a run ----------------------
[ -z "$(find "$MAN" -maxdepth 1 -name '*.installed.tmp' -print -quit 2>/dev/null)" ] \
  && note_ok "H-03 no fixed .installed.temp file" \
  || note_bad "H-03 a fixed manifest temp survived"

# --- H-01: INGOT_ROOT=// must not bypass the root check -------------------
# CI may be root; drop to nobody so the refusal path is real.
drop=
if [ "$(id -u)" -eq 0 ]; then
  if command -v setpriv >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
    drop="setpriv --reuid=$(id -u nobody) --regid=$(id -g nobody) --clear-groups --"
  elif command -v runuser >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
    drop="runuser -u nobody --"
  fi
fi
probe=$(mktemp -d "${TMPDIR:-/tmp}/ingot-security.XXXXXX")
cp "$INGOT" "$probe/ingot" && chmod 0755 "$probe" "$probe/ingot"
if [ -z "$drop" ] && [ "$(id -u)" -ne 0 ]; then
  out=$(cd "$probe" && env -u INGOT_ROOT INGOT_ROOT=// sh ./ingot install shareda 2>&1) || :
else
  [ -n "$drop" ] || out="cannot drop privileges; H-01 not exercised"
  if [ -n "$drop" ]; then
    out=$(cd "$probe" && env -u INGOT_ROOT $drop sh ./ingot install shareda 2>&1) || :
  fi
fi
printf '%s' "$out" | grep -q "needs root" \
  && note_ok "H-01 INGOT_ROOT=// does not bypass the root check" \
  || note_bad "H-01 root-check bypass still possible: $out"
rm -rf "$probe"

echo "    summary: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
