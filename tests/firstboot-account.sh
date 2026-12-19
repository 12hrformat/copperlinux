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

# Fake /bin/busybox for every namespace run below. chpasswd drains its stdin
# record and exits 0 by default so the password step succeeds; the
# account-mutating applets fail so the C writers are always the ones exercised.
# COPPER_FAKE_CHPASSWD switches chpasswd between success, failure, early exit
# and a short read; COPPER_FAKE_CHPASSWD_LOG captures what was piped in.
cat > "$TMP/no-busybox" <<'EOF'
#!/bin/sh
if [ "$1" = "chpasswd" ]; then
    case "${COPPER_FAKE_CHPASSWD:-ok}" in
        ok) cat > "${COPPER_FAKE_CHPASSWD_LOG:-/dev/null}"; exit 0 ;;
        fail|early) exit 1 ;;
        short) dd bs=1 count=3 of=/dev/null 2>/dev/null; exit 1 ;;
        *) exit 1 ;;
    esac
fi
exit 1
EOF
chmod +x "$TMP/no-busybox"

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

static int write_text(const char *path, const char *data) {
    FILE *f = fopen(path, "w");
    if (!f) return -1;
    fputs(data, f);
    return fclose(f) == 0 ? 0 : -1;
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

    /* --- remove_group_member drops one login and is idempotent --- */
    if (remove_group_member("wheel", "bo") == 0 &&
        remove_group_member("wheel", "bo") == 0) {
        read_all("/etc/group", buf, sizeof buf);
        const char *w = find_line(buf, "wheel:");
        if (w && strncmp(w, "wheel:x:10:ann\\n", 15) == 0)
            ok("remove_group_member drops bo and keeps ann");
        else bad("wheel line after removal is wrong");
    } else bad("remove_group_member(wheel, bo) failed");

    /* --- delete_group_entry matches by name and gid --- */
    {
        FILE *g = fopen("/etc/group", "a");
        if (g) { fputs("delgrp:x:2345:foo\\n", g); fclose(g); }
        int wrong_refused = delete_group_entry("delgrp", 9999) != 0;
        int right_ok = delete_group_entry("delgrp", 2345) == 0;
        read_all("/etc/group", buf, sizeof buf);
        if (wrong_refused && right_ok && find_line(buf, "delgrp:") == NULL)
            ok("delete_group_entry removes only on matching name and gid");
        else bad("delete_group_entry mismatch handling is wrong");
    }

    /* --- an owned primary group created by this attempt is reused --- */
    {
        FILE *g = fopen("/etc/group", "a");
        if (g) { fputs("owned:x:1500:\\n", g); fclose(g); }
        if (create_user_direct_impl("owned", "/usr/bin/bash", 1500) == 0) {
            read_all("/etc/passwd", buf, sizeof buf);
            const char *pw2 = find_line(buf, "owned:");
            read_all("/etc/group", buf, sizeof buf);
            snprintf(line, sizeof line,
                     "owned:x:1002:1500:owned:/home/owned:/usr/bin/bash");
            if (pw2 && strncmp(pw2, line, strlen(line)) == 0 &&
                count_prefix(buf, "owned:x:1500:") == 1)
                ok("owned primary group is reused with its gid");
            else bad("owned group reuse produced wrong records");
        } else bad("create_user_direct_impl failed to reuse an owned group");
    }

    /* --- an owned gid that does not match the existing group is refused --- */
    {
        FILE *g = fopen("/etc/group", "a");
        if (g) { fputs("mism:x:1600:\\n", g); fclose(g); }
        if (create_user_direct_impl("mism", "/usr/bin/bash", 1601) != 0) {
            read_all("/etc/passwd", buf, sizeof buf);
            int no_pw = find_line(buf, "mism:") == NULL;
            read_all("/etc/group", buf, sizeof buf);
            if (no_pw && count_prefix(buf, "mism:") == 1)
                ok("owned gid mismatch is refused without touching records");
            else bad("mismatched owned gid was accepted or altered the group");
        } else bad("mismatched owned gid unexpectedly succeeded");
    }

    /* --- a non-directory home path fails before any record is written --- */
    {
        if (write_text("/home/obstacle", "not a directory\\n") == 0 &&
            create_user_direct("obstacle", "/usr/bin/bash") != 0) {
            int no_pw, no_grp, no_sh;
            read_all("/etc/passwd", buf, sizeof buf);
            no_pw = find_line(buf, "obstacle:") == NULL;
            read_all("/etc/group", buf, sizeof buf);
            no_grp = find_line(buf, "obstacle:") == NULL;
            read_all("/etc/shadow", buf, sizeof buf);
            no_sh = find_line(buf, "obstacle:") == NULL;
            if (unlink("/home/obstacle") == 0 &&
                create_user_direct("obstacle", "/usr/bin/bash") == 0 &&
                lstat("/home/obstacle", &home_st) == 0 &&
                S_ISDIR(home_st.st_mode) &&
                home_st.st_uid == 1003 && home_st.st_gid == 1003) {
                if (no_pw && no_grp && no_sh)
                    ok("home obstacle is refused before records; retry succeeds");
                else bad("home obstacle left partial account records");
            } else bad("retry after removing the home obstacle failed");
        } else bad("home obstacle precondition failed");
    }

    /* --- set_password: stdin record, failures, early exit, short write --- */
    {
        struct sigaction before, after;
        unlink("/tmp/chpasswd.log");
        setenv("COPPER_FAKE_CHPASSWD", "ok", 1);
        setenv("COPPER_FAKE_CHPASSWD_LOG", "/tmp/chpasswd.log", 1);
        int r1 = set_password("alice", "s3cret");
        read_all("/tmp/chpasswd.log", buf, sizeof buf);
        if (r1 == 0 && strcmp(buf, "alice:s3cret\\n") == 0)
            ok("set_password pipes the credential on stdin and succeeds");
        else bad("set_password success path failed");

        setenv("COPPER_FAKE_CHPASSWD", "fail", 1);
        sigaction(SIGPIPE, NULL, &before);
        if (set_password("alice", "s3cret") != 0)
            ok("set_password reports a nonzero chpasswd exit");
        else bad("set_password ignored chpasswd failure");
        sigaction(SIGPIPE, NULL, &after);
        if (before.sa_handler == after.sa_handler)
            ok("set_password restores the SIGPIPE disposition");
        else bad("set_password changed the SIGPIPE disposition");

        setenv("COPPER_FAKE_CHPASSWD", "early", 1);
        if (set_password("alice", "s3cret") != 0)
            ok("set_password survives an early-exiting child");
        else bad("set_password succeeded with an early-exiting child");

        setenv("COPPER_FAKE_CHPASSWD", "short", 1);
        if (set_password("alice", "s3cret") != 0)
            ok("set_password reports a partial write / short read");
        else bad("set_password ignored a partial write");
        setenv("COPPER_FAKE_CHPASSWD", "ok", 1);
    }

    /* --- pending record schema and trust checks --- */
    {
        struct pending_setup p;
        unlink(FIRSTBOOT_PENDING);
        if (write_pending("pnd", 2001, 2002, "/home/pnd") == 0 &&
            stat(FIRSTBOOT_PENDING, &st) == 0 && st.st_uid == 0 &&
            (st.st_mode & 07777) == 0600 &&
            read_pending(&p) == 1 && strcmp(p.user, "pnd") == 0 &&
            p.uid == 2001 && p.gid == 2002 &&
            strcmp(p.home, "/home/pnd") == 0)
            ok("pending record round-trips with root-only 0600 mode");
        else bad("pending record write/read failed");

        unlink(FIRSTBOOT_PENDING);
        symlink("/etc/passwd", FIRSTBOOT_PENDING);
        if (read_pending(&p) == -1) ok("pending symlink is refused");
        else bad("pending symlink was accepted");
        unlink(FIRSTBOOT_PENDING);

        write_text(FIRSTBOOT_PENDING,
                   "user=pnd\\nuid=2001\\ngid=2002\\nhome=/home/pnd\\n");
        chmod(FIRSTBOOT_PENDING, 0644);
        if (read_pending(&p) == -1) ok("pending with 0644 mode is refused");
        else bad("pending with wrong mode was accepted");
        chmod(FIRSTBOOT_PENDING, 0600);
        if (read_pending(&p) == 1) ok("pending with 0600 mode is accepted");
        else bad("pending with 0600 mode was rejected");

        write_text(FIRSTBOOT_PENDING, "user=pnd\\nuid=2001\\ngid=2002\\n");
        if (read_pending(&p) == -1) ok("pending missing home key is refused");
        else bad("pending missing key was accepted");

        write_text(FIRSTBOOT_PENDING,
                   "user=pnd\\nuid=2001\\ngid=2002\\nhome=/home/pnd\\nextra=1\\n");
        if (read_pending(&p) == -1) ok("pending with unknown key is refused");
        else bad("pending with unknown key was accepted");

        write_text(FIRSTBOOT_PENDING,
                   "user=pnd\\nuid=2001\\ngid=2002\\nhome=/home/else\\n");
        if (read_pending(&p) == -1) ok("pending home mismatch is refused");
        else bad("pending with mismatched home was accepted");

        write_text(FIRSTBOOT_PENDING,
                   "user=pnd\\nuid=02001\\ngid=2002\\nhome=/home/pnd\\n");
        if (read_pending(&p) == -1) ok("pending non-canonical uid is refused");
        else bad("pending with leading-zero uid was accepted");

        write_text(FIRSTBOOT_PENDING,
                   "user=pnd\\nuid=2001\\ngid=2002\\nhome=/home/pnd\\n");
        if (chown(FIRSTBOOT_PENDING, 4242, 0) == 0) {
            if (read_pending(&p) == -1)
                ok("pending owned by another uid is refused");
            else bad("pending owned by another uid was accepted");
            chown(FIRSTBOOT_PENDING, 0, 0);
        } else {
            bad("could not chown pending file to another uid");
        }
        unlink(FIRSTBOOT_PENDING);
    }

    /* --- a group file past a megabyte streams through intact --- */
    {
        FILE *g = fopen("/etc/group", "w");
        if (!g) bad("could not build the large group file");
        else {
            fputs("root:x:0:\\nseedgroup:x:1000:\\nwheel:x:10:ann\\nbj:x:2000:\\n",
                  g);
            for (int i = 0; i < 60000; i++)
                fprintf(g, "filler%05d:x:%d:\\n", i, 30000 + i);
            fclose(g);
        }
        if (add_group_member("bj", "big") == 0) {
            FILE *in = fopen("/etc/group", "r");
            struct stat lst;
            int lines = 0, bj_ok = 0, first_ok = 0, last_ok = 0;
            char lbuf[256];
            if (in && fstat(fileno(in), &lst) == 0 && S_ISREG(lst.st_mode)) {
                while (fgets(lbuf, sizeof lbuf, in)) {
                    lbuf[strcspn(lbuf, "\\n")] = '\\0';
                    lines++;
                    if (strcmp(lbuf, "bj:x:2000:big") == 0) bj_ok = 1;
                    if (strcmp(lbuf, "filler00000:x:30000:") == 0) first_ok = 1;
                    if (strcmp(lbuf, "filler59999:x:89999:") == 0) last_ok = 1;
                }
                int big = lst.st_size > 1000000;
                fclose(in);
                if (big && lines == 60004 && bj_ok && first_ok && last_ok)
                    ok("1MiB+ group file keeps every line while adding a member");
                else bad("large group file was truncated or altered");
            } else {
                if (in) fclose(in);
                bad("could not reread the large group file");
            }
        } else bad("add_group_member failed on the large group file");
    }

    return fails ? 1 : 0;
}
EOF

if gcc -std=c11 -Wall -Wextra -Wno-unused-parameter -I "$(dirname "$SRC")" \
        "$TMP/check.c" -o "$TMP/check" 2>"$TMP/cc.log"; then
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$TMP/etc' /etc || exit 90
        mount --bind '$TMP/home' /home || exit 91
        if [ -e /bin/busybox ]; then
            mount --bind '$TMP/no-busybox' /bin/busybox || exit 92
        else
            echo 'no /bin/busybox to shim' >&2; exit 93
        fi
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
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$NA/etc' /etc || { echo 'bind mount failed'; exit 1; }
        mount --bind '$NA/home' /home || { echo 'home bind mount failed'; exit 1; }
        if [ -e /bin/busybox ]; then
            mount --bind '$TMP/no-busybox' /bin/busybox || { echo 'busybox bind failed'; exit 1; }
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
    out=$(unshare --mount --uts --propagation private /bin/sh -c "
        mount --bind '$PL/etc' /etc || { echo 'bind mount failed'; exit 1; }
        mount --bind '$PL/home' /home || { echo 'home bind mount failed'; exit 1; }
        if [ -e /bin/busybox ]; then
            mount --bind '$TMP/no-busybox' /bin/busybox || { echo 'busybox bind failed'; exit 1; }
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
echo "firstboot interrupted setup: password failure keeps pending; next run resumes"
RS="$TMP/resume"
mkdir -p "$RS/etc" "$RS/home"
if gcc -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter \
        -I "$(dirname "$SRC")" "$SRC" -o "$RS/wizard" 2>"$RS/cc.log"; then
    cp -a /etc/. "$RS/etc/" 2>/dev/null
    printf 'root:x:0:0:root:/root:/bin/sh\nseeduser:x:1000:1000:Seed User:/home/seeduser:/bin/sh\n' \
        > "$RS/etc/passwd"
    printf 'root:x:0:\nseedgroup:x:1000:\nwheel:x:10:\n' > "$RS/etc/group"
    printf 'root:!:19000:0:99999:7:::\nseeduser:!:19000:0:99999:7:::\n' \
        > "$RS/etc/shadow"
    run_wizard() {
        mode=$1; admin=$2; login=$3
        unshare --mount --uts --propagation private /bin/sh -c "
            mount --bind '$RS/etc' /etc || exit 91
            mount --bind '$RS/home' /home || exit 92
            if [ -e /bin/busybox ]; then
                mount --bind '$TMP/no-busybox' /bin/busybox || exit 93
            fi
            cd /tmp
            COPPER_FAKE_CHPASSWD='$mode' FIRSTBOOT_PLAIN=1 \
                FIRSTBOOT_ADMIN='$admin' FIRSTBOOT_USER='$login' \
                exec python3 '$TMP/driver.py' '$RS/wizard'
        " 2>&1
    }

    out=$(run_wizard fail y resbo)
    rc=$?
    if [ $rc -ne 0 ] && [ -f "$RS/etc/copper-firstboot.pending" ] &&
       [ ! -e "$RS/etc/copper-firstboot.done" ] &&
       grep -q '^resbo:' "$RS/etc/passwd" &&
       grep -Eq '^wheel:x:10(:.*)?resbo' "$RS/etc/group"; then
        ok "failed passwords exit nonzero, leave pending, write no done marker"
    else
        bad "password failure did not stop cleanly with a pending record"
        printf '%s\n' "$out" | tail -n 5
        ls "$RS/etc" | grep copper-firstboot || true
    fi
    pend_mode=$(stat -c '%a %u' "$RS/etc/copper-firstboot.pending" 2>/dev/null)
    if [ "$pend_mode" = "600 0" ]; then
        ok "pending record is root-owned 0600"
    else
        bad "pending record mode/owner is '$pend_mode', expected '600 0'"
    fi

    out=$(run_wizard ok n otherlog)
    rc=$?
    if [ $rc -ne 0 ] &&
       printf '%s' "$out" | grep -q 'A setup for resbo was interrupted'
    then
        if ! grep -q '^otherlog:' "$RS/etc/passwd" && [ -f "$RS/etc/copper-firstboot.pending" ]; then
            ok "pending setup refuses a different login and stays pending"
        else
            bad "different login changed records while a setup was pending"
        fi
    else
        bad "pending setup did not refuse a different login"
        printf '%s\n' "$out" | tail -n 5
    fi

    out=$(run_wizard ok n resbo)
    rc=$?
    if [ $rc -eq 0 ]; then
        ok "resumed run with the pending login succeeds"
    else
        bad "resumed run failed (exit $rc)"
        printf '%s\n' "$out" | tail -n 8
    fi
    if [ -f "$RS/etc/copper-firstboot.done" ] &&
       [ "$(head -n 1 "$RS/etc/copper-firstboot.done")" = resbo ]; then
        ok "resumed run writes the done marker"
    else
        bad "resumed run did not write the done marker"
    fi
    if [ ! -e "$RS/etc/copper-firstboot.pending" ]; then
        ok "resumed run clears the pending record"
    else
        bad "pending record still present after resume"
    fi
    if grep -Eq '^wheel:x:10(:.*)?resbo' "$RS/etc/group"; then
        bad "resume with admin=n left resbo in wheel"
    else
        ok "resume with admin=n removes wheel from the account"
    fi
    if [ "$(grep -c '^resbo:' "$RS/etc/passwd")" = 1 ] &&
       [ "$(grep -c '^resbo:' "$RS/etc/group")" = 1 ]; then
        ok "resume neither duplicates nor rebuilds the account records"
    else
        bad "resume duplicated or lost the account records"
    fi
else
    bad "resume wizard did not build"
    sed 's/^/       /' "$RS/cc.log"
fi

echo
if [ $fails -gt 0 ]; then
    echo "firstboot-account: $fails check(s) failed"
    exit 1
fi
echo "firstboot-account: all good"
