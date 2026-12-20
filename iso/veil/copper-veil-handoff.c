/*
 * copper-veil-handoff: bounded, symlink-safe copy from one Copper Veil
 * domain's outbox/<name> to another domain's inbox/<name>.
 *
 * Usage: copper-veil-handoff <from_root> <to_root> <name>
 * Success stdout (exactly one line):
 *   ok name=<name> size=<bytes> sha256=<hex>
 *
 * Exit codes:
 *   2  usage / bad arguments
 *   3  invalid name
 *   4  invalid root or same domain
 *   5  source missing or rejected (symlink, non-regular, too large, ...)
 *   6  destination already exists
 *   7  copy, size, hash or I/O verification failure
 *   8  kernel feature unavailable (openat2, renameat2, getrandom)
 *   9  destination setup / ownership failure
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifndef SYS_openat2
#if defined(__x86_64__)
#define SYS_openat2 437
#else
#error "SYS_openat2 unknown for this architecture"
#endif
#endif
#ifndef SYS_renameat2
#if defined(__x86_64__)
#define SYS_renameat2 316
#elif defined(__aarch64__)
#define SYS_renameat2 276
#else
#error "SYS_renameat2 unknown for this architecture"
#endif
#endif
#ifndef SYS_getrandom
#if defined(__x86_64__)
#define SYS_getrandom 318
#else
#error "SYS_getrandom unknown for this architecture"
#endif
#endif

#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0400000
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 02000000
#endif

#define RESOLVE_NO_MAGICLINKS 0x02
#define RESOLVE_NO_SYMLINKS   0x04
#define RESOLVE_BENEATH       0x08
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE 1U
#endif
#define MAX_BYTES (256ULL * 1024ULL * 1024ULL)

#define IO_BUFSIZE 65536

struct open_how_local {
    uint64_t flags;
    uint64_t mode;
    uint64_t resolve;
};

static int err_code;

static int fail(int code, const char *fmt, ...)
{
    va_list ap;
    fprintf(stderr, "copper-veil-handoff: ");
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    err_code = code;
    return code;
}

/* ---------------- SHA-256 (FIPS 180-4), self-contained ---------------- */
typedef struct {
    uint32_t h[8];
    uint64_t bits;
    unsigned char buf[64];
    size_t used;
} sha256_ctx;

static const uint32_t sha256_k[64] = {
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U,
    0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
    0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U,
    0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
    0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU,
    0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
    0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
    0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U,
    0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
    0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U,
    0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U,
    0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
    0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U,
    0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
};

static uint32_t rotr32(uint32_t x, unsigned n)
{
    return (x >> n) | (x << (32 - n));
}

static void sha256_block(sha256_ctx *c, const unsigned char *p)
{
    uint32_t w[64], a, b, d, e, f, g, h, cc, t1, t2;
    int i;

    for (i = 0; i < 16; i++) {
        w[i] = ((uint32_t)p[i * 4] << 24) |
               ((uint32_t)p[i * 4 + 1] << 16) |
               ((uint32_t)p[i * 4 + 2] << 8) |
               ((uint32_t)p[i * 4 + 3]);
    }
    for (i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^
                      (w[i - 15] >> 3);
        uint32_t s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^
                      (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = c->h[0]; b = c->h[1]; cc = c->h[2]; d = c->h[3];
    e = c->h[4]; f = c->h[5]; g = c->h[6]; h = c->h[7];
    for (i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & cc) ^ (b & cc);
        t1 = h + S1 + ch + sha256_k[i] + w[i];
        t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = cc; cc = b; b = a; a = t1 + t2;
    }
    c->h[0] += a; c->h[1] += b; c->h[2] += cc; c->h[3] += d;
    c->h[4] += e; c->h[5] += f; c->h[6] += g; c->h[7] += h;
}

static void sha256_init(sha256_ctx *c)
{
    c->h[0] = 0x6a09e667U; c->h[1] = 0xbb67ae85U;
    c->h[2] = 0x3c6ef372U; c->h[3] = 0xa54ff53aU;
    c->h[4] = 0x510e527fU; c->h[5] = 0x9b05688cU;
    c->h[6] = 0x1f83d9abU; c->h[7] = 0x5be0cd19U;
    c->bits = 0;
    c->used = 0;
}

static void sha256_update(sha256_ctx *c, const void *data, size_t len)
{
    const unsigned char *p = data;
    c->bits += (uint64_t)len * 8ULL;
    while (len > 0) {
        size_t space = sizeof(c->buf) - c->used;
        size_t take = len < space ? len : space;
        memcpy(c->buf + c->used, p, take);
        c->used += take;
        p += take;
        len -= take;
        if (c->used == sizeof(c->buf)) {
            sha256_block(c, c->buf);
            c->used = 0;
        }
    }
}

static void sha256_final(sha256_ctx *c, unsigned char out[32])
{
    unsigned char pad[72];
    size_t padlen;
    uint64_t bits = c->bits;
    int i;

    memset(pad, 0, sizeof(pad));
    pad[0] = 0x80;
    padlen = (c->used < 56) ? (56 - c->used) : (120 - c->used);
    sha256_update(c, pad, padlen);
    for (i = 0; i < 8; i++)
        pad[i] = (unsigned char)(bits >> (56 - 8 * i));
    /* update() would recount these length bytes; write the block directly */
    memcpy(c->buf + c->used, pad, 8);
    c->used += 8;
    sha256_block(c, c->buf);
    for (i = 0; i < 8; i++) {
        out[i * 4] = (unsigned char)(c->h[i] >> 24);
        out[i * 4 + 1] = (unsigned char)(c->h[i] >> 16);
        out[i * 4 + 2] = (unsigned char)(c->h[i] >> 8);
        out[i * 4 + 3] = (unsigned char)(c->h[i]);
    }
}

/* ---------------- validation helpers ---------------- */
static int valid_name(const char *s)
{
    size_t i, n = strlen(s);
    if (n < 1 || n > 128)
        return 0;
    if (!((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z') ||
          (s[0] >= '0' && s[0] <= '9')))
        return 0;
    for (i = 1; i < n; i++) {
        char c = s[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'))
            return 0;
    }
    return 1;
}

static int clean_abs_path(const char *p)
{
    size_t n = strlen(p);
    if (n < 2 || n > 1024 || p[0] != '/' || p[n - 1] == '/')
        return 0;
    if (strstr(p, "//") != NULL || strstr(p, "/./") != NULL ||
        strstr(p, "/../") != NULL)
        return 0;
    if (n >= 2 && strcmp(p + n - 2, "/.") == 0)
        return 0;
    if (n >= 3 && strcmp(p + n - 3, "/..") == 0)
        return 0;
    return 1;
}

static int open_root_dir(const char *path, int *out)
{
    struct stat st;
    int fd;

    if (lstat(path, &st) != 0)
        return fail(4, "root %s: %s", path, strerror(errno));
    if (!S_ISDIR(st.st_mode))
        return fail(4, "root %s is not a real directory", path);
    fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
        return fail(4, "root %s: %s", path, strerror(errno));
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode)) {
        close(fd);
        return fail(4, "root %s changed while opening", path);
    }
    *out = fd;
    return 0;
}

static int same_file(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static int times_equal(const struct stat *a, const struct stat *b)
{
    return a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
           a->st_ctim.tv_sec == b->st_ctim.tv_sec &&
           a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

static int fill_random(unsigned char *buf, size_t len)
{
    size_t got = 0;
    while (got < len) {
        long n = syscall(SYS_getrandom, buf + got, len - got, 0U);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return fail(8, "getrandom failed: %s", strerror(errno));
        }
        if (n == 0)
            return fail(8, "getrandom returned no data");
        got += (size_t)n;
    }
    return 0;
}

static int write_all(int fd, const unsigned char *buf, size_t len)
{
    while (len > 0) {
        ssize_t n = write(fd, buf, len);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EIO;
            return -1;
        }
        buf += n;
        len -= (size_t)n;
    }
    return 0;
}

static void hex_encode(const unsigned char *in, size_t len, char *out)
{
    static const char hex[] = "0123456789abcdef";
    size_t i;
    for (i = 0; i < len; i++) {
        out[i * 2] = hex[in[i] >> 4];
        out[i * 2 + 1] = hex[in[i] & 0x0f];
    }
    out[len * 2] = '\0';
}

int main(int argc, char **argv)
{
    const char *from_arg, *to_arg, *name;
    int from_fd = -1, to_fd = -1, outbox_fd = -1, inbox_fd = -1;
    int src_fd = -1, tmp_fd = -1, verify_fd = -1;
    struct stat from_st, to_st, outbox_st, inbox_st, src_st, src_st2, src_st3;
    struct stat dst_st;
    struct open_how_local how;
    char tmpname[96];
    int tmp_created = 0, renamed = 0;
    unsigned char rnd[16], digest_a[32], digest_b[32], buf[IO_BUFSIZE];
    char hex_a[65], hex_b[65];
    sha256_ctx sha;
    uint64_t total = 0;
    unsigned long long init_size;
    int rc = 2, attempt;
    ssize_t n;

    if (argc != 4) {
        fprintf(stderr,
                "usage: copper-veil-handoff <from_root> <to_root> <name>\n");
        return 2;
    }
    from_arg = argv[1];
    to_arg = argv[2];
    name = argv[3];

    if (!clean_abs_path(from_arg) || !clean_abs_path(to_arg))
        return fail(4, "roots must be clean absolute paths");
    if (!valid_name(name))
        return fail(3, "invalid handoff file name");
    if (strcmp(from_arg, to_arg) == 0)
        return fail(4, "source and destination domains are the same");
    err_code = 0;

    if (open_root_dir(from_arg, &from_fd) != 0) {
        rc = err_code;
        goto out;
    }
    if (open_root_dir(to_arg, &to_fd) != 0) {
        rc = err_code;
        goto out;
    }
    if (fstat(from_fd, &from_st) != 0 || fstat(to_fd, &to_st) != 0) {
        rc = fail(4, "cannot stat roots");
        goto out;
    }
    if (same_file(&from_st, &to_st)) {
        rc = fail(4, "source and destination roots are the same directory");
        goto out;
    }

    if (fstatat(from_fd, "outbox", &outbox_st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISDIR(outbox_st.st_mode)) {
        rc = fail(5, "source outbox is missing or not a directory");
        goto out;
    }
    outbox_fd = openat(from_fd, "outbox",
                       O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (outbox_fd < 0) {
        rc = fail(5, "cannot open source outbox: %s", strerror(errno));
        goto out;
    }
    if (fstatat(to_fd, "inbox", &inbox_st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISDIR(inbox_st.st_mode)) {
        rc = fail(9, "destination inbox is missing or not a directory");
        goto out;
    }
    inbox_fd = openat(to_fd, "inbox",
                      O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (inbox_fd < 0) {
        rc = fail(9, "cannot open destination inbox: %s", strerror(errno));
        goto out;
    }

    memset(&how, 0, sizeof(how));
    /* O_NONBLOCK keeps a planted FIFO from blocking the open; it is a no-op
     * for the regular files we accept and rejected types are refused below. */
    how.flags = (uint64_t)(O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    how.mode = 0;
    how.resolve = (uint64_t)(RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS |
                             RESOLVE_NO_MAGICLINKS);
    errno = 0;
    src_fd = (int)syscall(SYS_openat2, outbox_fd, name, &how, sizeof(how));
    if (src_fd < 0) {
        int e = errno;
        if (e == ENOSYS)
            rc = fail(8, "openat2 is unavailable; refusing unsafe fallback");
        else
            rc = fail(5, "source outbox/%s rejected: %s", name, strerror(e));
        goto out;
    }
    if (fstat(src_fd, &src_st) != 0) {
        rc = fail(5, "cannot stat source: %s", strerror(errno));
        goto out;
    }
    if (!S_ISREG(src_st.st_mode)) {
        rc = fail(5, "source is not a regular file");
        goto out;
    }
    if (src_st.st_size < 0 ||
        (uint64_t)src_st.st_size > MAX_BYTES) {
        rc = fail(5, "source exceeds the 256 MiB handoff limit");
        goto out;
    }
    init_size = (unsigned long long)src_st.st_size;

    if (fstatat(inbox_fd, name, &dst_st, AT_SYMLINK_NOFOLLOW) == 0) {
        rc = fail(6, "destination inbox/%s already exists", name);
        goto out;
    } else if (errno != ENOENT) {
        rc = fail(9, "cannot check destination: %s", strerror(errno));
        goto out;
    }

    tmpname[0] = '\0';
    for (attempt = 0; attempt < 16; attempt++) {
        if (fill_random(rnd, sizeof(rnd)) != 0) {
            rc = err_code;
            goto out;
        }
        hex_encode(rnd, sizeof(rnd), hex_a);
        snprintf(tmpname, sizeof(tmpname), ".copper-handoff-%s", hex_a);
        tmp_fd = openat(inbox_fd, tmpname,
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                        0600);
        if (tmp_fd >= 0) {
            tmp_created = 1;
            break;
        }
        if (errno != EEXIST) {
            rc = fail(9, "cannot create temporary handoff file: %s",
                      strerror(errno));
            goto out;
        }
    }
    if (!tmp_created) {
        rc = fail(9, "could not create a unique temporary handoff file");
        goto out;
    }
    if (fchmod(tmp_fd, 0600) != 0) {
        rc = fail(9, "cannot set temporary file mode: %s", strerror(errno));
        goto out;
    }
    if (geteuid() == 0) {
        if (fstat(inbox_fd, &dst_st) != 0) {
            rc = fail(9, "cannot stat destination inbox: %s", strerror(errno));
            goto out;
        }
        if (fchown(tmp_fd, dst_st.st_uid, dst_st.st_gid) != 0) {
            rc = fail(9, "cannot set temporary file owner: %s",
                      strerror(errno));
            goto out;
        }
    }

    sha256_init(&sha);
    for (;;) {
        n = read(src_fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            rc = fail(7, "source read failed: %s", strerror(errno));
            goto out;
        }
        if (n == 0)
            break;
        if (total + (uint64_t)n > (uint64_t)init_size ||
            total + (uint64_t)n > MAX_BYTES) {
            rc = fail(7, "source grew during copy; rejected");
            goto out;
        }
        sha256_update(&sha, buf, (size_t)n);
        if (write_all(tmp_fd, buf, (size_t)n) != 0) {
            rc = fail(7, "temporary file write failed: %s", strerror(errno));
            goto out;
        }
        total += (uint64_t)n;
    }
    sha256_final(&sha, digest_a);
    if (total != (uint64_t)init_size) {
        rc = fail(7, "source size changed during copy");
        goto out;
    }
    if (fstat(src_fd, &src_st2) != 0) {
        rc = fail(7, "cannot re-stat source: %s", strerror(errno));
        goto out;
    }
    if (!S_ISREG(src_st2.st_mode) || !same_file(&src_st, &src_st2) ||
        src_st2.st_size != src_st.st_size ||
        !times_equal(&src_st, &src_st2)) {
        rc = fail(7, "source changed during copy");
        goto out;
    }
    if (fstatat(outbox_fd, name, &src_st3, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(src_st3.st_mode) || !same_file(&src_st, &src_st3) ||
        src_st3.st_size != src_st.st_size ||
        !times_equal(&src_st, &src_st3)) {
        rc = fail(7, "source name changed during copy");
        goto out;
    }
    if (fsync(tmp_fd) != 0) {
        rc = fail(7, "fsync temporary file failed: %s", strerror(errno));
        goto out;
    }
    if (close(tmp_fd) != 0) {
        tmp_fd = -1;
        rc = fail(7, "close temporary file failed: %s", strerror(errno));
        goto out;
    }
    tmp_fd = -1;

    verify_fd = openat(inbox_fd, tmpname,
                       O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (verify_fd < 0) {
        rc = fail(7, "cannot reopen temporary file for verification: %s",
                  strerror(errno));
        goto out;
    }
    sha256_init(&sha);
    total = 0;
    for (;;) {
        n = read(verify_fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            rc = fail(7, "temporary file read-back failed: %s",
                      strerror(errno));
            goto out;
        }
        if (n == 0)
            break;
        sha256_update(&sha, buf, (size_t)n);
        total += (uint64_t)n;
    }
    sha256_final(&sha, digest_b);
    hex_encode(digest_a, 32, hex_a);
    hex_encode(digest_b, 32, hex_b);
    if (total != (uint64_t)init_size || memcmp(digest_a, digest_b, 32) != 0) {
        rc = fail(7, "copy verification failed (size or SHA-256 mismatch)");
        goto out;
    }
    close(verify_fd);
    verify_fd = -1;

    errno = 0;
    if (syscall(SYS_renameat2, inbox_fd, tmpname, inbox_fd, name,
                RENAME_NOREPLACE) != 0) {
        int e = errno;
        if (e == EEXIST)
            rc = fail(6, "destination inbox/%s already exists", name);
        else if (e == ENOSYS || e == EINVAL || e == EOPNOTSUPP)
            rc = fail(8, "renameat2(RENAME_NOREPLACE) unavailable: %s",
                      strerror(e));
        else
            rc = fail(7, "atomic publish failed: %s", strerror(e));
        goto out;
    }
    renamed = 1;
    if (fsync(inbox_fd) != 0) {
        int e = errno;
        unlinkat(inbox_fd, name, 0);
        renamed = 0;
        rc = fail(7, "fsync destination inbox failed: %s", strerror(e));
        goto out;
    }

    printf("ok name=%s size=%llu sha256=%s\n", name, init_size, hex_a);
    if (fflush(stdout) != 0) {
        rc = fail(7, "stdout write failed: %s", strerror(errno));
        goto out;
    }
    rc = 0;

out:
    if (verify_fd >= 0)
        close(verify_fd);
    if (tmp_fd >= 0)
        close(tmp_fd);
    if (tmp_created && !renamed && inbox_fd >= 0) {
        if (unlinkat(inbox_fd, tmpname, 0) != 0 && errno != ENOENT)
            fprintf(stderr,
                    "copper-veil-handoff: warning: could not remove temporary file %s: %s\n",
                    tmpname, strerror(errno));
    }
    if (src_fd >= 0)
        close(src_fd);
    if (inbox_fd >= 0)
        close(inbox_fd);
    if (outbox_fd >= 0)
        close(outbox_fd);
    if (to_fd >= 0)
        close(to_fd);
    if (from_fd >= 0)
        close(from_fd);
    return rc;
}
