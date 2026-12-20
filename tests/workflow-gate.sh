#!/usr/bin/env bash
# Rootless structural gate for the GitHub Actions workflows:
#   - least-privilege permissions, no write tokens on PR builds
#   - every action pinned to a full commit SHA (no mutable tags)
#   - checkout never persists credentials
#   - cache keys scoped per ref, cache save only on success
#   - artifact upload fails when the file is missing
#   - bounded jobs, pinned runner image, build deps include libcap2-bin
# Run: bash tests/workflow-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
WF="$REPO/.github/workflows"
BUILD="$WF/build-iso.yml"
DOCKER="$WF/copper-to-docker.yml"
PUBLISH="$WF/publish-latest-iso.yml"

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }

for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

# ---- action pins ----------------------------------------------------------
declare -A pin=(
    [actions/checkout]=11d5960a326750d5838078e36cf38b85af677262
    [actions/cache/restore]=0057852bfaa89a56745cba8c7296529d2fc39830
    [actions/cache/save]=0057852bfaa89a56745cba8c7296529d2fc39830
    [actions/upload-artifact]=ea165f8d65b6e75b540449e92b4886f43607fa02
    [actions/download-artifact]=d3f86a106a0bac45b974a628896c90dbdf5c8093
    [docker/setup-buildx-action]=8d2750c68a42422c14e847fe6c8ac0403b4cbd6f
    [docker/login-action]=c94ce9fb468520275223c153574b00df6fe4bcc9
)
uses_count=0
pin_bad=0
for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    while IFS= read -r line; do
        uses_count=$((uses_count + 1))
        if [[ ! "$line" =~ uses:[[:space:]]+([^@[:space:]]+)@([0-9a-f]{40})[[:space:]]+#[[:space:]]+v[0-9] ]]; then
            bad "every action is pinned to a 40-char SHA with a version comment" \
                "$(basename "$f"): $line"
            pin_bad=1
            continue
        fi
        action=${BASH_REMATCH[1]}
        sha=${BASH_REMATCH[2]}
        if [ -z "${pin[$action]:-}" ]; then
            bad "action $action is in the reviewed pin list" "unknown action in $(basename "$f")"
            pin_bad=1
        elif [ "${pin[$action]}" != "$sha" ]; then
            bad "action $action uses the reviewed SHA" \
                "$(basename "$f"): found $sha, expected ${pin[$action]}"
            pin_bad=1
        fi
    done < <(grep -E '^[[:space:]]*(- )?uses:' "$f")
done
[ "$uses_count" -ge 11 ] || { bad "all workflow actions were scanned" "only $uses_count uses lines"; pin_bad=1; }
[ "$pin_bad" -eq 0 ] && ok "all $uses_count action uses are SHA-pinned to reviewed commits"

# ---- checkout credentials -------------------------------------------------
for f in "$BUILD" "$DOCKER"; do
    co=$(grep -c 'uses: actions/checkout@' "$f" || true)
    pc=$(grep -A3 'uses: actions/checkout@' "$f" | grep -c 'persist-credentials: false' || true)
    if [ "$co" -gt 0 ] && [ "$co" -eq "$pc" ]; then
        ok "$(basename "$f") disables persisted checkout credentials ($co checkout(s))"
    else
        bad "$(basename "$f") disables persisted checkout credentials" \
            "$co checkout(s), $pc persist-credentials: false"
    fi
done

# ---- permissions ----------------------------------------------------------
for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    if grep -qE '^permissions:' "$f"; then
        ok "$(basename "$f") declares top-level permissions"
    else
        bad "$(basename "$f") declares top-level permissions" "missing permissions block"
    fi
done
if grep -A2 '^permissions:' "$BUILD" | grep -q 'contents: read' \
   && ! grep -qE 'contents: write|actions: write|write-all|read-all' "$BUILD"; then
    ok "build-iso grants only contents: read"
else
    bad "build-iso grants only contents: read" "top-level or job permissions too broad"
fi
if grep -A2 '^permissions:' "$DOCKER" | grep -q 'contents: read' \
   && ! grep -qE 'contents: write|actions: write|write-all|read-all' "$DOCKER"; then
    ok "copper-to-docker grants only contents: read"
else
    bad "copper-to-docker grants only contents: read" "permissions too broad"
fi
if grep -qE '^permissions: \{\}$' "$PUBLISH" \
   && grep -qF 'actions: read' "$PUBLISH" \
   && grep -qF 'contents: write' "$PUBLISH" \
   && ! grep -qE 'write-all|read-all' "$PUBLISH"; then
    ok "publish-latest-iso scopes actions:read/contents:write to its only job"
else
    bad "publish-latest-iso scopes actions:read/contents:write to its only job" \
        "top-level permissions must be empty and job tokens explicit"
fi
if grep -qE '^[[:space:]]*(pull_request_target|workflow_run):' "$WF"/*.yml; then
    bad "no workflow uses pull_request_target or workflow_run" "found privileged trigger"
else
    ok "no workflow uses pull_request_target or workflow_run"
fi
if [ "$(awk '/^on:/{f=1;next} /^[a-z]/{f=0} f' "$DOCKER" | grep -cE '^  (push|pull_request|pull_request_target):')" -eq 0 ] \
   && [ "$(awk '/^on:/{f=1;next} /^[a-z]/{f=0} f' "$PUBLISH" | grep -cE '^  (push|pull_request|pull_request_target):')" -eq 0 ]; then
    ok "publish workflows are workflow_dispatch-only"
else
    bad "publish workflows are workflow_dispatch-only" "found an automatic trigger"
fi

# ---- cache scoping and save conditions -----------------------------------
if grep -qF 'copper-work-${{ github.ref_name }}-${{ hashFiles' "$BUILD" \
   && grep -qF 'copper-work-${{ github.ref_name }}-' "$BUILD" \
   && ! grep -qF 'copper-work-${{ hashFiles' "$BUILD" \
   && ! grep -qE '^[[:space:]]+copper-work-[[:space:]]*$' "$BUILD"; then
    ok "build-iso cache key and restore key are scoped per ref"
else
    bad "build-iso cache key and restore key are scoped per ref" "unscoped or missing ref_name"
fi
if grep -qF 'REF_NAME: ${{ github.ref_name }}' "$DOCKER" \
   && grep -qF 'key: copper-docker-${{ runner.os }}-${{ env.REF_NAME }}-${{ hashFiles' "$DOCKER" \
   && grep -qF 'copper-docker-${{ runner.os }}-${{ env.REF_NAME }}-' "$DOCKER" \
   && grep -qF 'copper-work-${{ env.REF_NAME }}-' "$DOCKER" \
   && grep -qF 'key: ${{ steps.copper-cache.outputs.cache-primary-key }}' "$DOCKER" \
   && [ "$(grep -cF 'github.ref_name' "$DOCKER")" -eq 1 ] \
   && ! grep -qF 'copper-docker-${{ runner.os }}-${{ hashFiles' "$DOCKER" \
   && ! grep -qF "key: copper-docker-\${{ runner.os }}-\${{ env.REF_NAME }}-\${{ hashFiles" <(sed -n '/name: Save completed Copper build cache/,/^$/p' "$DOCKER"); then
    ok "copper-to-docker cache key, save reuse and restore keys are scoped per ref"
else
    bad "copper-to-docker cache key, save reuse and restore keys are scoped per ref" "unscoped, recomputed or missing env.REF_NAME"
fi
for f in "$BUILD" "$DOCKER"; do
    block=$(grep -B4 'uses: actions/cache/save@' "$f")
    if printf '%s\n' "$block" | grep -q 'if: success()' \
       && ! printf '%s\n' "$block" | grep -q 'if: always()'; then
        ok "$(basename "$f") saves the cache only on success"
    else
        bad "$(basename "$f") saves the cache only on success" \
            "$(printf '%s\n' "$block" | grep 'if:' | tail -1)"
    fi
done
if grep -qF 'if: always()' "$BUILD"; then
    bad "build-iso has no always() cleanup step that could mask a failure" "found if: always()"
else
    ok "build-iso has no always() cleanup step that could mask a failure"
fi

# ---- artifact settings ----------------------------------------------------
if grep -A8 'uses: actions/upload-artifact@' "$BUILD" | grep -qF 'if-no-files-found: error' \
   && grep -A8 'uses: actions/upload-artifact@' "$BUILD" | grep -qF 'retention-days:'; then
    ok "build-iso upload-artifact fails when copper.iso is missing"
else
    bad "build-iso upload-artifact fails when copper.iso is missing" "missing if-no-files-found: error"
fi
if grep -A8 'uses: actions/download-artifact@' "$PUBLISH" | grep -qF 'run-id: ${{ steps.source.outputs.run_id }}' \
   && grep -A8 'uses: actions/download-artifact@' "$PUBLISH" | grep -qF 'github-token: ${{ github.token }}'; then
    ok "publish-latest-iso downloads only the artifact from the selected main run"
else
    bad "publish-latest-iso downloads only the artifact from the selected main run" \
        "missing run-id or token wiring"
fi

# ---- bounded jobs, runner pin, build dependencies ------------------------
job_timeout_check() {
    local f=$1
    awk '
        /^jobs:/ { injobs=1; next }
        injobs && /^[^ ]/ { injobs=0 }
        injobs && /^  [A-Za-z0-9_-]+:/ {
            if (job != "" && !has_timeout) { print "MISSING:" job; bad=1 }
            job=$1; sub(/:$/, "", job); has_timeout=0; next
        }
        injobs && job != "" && /^    timeout-minutes:/ { has_timeout=1 }
        END {
            if (job != "" && !has_timeout) { print "MISSING:" job; bad=1 }
            exit bad
        }
    ' "$f"
}
for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    if msg=$(job_timeout_check "$f"); then
        ok "$(basename "$f") sets timeout-minutes on every job"
    else
        bad "$(basename "$f") sets timeout-minutes on every job" "$msg"
    fi
done
for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    if grep -qE '^[[:space:]]+runs-on: ubuntu-latest[[:space:]]*$' "$f"; then
        bad "$(basename "$f") pins a specific runner image" "uses ubuntu-latest"
    elif grep -qE '^[[:space:]]+runs-on: ubuntu-24\.04[[:space:]]*$' "$f"; then
        ok "$(basename "$f") pins ubuntu-24.04"
    else
        bad "$(basename "$f") pins a specific runner image" "unexpected runs-on value"
    fi
done
if grep -qF 'libcap2-bin' "$BUILD" && grep -qF 'libcap2-bin' "$DOCKER"; then
    ok "build workflows install libcap2-bin for the rootfs capability gate"
else
    bad "build workflows install libcap2-bin for the rootfs capability gate" "missing package"
fi
if grep -qF 'tests/workflow-gate.sh' "$BUILD" \
   && grep -qF 'tests/rootfs-privilege-gate.sh' "$BUILD" \
   && grep -qF 'tests/unit-hardening-gate.sh' "$BUILD" \
   && grep -qF 'tests/live-init-gate.sh' "$BUILD" \
   && grep -qF 'tests/ingot-hardening-gate.sh' "$BUILD" \
   && grep -qF 'tests/firstboot-account.sh' "$BUILD" \
   && grep -qF 'tests/copperinstaller-gate.sh' "$BUILD" \
   && grep -qF 'tests/fetch-gate.sh' "$BUILD" \
   && grep -qF 'tests/hotspot-gate.sh' "$BUILD" \
   && grep -qF 'tests/veil-gate.sh' "$BUILD" \
   && grep -qF 'tests/veil-ui-gate.sh' "$BUILD"; then
    ok "build-iso checks every new security gate is present and executable"
else
    bad "build-iso checks every new security gate is present and executable" "missing test entry"
fi
if [ "$(grep -cF "'iso/veil/**'" "$BUILD")" -eq 2 ]; then
    ok "build-iso cache keys hash the Copper Veil sources"
else
    bad "build-iso cache keys hash the Copper Veil sources" "missing 'iso/veil/**' in a cache key"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "workflow gate: all checks passed ($pass checks)"
    exit 0
fi
echo "workflow gate: $fail check(s) failed"
exit 1
