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
BUMP="$WF/kernel-bump.yml"
LIQUIDMETAL="$WF/liquidmetal-compat.yml"

pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1${2:+ -- $2}"; fail=$((fail + 1)); }
job_block() { # job_block <workflow> <job-id>
    awk -v job="$2" '
        $0 ~ "^  " job ":$" { f=1; next }
        f && /^  [A-Za-z0-9_-]+:/ { exit }
        f
    ' "$1"
}

for f in "$BUILD" "$DOCKER" "$PUBLISH" "$BUMP" "$LIQUIDMETAL"; do
    [ -f "$f" ] || { echo "FAIL missing $f" >&2; exit 1; }
done

# ---- action pins ----------------------------------------------------------
declare -A pin=(
    [actions/checkout]=d23441a48e516b6c34aea4fa41551a30e30af803
    [actions/cache/restore]=caa296126883cff596d87d8935842f9db880ef25
    [actions/cache/save]=caa296126883cff596d87d8935842f9db880ef25
    [actions/upload-artifact]=b7c566a772e6b6bfb58ed0dc250532a479d7789f
    [actions/download-artifact]=37930b1c2abaa49bbe596cd826c3c89aef350131
    [docker/setup-buildx-action]=8d2750c68a42422c14e847fe6c8ac0403b4cbd6f
    [docker/login-action]=c94ce9fb468520275223c153574b00df6fe4bcc9
)
uses_count=0
local_uses=0
pin_bad=0
for f in "$BUILD" "$DOCKER" "$PUBLISH" "$BUMP"; do
    while IFS= read -r line; do
        if [[ "$line" =~ uses:[[:space:]]+(\./\.github/workflows/[A-Za-z0-9._/-]+\.ya?ml)[[:space:]]*$ ]]; then
            local_uses=$((local_uses + 1))
            local_path=${BASH_REMATCH[1]#./}
            if [ ! -f "$REPO/$local_path" ]; then
                bad "local reusable workflow calls resolve to a workflow in this repository" \
                    "$(basename "$f"): ${BASH_REMATCH[1]}"
                pin_bad=1
            fi
            continue
        fi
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
[ "$local_uses" -ge 1 ] || { bad "publish workflow calls its reusable build workflow" "no local workflow_call job found"; pin_bad=1; }
[ "$pin_bad" -eq 0 ] && ok "all $uses_count action uses are SHA-pinned and $local_uses local reusable workflow calls resolve"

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
publish_top_perm=$(awk '/^permissions:/{f=1;next} f&&/^[^ ]/{exit} f' "$PUBLISH")
publish_build_job=$(job_block "$PUBLISH" build)
publish_job=$(job_block "$PUBLISH" publish)
if printf '%s\n' "$publish_top_perm" | grep -qE '^  contents: read$' \
   && ! printf '%s\n' "$publish_top_perm" | grep -qE 'write|read-all' \
   && printf '%s\n' "$publish_build_job" | grep -qE '^    permissions:' \
   && printf '%s\n' "$publish_build_job" | grep -qE '^      contents: read$' \
   && ! printf '%s\n' "$publish_build_job" | grep -qE '^      [a-z-]+: write$' \
   && printf '%s\n' "$publish_job" | grep -qE '^    permissions:' \
   && printf '%s\n' "$publish_job" | grep -qE '^      contents: write$' \
   && [ "$(grep -cE '^[[:space:]]+[a-z-]+:[[:space:]]+write$' "$PUBLISH")" -eq 1 ] \
   && ! grep -qE 'write-all|read-all' "$PUBLISH"; then
    ok "publish-latest-iso gives contents:write only to its publish job"
else
    bad "publish-latest-iso gives contents:write only to its publish job" \
        "top-level and build permissions must stay read-only; publish only gets contents:write"
fi
if grep -qE '^[[:space:]]*pull_request_target:' "$WF"/*.yml; then
    bad "no workflow uses pull_request_target" "found privileged trigger"
else
    ok "no workflow uses pull_request_target"
fi
workflow_run_files=$(grep -lE '^[[:space:]]*workflow_run:' "$WF"/*.yml | sed "s|^$WF/||" | sort || true)
RELEASE_ARTIFACT="$WF/release-iso-artifact.yml"
if [ "$workflow_run_files" = "release-iso-artifact.yml" ] \
   && grep -qF 'workflows: ["Build and publish Copper Linux ISO"]' "$RELEASE_ARTIFACT" \
   && grep -qF 'types: [completed]' "$RELEASE_ARTIFACT" \
   && grep -qF 'branches: [main]' "$RELEASE_ARTIFACT" \
   && grep -qF "github.event.workflow_run.conclusion == 'success'" "$RELEASE_ARTIFACT" \
   && grep -qF "github.event.workflow_run.head_branch == 'main'" "$RELEASE_ARTIFACT" \
   && grep -qF 'contents: read' "$RELEASE_ARTIFACT" \
   && ! grep -qF 'actions/checkout@' "$RELEASE_ARTIFACT"; then
    ok "release assembly uses a restricted successful-main workflow_run without checking out untrusted code"
else
    bad "release assembly uses a restricted successful-main workflow_run without checking out untrusted code" \
        "workflow_run must be exclusive to release-iso-artifact.yml and restricted to successful main builds"
fi
build_needs='needs: [kernel-gate, checks, desktop-recovery-checks, desktop-runtime-checks, hyprland-checks, niri-unit-checks, liquidmetal-unit-checks]'
if grep -qE '^  checks:' "$WF/build-iso.yml" \
   && grep -qF "$build_needs" "$WF/build-iso.yml"; then
    missing=0
    for job in checks desktop-recovery-checks desktop-runtime-checks hyprland-checks niri-unit-checks liquidmetal-unit-checks; do
        if ! grep -qE "^  $job:" "$WF/build-iso.yml"; then
            bad "ISO build declares independent check job $job"
            missing=1
        fi
    done
    if [ "$missing" -eq 0 ]; then
        ok "ISO build waits for kernel verification and every parallel check job"
    else
        bad "ISO build declares all required check jobs" "one or more check jobs are missing"
    fi
else
    bad "ISO build waits for all required check jobs" "missing checks job or build dependencies"
fi
docker_on=$(awk '/^on:/{f=1;next} /^[a-z]/{f=0} f' "$DOCKER")
publish_on=$(awk '/^on:/{f=1;next} /^[a-z]/{f=0} f' "$PUBLISH")
main_only_push() { # main_only_push <on-block>
    if printf '%s\n' "$1" | grep -qE '^  push:'; then
        printf '%s\n' "$1" | grep -qE '^    branches: \[main\]$'
    fi
}
if main_only_push "$docker_on" && main_only_push "$publish_on" \
   && ! printf '%s\n' "$docker_on" | grep -qE '^  (pull_request|pull_request_target|workflow_run|schedule|release|workflow_call):' \
   && ! printf '%s\n' "$publish_on" | grep -qE '^  (pull_request|pull_request_target|workflow_run|schedule|release|workflow_call):'; then
    ok "publish workflows trigger only from workflow_dispatch or pushes to main"
else
    bad "publish workflows trigger only from workflow_dispatch or pushes to main" \
        "found an automatic trigger other than a main-only push"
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
if printf '%s\n' "$publish_build_job" | grep -qF 'uses: ./.github/workflows/build-iso.yml' \
   && printf '%s\n' "$publish_job" | grep -qE '^    needs: build$' \
   && printf '%s\n' "$publish_job" | grep -A8 'uses: actions/download-artifact@' \
        | grep -qE '^[[:space:]]+name: copper-iso$'; then
    ok "publish-latest-iso publishes the artifact from its own tested build"
else
    bad "publish-latest-iso publishes the artifact from its own tested build" \
        "expected reusable build-iso call, needs: build, and copper-iso artifact download"
fi

# ---- bounded jobs, runner pin, build dependencies ------------------------
job_timeout_check() {
    local f=$1
    awk '
        /^jobs:/ { injobs=1; next }
        injobs && /^[^ ]/ { injobs=0 }
        injobs && /^  [A-Za-z0-9_-]+:/ {
            if (job != "" && !has_timeout && !reusable) { print "MISSING:" job; bad=1 }
            job=$1; sub(/:$/, "", job); has_timeout=0; reusable=0; next
        }
        injobs && job != "" && /^    uses:/ { reusable=1 }
        injobs && job != "" && /^    timeout-minutes:/ { has_timeout=1 }
        END {
            if (job != "" && !has_timeout && !reusable) { print "MISSING:" job; bad=1 }
            exit bad
        }
    ' "$f"
}
for f in "$BUILD" "$DOCKER" "$PUBLISH"; do
    if msg=$(job_timeout_check "$f"); then
        ok "$(basename "$f") sets timeout-minutes on every non-reusable job"
    else
        bad "$(basename "$f") sets timeout-minutes on every non-reusable job" "$msg"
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
   && grep -qF 'tests/veil-ui-gate.sh' "$BUILD" \
   && grep -qF 'tests/niri-desktop-gate.sh' "$BUILD" \
   && grep -qF 'tests/wifi-firmware-gate.sh' "$BUILD" \
   && grep -qF 'tests/wifi-firmware-gate-sabotage.sh' "$BUILD" \
   && grep -qF 'tests/wifi-selection-gate.sh' "$BUILD" \
   && grep -qF 'tests/wifi-selection-gate-sabotage.sh' "$BUILD"; then
    ok "build-iso checks every new security gate is present and executable"
else
    bad "build-iso checks every new security gate is present and executable" "missing test entry"
fi
if grep -qF 'tests/niri-desktop-gate.sh' "$REPO/tests/branch-gate.sh" \
   && grep -qF 'name: Copper Desktop Niri unit tests' "$BUILD" \
   && grep -qF 'test_niri_desktop.py' "$BUILD"; then
    ok "build-iso runs the Niri gate in the core suite and unit tests in parallel"
else
    bad "build-iso runs the Niri gate in the core suite and unit tests in parallel" "missing gate or unit-test job"
fi
if [ "$(grep -cF "'iso/veil/**'" "$BUILD")" -eq 2 ]; then
    ok "build-iso cache keys hash the Copper Veil sources"
else
    bad "build-iso cache keys hash the Copper Veil sources" "missing 'iso/veil/**' in a cache key"
fi
if [ "$(grep -cF "'iso/wifi-firmware.py'" "$BUILD")" -eq 2 ]; then
    ok "build-iso cache keys hash the Wi-Fi firmware staging helper"
else
    bad "build-iso cache keys hash the Wi-Fi firmware staging helper" \
        "missing 'iso/wifi-firmware.py' in a cache key (restore and save)"
fi
for gate in wifi-firmware-gate.sh wifi-firmware-gate-sabotage.sh \
            wifi-selection-gate.sh wifi-selection-gate-sabotage.sh; do
    if grep -qF "tests/$gate" "$BUILD" \
       && grep -qF "tests/$gate" "$REPO/tests/branch-gate.sh"; then
        ok "$gate is registered in the workflow and branch gate"
    else
        bad "$gate is registered in the workflow and branch gate" \
            "missing from build-iso.yml or tests/branch-gate.sh"
    fi
done
if awk '/name: Make the build tree readable by the cache/,/name: save the cache tree build/' "$BUILD" \
   | grep -qF 'find iso/work -xdev \( ! -type f ! -type l ! -type d \) -delete'; then
    ok "build-iso drops device nodes before saving its cache"
else
    bad "build-iso drops device nodes before saving its cache" \
        "cache save would include /dev/null and fail unprivileged restore"
fi
release_block=$(awk '/name: Prepare release files/,/name: Upload copper.iso/' "$BUILD")
if printf '%s\n' "$release_block" | grep -qF 'sudo mkdir -p release' \
   && printf '%s\n' "$release_block" | grep -qF 'sudo chown "$(id -u):$(id -g)" release' \
   && printf '%s\n' "$release_block" \
      | awk '/sudo chown .* release/{c=NR} /sha256sum copper\.iso > release\//{s=NR} END{exit !(c && s && c < s)}'; then
    ok "build-iso prepares the release directory writable by the unprivileged runner"
else
    bad "build-iso prepares the release directory writable by the unprivileged runner" \
        "iso/out is root-owned after sudo build.sh; release must be chowned before writing"
fi

core_checks=$(job_block "$BUILD" checks)
if printf '%s\n' "$core_checks" | grep -qF 'gir1.2-gtk-3.0' \
   && printf '%s\n' "$core_checks" | grep -qF 'python3-gi' \
   && printf '%s\n' "$core_checks" | grep -qF 'xvfb dbus-daemon' \
   && printf '%s\n' "$core_checks" | grep -qF 'sudo env -u XDG_RUNTIME_DIR ./tests/branch-gate.sh'; then
    ok "core regression job installs GTK 3 test dependencies and clears the root D-Bus runtime environment"
else
    bad "core regression job installs GTK 3 test dependencies and clears the root D-Bus runtime environment"
fi

if grep -Fq "branches: ['**']" "$LIQUIDMETAL" \
   && grep -qE '^  pull_request:$' "$LIQUIDMETAL" \
   && grep -qE '^  workflow_dispatch:$' "$LIQUIDMETAL" \
   && grep -qF 'uses: actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803 # v6' "$LIQUIDMETAL" \
   && grep -qF 'persist-credentials: false' "$LIQUIDMETAL" \
   && grep -qF 'contents: read' "$LIQUIDMETAL" \
   && grep -qF 'xvfb dbus-daemon' "$LIQUIDMETAL" \
   && grep -qF 'tests/liquidmetal-gate.sh' "$LIQUIDMETAL" \
   && grep -qF 'liquidmetal-compat.yml' "$REPO/tests/liquidmetal-gate.sh"; then
    ok "LiquidMetal compatibility workflow runs on main, branches and PRs with pinned read-only CI"
else
    bad "LiquidMetal compatibility workflow runs on main, branches and PRs with pinned read-only CI"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "workflow gate: all checks passed ($pass checks)"
    exit 0
fi
echo "workflow gate: $fail check(s) failed"
exit 1
