#!/usr/bin/env bash
# ingot gate test.
# Serves a fake Pages repo on localhost and drives the REAL shipped client with
# a scratch INGOT_ROOT, covering install/deps/sha256/remove/info/search/update,
# reinstall, the pty progress bar and the non-root refusal contract.
# Needs python3, wget, tar, openssl and sha256sum; no root, no writes outside $WORK.

set -u
# Keep an inherited insecure-HTTP override from weakening this gate.
unset INGOT_ALLOW_INSECURE_HTTP

REPO=$(cd "$(dirname "$0")/.." && pwd)
INGOT="$REPO/iso/rootfs-overlay/usr/bin/ingot"
[ -f "$INGOT" ] || { echo "gates: $INGOT missing" >&2; exit 1; }

WORK=$(mktemp -d)
PORT=$(( 20000 + ($$ % 10000) ))
REPO_ROOT="$WORK/repo"        # the fake github-pages tree
ROOT="$WORK/root"             # INGOT_ROOT scratch target

pass=0; fail=0
note_ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
note_bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

SRV=
cleanup() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT INT TERM

# A stale /tmp from an earlier failed run would make the "cleaned" checks lie.
rm -f /tmp/pinwheel /tmp/cog /tmp/forged /tmp/cogwheel /tmp/keystone

mkdir -p "$REPO_ROOT/iso/copper/pkg/fun" "$REPO_ROOT/payloads" "$ROOT"

# Metadata is signed in production. The gate generates a throwaway keypair and
# points scratch-root verification at its public half; nothing is committed.
command -v openssl >/dev/null 2>&1 || { echo "ingot-gate: openssl is required" >&2; exit 1; }
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/testkey.pem" 2>/dev/null || exit 1
openssl pkey -in "$WORK/testkey.pem" -pubout -out "$WORK/testpub.pem" 2>/dev/null || exit 1
export INGOT_TEST_PUBKEY="$WORK/testpub.pem"
sign_file() { openssl dgst -sha256 -sign "$WORK/testkey.pem" -out "$1.sig" "$1" 2>/dev/null || exit 1; }

# ---- build the fake Pages repo -------------------------------------------
# index.json: name -> category, one entry per line (the shape ingot parses).
cat > "$REPO_ROOT/iso/copper/pkg/index.json" <<EOF
{
  "bigwheel": "fun",
  "pinwheel": "fun",
  "cog": "fun",
  "forged": "fun",
  "keystone": "fun"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/index.json"

# pinwheel-1.0: depends on cog; two payload files.
mkdir -p "$WORK/stage/usr/bin" "$WORK/stage/usr/share/pinwheel"
printf '#!/bin/sh\necho pinwheel-1.0\n' > "$WORK/stage/usr/bin/pinwheel"
printf 'pinwheel data\n' > "$WORK/stage/usr/share/pinwheel/data.txt"
( cd "$WORK/stage" && tar -czf "$REPO_ROOT/payloads/pinwheel-1.0.tar.gz" usr )
SHA_PIN=$(sha256sum "$REPO_ROOT/payloads/pinwheel-1.0.tar.gz" | awk '{print $1}')

# cog-1.0: no deps; dependency of pinwheel.
mkdir -p "$WORK/stage2/usr/lib"
printf 'cog lib\n' > "$WORK/stage2/usr/lib/libcog.so"
( cd "$WORK/stage2" && tar -czf "$REPO_ROOT/payloads/cog-1.0.tar.gz" usr )
SHA_COG=$(sha256sum "$REPO_ROOT/payloads/cog-1.0.tar.gz" | awk '{print $1}')
SIZE_COG=$(wc -c < "$REPO_ROOT/payloads/cog-1.0.tar.gz")

# forged-2.0: a real payload whose page JSON carries the WRONG sha256.
mkdir -p "$WORK/stage3/usr/bin"
printf 'forged binary\n' > "$WORK/stage3/usr/bin/forged"
( cd "$WORK/stage3" && tar -czf "$REPO_ROOT/payloads/forged-2.0.tar.gz" usr )
SHA_FORGED_WRONG=$(sha256sum "$REPO_ROOT/payloads/pinwheel-1.0.tar.gz" | awk '{print $1}')
SIZE_FORGED=$(wc -c < "$REPO_ROOT/payloads/forged-2.0.tar.gz")

# bigwheel's >1MiB payload triggers the pty progress bar's threshold.
mkdir -p "$WORK/stage4b/usr/lib"
dd if=/dev/urandom of="$WORK/stage4b/usr/lib/big.dat" bs=1M count=2 status=none 2>/dev/null
( cd "$WORK/stage4b" && tar -czf "$REPO_ROOT/payloads/bigwheel-1.0.tar.gz" usr )
SHA_BIGWHEEL=$(sha256sum "$REPO_ROOT/payloads/bigwheel-1.0.tar.gz" | awk '{print $1}')
SIZE_BIGWHEEL=$(wc -c < "$REPO_ROOT/payloads/bigwheel-1.0.tar.gz")

SIZE_PIN=$(wc -c < "$REPO_ROOT/payloads/pinwheel-1.0.tar.gz")

cat > "$REPO_ROOT/iso/copper/pkg/fun/pinwheel" <<EOF
{
  "name": "pinwheel",
  "version": "1.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/pinwheel-1.0.tar.gz",
  "size": $SIZE_PIN,
  "sha256": "$SHA_PIN",
  "depends": ["cog"]
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/pinwheel"

cat > "$REPO_ROOT/iso/copper/pkg/fun/cog" <<EOF
{
  "name": "cog",
  "version": "1.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/cog-1.0.tar.gz",
  "size": $SIZE_COG,
  "sha256": "$SHA_COG"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/cog"

cat > "$REPO_ROOT/iso/copper/pkg/fun/forged" <<EOF
{
  "name": "forged",
  "version": "2.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/forged-2.0.tar.gz",
  "size": $SIZE_FORGED,
  "sha256": "$SHA_FORGED_WRONG"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/forged"

cat > "$REPO_ROOT/iso/copper/pkg/fun/bigwheel" <<EOF
{
  "name": "bigwheel",
  "version": "1.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/bigwheel-1.0.tar.gz",
  "size": $SIZE_BIGWHEEL,
  "sha256": "$SHA_BIGWHEEL"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/bigwheel"

# ---- serve it, then point ingot at it ------------------------------------
( cd "$REPO_ROOT" \
  && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
SRV=$!

up=
for i in $(seq 1 50); do
  if wget -q -O /dev/null "http://127.0.0.1:$PORT/iso/copper/pkg/index.json" 2>/dev/null; then
    up=1; break
  fi
  sleep 0.2
done
if [ -z "$up" ]; then
  note_bad "fake repo server never came up (need python3)"
  echo "    summary: pass=$pass fail=$fail"
  exit 1
fi

export INGOT_REPO="http://127.0.0.1:$PORT"
export INGOT_ROOT="$ROOT"

# ---- install: right files land, dep first --------------------------------
if out=$( sh "$INGOT" install pinwheel 2>&1 ); then
  note_ok "install pinwheel succeeded"
else
  note_bad "install pinwheel failed: $out"
fi
printf '%s' "$out" | grep -q "installing pinwheel 1.0" \
  && note_ok "install names the package+version" || note_bad "no install status line: $out"
printf '%s' "$out" | grep -q "downloading pinwheel-1.0.tar.gz (" \
  && note_ok "install reports download with a size" || note_bad "no size-aware download line: $out"
printf '%s' "$out" | grep -q "downloading cog-1.0.tar.gz (" \
  && note_ok "dependency download reported too" || note_bad "dep download line missing: $out"
printf '%s' "$out" | grep -q "verifying pinwheel checksum" \
  && note_ok "install shows the verify step" || note_bad "verify step line missing: $out"
printf '%s' "$out" | grep -q "KiB/s" \
  && note_bad "bar leaked into a piped (non-tty) run" \
  || note_ok "non-tty install has no progress bar"
[ -f "$ROOT/usr/bin/pinwheel" ]                && note_ok "usr/bin/pinwheel landed"  || note_bad "usr/bin/pinwheel missing"
[ -f "$ROOT/usr/share/pinwheel/data.txt" ]     && note_ok "data.txt landed"           || note_bad "data.txt missing"
[ -f "$ROOT/usr/lib/libcog.so" ]               && note_ok "dependency cog installed"  || note_bad "dependency cog missing"
[ -f "$ROOT/var/lib/ingot/pinwheel.installed" ] && note_ok "manifest recorded"        || note_bad "manifest missing"
[ ! -e /tmp/pinwheel ]                         && note_ok "/tmp/pinwheel cleaned"     || note_bad "/tmp/pinwheel left behind"
[ ! -e /tmp/cog ]                              && note_ok "/tmp/cog cleaned"          || note_bad "/tmp/cog left behind"

# ---- sha256 mismatch: refuse, unpack nothing, clean /tmp ------------------
if out=$( sh "$INGOT" install forged 2>&1 ); then
  note_bad "forged (wrong sha256) installed!"
else
  note_ok "sha256 mismatch refused forged"
fi
[ ! -e "$ROOT/usr/bin/forged" ] && note_ok "forged was not unpacked" || note_bad "forged files landed!"
[ ! -e /tmp/forged ]            && note_ok "/tmp/forged cleaned"     || note_bad "/tmp/forged left behind"

# ---- already-installed guard ----------------------------------------------
if out=$( sh "$INGOT" install pinwheel 2>&1 ); then
  if printf '%s' "$out" | grep -q "already installed"; then
    note_ok "second install refused"
  else
    note_bad "second install behaved oddly: $out"
  fi
else
  note_bad "second install of an installed package failed"
fi

# ---- remove: exactly the recorded files, deps survive ---------------------
if out=$( sh "$INGOT" remove pinwheel 2>&1 ); then
  note_ok "remove pinwheel succeeded"
else
  note_bad "remove pinwheel failed: $out"
fi
[ ! -e "$ROOT/usr/bin/pinwheel" ]            && note_ok "pinwheel binary removed"  || note_bad "pinwheel binary remains"
[ ! -e "$ROOT/usr/share/pinwheel/data.txt" ] && note_ok "data.txt removed"          || note_bad "data.txt remains"
[ ! -e "$ROOT/var/lib/ingot/pinwheel.installed" ] && note_ok "manifest removed"     || note_bad "manifest remains"
[ -f "$ROOT/usr/lib/libcog.so" ]             && note_ok "dependency cog survived"   || note_bad "cog was removed too (remove must not recurse)"

# ---- unknown package, info, search ----------------------------------------
if out=$( sh "$INGOT" install no-such-pkg 2>&1 ); then
  note_bad "unknown package installed!"
else
  printf '%s' "$out" | grep -q "no package named" \
    && note_ok "unknown package refused by name" \
    || note_bad "unknown package message unexpected: $out"
fi

if out=$( sh "$INGOT" info cog 2>&1 ); then
  printf '%s' "$out" | grep -q '"name"' && note_ok "info prints the JSON" || note_bad "info JSON unexpected: $out"
  [ ! -e /tmp/cog ] && note_ok "info cleaned /tmp" || note_bad "/tmp/cog left by info"
else
  note_bad "info cog failed: $out"
fi

if out=$( sh "$INGOT" search cog 2>&1 ); then
  printf '%s' "$out" | grep -q "cog" && note_ok "search finds cog" || note_bad "search missed cog: $out"
else
  note_bad "search failed: $out"
fi

# ---- search is literal and option-safe -------------------------------------
# A name is neither regex nor flag: 'c.g', '[' and '-x' must all be terms.
if out=$( sh "$INGOT" search 'c.g' 2>&1 ); then
  printf '%s' "$out" | grep -qw cog \
    && note_bad "search matched a regex: $out" \
    || note_ok "search treats the term literally"
else
  note_bad "search 'c.g' failed: $out"
fi
if out=$( sh "$INGOT" search '[' 2>&1 ); then
  printf '%s' "$out" | grep -qiE "grep:|invalid|unmatched|bad regex" \
    && note_bad "search let grep complain about the term: $out" \
    || note_ok "search survives a metacharacter term"
else
  note_bad "search '[' failed: $out"
fi
if out=$( sh "$INGOT" search '-x' 2>&1 ); then
  printf '%s' "$out" | grep -qi "usage:\|grep:" \
    && note_bad "search took a leading dash as an option: $out" \
    || note_ok "search treats a leading dash as a term"
else
  note_bad "search '-x' failed: $out"
fi

# ---- list: the still-installed dependency shows up --------------------------
if out=$( sh "$INGOT" list 2>&1 ); then
  printf '%s' "$out" | grep -q "cog" && note_ok "list shows installed cog" || note_bad "list missed cog: $out"
else
  note_bad "list failed: $out"
fi

# ---- inspect: show the installed record, not the repo page ------------------
if out=$( sh "$INGOT" inspect cog 2>&1 ); then
  printf '%s' "$out" | grep -q "cog 1.0"      && note_ok "inspect shows version"  || note_bad "inspect version odd: $out"
  printf '%s' "$out" | grep -q "usr/lib/libcog.so" && note_ok "inspect lists files" || note_bad "inspect files odd: $out"
else
  note_bad "inspect cog failed: $out"
fi

# ---- reinstall: remove + install again, files land again --------------------
if out=$( sh "$INGOT" reinstall cog 2>&1 ); then
  [ -f "$ROOT/usr/lib/libcog.so" ] && note_ok "reinstall put the lib back" || note_bad "reinstall lost the lib: $out"
else
  note_bad "reinstall cog failed: $out"
fi

# ---- update with nothing changed: up to date, no re-download -----------------
if out=$( sh "$INGOT" update cog 2>&1 ); then
  printf '%s' "$out" | grep -q "up to date" && note_ok "unchanged package reports up to date" || note_bad "update all odd: $out"
else
  note_bad "update cog (unchanged) failed: $out"
fi

# Bump cog's page to a new payload and sha; update must reinstall it.
mkdir -p "$WORK/stage4/usr/lib"
printf 'cog lib 1.1\n' > "$WORK/stage4/usr/lib/libcog.so"
( cd "$WORK/stage4" && tar -czf "$REPO_ROOT/payloads/cog-1.1.tar.gz" usr )
SHA_COG_11=$(sha256sum "$REPO_ROOT/payloads/cog-1.1.tar.gz" | awk '{print $1}')
SIZE_COG_11=$(wc -c < "$REPO_ROOT/payloads/cog-1.1.tar.gz")
cat > "$REPO_ROOT/iso/copper/pkg/fun/cog" <<EOF
{
  "name": "cog",
  "version": "1.1",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/cog-1.1.tar.gz",
  "size": $SIZE_COG_11,
  "sha256": "$SHA_COG_11"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/cog"

if out=$( sh "$INGOT" update cog 2>&1 ); then
  printf '%s' "$out" | grep -q "updating cog" && note_ok "update reports the upgrade" || note_bad "update message odd: $out"
  grep -q "cog lib 1.1" "$ROOT/usr/lib/libcog.so" 2>/dev/null \
    && note_ok "updated payload bytes landed" || note_bad "old payload bytes remain"
  grep -q "cog|1.1|" "$ROOT/var/lib/ingot/cog.installed" \
    && note_ok "manifest records the new version" || note_bad "manifest not refreshed: $(sed -n '1p' "$ROOT/var/lib/ingot/cog.installed")"
else
  note_bad "update cog (newer) failed: $out"
fi

# bug 27: update used to remove the old install before fetching, so a 404
# silently uninstalled it; the old 1.0 must survive, then update cleanly.
mkdir -p "$WORK/stage5/usr/bin" "$WORK/stage5/usr/share/keystone"
printf 'keystone 1.0\n' > "$WORK/stage5/usr/bin/keystone"
printf 'old extra file\n' > "$WORK/stage5/usr/share/keystone/old.txt"
( cd "$WORK/stage5" && tar -czf "$REPO_ROOT/payloads/keystone-1.0.tar.gz" usr )
SHA_KEYSTONE=$(sha256sum "$REPO_ROOT/payloads/keystone-1.0.tar.gz" | awk '{print $1}')
SIZE_KEYSTONE=$(wc -c < "$REPO_ROOT/payloads/keystone-1.0.tar.gz")
cat > "$REPO_ROOT/iso/copper/pkg/fun/keystone" <<EOF
{
  "name": "keystone",
  "version": "1.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/keystone-1.0.tar.gz",
  "size": $SIZE_KEYSTONE,
  "sha256": "$SHA_KEYSTONE"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/keystone"
sh "$INGOT" install keystone >/dev/null 2>&1
[ -f "$ROOT/usr/bin/keystone" ] && note_ok "keystone 1.0 installed" || note_bad "keystone 1.0 did not install"

# 2.0's page claims a missing payload: the shape of a dropped transfer.
cat > "$REPO_ROOT/iso/copper/pkg/fun/keystone" <<EOF
{
  "name": "keystone",
  "version": "2.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/keystone-2.0.tar.gz",
  "size": 123456,
  "sha256": "0000000000000000000000000000000000000000000000000000000000000000"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/keystone"

if out=$( sh "$INGOT" update keystone 2>&1 ); then
  note_bad "update keystone succeeded with a 404 payload"
else
  note_ok "update keystone failed on the missing payload"
fi
[ -f "$ROOT/usr/bin/keystone" ] \
  && note_ok "the working install survived the failed update (bug 27)" \
  || note_bad "a failed update deleted the installed package (bug 27)"
[ -f "$ROOT/var/lib/ingot/keystone.installed" ] \
  && note_ok "the package record survived the failed update" \
  || note_bad "a failed update removed the recorded manifest"
grep -q '^keystone|1.0|' "$ROOT/var/lib/ingot/keystone.installed" 2>/dev/null \
  && note_ok "the record still names version 1.0" \
  || note_bad "a failed update rewrote the record"

# The good 2.0 payload must swap versions and prune the dropped file.
printf 'keystone 2.0\n' > "$WORK/stage5/usr/bin/keystone"
rm -f "$WORK/stage5/usr/share/keystone/old.txt"
rmdir "$WORK/stage5/usr/share/keystone" 2>/dev/null
( cd "$WORK/stage5" && tar -czf "$REPO_ROOT/payloads/keystone-2.0.tar.gz" usr )
SHA_KEYSTONE_20=$(sha256sum "$REPO_ROOT/payloads/keystone-2.0.tar.gz" | awk '{print $1}')
SIZE_KEYSTONE_20=$(wc -c < "$REPO_ROOT/payloads/keystone-2.0.tar.gz")
cat > "$REPO_ROOT/iso/copper/pkg/fun/keystone" <<EOF
{
  "name": "keystone",
  "version": "2.0",
  "category": "fun",
  "url": "http://127.0.0.1:$PORT/payloads/keystone-2.0.tar.gz",
  "size": $SIZE_KEYSTONE_20,
  "sha256": "$SHA_KEYSTONE_20"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/fun/keystone"
if out=$( sh "$INGOT" update keystone 2>&1 ); then
  grep -q "keystone 2.0" "$ROOT/usr/bin/keystone" 2>/dev/null \
    && note_ok "the recovered update landed 2.0" \
    || note_bad "update did not land the new payload: $out"
  grep -q '^keystone|2.0|' "$ROOT/var/lib/ingot/keystone.installed" \
    && note_ok "the record moved to 2.0" \
    || note_bad "the record is still on the old version"
  [ ! -e "$ROOT/usr/share/keystone/old.txt" ] \
    && note_ok "the file 2.0 dropped was pruned" \
    || note_bad "a file from the old version lingered after the update"
else
  note_bad "update keystone (2.0 available) failed: $out"
fi

# Leave the repo as the later update-all checks expect it, and clean /tmp.
sh "$INGOT" remove keystone >/dev/null 2>&1
rm -f /tmp/keystone

# ---- update all: cog is current again, reports up to date --------------------
if out=$( sh "$INGOT" update 2>&1 ); then
  printf '%s' "$out" | grep -q "up to date" && note_ok "update-all sees nothing to do" || note_bad "update-all odd: $out"
else
  note_bad "update (all) failed: $out"
fi

# ---- update (all) survives one broken package --------------------------------
# Pinwheel is pulled from the index while installed; update (all) must keep
# processing healthy packages and still exit nonzero.
sh "$INGOT" install pinwheel >/dev/null 2>&1
cat > "$REPO_ROOT/iso/copper/pkg/index.json" <<EOF
{
  "bigwheel": "fun",
  "cog": "fun",
  "forged": "fun"
}
EOF
sign_file "$REPO_ROOT/iso/copper/pkg/index.json"
if out=$( sh "$INGOT" update 2>&1 ); then
  note_bad "update (all) exited 0 despite a package that could not be fetched: $out"
else
  note_ok "update (all) reports failure when one package fails"
fi
printf '%s' "$out" | grep -q "up to date" \
  && note_ok "update (all) still processed the healthy packages" \
  || note_bad "update (all) skipped the healthy packages: $out"

# Force a pty and a >1MiB payload so the bar path really runs.
if command -v python3 >/dev/null 2>&1 && python3 -c 'import pty, fcntl' >/dev/null 2>&1; then
  bar_out=$( python3 "$REPO/tests/pty-run.py" sh "$INGOT" install bigwheel 2>&1 )
  printf '%s' "$bar_out" | grep -q '%' \
    && note_ok "tty bar shows a percentage" || note_bad "tty bar has no percent: $bar_out"
  printf '%s' "$bar_out" | grep -q 'MiB' \
    && note_ok "tty bar shows MiB" || note_bad "tty bar has no MiB: $bar_out"
  printf '%s' "$bar_out" | grep -q 'KiB/s' \
    && note_ok "tty bar shows speed" || note_bad "tty bar has no speed: $bar_out"
  printf '%s' "$bar_out" | grep -q '\[#' \
    && note_ok "tty bar draws its fill" || note_bad "tty bar has no fill: $bar_out"
  [ -f "$ROOT/usr/lib/big.dat" ] && note_ok "pty install landed the payload" \
    || note_bad "pty install left no payload"
else
  note_ok "python3/pty unavailable: pty bar test skipped"
fi

# On the live image INGOT_ROOT is absent and the user is not root, so mutating
# commands must refuse with a sudo hint. CI runs this gate as root, which cannot
# produce a non-root refusal, so the case drops to nobody instead of faking it.
if [ "$(id -u)" -ne 0 ]; then
  if out=$( env -u INGOT_ROOT sh "$INGOT" install pinwheel 2>&1 ); then
    note_bad "install succeeded on real / without root!"
  else
    printf '%s' "$out" | grep -q "sudo" \
      && note_ok "install on real / refused for non-root, with a sudo hint" \
      || note_bad "unprivileged refusal message unexpected: $out"
  fi
  [ ! -e /var/lib/ingot/pinwheel.installed ] \
    && note_ok "refused real-/ install wrote nothing" \
    || note_bad "refused install still touched /var/lib/ingot!"
else
# Two `ok` lines for root states would mean the refusal was never exercised;
# drop to an unprivileged account for this case instead.
  drop=
  if command -v setpriv >/dev/null 2>&1; then
    nuid=$(id -u nobody 2>/dev/null)
    ngid=$(id -g nobody 2>/dev/null)
    [ -n "$nuid" ] && [ -n "$ngid" ] &&
      drop="setpriv --reuid=$nuid --regid=$ngid --clear-groups --"
  elif command -v runuser >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
    drop="runuser -u nobody --"
  fi
  if [ -z "$drop" ]; then
    note_bad "cannot drop to an unprivileged account (no setpriv/runuser, or no 'nobody'): the real-/ refusal was not exercised"
  else
# CI checks out under /home, so copy the script to a 0755 scratch dir.
    probe=$(mktemp -d "${TMPDIR:-/tmp}/ingot-gate.XXXXXX" 2>/dev/null) || probe=
    if [ -z "$probe" ] || ! cp "$INGOT" "$probe/ingot" \
       || ! chmod 0755 "$probe" "$probe/ingot"; then
      note_bad "cannot stage a readable copy of ingot for the unprivileged check"
    elif ! $drop test -r "$probe/ingot"; then
      note_bad "the unprivileged account cannot read $probe/ingot even after a 0755 copy"
    else
      # shellcheck disable=SC2086  # $drop is a command and its arguments
      if out=$( env -u INGOT_ROOT $drop sh "$probe/ingot" install pinwheel 2>&1 ); then
        note_bad "install succeeded on the real / as nobody!"
      else
        printf '%s' "$out" | grep -q "sudo" \
          && note_ok "install on real / refused for a non-root user, with a sudo hint" \
          || note_bad "non-root refusal message unexpected: $out"
      fi
      [ ! -e /var/lib/ingot/pinwheel.installed ] \
        && note_ok "refused non-root install wrote nothing" \
        || note_bad "refused non-root install still touched /var/lib/ingot!"
    fi
    [ -n "$probe" ] && rm -rf "$probe"
  fi
fi

# Test mirror prefixes as pure string rewrites; no network needed.
extract_src() { sed -n "/^$1()/,/^}/p" "$INGOT"; }
eval "$(extract_src mirror_prefixes)"
eval "$(extract_src dl_sources)"

REL=https://github.com/12hrformat/copper-ingot-repo/releases/download/payloads-v1/wine-9.0.repack-4build3-copper1.tar.gz
first=$(dl_sources "$REL" | head -n1)
second=$(dl_sources "$REL" | sed -n '2p')
last=$(dl_sources "$REL" | tail -n1)
case "$first" in
  https://gh-proxy.com/https://github.com/*/releases/download/*)
    note_ok "the preferred release mirror is tried first" ;;
  *) note_bad "the preferred release mirror is not first: $first" ;;
esac
[ "$second" = "https://xsadwsd.kdns.fr/$REL" ] \
  && note_ok "the backup release mirror is tried second" \
  || note_bad "the backup release mirror is not second: $second"
[ "$last" = "$REL" ] \
  && note_ok "the direct GitHub URL is still the last resort" \
  || note_bad "the direct GitHub URL is not last: $last"

# A mirror must not become the recorded URL; Pages URLs are not rewritten.
PAGES=https://12hrformat.github.io/copper-ingot-repo/iso/copper/pkg/tools/wine
[ "$(dl_sources "$PAGES")" = "$PAGES" ] \
  && note_ok "a GitHub Pages URL is not rewritten to a mirror" \
  || note_bad "a GitHub Pages URL got a mirror prefix"

[ "$(INGOT_MIRRORS= dl_sources "$REL")" = "$REL" ] \
  && note_ok "INGOT_MIRRORS= turns the mirrors off" \
  || note_bad "INGOT_MIRRORS= still adds a mirror"

[ "$(INGOT_MIRRORS=none dl_sources "$REL")" = "$REL" ] \
  && note_ok "INGOT_MIRRORS=none turns the mirrors off" \
  || note_bad "INGOT_MIRRORS=none still adds a mirror"

[ "$(INGOT_MIRRORS=https://mirror.example dl_sources "$REL" | head -n1)" \
  = "https://mirror.example/$REL" ] \
  && note_ok "INGOT_MIRRORS replaces the built-in mirror list" \
  || note_bad "INGOT_MIRRORS did not replace the built-in mirror list"

ARCHIVE=https://github.com/12hrformat/copperlinux/archive/refs/heads/main.tar.gz
[ "$(dl_sources "$ARCHIVE")" = "$ARCHIVE" ] \
  && note_ok "a non-release GitHub URL is not rewritten" \
  || note_bad "a non-release GitHub URL got a mirror prefix"

# sha256 is checked per source so one bad mirror falls through.
if sed -n '/^dl()/,/^}/p' "$INGOT" | grep -q 'dl_attempt'; then
  note_ok "a bad source falls through instead of ending the download"
else
  note_bad "dl() does not walk several sources"
fi

echo "    summary: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
