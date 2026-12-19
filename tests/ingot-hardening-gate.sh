#!/usr/bin/env bash
# Hardening regression gate for ingot:
# signed metadata trust anchor, HTTPS-only URLs, size caps, strict archive
# validation, staging confinement, destination-symlink refusal, and rollback
# on copy/commit failure. Runs the REAL shipped client against a scratch repo
# and scratch INGOT_ROOT; no root and no network beyond 127.0.0.1.
# Needs python3, wget, tar, openssl and sha256sum.
# Run: bash tests/ingot-hardening-gate.sh

set -u
unset INGOT_ALLOW_INSECURE_HTTP

REPO=$(cd "$(dirname "$0")/.." && pwd)
INGOT="$REPO/iso/rootfs-overlay/usr/bin/ingot"
[ -f "$INGOT" ] || { echo "ingot-hardening: $INGOT missing" >&2; exit 1; }
for tool in python3 wget tar openssl sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ingot-hardening: need $tool" >&2; exit 1; }
done
REAL_MV=$(command -v mv)
REAL_CP=$(command -v cp)
REAL_RM=$(command -v rm)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ingot-hardening.XXXXXX") || exit 1
PORT=$(( 28000 + ($$ % 7000) ))
PORT2=$(( PORT + 1 ))
REPO_ROOT="$WORK/repo"
PAGES="$REPO_ROOT/iso/copper/pkg/test"
PAYLOADS="$REPO_ROOT/payloads"
mkdir -p "$PAGES" "$PAYLOADS" "$WORK/roots" "$WORK/pristine"

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail + 1)); }

SRV=
SLOWSRV=
cleanup() {
  [ -n "$SRV" ] && kill "$SRV" 2>/dev/null
  [ -n "$SLOWSRV" ] && kill "$SLOWSRV" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# A server that accepts requests and stalls, to exercise the wall-clock cap.
cat > "$WORK/slowserver.py" <<'PY'
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(32)
while True:
    c, _ = s.accept()
    try:
        c.recv(4096)
        time.sleep(60)
    except Exception:
        pass
    finally:
        try:
            c.close()
        except Exception:
            pass
PY
python3 "$WORK/slowserver.py" "$PORT2" >/dev/null 2>&1 &
SLOWSRV=$!

# ---- throwaway signing keys and helpers -----------------------------------
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/key.pem" 2>/dev/null || exit 1
openssl pkey -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" 2>/dev/null || exit 1
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/wrong.pem" 2>/dev/null || exit 1
export INGOT_TEST_PUBKEY="$WORK/pub.pem"
sign_with() { # sign_with <key> <file>
  openssl dgst -sha256 -sign "$1" -out "$2.sig" "$2" 2>/dev/null
}
sign_file() { sign_with "$WORK/key.pem" "$1"; }

# ---- build good payloads --------------------------------------------------
mkdir -p "$WORK/stage/usr/bin"
printf '#!/bin/sh\necho valid\n' > "$WORK/stage/usr/bin/validtool"
chmod 0755 "$WORK/stage/usr/bin/validtool"
tar -czf "$PAYLOADS/validpkg.tar.gz" -C "$WORK/stage" usr

mkdir -p "$WORK/stage-sym/usr/bin"
printf 'from pkg\n' > "$WORK/stage-sym/usr/bin/frompkg"
tar -czf "$PAYLOADS/symlinkdest.tar.gz" -C "$WORK/stage-sym" usr

mkdir -p "$WORK/stage-ow/etc"
printf 'inside\n' > "$WORK/stage-ow/etc/target"
tar -czf "$PAYLOADS/overwrite.tar.gz" -C "$WORK/stage-ow" etc

mkdir -p "$WORK/stage-removelock/usr/bin"
printf 'remove me\n' > "$WORK/stage-removelock/usr/bin/removelock"
tar -czf "$PAYLOADS/removelock.tar.gz" -C "$WORK/stage-removelock" usr

# ---- craft malicious and ordered archives with python tarfile -------------
python3 - "$PAYLOADS" "$WORK" <<'PY'
import os, sys, tarfile, io
payloads, work = sys.argv[1], sys.argv[2]

def add(tf, name, data=b"", typ=tarfile.REGTYPE, mode=0o644, linkname="", devmajor=0, devminor=0):
    ti = tarfile.TarInfo(name)
    ti.type = typ
    ti.mode = mode
    ti.linkname = linkname
    ti.devmajor = devmajor
    ti.devminor = devminor
    if typ == tarfile.REGTYPE:
        ti.size = len(data)
        tf.addfile(ti, io.BytesIO(data))
    else:
        ti.size = 0
        tf.addfile(ti)

def new(name):
    return tarfile.open(os.path.join(payloads, name), "w:gz")

with new("abs.tar.gz") as tf:
    add(tf, os.path.join(work, "abs-escape"), b"abs\n")

with new("ups.tar.gz") as tf:
    add(tf, "../escape-ups", b"ups\n")

with new("symabs.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/ok", b"ok\n")
    add(tf, "usr/bin/abslink", typ=tarfile.SYMTYPE, mode=0o777, linkname="/etc/passwd")

with new("symrel.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/rellink", typ=tarfile.SYMTYPE, mode=0o777, linkname="../../../../etc/passwd")

with new("nestedlink.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/lib/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/lib/link", typ=tarfile.SYMTYPE, mode=0o777, linkname=".")
    add(tf, "usr/lib/link/pwn", b"pwn\n")

with new("hardlink.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/base", b"base\n")
    add(tf, "usr/bin/hard", typ=tarfile.LNKTYPE, linkname="usr/bin/base")

with new("fifo.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/fifo", typ=tarfile.FIFOTYPE)

with new("chardev.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/dev", typ=tarfile.CHRTYPE, devmajor=1, devminor=3)

with new("tabname.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/bad\tname", b"tab\n")

with new("newname.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/bad\nname", b"nl\n")

with new("dbpath.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "var/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "var/lib/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "var/lib/ingot/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "var/lib/ingot/evil", b"evil\n")

with new("dup.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/dup", b"one\n")
    add(tf, "usr/bin/dup", b"two\n")

with new("dotpkg.tar.gz") as tf:
    add(tf, "./", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "./usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "./usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "./usr/bin/dottool", b"dot\n")

with new("rollbackpkg.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/keep", b"new\n")
    add(tf, "usr/bin/zconflict", b"file\n")

with new("partialpkg.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/newone", b"fresh\n")
    add(tf, "usr/bin/zconflict", b"file\n")

with new("commitpkg.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/share/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/share/commitpkg/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/keep", b"new\n")
    add(tf, "usr/share/commitpkg/new.txt", b"new file\n")

with new("symlinkrestore.tar.gz") as tf:
    add(tf, "usr/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/", typ=tarfile.DIRTYPE, mode=0o755)
    add(tf, "usr/bin/link", typ=tarfile.SYMTYPE, mode=0o777, linkname="target")
    add(tf, "usr/bin/zconflict", b"file\n")
PY

# ---- signed pages and index ----------------------------------------------
publish_tar() { # publish_tar <name> <version> [extra-json-lines]
  local name=$1 version=$2 extra=${3:-}
  local tgz="$PAYLOADS/$name.tar.gz"
  local sha size
  sha=$(sha256sum "$tgz" | awk '{print $1}')
  size=$(wc -c < "$tgz")
  cat > "$PAGES/$name" <<EOF
{
  "name": "$name",
  "version": "$version",
  "category": "test",
  "url": "http://127.0.0.1:$PORT/payloads/$name.tar.gz",
  "size": $size,
  "sha256": "$sha"
$extra
}
EOF
  sign_file "$PAGES/$name"
}
publish_custom() { # publish_custom <name> <version> <url> <size> <sha> [depends]
  local name=$1 version=$2 url=$3 size=$4 sha=$5
  cat > "$PAGES/$name" <<EOF
{
  "name": "$name",
  "version": "$version",
  "category": "test",
  "url": "$url",
  "size": $size,
  "sha256": "$sha"
}
EOF
  sign_file "$PAGES/$name"
}
publish_broken() { # publish_broken <name> <version> <url> <size> <sha>
  cat > "$PAGES/$1" <<EOF
{
  "name": "$1",
  "version": "$2",
  "category": "test",
  "url": "$3",
  "size": $4,
  "sha256": "$5"
}
EOF
  sign_file "$PAGES/$1"
}

for p in validpkg symlinkdest overwrite abs ups symabs symrel nestedlink \
         hardlink fifo chardev tabname newname dbpath dup dotpkg \
         rollbackpkg partialpkg commitpkg symlinkrestore removelock; do
  publish_tar "$p" "1.0"
done

# Publish pages whose metadata itself violates install validation.
size_real=$(wc -c < "$PAYLOADS/validpkg.tar.gz")
sha_real=$(sha256sum "$PAYLOADS/validpkg.tar.gz" | awk '{print $1}')
publish_broken sizebad "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" "$((size_real + 1))" "$sha_real"

publish_broken sizehuge "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 4294967297 "$sha_real"
publish_broken leadzero "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 010 "$sha_real"
publish_broken sizezero "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 0 "$sha_real"
publish_broken urlhttp "1.0" "http://example.com/evil.tar.gz" 10 "$sha_real"
publish_broken badversion "1.0|evil" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 10 "$sha_real"
publish_broken badsha "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 10 "zzzz"
publish_broken baddep "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" 10 "$sha_real"
publish_broken badsize "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" "notanumber" "$sha_real"

# A served payload larger than the signed size must be cut off during transfer.
cp "$PAYLOADS/validpkg.tar.gz" "$PAYLOADS/overcap.tar.gz"
dd if=/dev/zero bs=1048576 count=4 >> "$PAYLOADS/overcap.tar.gz" 2>/dev/null
publish_broken overcap "1.0" "http://127.0.0.1:$PORT/payloads/overcap.tar.gz" "$size_real" "$sha_real"

# A metadata signature larger than MAX_SIG_BYTES must be refused before verify.
publish_broken bigsig "1.0" "http://127.0.0.1:$PORT/payloads/validpkg.tar.gz" "$size_real" "$sha_real"
dd if=/dev/zero bs=1024 count=9 >> "$PAGES/bigsig.sig" 2>/dev/null

# A metadata page pointing at a payload server that never responds.
publish_broken slowpkg "1.0" "http://127.0.0.1:$PORT2/slow.tar.gz" 10 "$sha_real"

# name/category mismatches with valid signatures.
cat > "$PAGES/namemismatch" <<EOF
{"name":"someoneelse","version":"1.0","category":"test","url":"http://127.0.0.1:$PORT/payloads/validpkg.tar.gz","size":10,"sha256":"$sha_real"}
EOF
sign_file "$PAGES/namemismatch"
cat > "$PAGES/badcategory" <<EOF
{"name":"badcategory","version":"1.0","category":"other","url":"http://127.0.0.1:$PORT/payloads/validpkg.tar.gz","size":10,"sha256":"$sha_real"}
EOF
sign_file "$PAGES/badcategory"

# baddep page needs the depends field.
cat > "$PAGES/baddep" <<EOF
{"name":"baddep","version":"1.0","category":"test","url":"http://127.0.0.1:$PORT/payloads/validpkg.tar.gz","size":10,"sha256":"$sha_real","depends":["../evil"]}
EOF
sign_file "$PAGES/baddep"

# Dependency cycle.
for c in cycle-a cycle-b; do
  other=$([ "$c" = cycle-a ] && echo cycle-b || echo cycle-a)
  cat > "$PAGES/$c" <<EOF
{"name":"$c","version":"1.0","category":"test","url":"http://127.0.0.1:$PORT/payloads/validpkg.tar.gz","size":10,"sha256":"$sha_real","depends":["$other"]}
EOF
  sign_file "$PAGES/$c"
done

names="validpkg symlinkdest overwrite abs ups symabs symrel nestedlink hardlink fifo chardev tabname newname dbpath dup dotpkg rollbackpkg partialpkg commitpkg symlinkrestore removelock sizebad sizehuge leadzero sizezero urlhttp badversion badsha baddep badsize overcap bigsig slowpkg namemismatch badcategory cycle-a cycle-b"
{
  printf '{\n'
  first=1
  for n in $names; do
    if [ "$first" = 1 ]; then first=0; else printf ',\n'; fi
    printf '  "%s": "test"' "$n"
  done
  printf '\n}\n'
} > "$REPO_ROOT/iso/copper/pkg/index.json"
sign_file "$REPO_ROOT/iso/copper/pkg/index.json"

# Pristine copies for restore after tamper tests.
cp -a "$PAGES" "$WORK/pristine/pages"
cp "$REPO_ROOT/iso/copper/pkg/index.json" "$WORK/pristine/index.json"
cp "$REPO_ROOT/iso/copper/pkg/index.json.sig" "$WORK/pristine/index.json.sig"

# ---- serve the repo -------------------------------------------------------
( cd "$REPO_ROOT" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
SRV=$!
up=
for i in $(seq 1 50); do
  if wget -q -O /dev/null "http://127.0.0.1:$PORT/iso/copper/pkg/index.json" 2>/dev/null; then
    up=1; break
  fi
  sleep 0.2
done
if [ -z "$up" ]; then
  echo "ingot-hardening: fake repo never came up" >&2
  exit 1
fi

REPO_URL="http://127.0.0.1:$PORT"

new_root() { # new_root <label> -> prints path
  local r="$WORK/roots/$1"
  rm -rf "$r"
  mkdir -p "$r"
  printf '%s\n' "$r"
}

run_root() { # run_root <root> <args...>
  local r=$1; shift
  INGOT_REPO="$REPO_URL" INGOT_ROOT="$r" sh "$INGOT" "$@"
}

no_stage_left() { # no_stage_left <root> <label>
  local r=$1 label=$2
  if find "$r" -maxdepth 1 \( -name '.ingot-stage.*' -o -name '.txn.*' \) -print -quit 2>/dev/null | grep -q . \
     || find "$r/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null | grep -q .; then
    bad "$2: staging/transaction directory cleaned" "$(find "$r" "$r/var/lib/ingot" -maxdepth 1 \( -name '.ingot-stage.*' -o -name '.txn.*' \) -print 2>/dev/null | tr '\n' ' ')"
  else
    ok "$2: staging/transaction directory cleaned"
  fi
}

# ---- URL validation unit checks (shipped valid_url) ----------------------
eval "$(sed -n '/^is_uint()/,/^}/p; /^valid_hostname()/,/^}/p; /^valid_port()/,/^}/p; /^valid_url()/,/^}/p' "$INGOT")"
if ( ROOT=/; valid_url "https://example.com/a/b" ) \
   && ( ROOT=/; ! valid_url "http://127.0.0.1:8080/x" ) \
   && ( ROOT=/; ! valid_url "http://example.com/x" ) \
   && ( ROOT=/scratch; valid_url "http://127.0.0.1:8080/x" ) \
   && ( ROOT=/scratch; valid_url "http://localhost:8080/x" ) \
   && ( ROOT=/scratch; ! valid_url "http://example.com/x" ) \
   && ( ROOT=/scratch; INGOT_ALLOW_INSECURE_HTTP=1; valid_url "http://example.com/x" ) \
   && ( ROOT=/; ! valid_url "https://user:pass@example.com/x" ) \
   && ( ROOT=/; ! valid_url "https://exa_mple.com/x" ) \
   && ( ROOT=/; ! valid_url "https://-bad.example/x" ) \
   && ( ROOT=/; ! valid_url "https://example.com/a b" ) \
   && ( ROOT=/; ! valid_url "ftp://example.com/x" ) \
   && ( ROOT=/; ! valid_url 'https://example.com/x?y=1' ) \
   && ( ROOT=/; ! valid_url "https://example.com:99999/x" ); then
  ok "URL validator: https-only on real root, loopback/override only in scratch roots"
else
  bad "URL validator: https-only on real root, loopback/override only in scratch roots"
fi

# ---- signed metadata trust ------------------------------------------------
R=$(new_root unsigned-index)
printf '\n' >> "$REPO_ROOT/iso/copper/pkg/index.json"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
cp "$WORK/pristine/index.json" "$REPO_ROOT/iso/copper/pkg/index.json"
cp "$WORK/pristine/index.json.sig" "$REPO_ROOT/iso/copper/pkg/index.json.sig"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "tampered index signature is refused"
else
  bad "tampered index signature is refused" "rc=$rc out=$out"
fi
[ ! -e "$R/usr/bin/validtool" ] && ok "tampered index installed nothing" || bad "tampered index installed nothing"

R=$(new_root wrong-index-key)
sign_with "$WORK/wrong.pem" "$REPO_ROOT/iso/copper/pkg/index.json"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
cp "$WORK/pristine/index.json.sig" "$REPO_ROOT/iso/copper/pkg/index.json.sig"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "index signed by a different key is refused"
else
  bad "index signed by a different key is refused" "rc=$rc out=$out"
fi

R=$(new_root tamper-page)
printf '\n' >> "$PAGES/validpkg"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
cp "$WORK/pristine/pages/validpkg" "$PAGES/validpkg"
cp "$WORK/pristine/pages/validpkg.sig" "$PAGES/validpkg.sig"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "tampered package page is refused"
else
  bad "tampered package page is refused" "rc=$rc out=$out"
fi

R=$(new_root wrong-page-key)
sign_with "$WORK/wrong.pem" "$PAGES/validpkg"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
cp "$WORK/pristine/pages/validpkg" "$PAGES/validpkg"
cp "$WORK/pristine/pages/validpkg.sig" "$PAGES/validpkg.sig"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "package page signed by a different key is refused"
else
  bad "package page signed by a different key is refused" "rc=$rc out=$out"
fi

R=$(new_root corrupt-sig)
cp "$PAGES/validpkg.sig" "$WORK/pristine/validpkg.sig.bak"
python3 - "$PAGES/validpkg.sig" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, 'rb').read())
b[-1] ^= 0xff
open(p, 'wb').write(b)
PY
out=$(run_root "$R" install validpkg 2>&1); rc=$?
cp "$WORK/pristine/validpkg.sig.bak" "$PAGES/validpkg.sig"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "corrupted page signature is refused"
else
  bad "corrupted page signature is refused" "rc=$rc out=$out"
fi

R=$(new_root no-test-override)
out=$(env -u INGOT_TEST_PUBKEY INGOT_REPO="$REPO_URL" INGOT_ROOT="$R" sh "$INGOT" install validpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature is missing or invalid'; then
  ok "without the test override the embedded release key is required"
else
  bad "without the test override the embedded release key is required" "rc=$rc out=$out"
fi

# ---- HTTPS-only repo URL --------------------------------------------------
R=$(new_root http-repo)
out=$(INGOT_REPO="http://example.com" INGOT_ROOT="$R" sh "$INGOT" install validpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'repo URL must be https'; then
  ok "non-loopback plain http repo URL is refused"
else
  bad "non-loopback plain http repo URL is refused" "rc=$rc out=$out"
fi
out=$(INGOT_REPO="https://user:pass@example.com" INGOT_ROOT="$R" sh "$INGOT" install validpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'repo URL must be https'; then
  ok "repo URL with embedded credentials is refused"
else
  bad "repo URL with embedded credentials is refused" "rc=$rc out=$out"
fi

# ---- metadata validation --------------------------------------------------
expect_refused() { # expect_refused <label> <pkg> <message-pattern>
  local label=$1 pkg=$2 pat=$3 r out rc
  r=$(new_root "$label")
  out=$(run_root "$r" install "$pkg" 2>&1); rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "$pat"; then
    ok "$label refused"
  else
    bad "$label refused" "rc=$rc out=$out"
  fi
  if [ ! -e "$r/var/lib/ingot/$pkg.installed" ] \
     && [ -z "$(find "$r" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ] \
     && [ ! -e "$r/var/lib/ingot/.lock" ] \
     && [ -z "$(find "$r/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
    ok "$label left no record, lock or staging"
  else
    bad "$label left no record, lock or staging"
  fi
}
expect_refused metadata-name-mismatch namemismatch "different package"
expect_refused metadata-category-mismatch badcategory "different category"
expect_refused metadata-bad-version badversion "invalid version"
expect_refused metadata-bad-sha badsha "no valid sha256"
expect_refused metadata-bad-dep baddep "invalid dependency"
expect_refused metadata-huge-size sizehuge "invalid size"
expect_refused metadata-leading-zero-size leadzero "invalid size"
expect_refused metadata-zero-size sizezero "invalid size"
expect_refused metadata-bad-size badsize "invalid size"
expect_refused metadata-http-payload urlhttp "usable https"
expect_refused payload-size-mismatch sizebad "size does not match"

R=$(new_root dep-cycle)
out=$(run_root "$R" install cycle-a 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'dependency nesting too deep'; then
  ok "dependency cycle is capped"
else
  bad "dependency cycle is capped" "rc=$rc out=${out: -300}"
fi
[ ! -e "$R/var/lib/ingot/cycle-a.installed" ] && [ ! -e "$R/var/lib/ingot/cycle-b.installed" ] \
  && ok "dependency cycle installed nothing" || bad "dependency cycle installed nothing"

# ---- good payload with ./ member prefixes normalizes ----------------------
R=$(new_root dotpkg)
if run_root "$R" install dotpkg >/dev/null 2>&1 \
   && [ -f "$R/usr/bin/dottool" ] \
   && grep -Fxq 'usr/bin/dottool' "$R/var/lib/ingot/dotpkg.installed" \
   && ! grep -q '^\./' "$R/var/lib/ingot/dotpkg.installed"; then
  ok "tar ./-prefixed members install with normalized manifest paths"
else
  bad "tar ./-prefixed members install with normalized manifest paths"
fi
if run_root "$R" remove dotpkg >/dev/null 2>&1 && [ ! -e "$R/usr/bin/dottool" ]; then
  ok "normalized manifest removes cleanly"
else
  bad "normalized manifest removes cleanly"
fi

# ---- malicious archives ---------------------------------------------------
for case in abs ups symabs symrel nestedlink hardlink fifo chardev tabname \
            newname dbpath dup; do
  R=$(new_root "tar-$case")
  out=$(run_root "$R" install "$case" 2>&1); rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'refus'; then
    ok "archive-$case is refused"
  else
    bad "archive-$case is refused" "rc=$rc out=$out"
  fi
  if [ ! -e "$R/var/lib/ingot/$case.installed" ] \
     && [ ! -e "$WORK/abs-escape" ] && [ ! -e "$WORK/roots/escape-ups" ] \
     && [ -z "$(find "$R" -path "$R/var/lib/ingot" -prune -o \( -type f -o -type l \) -print -quit 2>/dev/null)" ]; then
    ok "archive-$case installed nothing and escaped nothing"
  else
    bad "archive-$case installed nothing and escaped nothing"
  fi
  no_stage_left "$R" "archive-$case"
  [ ! -e "$R/var/lib/ingot/.lock" ] && ok "archive-$case released lock" || bad "archive-$case released lock"
done

# ---- destination symlink refusal -----------------------------------------
R=$(new_root dest-symlink-ancestor)
mkdir -p "$R/usr" "$WORK/outside-dest"
ln -s "$WORK/outside-dest" "$R/usr/bin"
out=$(run_root "$R" install symlinkdest 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'symlink'; then
  ok "install through a symlinked destination directory is refused"
else
  bad "install through a symlinked destination directory is refused" "rc=$rc out=$out"
fi
[ ! -e "$WORK/outside-dest/frompkg" ] \
  && ok "nothing was written through the destination symlink" \
  || bad "nothing was written through the destination symlink"
[ ! -e "$R/var/lib/ingot/symlinkdest.installed" ] \
  && ok "symlinked destination left no manifest" \
  || bad "symlinked destination left no manifest"
[ ! -e "$R/var/lib/ingot/.lock" ] \
  && ok "symlinked destination released lock" || bad "symlinked destination released lock"

R=$(new_root dest-symlink-file)
mkdir -p "$R/etc" "$WORK/outside-file"
printf 'outside\n' > "$WORK/outside-file/target"
ln -s "$WORK/outside-file/target" "$R/etc/target"
if run_root "$R" install overwrite >/dev/null 2>&1 \
   && [ ! -L "$R/etc/target" ] && [ -f "$R/etc/target" ] \
   && [ "$(cat "$R/etc/target")" = inside ] \
   && [ "$(cat "$WORK/outside-file/target")" = outside ]; then
  ok "replacing a destination symlink unlinks the link, not its target"
else
  bad "replacing a destination symlink unlinks the link, not its target"
fi

# ---- rollback when copy fails mid-transaction -----------------------------
R=$(new_root rollback-copy)
mkdir -p "$R/usr/bin/zconflict"
printf 'old\n' > "$R/usr/bin/keep"
printf 'keepdir\n' > "$R/usr/bin/zconflict/inside"
out=$(run_root "$R" install rollbackpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'rolling back'; then
  ok "failed copy triggers rollback"
else
  bad "failed copy triggers rollback" "rc=$rc out=$out"
fi
if [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old ] \
   && [ "$(cat "$R/usr/bin/zconflict/inside" 2>/dev/null)" = keepdir ] \
   && [ ! -e "$R/var/lib/ingot/rollbackpkg.installed" ]; then
  ok "rollback restored the overwritten file and kept the conflicting dir"
else
  bad "rollback restored the overwritten file and kept the conflicting dir" \
      "keep=$(cat "$R/usr/bin/keep" 2>/dev/null)"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] && ok "rollback released the lock" || bad "rollback released the lock"
no_stage_left "$R" "rollback-copy"
if [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "rollback removed its transaction directory"
else
  bad "rollback removed its transaction directory"
fi

# ---- rollback when manifest commit fails ----------------------------------
R=$(new_root rollback-commit)
mkdir -p "$R/usr/bin" "$WORK/failbin"
printf 'old\n' > "$R/usr/bin/keep"
cat > "$WORK/failbin/mv" <<EOF
#!/bin/sh
for last; do :; done
case "\$last" in
  *.installed) exit 1 ;;
esac
exec "$REAL_MV" "\$@"
EOF
chmod +x "$WORK/failbin/mv"
out=$(PATH="$WORK/failbin:$PATH" run_root "$R" install commitpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'could not commit'; then
  ok "failed manifest commit is reported"
else
  bad "failed manifest commit is reported" "rc=$rc out=$out"
fi
if [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old ] \
   && [ ! -e "$R/usr/share/commitpkg/new.txt" ] \
   && [ ! -e "$R/var/lib/ingot/commitpkg.installed" ]; then
  ok "failed manifest commit rolls back copied and overwritten files"
else
  bad "failed manifest commit rolls back copied and overwritten files" \
      "keep=$(cat "$R/usr/bin/keep" 2>/dev/null) new=$(ls "$R/usr/share/commitpkg" 2>/dev/null)"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] && ok "failed commit released the lock" || bad "failed commit released the lock"
if [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ] \
   && [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "failed commit cleaned staging and transaction state"
else
  bad "failed commit cleaned staging and transaction state"
fi

# ---- partial copy removes a newly created destination ---------------------
R=$(new_root partial-copy)
mkdir -p "$R/usr/bin/zconflict"
printf 'keepdir\n' > "$R/usr/bin/zconflict/inside"
out=$(run_root "$R" install partialpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$R/usr/bin/newone" ] \
   && [ "$(cat "$R/usr/bin/zconflict/inside" 2>/dev/null)" = keepdir ] \
   && [ ! -e "$R/var/lib/ingot/partialpkg.installed" ]; then
  ok "partial copy rolled back its recorded destination"
else
  bad "partial copy rolled back its recorded destination" \
      "rc=$rc newone=$(test -e "$R/usr/bin/newone" && echo present) out=$out"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] \
  && ok "partial copy rollback released the lock" \
  || bad "partial copy rollback released the lock"
if [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "partial copy rollback cleaned transaction state"
else
  bad "partial copy rollback cleaned transaction state"
fi

# ---- failed rollback keeps its recovery workspace --------------------------
R=$(new_root rollback-preserve)
mkdir -p "$R/usr/bin/zconflict" "$WORK/failrestore-bin"
printf 'old\n' > "$R/usr/bin/keep"
printf 'keepdir\n' > "$R/usr/bin/zconflict/inside"
cat > "$WORK/failrestore-bin/mv" <<EOF
#!/bin/sh
for last; do :; done
case "\$last" in
  */usr/bin/keep) exit 1 ;;
esac
exec "$REAL_MV" "\$@"
EOF
chmod +x "$WORK/failrestore-bin/mv"
out=$(PATH="$WORK/failrestore-bin:$PATH" run_root "$R" install rollbackpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'rollback incomplete' \
   && printf '%s' "$out" | grep -q 'recovery data kept in'; then
  ok "incomplete rollback is reported and keeps the workspace"
else
  bad "incomplete rollback is reported and keeps the workspace" "rc=$rc out=$out"
fi
txn=$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)
if [ -n "$txn" ] && grep -Rqs '^old$' "$txn"/old.* 2>/dev/null; then
  ok "recovery backup survives the failed rollback"
else
  bad "recovery backup survives the failed rollback" "txn=${txn:-missing}"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] \
  && ok "failed rollback released the lock" \
  || bad "failed rollback released the lock"
if [ ! -e "$R/var/lib/ingot/rollbackpkg.installed" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "failed rollback left no record or staging"
else
  bad "failed rollback left no record or staging"
fi

# ---- signal during copy rolls back -----------------------------------------
R=$(new_root signal-copy)
mkdir -p "$R/usr/bin" "$WORK/sigcopy-bin"
printf 'old\n' > "$R/usr/bin/keep"
cat > "$WORK/sigcopy-bin/cp" <<EOF
#!/bin/sh
"$REAL_CP" "\$@" || exit \$?
case "\$2" in
  */usr/bin/keep) kill -TERM "\$PPID" 2>/dev/null || : ;;
esac
exit 0
EOF
chmod +x "$WORK/sigcopy-bin/cp"
out=$(PATH="$WORK/sigcopy-bin:$PATH" run_root "$R" install commitpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'install interrupted; rolling back'; then
  ok "signal during copy triggers rollback"
else
  bad "signal during copy triggers rollback" "rc=$rc out=$out"
fi
if [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old ] \
   && [ ! -e "$R/usr/share/commitpkg/new.txt" ] \
   && [ ! -e "$R/var/lib/ingot/commitpkg.installed" ]; then
  ok "signal during copy restored the old tree"
else
  bad "signal during copy restored the old tree" \
      "keep=$(cat "$R/usr/bin/keep" 2>/dev/null) out=$out"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] \
  && ok "signal during copy released the lock" \
  || bad "signal during copy released the lock"
if [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "signal during copy cleaned transaction state"
else
  bad "signal during copy cleaned transaction state"
fi

# ---- signal after the record rename keeps the installed tree --------------
R=$(new_root signal-commit)
mkdir -p "$R/usr/bin" "$WORK/sigcommit-bin"
printf 'old\n' > "$R/usr/bin/keep"
cat > "$WORK/sigcommit-bin/mv" <<EOF
#!/bin/sh
"$REAL_MV" "\$@" || exit \$?
for last; do :; done
case "\$last" in
  *.installed) kill -TERM "\$PPID" 2>/dev/null || : ;;
esac
exit 0
EOF
chmod +x "$WORK/sigcommit-bin/mv"
out=$(PATH="$WORK/sigcommit-bin:$PATH" run_root "$R" install commitpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'package record committed; installed files kept'; then
  ok "signal after rename keeps the committed tree"
else
  bad "signal after rename keeps the committed tree" "rc=$rc out=$out"
fi
if [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = new ] \
   && [ "$(cat "$R/usr/share/commitpkg/new.txt" 2>/dev/null)" = 'new file' ] \
   && [ -f "$R/var/lib/ingot/commitpkg.installed" ]; then
  ok "committed files and record survive the signal"
else
  bad "committed files and record survive the signal"
fi
[ ! -e "$R/var/lib/ingot/.lock" ] \
  && ok "post-rename signal released the lock" \
  || bad "post-rename signal released the lock"
if [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "post-rename signal cleaned transaction state"
else
  bad "post-rename signal cleaned transaction state"
fi

# ---- forced-install snapshot happens under the manifest lock ---------------
if awk '/^cmd_install\(\)/,/^}/' "$INGOT" | awk '
  /acquire_lock/ { lock = NR }
  /old\.manifest/ { snap = NR }
  END { exit (lock && snap && snap > lock) ? 0 : 1 }' \
   && ! grep -q 'make_tmp "ingot-\$name-old"' "$INGOT"; then
  ok "forced-install snapshot is taken inside the locked workspace"
else
  bad "forced-install snapshot is taken inside the locked workspace"
fi

# ---- recovery of an interrupted transaction on the next locked command -----
R=$(new_root rollback-preserved-recover)
mkdir -p "$R/usr/bin/zconflict" "$WORK/failrestore2-bin"
printf 'old\n' > "$R/usr/bin/keep"
printf 'keepdir\n' > "$R/usr/bin/zconflict/inside"
cat > "$WORK/failrestore2-bin/mv" <<EOF
#!/bin/sh
for last; do :; done
case "\$last" in
  */usr/bin/keep) exit 1 ;;
esac
exec "$REAL_MV" "\$@"
EOF
chmod +x "$WORK/failrestore2-bin/mv"
out=$(PATH="$WORK/failrestore2-bin:$PATH" run_root "$R" install rollbackpkg 2>&1); rc=$?
txn=$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)
out2=$(run_root "$R" install validpkg 2>&1); rc2=$?
if [ "$rc" -ne 0 ] && [ -n "$txn" ] && [ "$rc2" -eq 0 ] \
   && printf '%s' "$out2" | grep -q 'recovering interrupted transaction' \
   && [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old ] \
   && [ "$(cat "$R/usr/bin/zconflict/inside" 2>/dev/null)" = keepdir ] \
   && [ -f "$R/usr/bin/validtool" ] \
   && [ ! -e "$R/var/lib/ingot/rollbackpkg.installed" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ] \
   && [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "next locked command recovers a preserved interrupted transaction"
else
  bad "next locked command recovers a preserved interrupted transaction" "rc=$rc rc2=$rc2 out=$out2 txn=$txn"
fi

# ---- rollback restores a displaced relative symlink ------------------------
R=$(new_root rollback-symlink)
mkdir -p "$R/usr/bin/zconflict"
printf 'target-original\n' > "$R/usr/bin/target"
ln -s target "$R/usr/bin/link"
printf 'keepdir\n' > "$R/usr/bin/zconflict/inside"
out=$(run_root "$R" install symlinkrestore 2>&1); rc=$?
if [ "$rc" -ne 0 ] \
   && [ -L "$R/usr/bin/link" ] \
   && [ "$(readlink "$R/usr/bin/link")" = target ] \
   && [ "$(cat "$R/usr/bin/target")" = target-original ] \
   && [ "$(cat "$R/usr/bin/zconflict/inside")" = keepdir ] \
   && [ ! -e "$R/var/lib/ingot/symlinkrestore.installed" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ] \
   && [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "rollback restores a displaced relative symlink"
else
  bad "rollback restores a displaced relative symlink" "rc=$rc out=$out link=$(readlink "$R/usr/bin/link" 2>/dev/null)"
fi

# Shared dead-owner lock setup for crash-recovery cases.
dead_pid=999999
while [ -d "/proc/$dead_pid" ]; do dead_pid=$((dead_pid - 1)); done
make_dead_lock() { # make_dead_lock <man-dir>
  mkdir -m 0700 "$1/.lock"
  printf 'pid=%s\nstart=1\n' "$dead_pid" > "$1/.lock/owner"
}
dummy_sha=$(printf '0%.0s' $(seq 1 64))

# ---- stale lock: interrupted uncommitted copy is rolled back ---------------
R=$(new_root stale-uncommitted)
MAN_R="$R/var/lib/ingot"
mkdir -p "$MAN_R" "$R/usr/bin" "$R/usr/crashdir"
TXN="$MAN_R/.txn.crashed"
mkdir -m 0700 "$TXN"
{
  printf 'begin\tvalidpkg\n'
  printf 'newdir\tusr/crashdir\n'
  printf 'newdir-created\tusr/crashdir\n'
  printf 'backup\tusr/bin/keep\told.1\n'
  printf 'copy\tusr/bin/keep\n'
  printf 'copy\tusr/bin/fresh\n'
} > "$TXN/journal"
printf 'old-crash\n' > "$TXN/old.1"
printf 'new-crash\n' > "$R/usr/bin/keep"
printf 'new-fresh\n' > "$R/usr/bin/fresh"
make_dead_lock "$MAN_R"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'recovering interrupted transaction' \
   && [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old-crash ] \
   && [ ! -e "$R/usr/bin/fresh" ] \
   && [ ! -e "$R/usr/crashdir" ] \
   && [ -f "$R/usr/bin/validtool" ] \
   && [ ! -e "$MAN_R/.lock" ] \
   && [ -z "$(find "$MAN_R" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "stale lock with an uncommitted journal is recovered by rollback"
else
  bad "stale lock with an uncommitted journal is recovered by rollback" "rc=$rc out=$out keep=$(cat "$R/usr/bin/keep" 2>/dev/null)"
fi

# ---- stale lock: published inode is recognized and pruned ------------------
R=$(new_root stale-committed)
MAN_R="$R/var/lib/ingot"
mkdir -p "$MAN_R" "$R/usr/bin"
printf 'commitcrash|1.0|http://example.invalid/x|%s\nusr/bin/kept\n' "$dummy_sha" > "$MAN_R/commitcrash.installed"
printf 'newkept\n' > "$R/usr/bin/kept"
printf 'oldprune\n' > "$R/usr/bin/oldfile"
TXN="$MAN_R/.txn.committedcrash"
mkdir -m 0700 "$TXN"
printf 'commitcrash|1.0|http://example.invalid/x|%s\nusr/bin/oldfile\n' "$dummy_sha" > "$TXN/old.manifest"
txn_sha=$(sha256sum "$MAN_R/commitcrash.installed" | awk '{print $1}')
txn_ino=$(ls -di "$MAN_R/commitcrash.installed" | awk '{print $1}')
{
  printf 'begin\tcommitcrash\n'
  printf 'publish\tcommitcrash\t%s\t%s\n' "$txn_sha" "$txn_ino"
} > "$TXN/journal"
make_dead_lock "$MAN_R"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'finalized committed transaction' \
   && [ ! -e "$R/usr/bin/oldfile" ] \
   && [ "$(cat "$R/usr/bin/kept" 2>/dev/null)" = newkept ] \
   && [ -f "$MAN_R/commitcrash.installed" ] \
   && [ -f "$R/usr/bin/validtool" ] \
   && [ ! -e "$MAN_R/.lock" ] \
   && [ -z "$(find "$MAN_R" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "stale lock with a published inode finalizes the committed transaction"
else
  bad "stale lock with a published inode finalizes the committed transaction" "rc=$rc out=$out"
fi

# ---- identical old/new manifest bytes are not mistaken for publication -----
R=$(new_root stale-same-digest)
MAN_R="$R/var/lib/ingot"
mkdir -p "$MAN_R" "$R/usr/bin"
printf 'samedigest|1.0|http://example.invalid/x|%s\nusr/bin/keep\n' "$dummy_sha" > "$MAN_R/samedigest.installed"
TXN="$MAN_R/.txn.samedigest"
mkdir -m 0700 "$TXN"
printf 'samedigest|1.0|http://example.invalid/x|%s\nusr/bin/keep\n' "$dummy_sha" > "$TXN/manifest.new"
printf 'old-original\n' > "$TXN/old.1"
printf 'partial-new\n' > "$R/usr/bin/keep"
txn_sha=$(sha256sum "$TXN/manifest.new" | awk '{print $1}')
txn_ino=$(ls -di "$TXN/manifest.new" | awk '{print $1}')
{
  printf 'begin\tsamedigest\n'
  printf 'backup\tusr/bin/keep\told.1\n'
  printf 'copy\tusr/bin/keep\n'
  printf 'publish\tsamedigest\t%s\t%s\n' "$txn_sha" "$txn_ino"
} > "$TXN/journal"
make_dead_lock "$MAN_R"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'recovering interrupted transaction' \
   && ! printf '%s' "$out" | grep -q 'finalized committed transaction' \
   && [ "$(cat "$R/usr/bin/keep" 2>/dev/null)" = old-original ] \
   && [ -f "$MAN_R/samedigest.installed" ] \
   && [ -f "$R/usr/bin/validtool" ] \
   && [ -z "$(find "$MAN_R" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "same-digest old record is not mistaken for a committed publication"
else
  bad "same-digest old record is not mistaken for a committed publication" "rc=$rc out=$out keep=$(cat "$R/usr/bin/keep" 2>/dev/null)"
fi

# ---- fresh workspace never reuses or deletes an existing .txn entry --------
R=$(new_root preserve-foreign-workspace)
mkdir -p "$R/var/lib/ingot/.txn.foreign"
printf 'precious\n' > "$R/var/lib/ingot/.txn.foreign/old.1"
out=$(run_root "$R" install validpkg 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$R/var/lib/ingot/.txn.foreign/old.1" 2>/dev/null)" = precious ] \
   && [ -f "$R/usr/bin/validtool" ]; then
  ok "fresh transaction workspace leaves an existing recovery workspace untouched"
else
  bad "fresh transaction workspace leaves an existing recovery workspace untouched" "rc=$rc out=$out"
fi

# ---- removal holds the manifest lock across unlink and record removal ------
R=$(new_root remove-holds-lock)
if run_root "$R" install removelock >/dev/null 2>&1; then
  mkdir -p "$WORK/lockcheck-bin"
  cat > "$WORK/lockcheck-bin/rm" <<EOF
#!/bin/sh
if [ -f "$R/var/lib/ingot/.lock/owner" ]; then
  : > "$WORK/remove-lock-seen"
fi
exec "$REAL_RM" "\$@"
EOF
  chmod +x "$WORK/lockcheck-bin/rm"
  rm -f "$WORK/remove-lock-seen"
  out=$(PATH="$WORK/lockcheck-bin:$PATH" run_root "$R" remove removelock 2>&1); rc=$?
  if [ "$rc" -eq 0 ] && [ -f "$WORK/remove-lock-seen" ] \
     && [ ! -e "$R/usr/bin/removelock" ] \
     && [ ! -e "$R/var/lib/ingot/removelock.installed" ] \
     && [ ! -e "$R/var/lib/ingot/.lock" ]; then
    ok "removal holds the manifest lock until the record is gone"
  else
    bad "removal holds the manifest lock until the record is gone" "rc=$rc out=$out"
  fi
else
  bad "removal holds the manifest lock until the record is gone" "removelock install failed"
fi
if awk '/^cmd_remove\(\)/,/^}/' "$INGOT" | awk '
  /acquire_lock/ { lock = NR }
  /validate_manifest/ { readmf = NR }
  END { exit (lock && readmf && readmf > lock) ? 0 : 1 }'; then
  ok "cmd_remove acquires the lock before validating the record"
else
  bad "cmd_remove acquires the lock before validating the record"
fi

# ---- download byte limits, signature limit, and wall-clock cap -------------
R=$(new_root download-cap)
mkdir -p "$R/tmp"
out=$(INGOT_REPO="$REPO_URL" INGOT_ROOT="$R" TMPDIR="$R/tmp" sh "$INGOT" install overcap 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'byte limit' \
   && [ ! -e "$R/usr/bin/validtool" ] \
   && [ ! -e "$R/var/lib/ingot/overcap.installed" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ] \
   && [ -z "$(find "$R/tmp" -name 'ingot-payload.*' -print -quit 2>/dev/null)" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "oversized payload is cut off at the signed size and cleaned up"
else
  bad "oversized payload is cut off at the signed size and cleaned up" "rc=$rc out=${out: -300}"
fi

R=$(new_root signature-cap)
out=$(run_root "$R" install bigsig 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unexpected size' \
   && [ ! -e "$R/usr/bin/validtool" ] \
   && [ ! -e "$R/var/lib/ingot/bigsig.installed" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ] \
   && [ -z "$(find "$R/var/lib/ingot" -maxdepth 1 -name '.txn.*' -print -quit 2>/dev/null)" ]; then
  ok "oversized metadata signature is refused before verification"
else
  bad "oversized metadata signature is refused before verification" "rc=$rc out=${out: -300}"
fi

R=$(new_root download-timeout)
out=$(INGOT_DOWNLOAD_TIMEOUT=1 INGOT_REPO="$REPO_URL" INGOT_ROOT="$R" sh "$INGOT" install slowpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'timed out after 1s' \
   && [ ! -e "$R/var/lib/ingot/slowpkg.installed" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ] \
   && [ -z "$(find "$R" -maxdepth 1 -name '.ingot-stage.*' -print -quit 2>/dev/null)" ]; then
  ok "stalled download is stopped at the wall-clock limit"
else
  bad "stalled download is stopped at the wall-clock limit" "rc=$rc out=${out: -300}"
fi

# ---- index command prints only the verified JSON ---------------------------
R=$(new_root index-command)
out=$(run_root "$R" index 2>"$WORK/index.err"); rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$(cat "$REPO_ROOT/iso/copper/pkg/index.json")" ] \
   && [ ! -e "$R/var/lib/ingot/.lock" ]; then
  ok "index command prints the verified package index JSON"
else
  bad "index command prints the verified package index JSON" "rc=$rc out=${out:0:120} err=$(cat "$WORK/index.err")"
fi
cp "$REPO_ROOT/iso/copper/pkg/index.json" "$WORK/pristine/index.json"
cp "$REPO_ROOT/iso/copper/pkg/index.json.sig" "$WORK/pristine/index.json.sig"
printf '\n' >> "$REPO_ROOT/iso/copper/pkg/index.json"
out=$(run_root "$R" index 2>"$WORK/index-tamper.err"); rc=$?
if [ "$rc" -ne 0 ] && [ -z "$out" ] \
   && grep -q 'signature is missing or invalid' "$WORK/index-tamper.err"; then
  ok "index command refuses a tampered index signature"
else
  bad "index command refuses a tampered index signature" "rc=$rc out=$out err=$(cat "$WORK/index-tamper.err")"
fi
cp "$WORK/pristine/index.json" "$REPO_ROOT/iso/copper/pkg/index.json"
cp "$WORK/pristine/index.json.sig" "$REPO_ROOT/iso/copper/pkg/index.json.sig"

# ---- metadata size cap (last: replaces the index) -------------------------
python3 - "$REPO_ROOT/iso/copper/pkg/index.json" <<'PY'
import sys
p = sys.argv[1]
pad = " " * (1048576 + 2048)
open(p, "w").write('{"validpkg": "test"' + pad + '}\n')
PY
sign_file "$REPO_ROOT/iso/copper/pkg/index.json"
R=$(new_root huge-index)
out=$(run_root "$R" install validpkg 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'empty or too large'; then
  ok "oversized index metadata is refused"
else
  bad "oversized index metadata is refused" "rc=$rc out=${out: -200}"
fi

echo
echo "ingot-hardening summary: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
