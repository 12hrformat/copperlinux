#!/usr/bin/env bash
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
PROBE="$REPO/iso/veil/copper-veil-capabilities"
pass=0; fail=0
ok(){ printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad(){ printf '  FAIL  %s -- %s\n' "$1" "$2"; fail=$((fail+1)); }
[ -x "$PROBE" ] || { echo 'FAIL capability probe missing or not executable'; exit 1; }
if grep -qF 'install -m 0755 "$ROOT/veil/copper-veil-capabilities"' "$REPO/iso/build.sh" && grep -qF 'copper-veil-capabilities' "$REPO/iso/build.sh"; then ok 'build installs and tracks the capability probe'; else bad 'build installs and tracks the capability probe' 'packaging contract missing'; fi
if [ "$(grep -cF 'copper-veil-capabilities' "$REPO/iso/build.sh")" -ge 5 ]; then ok 'build cache guard, stamps, install and presence checks include the capability probe'; else bad 'build cache guard, stamps, install and presence checks include the capability probe' 'cache invalidation contract missing'; fi
if grep -qF 'if [ "${1:-}" = "capabilities" ]; then' "$REPO/iso/veil/copper-veil"; then ok 'CLI exposes the capability command'; else bad 'CLI exposes the capability command' 'dispatch missing'; fi
if grep -qF 'bash tests/veil-adaptive-gate.sh' "$REPO/tests/branch-gate.sh"; then ok 'branch gate runs the adaptive compatibility checks'; else bad 'branch gate runs the adaptive compatibility checks' 'CI registration missing'; fi
if awk '/capabilities/ && /if/ { c=NR } /^    init_layout$/ { i=NR } END { exit !(c && i && c < i) }' "$REPO/iso/veil/copper-veil"; then ok 'capability diagnostics run before state initialization'; else bad 'capability diagnostics run before state initialization' 'diagnostic path mutates or initializes domain state'; fi
if sh -n "$PROBE"; then ok 'capability probe parses as POSIX shell'; else bad 'capability probe parses as POSIX shell' 'syntax error'; fi
if out=$("$PROBE" 2>/dev/null); then ok 'capability probe completes'; else bad 'capability probe completes' 'probe returned failure'; out=; fi
for key in capability_schema probe_version kernel_release landlock landlock_abi network_namespace nftables_runtime systemd_manager systemd_version seccomp adapter_catalog_schema adapter_candidates; do
  if printf '%s\n' "$out" | grep -q "^${key}="; then ok "protocol exposes $key"; else bad "protocol exposes $key" 'missing key'; fi
done
if [ "$(printf '%s\n' "$out" | grep -c '=')" -eq 12 ]; then ok 'protocol emits exactly the documented fields'; else bad 'protocol emits exactly the documented fields' 'unexpected or missing fields'; fi
for key in landlock network_namespace nftables_runtime systemd_manager seccomp; do
  value=$(printf '%s\n' "$out" | sed -n "s/^${key}=//p")
  case "$value" in available|unavailable|unknown|present) ok "$key uses a recognized capability state" ;; *) bad "$key uses a recognized capability state" "value=$value" ;; esac
done
if printf '%s\n' "$out" | grep -q '^capability_schema=1$' && printf '%s\n' "$out" | grep -q '^probe_version=1$' && printf '%s\n' "$out" | grep -q '^adapter_catalog_schema=1$' && printf '%s\n' "$out" | grep -q '^adapter_candidates=landlock,network-namespace,nftables,systemd,seccomp$'; then ok 'protocol and probe versions are explicit'; else bad 'protocol and probe versions are explicit' 'version mismatch'; fi
"$PROBE" unexpected >/dev/null 2>&1; rc=$?; if [ "$rc" -eq 2 ]; then ok 'unknown arguments are rejected'; else bad 'unknown arguments are rejected' "exit=$rc"; fi
if "$PROBE" --help 2>/dev/null | grep -q '^usage: copper-veil-capabilities$'; then ok 'help is available without probing'; else bad 'help is available without probing' 'missing usage'; fi
printf '\nsummary: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
