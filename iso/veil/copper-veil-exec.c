/*
 * copper-veil-exec: last line of defence for a Copper Veil session.
 *
 * Runs inside the transient systemd unit, already confined by the unit's
 * namespaces, cgroup BPF and resource limits.  Before exec it:
 *   1. re-checks the lease gate file (in-place bind-mounted into the unit),
 *   2. drops every environment variable outside a fixed whitelist,
 *   3. applies a Landlock ABI >= 6 filesystem ruleset and scopes,
 *   4. execs the requested command.
 *
 * Exit codes:
 *   125  setup/Landlock/environment failure (fail closed)
 *   126  lease gate denial (missing, malformed, revoked, expired, wrong id)
 *   127  exec failed
 *   2    usage error
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifndef O_PATH
#define O_PATH 010000000
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 02000000
#endif
#ifndef SYS_landlock_create_ruleset
#define SYS_landlock_create_ruleset 444
#endif
#ifndef SYS_landlock_add_rule
#define SYS_landlock_add_rule 445
#endif
#ifndef SYS_landlock_restrict_self
#define SYS_landlock_restrict_self 446
#endif

#define LL_CREATE_RULESET_VERSION 1U
#define LL_RULE_PATH_BENEATH 1

#define LL_FS_EXECUTE     (1ULL << 0)
#define LL_FS_WRITE_FILE  (1ULL << 1)
#define LL_FS_READ_FILE   (1ULL << 2)
#define LL_FS_READ_DIR    (1ULL << 3)
#define LL_FS_REMOVE_DIR  (1ULL << 4)
#define LL_FS_REMOVE_FILE (1ULL << 5)
#define LL_FS_MAKE_CHAR   (1ULL << 6)
#define LL_FS_MAKE_DIR    (1ULL << 7)
#define LL_FS_MAKE_REG    (1ULL << 8)
#define LL_FS_MAKE_SOCK   (1ULL << 9)
#define LL_FS_MAKE_FIFO   (1ULL << 10)
#define LL_FS_MAKE_BLOCK  (1ULL << 11)
#define LL_FS_MAKE_SYM    (1ULL << 12)
#define LL_FS_REFER       (1ULL << 13)
#define LL_FS_TRUNCATE    (1ULL << 14)

/* Bits 0..14: EXECUTE through TRUNCATE.  IOCTL_DEV (bit 15) is
 * deliberately not handled; the kernel keeps its existing behaviour. */
#define LL_HANDLED_FS ((1ULL << 15) - 1)

#define LL_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define LL_SCOPE_SIGNAL               (1ULL << 1)
#define LL_SCOPES (LL_SCOPE_ABSTRACT_UNIX_SOCKET | LL_SCOPE_SIGNAL)

#define LL_MIN_ABI 6
#define GATE_MAX_BYTES 256

struct ll_ruleset_attr {
    uint64_t handled_access_fs;
    uint64_t handled_access_net;
    uint64_t scoped;
};

struct ll_path_beneath_attr {
    uint64_t allowed_access;
    int32_t parent_fd;
} __attribute__((packed));

static void msg(const char *what)
{
    fprintf(stderr, "copper-veil-exec: %s\n", what);
}

static int is_hex_lower(char c)
{
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
}

static int valid_uuid(const char *s)
{
    size_t i;
    if (strlen(s) != 36)
        return 0;
    for (i = 0; i < 36; i++) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (s[i] != '-')
                return 0;
        } else if (!is_hex_lower(s[i])) {
            return 0;
        }
    }
    return 1;
}

static int check_abi(long *out)
{
    long abi;
    errno = 0;
    abi = syscall(SYS_landlock_create_ruleset, NULL, (size_t)0,
                  LL_CREATE_RULESET_VERSION);
    if (abi < 0) {
        fprintf(stderr, "copper-veil-exec: Landlock unavailable: %s\n",
                strerror(errno));
        return -1;
    }
    if (out)
        *out = abi;
    return 0;
}

static int cmd_check(void)
{
    long abi = -1;
    printf("landlock_scopes=abstract-unix-socket,signal\n");
    if (check_abi(&abi) != 0) {
        return 125;
    }
    printf("landlock_abi=%ld\n", abi);
    if (abi < LL_MIN_ABI) {
        fprintf(stderr,
                "copper-veil-exec: Landlock ABI %ld is too old (need >= %d)\n",
                abi, LL_MIN_ABI);
        return 125;
    }
    return 0;
}

/* Verify the gate file right now.  Returns 0 when the lease is active and
 * unexpired for expected_id, -1 for every denial or I/O error. */
static int verify_gate(const char *gate_path, const char *expected_id)
{
    int fd;
    struct stat st;
    char buf[GATE_MAX_BYTES + 2];
    size_t used = 0;
    ssize_t n;
    char *p, *t1, *t2, *t3;
    unsigned long long exp = 0;
    time_t now;
    size_t i;

    fd = open(gate_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "copper-veil-exec: gate refused: %s\n",
                strerror(errno));
        return -1;
    }
    if (fstat(fd, &st) != 0) {
        msg("gate refused: stat failed");
        close(fd);
        return -1;
    }
    if (!S_ISREG(st.st_mode)) {
        msg("gate refused: not a regular file");
        close(fd);
        return -1;
    }
    if (st.st_uid != 0) {
        msg("gate refused: not owned by root");
        close(fd);
        return -1;
    }
    if ((st.st_mode & 0022) != 0) {
        msg("gate refused: group or other writable");
        close(fd);
        return -1;
    }
    if (st.st_size <= 0 || st.st_size > GATE_MAX_BYTES) {
        msg("gate refused: bad size");
        close(fd);
        return -1;
    }
    while (used < sizeof(buf) - 1) {
        n = read(fd, buf + used, sizeof(buf) - 1 - used);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            msg("gate refused: read failed");
            close(fd);
            return -1;
        }
        if (n == 0)
            break;
        used += (size_t)n;
    }
    close(fd);
    if (used == 0 || used > GATE_MAX_BYTES) {
        msg("gate refused: bad content length");
        return -1;
    }
    for (i = 0; i < used; i++) {
        if (buf[i] == '\0') {
            msg("gate refused: NUL in content");
            return -1;
        }
    }
    buf[used] = '\0';

    p = buf;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
        p++;
    t1 = p;
    while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
        p++;
    if (*p)
        *p++ = '\0';
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
        p++;
    t2 = p;
    while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
        p++;
    if (*p)
        *p++ = '\0';
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
        p++;
    t3 = p;
    while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
        p++;
    if (*p)
        *p++ = '\0';
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
        p++;
    if (*p != '\0') {
        msg("gate refused: trailing data");
        return -1;
    }

    if (strcmp(t1, "active") != 0) {
        msg("gate refused: lease not active");
        return -1;
    }
    if (!valid_uuid(expected_id) || strcmp(t2, expected_id) != 0) {
        msg("gate refused: lease id mismatch");
        return -1;
    }
    if (*t3 == '\0' || strlen(t3) > 19) {
        msg("gate refused: bad expiry");
        return -1;
    }
    for (i = 0; t3[i] != '\0'; i++) {
        if (t3[i] < '0' || t3[i] > '9') {
            msg("gate refused: bad expiry");
            return -1;
        }
        exp = exp * 10ULL + (unsigned long long)(t3[i] - '0');
    }
    errno = 0;
    now = time(NULL);
    if (now == (time_t)-1) {
        msg("gate refused: clock unavailable");
        return -1;
    }
    if ((unsigned long long)now < 1700000000ULL) {
        msg("gate refused: clock implausible");
        return -1;
    }
    if (exp <= (unsigned long long)now) {
        msg("gate refused: lease expired");
        return -1;
    }
    return 0;
}

static int add_path_rule(int ruleset_fd, const char *path, uint64_t access,
                         int must_exist, int nofollow, int need_dir)
{
    int fd;
    struct stat st;
    struct ll_path_beneath_attr attr;

    fd = open(path, O_PATH | O_CLOEXEC | (nofollow ? O_NOFOLLOW : 0) |
                       (need_dir ? O_DIRECTORY : 0));
    if (fd < 0) {
        if (!must_exist && errno == ENOENT)
            return 0;
        fprintf(stderr, "copper-veil-exec: cannot open Landlock path %s: %s\n",
                path, strerror(errno));
        return -1;
    }
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "copper-veil-exec: cannot stat Landlock path %s: %s\n",
                path, strerror(errno));
        close(fd);
        return -1;
    }
    if (need_dir && !S_ISDIR(st.st_mode)) {
        fprintf(stderr, "copper-veil-exec: Landlock path %s is not a directory\n",
                path);
        close(fd);
        return -1;
    }
    attr.allowed_access = access;
    attr.parent_fd = fd;
    errno = 0;
    if (syscall(SYS_landlock_add_rule, ruleset_fd, LL_RULE_PATH_BENEATH,
                &attr, 0U) != 0) {
        fprintf(stderr, "copper-veil-exec: Landlock add_rule %s failed: %s\n",
                path, strerror(errno));
        close(fd);
        return -1;
    }
    close(fd);
    return 0;
}

static int prepare_landlock(const char *workspace)
{
    static const char *const sysdirs[] = {
        "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/proc", "/sys"
    };
    struct ll_ruleset_attr attr;
    int ruleset_fd;
    size_t i;
    uint64_t sys_access = LL_FS_EXECUTE | LL_FS_READ_FILE | LL_FS_READ_DIR;
    uint64_t dev_access = LL_FS_READ_FILE | LL_FS_WRITE_FILE |
                          LL_FS_READ_DIR | LL_FS_TRUNCATE;
    uint64_t ws_access = LL_HANDLED_FS &
                         ~(LL_FS_MAKE_CHAR | LL_FS_MAKE_BLOCK);

    memset(&attr, 0, sizeof(attr));
    attr.handled_access_fs = LL_HANDLED_FS;
    attr.handled_access_net = 0;
    attr.scoped = LL_SCOPES;

    ruleset_fd = (int)syscall(SYS_landlock_create_ruleset, &attr,
                              sizeof(attr), 0U);
    if (ruleset_fd < 0) {
        fprintf(stderr,
                "copper-veil-exec: Landlock create_ruleset failed: %s\n",
                strerror(errno));
        return -1;
    }

    for (i = 0; i < sizeof(sysdirs) / sizeof(sysdirs[0]); i++) {
        if (add_path_rule(ruleset_fd, sysdirs[i], sys_access, 0, 0, 1) != 0) {
            close(ruleset_fd);
            return -1;
        }
    }
    if (add_path_rule(ruleset_fd, "/dev", dev_access, 1, 0, 1) != 0) {
        close(ruleset_fd);
        return -1;
    }
    if (add_path_rule(ruleset_fd, workspace, ws_access, 1, 1, 1) != 0) {
        close(ruleset_fd);
        return -1;
    }
    return ruleset_fd;
}

static int enforce_landlock(int ruleset_fd)
{
    errno = 0;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
        fprintf(stderr, "copper-veil-exec: no_new_privs failed: %s\n",
                strerror(errno));
        close(ruleset_fd);
        return -1;
    }
    errno = 0;
    if (syscall(SYS_landlock_restrict_self, ruleset_fd, 0U) != 0) {
        fprintf(stderr, "copper-veil-exec: Landlock restrict_self failed: %s\n",
                strerror(errno));
        close(ruleset_fd);
        return -1;
    }
    close(ruleset_fd);
    return 0;
}

static int is_required_env(const char *name)
{
    return strcmp(name, "HOME") == 0 || strcmp(name, "PATH") == 0 ||
           strcmp(name, "TMPDIR") == 0 ||
           strcmp(name, "COPPER_VEIL_DOMAIN") == 0 ||
           strcmp(name, "COPPER_VEIL_INBOX") == 0 ||
           strcmp(name, "COPPER_VEIL_OUTBOX") == 0;
}

static int is_abs_env(const char *name)
{
    return strcmp(name, "HOME") == 0 || strcmp(name, "PATH") == 0 ||
           strcmp(name, "TMPDIR") == 0 ||
           strcmp(name, "COPPER_VEIL_INBOX") == 0 ||
           strcmp(name, "COPPER_VEIL_OUTBOX") == 0 ||
           strcmp(name, "XDG_CONFIG_HOME") == 0 ||
           strcmp(name, "XDG_CACHE_HOME") == 0 ||
           strcmp(name, "XDG_DATA_HOME") == 0 ||
           strcmp(name, "XDG_STATE_HOME") == 0;
}

static int sanitize_env(void)
{
    static const char *const keep[] = {
        "HOME", "PATH", "TMPDIR", "USER", "LOGNAME", "LANG", "TERM",
        "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
        "XDG_STATE_HOME", "COPPER_VEIL_DOMAIN", "COPPER_VEIL_INBOX",
        "COPPER_VEIL_OUTBOX"
    };
    char *saved[sizeof(keep) / sizeof(keep[0])];
    size_t i, n = sizeof(keep) / sizeof(keep[0]);
    int rc = 0;

    memset(saved, 0, sizeof(saved));
    for (i = 0; i < n; i++) {
        const char *v = getenv(keep[i]);
        if (v != NULL) {
            if (v[0] == '\0') {
                if (is_required_env(keep[i])) {
                    fprintf(stderr,
                            "copper-veil-exec: required environment %s is empty\n",
                            keep[i]);
                    rc = -1;
                    goto out;
                }
                continue;
            }
            if (is_abs_env(keep[i]) && v[0] != '/') {
                fprintf(stderr,
                        "copper-veil-exec: environment %s must be absolute\n",
                        keep[i]);
                rc = -1;
                goto out;
            }
            saved[i] = strdup(v);
            if (saved[i] == NULL) {
                msg("out of memory while sanitizing environment");
                rc = -1;
                goto out;
            }
        } else if (is_required_env(keep[i])) {
            fprintf(stderr, "copper-veil-exec: required environment %s is missing\n",
                    keep[i]);
            rc = -1;
            goto out;
        }
    }

    if (clearenv() != 0) {
        msg("clearenv failed");
        rc = -1;
        goto out;
    }
    for (i = 0; i < n; i++) {
        if (saved[i] != NULL && setenv(keep[i], saved[i], 1) != 0) {
            fprintf(stderr, "copper-veil-exec: setenv %s failed: %s\n",
                    keep[i], strerror(errno));
            rc = -1;
            goto out;
        }
    }
out:
    for (i = 0; i < n; i++) {
        if (saved[i] != NULL) {
            volatile char *p = saved[i];
            size_t len = strlen(saved[i]);
            while (len-- > 0)
                *p++ = '\0';
            free(saved[i]);
        }
    }
    return rc;
}

static int usage(void)
{
    fprintf(stderr,
            "usage: copper-veil-exec --check\n"
            "       copper-veil-exec --workspace DIR --gate FILE --lease UUID -- CMD [ARGS...]\n");
    return 2;
}

int main(int argc, char **argv)
{
    const char *workspace = NULL, *gate = NULL, *lease = NULL;
    int i = 1, cmd_index;
    long abi = -1;

    if (argc == 2 && strcmp(argv[1], "--check") == 0)
        return cmd_check();
    if (argc < 2)
        return usage();

    while (i < argc && strcmp(argv[i], "--") != 0) {
        const char *opt = argv[i];
        if (i + 1 >= argc)
            return usage();
        if (strcmp(opt, "--workspace") == 0) {
            if (workspace != NULL)
                return usage();
            workspace = argv[i + 1];
        } else if (strcmp(opt, "--gate") == 0) {
            if (gate != NULL)
                return usage();
            gate = argv[i + 1];
        } else if (strcmp(opt, "--lease") == 0) {
            if (lease != NULL)
                return usage();
            lease = argv[i + 1];
        } else {
            return usage();
        }
        i += 2;
    }
    if (i >= argc || strcmp(argv[i], "--") != 0)
        return usage();
    cmd_index = i + 1;
    if (cmd_index >= argc)
        return usage();
    if (workspace == NULL || gate == NULL || lease == NULL)
        return usage();
    if (workspace[0] != '/' || gate[0] != '/') {
        msg("workspace and gate paths must be absolute");
        return 2;
    }
    if (!valid_uuid(lease)) {
        msg("lease id is not a canonical lowercase UUID");
        return 2;
    }
    if (check_abi(&abi) != 0 || abi < LL_MIN_ABI) {
        if (abi > 0 && abi < LL_MIN_ABI)
            fprintf(stderr, "copper-veil-exec: Landlock ABI %ld too old\n", abi);
        return 125;
    }

    /* Early gate check so a revoked/expired lease is refused before any
     * ruleset work; verify_gate runs again immediately before restrict. */
    if (verify_gate(gate, lease) != 0)
        return 126;
    if (sanitize_env() != 0)
        return 125;
    {
        int ruleset_fd = prepare_landlock(workspace);
        if (ruleset_fd < 0)
            return 125;

        /* Binding-time check: verify the gate and enforce Landlock as close
         * to exec as this helper can make them.  A revocation that lands
         * after this read is handled by stopping the unit's control group. */
        if (verify_gate(gate, lease) != 0) {
            close(ruleset_fd);
            return 126;
        }
        if (enforce_landlock(ruleset_fd) != 0)
            return 125;
    }
    execvp(argv[cmd_index], &argv[cmd_index]);
    fprintf(stderr, "copper-veil-exec: exec %s failed: %s\n",
            argv[cmd_index], strerror(errno));
    return 127;
}
