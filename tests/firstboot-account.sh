#!/bin/sh
# Behavioral checks for the first-boot account helpers and the administrator
# answer. Run as root: sudo tests/firstboot-account.sh
#
# The C harness calls the real create_user_direct() and add_group_member()
# inside a private mount namespace with a disposable /etc and /home, so the
# host account databases are never touched. The second half drives the real
# wizard through tests/firstboot-drive.py with FIRSTBOOT_ADMIN=n and checks
# that the account is created without joining wheel.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
SRC="$REPO/iso/firstboot/copper-firstboot.c"
DRIVER="$REPO/tests/firstboot-drive.py"

if [ "$(id -u)" -ne 0 ]; then
    echo "tests/firstboot-account.sh must run as root: sudo tests/firstboot-account.sh" >&2
    exit 1
fi
command -v unshare >/dev/null 2>&1 || { echo "FAIL unshare not available" >&2; exit 1; }

TMP=$(mktemp -d /tmp/copper-firstboot-account.XXXXXX) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM HUP

fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

echo "firstboot account helpers"

mkdir -p "$TMP/etc/skel" "$TMP/home"
printf 'skelmark\n' > "$TMP/etc/skel/.bashrc"
printf 'root:x:0:0:root:/root:/bin/sh\nseeduser:x:1000:1000:Seed User:/home/seeduser:/bin/sh\n' \
    > "$TMP/etc/passwd"
printf 'root:x:0:\nseedgroup:x:1000:\nwheel:x:10:ann\nrex:x:1234:\nother:x:1001:\n' \
    > "$TMP/etc/group"
printf 'root:!:19000:0:99999:7:::\nseeduser:!:19000:0:99999:7:::\n' \
    > "$TMP/etc/shadow"

cat > "$TMP/check.c" <<EOF
#define main copper_firstboot_unused_main
#include "$SRC"
#undef main

static int fails;
static void ok(const char *what) { printf("  ok   %s\n", what); }
static void bad(const char *what) { printf("  FAIL %s\n", what); fails++; }

static int read_all(const char *path, char *buf, size_t cap) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    size_t n = fread(buf, 1, cap - 1, f);
    buf[n] = '\\0';
    fclose(f);
    return 0;
}

static const char *find_line(const char *buf, const char *prefix) {
    size_t pl = strlen(prefix);
    const char *p = buf;
    while (*p) {
        const char *nl = strchr(p, '\\n');
        size_t l = nl ? (size_t)(nl - p) : strlen(p);
        if (l >= pl && strncmp(p, prefix, pl) == 0) return p;
        if (!nl) break;
        p = nl + 1;
    }
    return NULL;
}

static int count_prefix(const char *buf, const char *prefix) {
    int n = 0;
    const char *p = buf;
    size_t pl = strlen(prefix);
    while (*p) {
        const char *nl = strchr(p, '\\n');
        size_t l = nl ? (size_t)(nl - p) : strlen(p);
        if (l >= pl && strncmp(p, prefix, pl) == 0) n++;
        if (!nl) break;
        p = nl + 1;
    }
    return n;
}

int main(void) {
    char buf[65536], line[512];
    struct stat st, sk, home_st;

    if (create_user_direct("bo", "/usr/bin/bash") != 0) bad("create_user_direct(bo) failed");
    else ok("create_user_direct(bo) succeeds");

    read_all("/etc/passwd", buf, sizeof buf);
    const char *pw = find_line(buf, "bo:");
    if (pw) {
        snprintf(line, sizeof line, "bo:x:1001:1002:bo:/home/bo:/usr/bin/bash");
        if (strncmp(pw, line, strlen(line)) == 0) ok("bo gets a free uid and a collision-free gid");
        else bad("bo passwd record has a duplicate uid/gid");
    } else bad("bo has no passwd record");

    read_all("/etc/group", buf, sizeof buf);
    if (find_line(buf, "bo:x:1002:")) ok("bo primary group uses the free gid");
    else bad("bo primary group missing or colliding");
    if (count_prefix(buf, "other:x:1001:") == 1) ok("existing 1001 group left intact");
    else bad("existing 1001 group was altered");

    if (lstat("/home/bo", &home_st) == 0 && S_ISDIR(home_st.st_mode) &&
        (home_st.st_mode & 07777) == 0755 && home_st.st_uid == 1001 &&
        home_st.st_gid == 1002)
        ok("bo home is 0755 owned by bo's uid/gid");
    else bad("bo home mode or ownership is wrong");

    if (lstat("/etc/skel/.bashrc", &sk) == 0 &&
        lstat("/home/bo/.bashrc", &st) == 0 &&
        S_ISREG(st.st_mode) && st.st_ino != sk.st_ino &&
        st.st_uid == 1001 && st.st_gid == 1002) {
        ok("skel file is copied, not hardlinked to /etc/skel");
        FILE *f = fopen("/home/bo/.bashrc", "a");
        if (f) { fputs("tamper\\n", f); fclose(f); }
        read_all("/etc/skel/.bashrc", buf, sizeof buf);
        if (strcmp(buf, "skelmark\\n") == 0) ok("editing the home dotfile leaves /etc/skel alone");
        else bad("editing the home dotfile changed /etc/skel");
    } else bad("skel copy missing, wrong owner or hardlinked");

    if (create_user_direct("rex", "/usr/bin/bash") != 0) {
        int no_rex_pw, one_rex_grp;
        read_all("/etc/passwd", buf, sizeof buf);
        no_rex_pw = find_line(buf, "rex:") == NULL;
        read_all("/etc/group", buf, sizeof buf);
        one_rex_grp = count_prefix(buf, "rex:") == 1;
        if (no_rex_pw && one_rex_grp)
            ok("existing group name is refused instead of reusing its gid");
        else bad("existing group name was reused or altered");
    } else bad("create_user_direct(rex) unexpectedly succeeded");
    if (create_user_direct("wheel", "/usr/bin/bash") != 0) {
        read_all("/etc/passwd", buf, sizeof buf);
        if (find_line(buf, "wheel:") == NULL)
            ok("a username matching the wheel group is refused");
        else bad("wheel-name account was written");
    } else bad("create_user_direct(wheel) unexpectedly succeeded");

    if (add_group_member("wheel", "bo") == 0 && add_group_member("wheel", "bo") == 0) {
        read_all("/etc/group", buf, sizeof buf);
        const char *w = find_line(buf, "wheel:");
        if (w) {
            char wl[256];
            size_t l = 0;
            while (w[l] && w[l] != '\\n' && l + 1 < sizeof wl) { wl[l] = w[l]; l++; }
            wl[l] = '\\0';
            if (strcmp(wl, "wheel:x:10:ann,bo") == 0) ok("wheel membership is added once and keeps ann");
            else bad("wheel line is wrong");
        } else bad("wheel group vanished");
    } else bad("add_group_member(wheel) failed");

    if (add_group_member("no-such-group", "bo") != 0) ok("adding to a missing group is refused");
    else bad("missing group unexpectedly succeeded");

    read_all("/etc/shadow", buf, sizeof buf);
    const char *sh = find_line(buf, "bo:");
    if (sh && strncmp(sh, "bo:!:0:0:99999:7:::", 19) == 0)
        ok("new shadow entry starts locked with nine fields");
    else bad("shadow entry missing or not locked");

    return fails ? 1 : 0;
}
EOF

if gcc -std=c11 -Wall -Wextra -Wno-unused-parameter -I "$(dirname "$SRC")" \
        "$TMP/check.c" -o "$TMP/check" 2>"$TMP/cc.log"; then
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$TMP/etc' /etc || exit 90
        mount --bind '$TMP/home' /home || exit 91
        exec '$TMP/check'
    " 2>&1)
    rc=$?
    printf '%s\n' "$out"
    [ $rc -eq 0 ] || fails=$((fails + 1))
else
    bad "account harness did not build"
    sed 's/^/       /' "$TMP/cc.log"
fi

echo
echo "firstboot administrator answer (FIRSTBOOT_ADMIN=n)"
NA="$TMP/noadmin"
mkdir -p "$NA/etc" "$NA/home"
cp "$DRIVER" "$TMP/driver.py"
if gcc -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter \
        -I "$(dirname "$SRC")" "$SRC" -o "$NA/wizard" 2>"$NA/cc.log"; then
    cp -a /etc/. "$NA/etc/" 2>/dev/null
    printf 'root:x:0:0:root:/root:/bin/sh\nseeduser:x:1000:1000:Seed User:/home/seeduser:/bin/sh\n' \
        > "$NA/etc/passwd"
    printf 'root:x:0:\nseedgroup:x:1000:\nwheel:x:10:\n' > "$NA/etc/group"
    printf 'root:!:19000:0:99999:7:::\nseeduser:!:19000:0:99999:7:::\n' \
        > "$NA/etc/shadow"
    printf '#!/bin/sh\nexit 1\n' > "$NA/no-busybox"
    chmod +x "$NA/no-busybox"
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$NA/etc' /etc || { echo 'bind mount failed'; exit 1; }
        mount --bind '$NA/home' /home || { echo 'home bind mount failed'; exit 1; }
        if [ -e /bin/busybox ]; then
            mount --bind '$NA/no-busybox' /bin/busybox || true
        fi
        cd /tmp
        FIRSTBOOT_ADMIN=n exec python3 '$TMP/driver.py' '$NA/wizard'
    " 2>&1)
    rc=$?
    if [ $rc -ne 0 ]; then
        bad "non-admin wizard run did not complete (exit $rc)"
        printf '%s\n' "$out" | tail -n 5
    else
        if grep -q '^bo:' "$NA/etc/passwd"; then
            ok "non-admin wizard still creates the account"
        else
            bad "non-admin wizard did not create the account"
        fi
        if awk -F: '$1=="wheel" { n=split($4,a,","); for(i=1;i<=n;i++) if(a[i]=="bo") found=1 } END { exit found ? 0 : 1 }' "$NA/etc/group"; then
            bad "non-admin answer still added bo to wheel"
        else
            ok "non-admin answer leaves bo out of wheel"
        fi
    fi
else
    bad "non-admin wizard did not build"
    sed 's/^/       /' "$NA/cc.log"
fi

echo
echo "firstboot plain-mode administrator prompt (blank answer keeps default)"
PL="$TMP/plain"
mkdir -p "$PL/etc" "$PL/home"
if gcc -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter \
        -I "$(dirname "$SRC")" "$SRC" -o "$PL/wizard" 2>"$PL/cc.log"; then
    cp -a /etc/. "$PL/etc/" 2>/dev/null
    printf 'root:x:0:0:root:/root:/bin/sh\nseeduser:x:1000:1000:Seed User:/home/seeduser:/bin/sh\n' \
        > "$PL/etc/passwd"
    printf 'root:x:0:\nseedgroup:x:1000:\nwheel:x:10:\n' > "$PL/etc/group"
    printf 'root:!:19000:0:99999:7:::\nseeduser:!:19000:0:99999:7:::\n' \
        > "$PL/etc/shadow"
    printf '#!/bin/sh\nexit 1\n' > "$PL/no-busybox"
    chmod +x "$PL/no-busybox"
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$PL/etc' /etc || { echo 'bind mount failed'; exit 1; }
        mount --bind '$PL/home' /home || { echo 'home bind mount failed'; exit 1; }
        if [ -e /bin/busybox ]; then
            mount --bind '$PL/no-busybox' /bin/busybox || true
        fi
        cd /tmp
        FIRSTBOOT_PLAIN=1 FIRSTBOOT_ADMIN= FIRSTBOOT_USER=plainbo exec python3 '$TMP/driver.py' '$PL/wizard'
    " 2>&1)
    rc=$?
    if [ $rc -ne 0 ]; then
        bad "plain-mode wizard run did not complete (exit $rc)"
        printf '%s\n' "$out" | tail -n 5
    else
        if printf '%s' "$out" | grep -q 'Give this account administrator rights? \[Y/n\]:'; then
            ok "plain mode asks the administrator question and offers Y as default"
        else
            bad "plain mode did not prompt for administrator rights"
        fi
        if grep -q '^plainbo:' "$PL/etc/passwd"; then
            ok "plain-mode wizard creates the account"
        else
            bad "plain-mode wizard did not create the account"
        fi
        if awk -F: '$1=="wheel" { n=split($4,a,","); for(i=1;i<=n;i++) if(a[i]=="plainbo") found=1 } END { exit found ? 0 : 1 }' "$PL/etc/group"; then
            ok "blank plain-mode answer keeps the default administrator grant"
        else
            bad "blank plain-mode answer did not grant wheel"
        fi
    fi
else
    bad "plain-mode wizard did not build"
    sed 's/^/       /' "$PL/cc.log"
fi

echo
if [ $fails -gt 0 ]; then
    echo "firstboot-account: $fails check(s) failed"
    exit 1
fi
echo "firstboot-account: all good"
