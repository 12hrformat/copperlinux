#!/usr/bin/env bash
# Resolve an upstream Linux kernel release without hardcoding any version.
#
# kernel.org publishes https://www.kernel.org/releases.json (current releases,
# EOL status, source URLs) and a PGP-signed sha256sums.asc beside every tarball.
# The manifest signature is checked with gpgv against the pinned kernel.org
# checksum autosigner key (iso/kernel-autosigner.gpg), so a compromised mirror
# or JSON response cannot substitute tarball bytes.
#
# iso/kernel.lock is the generated, reviewed record of the last resolution:
# builds read it so every stage uses the same kernel and offline builds work.
# .github/workflows/kernel-bump.yml refreshes it automatically as upstream stable
# releases advance. Nothing in the build scripts hardcodes a kernel version.
#
# Usage:
#   kernel-release.sh --from-lock                # print the locked resolution
#   kernel-release.sh --update-lock [options]    # resolve live, update lock
#   kernel-release.sh [options]                  # resolve live, print only
#   options: --version X.Y.Z  --series X.Y
#
# Output: "<version> <source-url> <sha256> <released-date>"

set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
LOCK="$ROOT/kernel.lock"
KEYRING="$ROOT/kernel-autosigner.gpg"
FPR="B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1"
RELEASES_URL="https://www.kernel.org/releases.json"
KORG_CDN="https://cdn.kernel.org/pub/linux/kernel"

die() { echo "kernel-release: $*" >&2; exit 1; }

TMPDIRS=()
mktmp() {
  local d
  d=$(mktemp -d) || die "could not create temp dir"
  TMPDIRS+=("$d")
  printf '%s\n' "$d"
}
trap 'if [ ${#TMPDIRS[@]} -gt 0 ]; then rm -rf "${TMPDIRS[@]}"; fi' EXIT

version_ok() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
}

# Fetch an HTTPS resource into a file using build.sh's downloader.
get_https() { # get_https <url> <dest>
  local url="$1" dest="$2"
  case "$url" in
    https://*) ;;
    *) die "refusing non-HTTPS URL: $url" ;;
  esac
  local cmd=(wget -q -t 1 -T 60 --connect-timeout=20 -O "$dest" "$url")
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=10 120 "${cmd[@]}" || die "download failed: $url"
  else
    "${cmd[@]}" || die "download failed: $url"
  fi
  [ -s "$dest" ] || die "empty response from $url"
}

# Pick the highest non-EOL stable release (or an exact --version / --series) from
# kernel.org's releases.json. The source URL must be the canonical CDN path for
# that version; a JSON response pointing elsewhere is rejected.
choose_release() { # choose_release <json-file> <version> <series>
  local json="$1" want_ver="$2" want_series="$3"
  python3 - "$json" "$want_ver" "$want_series" "$KORG_CDN" <<'PY'
import json, re, sys
path, want_ver, want_series, cdn = sys.argv[1:5]
try:
    data = json.load(open(path, encoding="utf-8"))
except Exception as e:
    sys.exit(f"invalid releases.json: {e}")

def key(ver):
    return tuple(int(p) for p in ver.split("."))

candidates = []
for rel in data.get("releases", []):
    ver = rel.get("version")
    src = rel.get("source")
    if not isinstance(ver, str) or not re.fullmatch(r"[0-9]+\.[0-9]+(\.[0-9]+)?", ver):
        continue
    if not isinstance(src, str) or not src.startswith("https://"):
        continue
    if want_ver:
        if ver != want_ver:
            continue
    else:
        if rel.get("moniker") != "stable" or rel.get("iseol"):
            continue
        if want_series and not ver.startswith(want_series + "."):
            continue
    major = ver.split(".")[0]
    canonical = f"{cdn}/v{major}.x/linux-{ver}.tar.xz"
    if src != canonical:
        sys.exit(f"releases.json source for {ver} is not the canonical CDN URL: {src}")
    date = rel.get("released", {}).get("isodate")
    if not isinstance(date, str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", date):
        sys.exit(f"releases.json has no release date for {ver}")
    candidates.append((key(ver), ver, src, date))

if not candidates:
    sys.exit("no matching active kernel release in releases.json")
candidates.sort(reverse=True)
_, ver, src, date = candidates[0]
print(f"{ver}\t{src}\t{date}")
PY
}

# Authenticate sha256sums.asc with gpgv and pull the exact tarball digest out
# of the signed text. gpgv's exit status alone is not enough: require VALIDSIG
# with our pinned autosigner fingerprint and exactly one digest line.
verify_signed_hash() { # verify_signed_hash <manifest> <version> -> sha256
  local manifest="$1" ver="$2" tmp status text digest lines
  [ -r "$KEYRING" ] || die "missing kernel autosigner keyring: $KEYRING"
  command -v gpgv >/dev/null 2>&1 || die "gpgv is required to verify kernel.org checksums"
  tmp=$(mktmp)
  status="$tmp/status"
  text="$tmp/manifest.txt"
  gpgv --keyring "$KEYRING" --status-fd 1 --output "$text" "$manifest" >"$status" 2>"$tmp/err" || \
    die "bad kernel.org manifest signature: $(tr '\n' ' ' < "$tmp/err")"
  awk -v fpr="$FPR" '
      $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $3 == fpr { ok = 1 }
      END { exit !ok }
  ' "$status" || die "manifest was not signed by kernel autosigner $FPR"
  lines=$(awk -v name="linux-$ver.tar.xz" '
      $2 == name && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ { print $1 }
  ' "$text")
  digest=$(printf '%s\n' "$lines" | sed -n '1p')
  [ -n "$digest" ] || die "signed manifest has no SHA-256 for linux-$ver.tar.xz"
  [ "$(printf '%s\n' "$lines" | wc -l)" -eq 1 ] || \
    die "signed manifest has conflicting SHA-256 lines for linux-$ver.tar.xz"
  printf '%s\n' "$digest"
}

lock_fields() { # lock_fields <lock-file> -> "<ver> <url> <sha256> <date>"
  local file="$1" line n=0 ver url sha date major
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    n=$((n + 1))
    [ "$n" -eq 1 ] || die "lock file has more than one release line: $file"
    read -r ver url sha date extra <<EOF
$line
EOF
    [ -z "${extra:-}" ] || die "malformed lock line in $file"
    version_ok "$ver" || die "malformed version in $file: $ver"
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "malformed SHA-256 in $file: $sha"
    [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "malformed date in $file: $date"
    major=${ver%%.*}
    [ "$url" = "$KORG_CDN/v$major.x/linux-$ver.tar.xz" ] || \
      die "lock URL does not match kernel.org CDN for $ver: $url"
    printf '%s %s %s %s\n' "$ver" "$url" "$sha" "$date"
    return 0
  done < "$file"
  die "no release line in $file"
}

write_lock() { # write_lock <ver> <url> <sha256> <date>
  local tmp
  tmp="$(dirname "$LOCK")/.kernel.lock.$$"
  cat > "$tmp" <<EOF
# Generated by iso/kernel-release.sh --update-lock; do not edit by hand.
# Latest non-EOL stable release from $RELEASES_URL; SHA-256 from
# kernel.org's PGP-signed sha256sums.asc (autosigner $FPR).
$1 $2 $3 $4
EOF
  mv -f "$tmp" "$LOCK"
}

resolve_live() { # resolve_live <version> <series> -> "<ver> <url> <sha256> <date>"
  local want_ver="$1" want_series="$2"
  local tmp ver url date major manifest sha
  [ -n "$want_ver" ] && ! version_ok "$want_ver" && die "malformed --version: $want_ver"
  [ -n "$want_series" ] && [[ ! "$want_series" =~ ^[0-9]+\.[0-9]+$ ]] && \
    die "malformed --series: $want_series"
  command -v python3 >/dev/null 2>&1 || die "python3 is required to parse releases.json"
  tmp=$(mktmp)
  get_https "$RELEASES_URL" "$tmp/releases.json"
  chosen=$(choose_release "$tmp/releases.json" "$want_ver" "$want_series")
  IFS=$'\t' read -r ver url date <<< "$chosen"
  major=${ver%%.*}
  manifest="$KORG_CDN/v$major.x/sha256sums.asc"
  get_https "$manifest" "$tmp/sha256sums.asc"
  sha=$(verify_signed_hash "$tmp/sha256sums.asc" "$ver")
  printf '%s %s %s %s\n' "$ver" "$url" "$sha" "$date"
}

main() {
  local mode=resolve want_ver="" want_series="" fields cur
  while [ $# -gt 0 ]; do
    case "$1" in
      --from-lock)   mode=lock ;;
      --update-lock) mode=update ;;
      --version)     [ $# -ge 2 ] || die "--version needs an argument"; want_ver="$2"; shift ;;
      --series)      [ $# -ge 2 ] || die "--series needs an argument"; want_series="$2"; shift ;;
      *)             die "unknown option: $1" ;;
    esac
    shift
  done
  case "$mode" in
    lock)
      [ -r "$LOCK" ] || die "missing $LOCK; run --update-lock or set COPPER_KERNEL_AUTO=1"
      lock_fields "$LOCK" ;;
    resolve)
      resolve_live "$want_ver" "$want_series" ;;
    update)
      fields=$(resolve_live "$want_ver" "$want_series")
      if [ -r "$LOCK" ] && [ "$(lock_fields "$LOCK" 2>/dev/null || :)" = "$fields" ]; then
        printf '%s\n' "$fields"
        return 0
      fi
      # shellcheck disable=SC2086
      write_lock $fields
      echo "kernel-release: kernel bumped to $fields" >&2
      printf '%s\n' "$fields" ;;
  esac
}

main "$@"
