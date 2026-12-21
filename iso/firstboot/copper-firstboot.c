/*
 * copper-firstboot — first-boot personalization, in the spirit of the OOBE
 * on real distros / Windows. systemd runs this once (until the marker
 * /etc/copper-firstboot.done exists).
 * 
 * Now i realized something, why is everything named copper_name i mean bruh ok bro we get it T-T
 *
 * Draws the boot animation, then a centred table of every question, then
 * applies the answers.
 *
 * Live-session only for now (the overlay is tmpfs, so it re-runs next
 * boot) — real persistence is a later phase.
 */

#define _GNU_SOURCE

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/reboot.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

static void banner(void) {
    printf("\n===================================================\n");
    printf("         Welcome to Copper Linux\n");
    printf("===================================================\n");
    printf("A couple of questions and you're in. This is a live\n");
    printf("session: it runs from the ISO, and at the end you can\n");
    printf("hand it a spare disk so your files are kept.\n\n");
}

/* stdin_eof: a rejected answer with closed stdin spins forever. */
static int stdin_eof;

static int read_line(char *buf, size_t cap) {
    if (!fgets(buf, cap, stdin)) { stdin_eof = 1; return 0; }
    buf[strcspn(buf, "\n")] = '\0';
    return 1;
}


static int term_cols = 80, term_rows = 25;

/* Query the terminal: VGA lies about size, and serial/pty windows differ. */
static void term_size(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        term_cols = ws.ws_col;
        term_rows = ws.ws_row;
    }
}

/* A real terminal only: on a serial console this would erase scrollback. */
static int ui_fancy;

static void ui_init(void) {
    term_size();
    ui_fancy = isatty(STDOUT_FILENO) && isatty(STDIN_FILENO) &&
               term_cols >= 46 && term_rows >= 14;
}

static void msleep(int ms) { usleep((useconds_t)ms * 1000); }

/* Reset the scroll region before erasing: otherwise \033[H homes to the
   region's top and a scrolled console draws everything low. */
static void clr(void)      { fputs("\033[r\033[2J\033[H", stdout); }
static void at(int r, int c) { printf("\033[%d;%dH", r, c); }

/* Only account questions: desktop/shell/audio/init are details with working defaults. */
enum { F_NAME, F_USER, F_HOST, F_ROOTPW, F_USERPW, F_ADMIN, F_TZ, F_COUNT };

#define FIELD_CAP 192

static int valid_user(const char *s);
static int valid_host(const char *s);
static int valid_tz(const char *s);

struct field {
    const char *label;
/* Help lives under the table; in the value cell it left debris after typed characters. */
    const char *help;
    const char *ask;       /* the status line while this one is live */
    const char *reject;    /* why the last answer was not accepted */
    char value[FIELD_CAP];
    int  secret;
    int  has_value;
/* Validate every answer pasted into a shell command (hostname, timezone) before use. */
    int (*ok)(const char *);
};

static int ok_host(const char *s) { return !s[0] || valid_host(s); }
static int ok_tz(const char *s)   { return !s[0] || valid_tz(s); }
static int ok_pw(const char *s)   { return s[0] != '\0'; }
/* Blank/Enter keeps the documented default of administrator rights on. */
static int ok_yesno(const char *s) {
    if (!s[0]) return 1;
    if (s[1] == '\0' && strchr("yYnN", s[0])) return 1;
    return strcmp(s, "yes") == 0 || strcmp(s, "no") == 0 ||
           strcmp(s, "YES") == 0 || strcmp(s, "NO") == 0;
}


/* Initialise every field member: a missing `secret` would print a password. */
#define FIELD(lbl, hlp, prompt, rej, sec, chk) \
    { (lbl), (hlp), (prompt), (rej), {0}, (sec), 0, (chk) }

static struct field fields[F_COUNT] = {
    FIELD("Your name",     "Enter alone to use \"friend\"",
          "What should Copper call you?", 0, 0, NULL),
    FIELD("Username",      "letters, digits, dash and underscore",
          "Pick a login name", "Letters, digits, dash and underscore only", 0, valid_user),
    FIELD("Hostname",      "Enter alone to use \"copperlinux\"",
          "Name this machine",
          "Letters, digits, dot and dash only", 0, ok_host),
    FIELD("Root password", 0,
          "Set the root password",
          "A password cannot be blank", 1, ok_pw),
    FIELD("Your password", 0,
          "Set your own password",
          "A password cannot be blank", 1, ok_pw),
    FIELD("Administrator", "Enter alone for yes; can use sudo and admin tools",
          "Give this account administrator rights?",
          "Answer y or n", 0, ok_yesno),
    FIELD("Timezone",      "Enter alone to use \"UTC\", or Europe/London",
          "Timezone, e.g. Europe/London",
          "That does not look like a timezone", 0, ok_tz),
};

#define LABEL_COL 18

#define BOX_PAD 3

/* VALUE_COL derives from the same row geometry, so cursor and text cannot disagree. */
#define VALUE_COL (box_left + 1 + BOX_PAD + LABEL_COL + 2)

static int box_w(void) {
    int w = term_cols - 8;
    if (w > 66) w = 66;
    if (w < 40) w = 40;
    return w;
}

static int box_left;

static void box_begin(int w, int rows) {
    box_left = (term_cols - w) / 2;
    if (box_left < 0) box_left = 0;
    (void)rows;
}

/* Absolute rows only: cursor-relative layout drifts after any scrolling. */
static void box_line(const char *text, int w, int row) {
    int room = w - 2;
    int len = (int)strlen(text);
/* Truncate, never wrap: a wrapped status line tears a hole in the table wall. */
    if (len > room) len = room;
    int pad = room - len;
    at(row, box_left + 1);
    printf("|%.*s%*s|", len, text, pad, "");
}

static void box_rule(int w, int row) {
    char bar[80];
    memset(bar, '-', (size_t)(w - 2));
    bar[w - 2] = '\0';
    at(row, box_left + 1);
    printf("+%s+", bar);
}

static void render_form(int active, const char *status) {
    int w = box_w();
    int total = 4 + F_COUNT + 2;
    int top = (term_rows - total) / 2;
    if (top < 1) top = 1;   /* screen rows are 1-based; row 0 is not a row */

    clr();
    box_begin(w, total);

    int r = top;
    box_rule(w, r++);
    box_line("   Copper Linux  -  first boot setup", w, r++);
    box_rule(w, r++);

    const int first_field = r;

    for (int i = 0; i < F_COUNT; i++, r++) {
        char shown[220];
        const struct field *f = &fields[i];
        if (f->secret && f->has_value) {
            int n = (int)strlen(f->value);
            if (n > 40) n = 40;
            for (int k = 0; k < n; k++) shown[k] = '*';
            shown[n] = '\0';
        } else if (f->has_value) {
            snprintf(shown, sizeof shown, "%s", f->value);
        } else {
            shown[0] = '\0';     /* empty. Never a hint -- see struct field. */
        }
        char row[256];
        snprintf(row, sizeof row, "%*s%-*s %s", BOX_PAD, "", LABEL_COL,
                 f->label, shown);
        box_line(row, w, r);
    }

    box_rule(w, r++);

    char line[256];
    const char *help =
        (active >= 0 && active < F_COUNT) ? fields[active].help : 0;
    if (help && *help)
        snprintf(line, sizeof line, " %s  --  %s", status, help);
    else
        snprintf(line, sizeof line, " %s", status);
    box_line(line, w, r++);
    box_rule(w, r);

    if (active >= 0) at(first_field + active, VALUE_COL);
}


static struct termios saved_tio;
static int raw_on;

/* Raw mode, but keep ISIG so Ctrl-C still kills the wizard. */
static void raw_begin(void) {
    if (!isatty(STDIN_FILENO)) return;
    struct termios t;
    if (tcgetattr(STDIN_FILENO, &t) != 0) return;
    saved_tio = t;
    t.c_lflag &= (tcflag_t)~(ICANON | ECHO);
    t.c_cc[VMIN] = 1;
    t.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &t) == 0) raw_on = 1;
}

static void raw_end(void) {
    if (raw_on) { tcsetattr(STDIN_FILENO, TCSANOW, &saved_tio); raw_on = 0; }
}

static void erase_left(int n) {
    while (n-- > 0) { putchar('\b'); putchar(' '); putchar('\b'); }
}

static int valid_user(const char *u) {
    if (!u[0]) return 0;
    size_t n = strlen(u);
    if (n > 32) return 0;
    if (!(isalpha((unsigned char)u[0]) || u[0] == '_')) return 0;
/* root already exists: accepting it would skip creation and reuse uid 0. */
    if (strcmp(u, "root") == 0) return 0;
    for (const char *p = u + 1; *p; p++)
        if (!(isalnum((unsigned char)*p) || *p == '_' || *p == '-'))
            return 0;
    return 1;
}

static int valid_host(const char *h) {
    if (!h[0]) return 0;
    size_t n = strlen(h);
    if (n > 63) return 0;
/* `hostname %s` has no `--`: a leading dash would be read as an option. */
    if (*h == '-') return 0;
    if (*h == '.' || h[n - 1] == '.' || strstr(h, "..") != NULL) return 0;
    int label = 0;
    for (const char *p = h; ; p++) {
        if (*p == '.' || *p == '\0') {
            if (label == 0 || label > 63) return 0;
            if (p[-1] == '-') return 0;
            if (*p == '\0') break;
            label = 0;
            continue;
        }
        if (!(isalnum((unsigned char)*p) || *p == '-')) return 0;
        if (*p == '-' && label == 0) return 0;
        label++;
    }
    return 1;
}

static int valid_tz(const char *z) {
    if (!z[0] || strlen(z) > 100) return 0;
/* Same reason: this value reaches `ln -sf` and `echo > /etc/timezone`. */
    if (*z == '-') return 0;
/* Relative zone name only: no absolute path, empty component or trailing /. */
    if (*z == '/' || z[strlen(z) - 1] == '/' || strstr(z, "//") != NULL)
        return 0;
    for (const char *p = z; *p; p++)
        if (!(isalnum((unsigned char)*p) || *p == '_' || *p == '-' ||
              *p == '+' || *p == '/'))
            return 0;
    return 1;   /* bare zones (UTC) and paths (America/New_York) both OK */
}

/* A login shell must be a root-owned executable regular file. The wizard
   passes it to adduser, which records it in /etc/passwd. */
static int valid_shell(const char *path) {
    if (!path || path[0] != '/') return 0;
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode) || st.st_uid != 0) return 0;
    if ((st.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;
    return access(path, X_OK) == 0;
}

/* Account files ship with no trailing newline; appending welds two records into
   one unparseable line, so add the missing byte before any append. */
static void ensure_trailing_newline(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) return;
    if (fseek(f, -1, SEEK_END) == 0 && fgetc(f) != '\n') {
        fclose(f);
        FILE *w = fopen(path, "a");
        if (w) { fputc('\n', w); fclose(w); }
        return;
    }
    fclose(f);
}

/* Write a buffer in full, retrying interrupted writes. */
static int write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}

static int file_size_at(const char *path, off_t *out) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return -1;
    *out = st.st_size;
    return 0;
}

static void truncate_to(const char *path, off_t size) {
    if (size < 0) return;
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return;
    (void)ftruncate(fd, size);
    (void)close(fd);
}

/* Append one record and report write/close errors instead of ignoring them. */
static int append_record(const char *path, const char *data) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
                  0644);
    if (fd < 0) return -1;
    int rc = write_all(fd, data, strlen(data));
    if (close(fd) != 0) rc = -1;
    return rc;
}

/* Transform one line (without its newline). Return 0 to copy the input line,
   1 to write the malloc'd replacement, 2 to drop the line, -1 on error. */
typedef int (*group_line_cb)(const char *line, size_t len, void *ctx,
                             char **out, size_t *out_len);

/* Stream /etc/group into a fresh temp file and rename it into place. Every
   line is transformed, including records past any former buffer limit, and a
   read or write failure discards the temp instead of installing a partial
   copy. When require_found is set, a callback that never saw its group leaves
   the file untouched and returns -1. */
static int rewrite_group_file(group_line_cb cb, void *ctx, int require_found,
                              int *found_flag) {
    ensure_trailing_newline("/etc/group");
    FILE *in = fopen("/etc/group", "r");
    if (!in) return -1;
    char tmpl[] = "/etc/group.XXXXXX";
    int fd = mkstemp(tmpl);
    if (fd < 0) { fclose(in); return -1; }

    char *line = NULL;
    size_t cap = 0;
    ssize_t nr;
    int bad = 0;
    while ((nr = getline(&line, &cap, in)) != -1) {
        size_t len = (size_t)nr;
        if (memchr(line, '\0', len) != NULL) { bad = 1; break; }
        if (len > 0 && line[len - 1] == '\n') len--;
        char *out = NULL;
        size_t olen = 0;
        int action = cb(line, len, ctx, &out, &olen);
        if (action == 2) { free(out); continue; }
        if (action < 0 || action > 1) { free(out); bad = 1; break; }
        const char *wbuf = action == 1 ? out : line;
        size_t wlen = action == 1 ? olen : len;
        if (write_all(fd, wbuf, wlen) != 0 || write_all(fd, "\n", 1) != 0) {
            free(out);
            bad = 1;
            break;
        }
        free(out);
    }
    if (!bad && ferror(in)) bad = 1;
    free(line);
    fclose(in);
    if (!bad && require_found && (!found_flag || !*found_flag)) bad = 2;
    if (bad) {
        close(fd);
        unlink(tmpl);
        return -1;
    }
    if (fchmod(fd, 0644) != 0 || fsync(fd) != 0) {
        close(fd);
        unlink(tmpl);
        return -1;
    }
    if (close(fd) != 0) {
        unlink(tmpl);
        return -1;
    }
    if (rename(tmpl, "/etc/group") != 0) {
        unlink(tmpl);
        return -1;
    }
    return 0;
}

struct group_member_ctx {
    const char *group;
    size_t glen;
    const char *user;
    size_t ulen;
    int add;
    int found;
};

static int group_member_cb(const char *line, size_t l, void *vctx,
                           char **out, size_t *out_len) {
    struct group_member_ctx *c = vctx;
    if (c->found) return 0;
    if (l <= c->glen || strncmp(line, c->group, c->glen) != 0 ||
        line[c->glen] != ':')
        return 0;
    c->found = 1;
    const char *c1 = memchr(line, ':', l);
    const char *c2 = c1 ? memchr(c1 + 1, ':', (size_t)(line + l - (c1 + 1))) : NULL;
    const char *c3 = c2 ? memchr(c2 + 1, ':', (size_t)(line + l - (c2 + 1))) : NULL;
    if (!c3) return -1;
    size_t prefix = (size_t)(c3 + 1 - line);
    const char *m = line + prefix;
    size_t mlen = l - prefix;
    int present = 0;
    size_t pos = 0;
    while (pos < mlen) {
        size_t end = pos;
        while (end < mlen && m[end] != ',') end++;
        if (end - pos == c->ulen && strncmp(m + pos, c->user, c->ulen) == 0) {
            present = 1;
            break;
        }
        pos = end + 1;
    }
    if (c->add) {
        if (present) return 0;
        size_t need = prefix + mlen + (mlen > 0 ? 1 : 0) + c->ulen;
        char *buf = malloc(need ? need : 1);
        if (!buf) return -1;
        memcpy(buf, line, prefix + mlen);
        size_t o = prefix + mlen;
        if (mlen > 0) buf[o++] = ',';
        memcpy(buf + o, c->user, c->ulen);
        o += c->ulen;
        *out = buf;
        *out_len = o;
        return 1;
    }
    if (!present) return 0;
    char *buf = malloc(l ? l : 1);
    if (!buf) return -1;
    memcpy(buf, line, prefix);
    size_t o = prefix;
    int first = 1;
    pos = 0;
    while (pos < mlen) {
        size_t end = pos;
        while (end < mlen && m[end] != ',') end++;
        if (!(end - pos == c->ulen &&
              strncmp(m + pos, c->user, c->ulen) == 0)) {
            if (!first) buf[o++] = ',';
            memcpy(buf + o, m + pos, end - pos);
            o += end - pos;
            first = 0;
        }
        pos = end + 1;
    }
    *out = buf;
    *out_len = o;
    return 1;
}

/* Add or remove a login in a supplementary group by rewriting /etc/group
   atomically. This is the C fallback for busybox addgroup/delgroup, so group
   membership (including the wheel decision) does not depend on the applet
   being available or seeing the same file. */
static int add_group_member(const char *group, const char *user) {
    struct group_member_ctx c = { group, strlen(group), user, strlen(user), 1, 0 };
    return rewrite_group_file(group_member_cb, &c, 1, &c.found) == 0 ? 0 : -1;
}

static int remove_group_member(const char *group, const char *user) {
    struct group_member_ctx c = { group, strlen(group), user, strlen(user), 0, 0 };
    return rewrite_group_file(group_member_cb, &c, 1, &c.found) == 0 ? 0 : -1;
}

struct group_delete_ctx {
    const char *group;
    size_t glen;
    int gid;
    int found;
};

static int group_delete_cb(const char *line, size_t l, void *vctx,
                           char **out, size_t *out_len) {
    (void)out;
    (void)out_len;
    struct group_delete_ctx *c = vctx;
    if (l <= c->glen || strncmp(line, c->group, c->glen) != 0 ||
        line[c->glen] != ':')
        return 0;
    const char *c1 = memchr(line, ':', l);
    const char *c2 = c1 ? memchr(c1 + 1, ':', (size_t)(line + l - (c1 + 1))) : NULL;
    const char *c3 = c2 ? memchr(c2 + 1, ':', (size_t)(line + l - (c2 + 1))) : NULL;
    if (!c3) return 0;
    char num[16];
    size_t gl = (size_t)(c3 - (c2 + 1));
    if (gl == 0 || gl >= sizeof num) return 0;
    memcpy(num, c2 + 1, gl);
    num[gl] = '\0';
    char *endp = NULL;
    long gid = strtol(num, &endp, 10);
    if (!endp || *endp != '\0' || gid != c->gid) return 0;
    c->found = 1;
    return 2;
}

/* Roll back the primary group created earlier in this setup attempt. Only a
   matching name and gid are removed; a pre-existing group with the same name
   is left alone. */
static int delete_group_entry(const char *group, int gid) {
    struct group_delete_ctx c = { group, strlen(group), gid, 0 };
    return rewrite_group_file(group_delete_cb, &c, 1, &c.found) == 0 ? 0 : -1;
}

/* Publish one /etc/skel file only after the whole copy has succeeded. A failed
   open or write leaves the destination untouched and removes the temp file. */
static void copy_skel_into_home(const char *home, uid_t uid, gid_t gid) {
    const char *skel = "/etc/skel";
    if (access(skel, R_OK) != 0) return;
    DIR *d = opendir(skel);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 ||
            strcmp(de->d_name, "..") == 0) continue;
        char from[512], to[512], tmp[512];
        if (snprintf(from, sizeof from, "%s/%s", skel, de->d_name)
                >= (int)sizeof from) continue;
        if (snprintf(to, sizeof to, "%s/%s", home, de->d_name)
                >= (int)sizeof to) continue;
        struct stat st;
        if (lstat(from, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        int fin = open(from, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fin < 0) continue;
        if (snprintf(tmp, sizeof tmp, "%s/.copper-skel.XXXXXX", home)
                >= (int)sizeof tmp) {
            close(fin);
            continue;
        }
        int fout = mkstemp(tmp);
        if (fout < 0) { close(fin); continue; }
        char buf[4096];
        ssize_t n;
        int bad = 0;
        while ((n = read(fin, buf, sizeof buf)) > 0) {
            if (write_all(fout, buf, (size_t)n) != 0) { bad = 1; break; }
        }
        if (n < 0) bad = 1;
        close(fin);
        if (!bad && fchmod(fout, 0644) != 0) bad = 1;
        if (!bad && fchown(fout, uid, gid) != 0) bad = 1;
        if (close(fout) != 0) bad = 1;
        if (bad) {
            unlink(tmp);
            continue;
        }
        if (rename(tmp, to) != 0) unlink(tmp);
    }
    closedir(d);
}

static void rollback_account_files(off_t pw_size, off_t gr_size,
                                   off_t sh_size) {
    truncate_to("/etc/passwd", pw_size);
    truncate_to("/etc/group", gr_size);
    truncate_to("/etc/shadow", sh_size);
}

/* Write the three account files directly: busybox adduser has failed twice here,
   and the format is ours. owned_gid is a primary group created earlier in this
   same setup attempt; -1 means no group has been created yet. Returns 0 on
   success. A pre-existing group with the same name is rejected unless its gid
   is the one this attempt created. */
static int create_user_direct_impl(const char *user, const char *shell,
                                   int owned_gid) {
/* Nine shadow fields versus seven passwd fields: one colon decides login. */
    ensure_trailing_newline("/etc/passwd");
    ensure_trailing_newline("/etc/group");
    ensure_trailing_newline("/etc/shadow");

    FILE *chk = fopen("/etc/passwd", "r");
    if (chk) {
        char line[512];
        while (fgets(line, sizeof line, chk)) {
            if (strncmp(line, user, strlen(user)) == 0 && line[strlen(user)] == ':') {
                fclose(chk);
                return 0;      /* present already, not a failure */
            }
        }
        fclose(chk);
    }

/* uid is the THIRD passwd field; reading the password field gave atoi("x")==0
   and handed every account 1000, so avoid the ids actually in use. */
    int uid = 1000;
    FILE *p = fopen("/etc/passwd", "r");
    if (!p) return 1;
    {
        char line[512];
        int used[65536];
        memset(used, 0, sizeof used);
        while (fgets(line, sizeof line, p)) {
            char *c1 = strchr(line, ':');
            if (!c1) continue;
            char *c2 = strchr(c1 + 1, ':');
            if (!c2) continue;
            int v = atoi(c2 + 1);          /* third field: uid */
            if (v > 0 && v < 65536) used[v] = 1;
        }
        fclose(p);
        while (uid < 65535 && used[uid]) uid++;
        if (uid >= 65535) return 1;   /* no id left; do not reuse one */
    }

    char home[128], gecos[256];
    snprintf(home, sizeof home, "/home/%s", user);
    snprintf(gecos, sizeof gecos, "%s", user);

/* A username that collides with an existing group (for example wheel) would
   otherwise inherit that group as its primary gid and its sudo access. Reuse
   only the group this setup attempt created, and only when its gid matches. */
    int gid = uid;
    int need_group = 1;
    struct group *grp = getgrnam(user);
    if (grp) {
        if (owned_gid < 0 || (int)grp->gr_gid != owned_gid) {
            printf("(the group name %s already exists; choose another login name)\n",
                   user);
            return 1;
        }
        gid = owned_gid;
        need_group = 0;
    } else {
        static int gused[65536];
        memset(gused, 0, sizeof gused);
        FILE *g = fopen("/etc/group", "r");
        if (g) {
            char line[512];
            while (fgets(line, sizeof line, g)) {
                char *c1 = strchr(line, ':');
                char *c2 = c1 ? strchr(c1 + 1, ':') : NULL;
                int v = c2 ? atoi(c2 + 1) : 0;
                if (v > 0 && v < 65536) gused[v] = 1;
            }
            fclose(g);
        }
        if (gid < 65536 && gused[gid]) {
            int cand = 1000;
            while (cand < 65535 && gused[cand]) cand++;
            if (cand >= 65535) return 1;
            gid = cand;
        }
        if (gid >= 65536) return 1;
    }

/* Check or create the home before publishing any account record. A regular
   file, symlink or other non-directory at the path fails here, leaving the
   account databases untouched so a retry can work. */
    struct stat hst;
    int had_home = 0, made_home = 0;
    if (lstat(home, &hst) == 0) {
        if (!S_ISDIR(hst.st_mode)) {
            printf("(note: %s is not a real directory)\n", home);
            return 1;
        }
        had_home = 1;
    } else if (errno == ENOENT) {
        if (mkdir(home, 0755) != 0) {
            printf("(note: couldn't create %s)\n", home);
            return 1;
        }
        if (lstat(home, &hst) != 0 || !S_ISDIR(hst.st_mode)) {
            printf("(note: %s is not a real directory)\n", home);
            rmdir(home);
            return 1;
        }
        made_home = 1;
    } else {
        printf("(note: couldn't inspect %s)\n", home);
        return 1;
    }

    off_t pw_size = -1, gr_size = -1, sh_size = -1;
    if (file_size_at("/etc/passwd", &pw_size) != 0 ||
        file_size_at("/etc/group", &gr_size) != 0 ||
        file_size_at("/etc/shadow", &sh_size) != 0) {
        if (made_home) rmdir(home);
        return 1;
    }

    char rec[512];
    int n;
    if (need_group) {
        n = snprintf(rec, sizeof rec, "%s:x:%d:\n", user, gid);
        if (n < 0 || (size_t)n >= sizeof rec ||
            append_record("/etc/group", rec) != 0) {
            rollback_account_files(pw_size, gr_size, sh_size);
            if (made_home) rmdir(home);
            return 1;
        }
    }

    n = snprintf(rec, sizeof rec, "%s:x:%d:%d:%s:%s:%s\n",
                 user, uid, gid, gecos, home, shell);
    if (n < 0 || (size_t)n >= sizeof rec ||
        append_record("/etc/passwd", rec) != 0) {
        rollback_account_files(pw_size, gr_size, sh_size);
        if (made_home) rmdir(home);
        return 1;
    }

/* Start locked so there is no empty-password window. Shadow has nine fields;
   an empty lastchg shifts them all and no parser accepts the record. */
    int have_shadow = 0;
    FILE *s = fopen("/etc/shadow", "r");
    if (s) {
        char line[512];
        while (fgets(line, sizeof line, s))
            if (strncmp(line, user, strlen(user)) == 0 && line[strlen(user)] == ':') {
                have_shadow = 1; break;
            }
        fclose(s);
    }
    if (!have_shadow) {
        n = snprintf(rec, sizeof rec, "%s:!:0:0:99999:7:::\n", user);
        if (n < 0 || (size_t)n >= sizeof rec ||
            append_record("/etc/shadow", rec) != 0) {
            rollback_account_files(pw_size, gr_size, sh_size);
            if (made_home) rmdir(home);
            return 1;
        }
    }

    if (chown(home, (uid_t)uid, (gid_t)gid) != 0 ||
        chmod(home, 0755) != 0) {
        printf("(note: could not set ownership on %s)\n", home);
        rollback_account_files(pw_size, gr_size, sh_size);
        if (had_home) {
            (void)chown(home, hst.st_uid, hst.st_gid);
            (void)chmod(home, hst.st_mode & 07777);
        } else if (made_home) {
            rmdir(home);
        }
        return 1;
    }

/* Copy skel files instead of hardlinking: a hardlink chowned to the new user
   would let that user rewrite /etc/skel for every future account. */
    copy_skel_into_home(home, (uid_t)uid, (gid_t)gid);
    return 0;
}

/* Kept for the test harness; the wizard itself calls the _impl form so it can
   pass the gid of the primary group it just created. */
__attribute__((unused))
static int create_user_direct(const char *user, const char *shell) {
    return create_user_direct_impl(user, shell, -1);
}

/* getpass() needs a controlling tty the forked wizard lacks; when it fails,
   print the prompt ourselves so the answer is not typed blind. */
static void ask_password(const char *prompt, char *buf, size_t cap) {
    char *p = getpass(prompt);
    if (p) {
        if (strlen(p) < cap)
            snprintf(buf, cap, "%s", p);
        else
            buf[0] = '\0';
        return;
    }
    printf("%s", prompt);
    fflush(stdout);
    if (!read_line(buf, cap)) buf[0] = '\0';
}

static void read_password(const char *prompt, char *buf, size_t cap,
                          const char *confirm_prompt) {
    char again[256];
    for (;;) {
        ask_password(prompt, buf, cap);
/* stdin_eof: closed stdin here would spin this retry loop printing errors. */
        if (stdin_eof) return;

        if (confirm_prompt) {
            ask_password(confirm_prompt, again, sizeof again);
            if (stdin_eof) return;
            if (buf[0] && strcmp(buf, again) == 0) return;
            printf("Those didn't match — try again.\n");
            fflush(stdout);
            continue;
        }
        if (buf[0]) return;
        printf("Password can't be empty.\n");
        fflush(stdout);
    }
}

/* Discard busybox's routine warnings: they buried the prompt and looked like a re-ask. */
static int run_quiet(const char *fmt, ...) {
    char cmd[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(cmd, sizeof cmd, fmt, ap);
    va_end(ap);
    char quiet[1200];
    snprintf(quiet, sizeof quiet, "%s >/dev/null 2>&1", cmd);
    return system(quiet);
}

/* Diagnostics on failure, silence on success. `fmt` must be the last named
   parameter or va_start reads garbage. */
static int run_capture(char *out, size_t cap, const char *fmt, ...) {
    char cmd[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(cmd, sizeof cmd, fmt, ap);
    va_end(ap);

    char wrapped[2300];
    snprintf(wrapped, sizeof wrapped, "%s 2>&1", cmd);

    out[0] = '\0';
    FILE *p = popen(wrapped, "r");
    if (!p) return -1;

    size_t n = fread(out, 1, cap - 1, p);
    out[n] = '\0';
    int rc = pclose(p);
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r')) out[--n] = '\0';
    return rc;
}

/* Write a root-owned configuration file without a shell. O_NOFOLLOW stops a
   planted symlink from redirecting the write elsewhere. */
static int write_file(const char *path, const char *data, mode_t mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
                  mode);
    if (fd < 0) return -1;
    size_t len = strlen(data), off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += (size_t)n;
    }
    if (fchmod(fd, mode) != 0 || close(fd) != 0) return -1;
    return 0;
}

/* Feed the credential over a pipe to busybox chpasswd, never through argv,
   the environment or a shell. SIGPIPE is ignored while the parent writes so an
   early child exit cannot kill the wizard; the child restores the default
   disposition before exec. Returns 0 only when the full record was written and
   chpasswd exited zero. */
static int set_password(const char *user, const char *pw) {
    char line[1024];
    int n = snprintf(line, sizeof line, "%s:%s\n", user, pw);
    if (n <= 0 || (size_t)n >= sizeof line) {
        printf("(password for %s is too long; it was not set)\n", user);
        memset(line, 0, sizeof line);
        return -1;
    }
    int pfd[2];
    if (pipe(pfd) != 0) {
        printf("(could not set the password for %s)\n", user);
        memset(line, 0, sizeof line);
        return -1;
    }

    struct sigaction ign, old;
    memset(&ign, 0, sizeof ign);
    ign.sa_handler = SIG_IGN;
    sigemptyset(&ign.sa_mask);
    int have_old = sigaction(SIGPIPE, &ign, &old) == 0;

    pid_t pid = fork();
    if (pid == 0) {
        struct sigaction dfl;
        memset(&dfl, 0, sizeof dfl);
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        (void)sigaction(SIGPIPE, &dfl, NULL);
        close(pfd[1]);
        if (dup2(pfd[0], STDIN_FILENO) < 0) _exit(127);
        if (pfd[0] > 2) close(pfd[0]);
        int dn = open("/dev/null", O_WRONLY | O_CLOEXEC);
        if (dn >= 0) {
            (void)dup2(dn, STDOUT_FILENO);
            (void)dup2(dn, STDERR_FILENO);
            if (dn > 2) close(dn);
        }
        execl("/bin/busybox", "busybox", "chpasswd", (char *)NULL);
        _exit(127);
    }

    close(pfd[0]);
    int failed = 0;
    if (pid < 0) {
        close(pfd[1]);
        failed = 1;
    } else {
        if (write_all(pfd[1], line, (size_t)n) != 0) failed = 1;
        if (close(pfd[1]) != 0) failed = 1;
        int st = 0;
        pid_t w;
        do {
            w = waitpid(pid, &st, 0);
        } while (w < 0 && errno == EINTR);
        if (w < 0) failed = 1;
        else if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) failed = 1;
    }
    if (have_old) (void)sigaction(SIGPIPE, &old, NULL);
    memset(line, 0, sizeof line);
    if (failed) {
        printf("(could not set the password for %s)\n", user);
        return -1;
    }
    return 0;
}

/* The interrupted-setup record: root-owned 0600, exact keys, no symlink. */
#define FIRSTBOOT_PENDING "/etc/copper-firstboot.pending"
#define FIRSTBOOT_DONE "/etc/copper-firstboot.done"

struct pending_setup {
    char user[FIELD_CAP];
    int uid;
    int gid;
    char home[FIELD_CAP];
};

static int parse_small_uint(const char *s, int *out) {
    if (!s || !*s) return -1;
    if (s[0] == '0') return -1;          /* canonical decimal, no leading zero */
    long v = 0;
    for (const char *p = s; *p; p++) {
        if (!isdigit((unsigned char)*p)) return -1;
        v = v * 10 + (*p - '0');
        if (v > 65535) return -1;
    }
    if (v <= 0) return -1;
    *out = (int)v;
    return 0;
}

/* Read the whole pending file into a bounded buffer. Shared ownership and mode
   checks keep a user-written or symlinked file from steering a resume. */
static int read_pending(struct pending_setup *p) {
    memset(p, 0, sizeof *p);
    int fd = open(FIRSTBOOT_PENDING, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return (errno == ENOENT || errno == ENOTDIR) ? 0 : -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 ||
        (st.st_mode & 07777) != 0600 || st.st_size < 0 ||
        st.st_size > 4096) {
        close(fd);
        return -1;
    }
    char buf[4097];
    size_t off = 0;
    for (;;) {
        if (off >= sizeof buf - 1) { close(fd); return -1; }
        ssize_t r = read(fd, buf + off, sizeof buf - 1 - off);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (r == 0) break;
        off += (size_t)r;
    }
    close(fd);
    if (off == 0 || memchr(buf, '\0', off) != NULL) return -1;
    buf[off] = '\0';
    if (buf[off - 1] != '\n') return -1;

    int seen_user = 0, seen_uid = 0, seen_gid = 0, seen_home = 0;
    char *line = buf;
    while (*line) {
        char *nl = strchr(line, '\n');
        if (!nl) return -1;
        *nl = '\0';
        if (!*line) return -1;
        if (strncmp(line, "user=", 5) == 0) {
            if (seen_user++) return -1;
            if (strlen(line + 5) >= sizeof p->user) return -1;
            snprintf(p->user, sizeof p->user, "%s", line + 5);
        } else if (strncmp(line, "uid=", 4) == 0) {
            if (seen_uid++ || parse_small_uint(line + 4, &p->uid) != 0)
                return -1;
        } else if (strncmp(line, "gid=", 4) == 0) {
            if (seen_gid++ || parse_small_uint(line + 4, &p->gid) != 0)
                return -1;
        } else if (strncmp(line, "home=", 5) == 0) {
            if (seen_home++) return -1;
            if (strlen(line + 5) >= sizeof p->home) return -1;
            snprintf(p->home, sizeof p->home, "%s", line + 5);
        } else {
            return -1;
        }
        line = nl + 1;
    }
    if (seen_user != 1 || seen_uid != 1 || seen_gid != 1 || seen_home != 1)
        return -1;
    if (!valid_user(p->user)) return -1;
    char want_home[FIELD_CAP + 8];
    snprintf(want_home, sizeof want_home, "/home/%s", p->user);
    if (strcmp(p->home, want_home) != 0) return -1;
    return 1;
}

static int write_pending(const char *user, int uid, int gid, const char *home) {
    char data[FIELD_CAP * 2 + 64];
    int n = snprintf(data, sizeof data, "user=%s\nuid=%d\ngid=%d\nhome=%s\n",
                     user, uid, gid, home);
    if (n < 0 || (size_t)n >= sizeof data) return -1;
    return write_file(FIRSTBOOT_PENDING, data, 0600);
}

static int write_done(const char *user, const char *name) {
    char data[FIELD_CAP * 2 + 4];
    int n = snprintf(data, sizeof data, "%s\n%s\n", user, name);
    if (n < 0 || (size_t)n >= sizeof data) return -1;
    return write_file(FIRSTBOOT_DONE, data, 0644);
}


static void type_into(int idx, const char *status, char *dest, size_t cap) {
    struct field *f = &fields[idx];

/* Cap input to the box width so a long answer cannot wrap and tear it. */
    int maxlen = box_w() - LABEL_COL - 8;
    if (maxlen > (int)cap - 1) maxlen = (int)cap - 1;
    if (maxlen < 1) maxlen = 1;

    render_form(idx, status);
    dest[0] = '\0';
    int n = 0;

    for (;;) {
        int c = getchar();
/* Record EOF, not just an empty answer, or the retry loops never end. */
        if (c == EOF) { dest[n] = '\0'; stdin_eof = 1; return; }
        if (c == '\r' || c == '\n') break;
        if (c == 127 || c == 8) {                 /* backspace */
            if (n > 0) { n--; erase_left(1); }
            continue;
        }
        if (c == 21) {                            /* Ctrl-U clears the field */
            erase_left(n);
            n = 0;
            continue;
        }
        if (c < 32 || c > 126) continue;          /* arrows, function keys */
        if (n >= maxlen) continue;
        dest[n++] = (char)c;
        putchar(f->secret ? '*' : (char)c);
    }
    dest[n] = '\0';
}

static void collect(int idx) {
    struct field *f = &fields[idx];
    f->has_value = 0;
    f->value[0] = '\0';

    if (ui_fancy) {
        raw_begin();
        const char *status = f->ask;
        for (;;) {
            if (f->secret) {
                type_into(idx, status, f->value, sizeof f->value);
                char again[FIELD_CAP];
                fields[idx].has_value = 0;
                type_into(idx, "Type it once more to be sure",
                          again, sizeof again);
/* EOF mid-confirmation must stop the loop, not re-ask forever. */
                if (stdin_eof) break;
                if (again[0] && strcmp(again, f->value) == 0) break;
                f->value[0] = '\0';
                msleep(900);
                continue;
            }
            type_into(idx, status, f->value, sizeof f->value);
            if (stdin_eof) break;   /* same, for the validating fields */
            if (f->ok && !f->ok(f->value)) {
                f->value[0] = '\0';
                status = f->reject;
                continue;
            }
            break;
        }
        raw_end();
        f->has_value = 1;
        return;
    }

    char buf[FIELD_CAP] = "";
    switch (idx) {
    case F_NAME:
        printf("Your name: ");
        fflush(stdout);
        read_line(buf, sizeof buf);
        break;
    case F_USER:
        for (;;) {
            printf("Username [letters, digits, - _]: ");
            fflush(stdout);
            if (!read_line(buf, sizeof buf)) {
/* EOF gets a known-valid name instead of spinning. */
                snprintf(buf, sizeof buf, "%s", "copper");
                break;
            }
            if (valid_user(buf)) break;
            printf("Letters, digits, dash and underscore only.\n");
        }
        break;
    case F_HOST:
        printf("Hostname [copperlinux]: ");
        fflush(stdout);
        if (read_line(buf, sizeof buf) && buf[0] && !valid_host(buf))
            buf[0] = '\0';
        break;
    case F_ROOTPW:
        read_password("Password (root): ", buf, sizeof buf,
                      "Confirm root password: ");
        break;
    case F_USERPW:
        read_password("Password (for you): ", buf, sizeof buf,
                      "Confirm your password: ");
        break;
    case F_TZ:
        printf("Timezone [UTC]: ");
        fflush(stdout);
        if (read_line(buf, sizeof buf) && buf[0] && !valid_tz(buf))
            buf[0] = '\0';
        break;
    case F_ADMIN:
        for (;;) {
            printf("Give this account administrator rights? [Y/n]: ");
            fflush(stdout);
            if (!read_line(buf, sizeof buf)) {
                buf[0] = '\0';
                break;
            }
            if (ok_yesno(buf)) break;
            printf("Answer y or n.\n");
        }
        break;
    }
    snprintf(f->value, sizeof f->value, "%s", buf);
    f->has_value = 1;
}


static const char *const apply_steps[] = {
    "hostname and networking", "your account", "passwords", "timezone", NULL
};

static void draw_progress(int upto) {
    if (!ui_fancy) return;
    int w = box_w();
    int n = 0;
    while (apply_steps[n]) n++;
    int total = 4 + n + 2;
    int top = (term_rows - total) / 2;
    if (top < 1) top = 1;

    clr();
    box_begin(w, total);

    int r = top;
    box_rule(w, r++);
    box_line("   Copper Linux  -  setting things up", w, r++);
    box_rule(w, r++);
    for (int i = 0; i < n; i++, r++) {
        char row[256];
        snprintf(row, sizeof row, "%*s[%c] %s", BOX_PAD, "",
                 i < upto ? 'x' : ' ', apply_steps[i]);
        box_line(row, w, r);
    }
    box_rule(w, r++);
    box_line(" one moment", w, r++);
    box_rule(w, r);

/* Park below the box so the next diagnostic cannot overwrite its bottom wall. */
    int park = r + 1;
    if (park > term_rows) park = term_rows;
    at(park, 1);
}

/* Test-bench overrides: skip the countdown, the done-screen hold and the
   reboot, so the persistence gate and its sabotage runs stay fast and never
   reboot the test host. Unset on a real boot. */
#define PERSIST_SECONDS_ENV "COPPER_PERSIST_SECONDS"
#define PERSIST_NOREBOOT_ENV "COPPER_PERSIST_NO_REBOOT"

static void screen_done(const char *name) {
    if (!ui_fancy) {
        printf("\n===================================================\n");
        printf("  Done -- welcome, %s.\n", name);
        printf("  Copper is yours. Type 'help' to see builtins.\n");
        printf("===================================================\n\n");
        return;
    }
    int w = box_w();
    int top = (term_rows - 5) / 2;
    if (top < 1) top = 1;

    clr();
    box_begin(w, 5);

    int r = top;
    box_rule(w, r++);
    {
        char l1[256], l2[256], l3[256];
        snprintf(l1, sizeof l1, "%*sDone -- welcome, %s.", BOX_PAD, "", name);
        snprintf(l2, sizeof l2, "%*sCopper is yours.", BOX_PAD, "");
        snprintf(l3, sizeof l3, "%*sType 'copper help' for Copper commands.",
                 BOX_PAD, "");
        box_line(l1, w, r++);
        box_line(l2, w, r++);
        box_line(l3, w, r++);
    }
    box_rule(w, r);
    if (!getenv(PERSIST_NOREBOOT_ENV)) msleep(2600);
    clr();
}


/* A COPPER-labelled spare disk becomes the writable layer, saving the session.
   Only real Copper boots are offered one; boot media and mounted disks are never
   candidates, and anything non-empty needs an explicit ERASE. */
#define PERSIST_MARKER "/var/lib/copper/live-boot"
#define PERSIST_MAX_DISKS 16
#define PERSIST_NAME 32

/* Marker names the boot disk and current upper layer, bare of /dev/. */
static char boot_media_disk[PERSIST_NAME];
static char boot_upper_disk[PERSIST_NAME];

/* Marker written by /init on every boot: media, upper, persist, persist_state,
   persist_reason. A missing marker is a boot that never reached the marker
   writer; a malformed one is refused instead of guessed at. */
static char boot_media_disk[PERSIST_NAME];
static char boot_upper_disk[PERSIST_NAME];
static char boot_persist_kind[16];
static char boot_persist_state[16];
static char boot_persist_reason[24];

/* Accept exactly "/dev/<name>" where name is a plain kernel device name that
   fits the marker's fixed buffers. */
static int marker_dev_name(const char *v, char *dst, size_t cap) {
    if (strncmp(v, "/dev/", 5) != 0) return -1;
    const char *n = v + 5;
    size_t len = strlen(n);
    if (len == 0 || len >= cap) return -1;
    for (const char *p = n; *p; p++) {
        if (!isalnum((unsigned char)*p) && *p != '-' && *p != '_' && *p != '.')
            return -1;
    }
    snprintf(dst, cap, "%s", n);
    return 0;
}

static int one_of(const char *v, const char *const *opts) {
    for (; *opts; opts++)
        if (strcmp(v, *opts) == 0) return 1;
    return 0;
}

/* 0 = no marker, 1 = valid marker loaded into the globals, -1 = marker present
   but untrustworthy (wrong owner/mode/link, bad keys, inconsistent fields). */
static int read_boot_marker(void) {
    boot_media_disk[0] = '\0';
    boot_upper_disk[0] = '\0';
    boot_persist_kind[0] = '\0';
    boot_persist_state[0] = '\0';
    boot_persist_reason[0] = '\0';

    int fd = open(PERSIST_MARKER, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return (errno == ENOENT || errno == ENOTDIR) ? 0 : -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 ||
        (st.st_mode & 0022) != 0 || st.st_size <= 0 || st.st_size > 1024) {
        close(fd);
        return -1;
    }
    char buf[1025];
    size_t off = 0;
    for (;;) {
        if (off >= sizeof buf - 1) { close(fd); return -1; }
        ssize_t r = read(fd, buf + off, sizeof buf - 1 - off);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (r == 0) break;
        off += (size_t)r;
    }
    close(fd);
    if (off == 0 || memchr(buf, '\0', off) != NULL) return -1;
    buf[off] = '\0';
    if (buf[off - 1] != '\n') return -1;

    char media[PERSIST_NAME + 8], upper[PERSIST_NAME + 8];
    char kind[16], state[16], reason[24];
    int seen_media = 0, seen_upper = 0, seen_kind = 0, seen_state = 0,
        seen_reason = 0;
    char *line = buf;
    while (*line) {
        char *nl = strchr(line, '\n');
        if (!nl) return -1;
        *nl = '\0';
        if (!*line) return -1;
        if (strncmp(line, "media=", 6) == 0) {
            if (seen_media++) return -1;
            if (strlen(line + 6) >= sizeof media) return -1;
            snprintf(media, sizeof media, "%s", line + 6);
        } else if (strncmp(line, "upper=", 6) == 0) {
            if (seen_upper++) return -1;
            if (strlen(line + 6) >= sizeof upper) return -1;
            snprintf(upper, sizeof upper, "%s", line + 6);
        } else if (strncmp(line, "persist=", 8) == 0) {
            if (seen_kind++) return -1;
            if (strlen(line + 8) >= sizeof kind) return -1;
            snprintf(kind, sizeof kind, "%s", line + 8);
        } else if (strncmp(line, "persist_state=", 14) == 0) {
            if (seen_state++) return -1;
            if (strlen(line + 14) >= sizeof state) return -1;
            snprintf(state, sizeof state, "%s", line + 14);
        } else if (strncmp(line, "persist_reason=", 15) == 0) {
            if (seen_reason++) return -1;
            if (strlen(line + 15) >= sizeof reason) return -1;
            snprintf(reason, sizeof reason, "%s", line + 15);
        } else {
            return -1;
        }
        line = nl + 1;
    }
    if (seen_media != 1 || seen_upper != 1 || seen_kind != 1 ||
        seen_state != 1 || seen_reason != 1)
        return -1;

    char media_dev[PERSIST_NAME], upper_dev[PERSIST_NAME];
    if (marker_dev_name(media, media_dev, sizeof media_dev) != 0) return -1;

    static const char *const kinds[] = {"auto", "selector", "off", "invalid", NULL};
    static const char *const blocked[] = {"unresolved", "mount-failed", "rejected", NULL};
    int mounted = strcmp(state, "mounted") == 0;
    int ram = strcmp(state, "ram") == 0;
    if (!mounted && !ram) return -1;
    if (!one_of(kind, kinds)) return -1;

    if (mounted) {
        if (strcmp(kind, "auto") != 0 && strcmp(kind, "selector") != 0)
            return -1;
        if (strcmp(reason, "mounted") != 0) return -1;
        if (marker_dev_name(upper, upper_dev, sizeof upper_dev) != 0)
            return -1;
    } else {
        if (strcmp(upper, "ram") != 0) return -1;
        int setup = strcmp(kind, "auto") == 0 && strcmp(reason, "none") == 0;
        int disabled = strcmp(kind, "off") == 0 && strcmp(reason, "off") == 0;
        int invalid = strcmp(kind, "invalid") == 0 &&
                      strcmp(reason, "invalid") == 0;
        int blocked_now = (strcmp(kind, "auto") == 0 ||
                           strcmp(kind, "selector") == 0) &&
                          one_of(reason, blocked);
        if (!setup && !disabled && !invalid && !blocked_now) return -1;
    }

    snprintf(boot_media_disk, sizeof boot_media_disk, "%s", media_dev);
    if (mounted) snprintf(boot_upper_disk, sizeof boot_upper_disk, "%s", upper_dev);
    snprintf(boot_persist_kind, sizeof boot_persist_kind, "%s", kind);
    snprintf(boot_persist_state, sizeof boot_persist_state, "%s", state);
    snprintf(boot_persist_reason, sizeof boot_persist_reason, "%s", reason);
    return 1;
}

/* Partitions belong to their whole disk; a shared prefix does not. */
static int dev_is_part_of(const char *dev, const char *disk) {
    size_t dl = strlen(disk);
    if (dl == 0 || dev[0] == '\0') return 0;
    if (strncmp(dev, disk, dl) != 0) return 0;
    char nxt = dev[dl];
    return nxt == '\0' || (nxt >= '0' && nxt <= '9') || nxt == 'p';
}

static int is_boot_medium(const char *disk) {
    return boot_media_disk[0] && dev_is_part_of(boot_media_disk, disk);
}

static int is_partition_device(const char *dev) {
    char path[160];
    snprintf(path, sizeof path, "/sys/class/block/%s/partition", dev);
    return access(path, F_OK) == 0;
}

/* Never wipe the marker's upper disk, even if /proc/mounts disagrees. */
static int is_upper_disk(const char *disk) {
    return boot_upper_disk[0] && dev_is_part_of(boot_upper_disk, disk);
}

/* Whole-disk names /sys/block can hold that a person might attach and hand
   over as Copper's writable layer, one entry per kernel naming class:
     sd      SATA/SAS/SCSI and USB mass storage (libata presents IDE as sd too)
     hd      the pre-libata ATA/IDE class (old guests, very old hardware)
     vd      virtio-blk
     xvd     Xen paravirtual disks
     nvme    NVMe namespaces
     mmcblk  SD cards and eMMC; only mmcblk<digits> is a whole card, not
             hardware partitions such as mmcblk0boot0 or mmcblk0rpmb
     pmem    NVDIMM persistent memory
     ubd     User-Mode Linux block devices
     dasd    s390 DASD

   sr* is the optical disc, and loop, ram, zram, dm-, md, nbd and rbd are not
   storage anyone hands to this wizard. /sys/block lists whole disks only --
   partitions live below them -- so nothing here can be a partition. */
static int is_disk_name(const char *n) {
    static const char *const classes[] = {
        "sd", "hd", "vd", "xvd", "nvme", "mmcblk", "pmem", "ubd", "dasd"
    };
    for (size_t i = 0; i < sizeof classes / sizeof classes[0]; i++) {
        size_t clen = strlen(classes[i]);
        if (strncmp(n, classes[i], clen) != 0) continue;
        const char *rest = n + clen;
        if (!*rest) return 0;
        if (strcmp(classes[i], "mmcblk") == 0) {
            for (; *rest; rest++) {
                if (!isdigit((unsigned char)*rest)) return 0;
            }
        }
        return 1;
    }
    return 0;
}

/* Any mount of the disk or a partition refuses the format. */
static int disk_in_use(const char *disk) {
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) return 1;                    /* cannot prove it is free: refuse */
    char line[512];
    int used = 0;
    while (fgets(line, sizeof line, f)) {
        char *sp = strchr(line, ' ');
        if (!sp) continue;
        *sp = '\0';
        const char *dev = line;
        if (strncmp(dev, "/dev/", 5) == 0) dev += 5;
        if (dev_is_part_of(dev, disk)) {
            used = 1;
            break;
        }
    }
    fclose(f);
    return used;
}

/* A partition table means the disk is not blank, even when no filesystem sits
   on any partition: taking it from the silent one-empty-disk path would throw
   someone's layout away. /sys/block/<disk>/<part>/partition exists for every
   partition, which also covers the tables busybox blkid does not name. */
static int disk_has_partitions(const char *disk) {
    char dir[160];
    snprintf(dir, sizeof dir, "/sys/block/%s", disk);
    DIR *d = opendir(dir);
    if (!d) return 0;
    int found = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char marker[512];
        snprintf(marker, sizeof marker, "%s/%s/partition", dir, de->d_name);
        if (access(marker, F_OK) == 0) { found = 1; break; }
    }
    closedir(d);
    return found;
}

/* A disk is blank only when a standalone blkid (never a busybox applet
   symlink/wrapper) exits 0 and prints nothing. Before asking blkid, read one
   sector with dd so a dead or short device is caught as "has data". Every
   other outcome -- blkid unavailable, exit 1 or 2, non-empty output, dd
   failure -- is inconclusive and returns 1, which forces the ERASE prompt
   instead of silently formatting from the empty-disk shortcut. */
static int disk_has_fs(const char *disk) {
    char dev[PERSIST_NAME + 8];
    snprintf(dev, sizeof dev, "/dev/%s", disk);
    char out[1024];
    int rc = run_capture(out, sizeof out,
        "if command -v dd >/dev/null 2>&1; then "
        "dd if=%s of=/dev/null bs=512 count=1 >/dev/null 2>&1 || exit 4; "
        "elif [ -x /bin/busybox ]; then "
        "/bin/busybox dd if=%s of=/dev/null bs=512 count=1 >/dev/null 2>&1 || exit 4; "
        "else exit 4; fi; "
        "for b in /sbin/blkid /usr/sbin/blkid /bin/blkid /usr/bin/blkid; do "
        "[ -x \"$b\" ] || continue; "
        "rp=$(readlink -f \"$b\" 2>/dev/null) || rp=$b; "
        "case ${rp##*/} in busybox) continue ;; esac; "
        "o=$(\"$b\" %s 2>/dev/null); st=$?; "
        "printf '%%s' \"$o\"; exit $st; "
        "done; exit 3", dev, dev, dev);
    int st = rc == -1 ? -1 : (rc >> 8) & 0xff;
    if (st == 0 && out[0] == '\0') return 0;
    return 1;
}

/* A COPPER label means a disk is already persistence, with nothing to lose. Kept
   separate from disk_has_fs() because its answer no longer decides the branch. */
static int disk_is_copper(const char *disk) {
    char dev[PERSIST_NAME + 8];
    snprintf(dev, sizeof dev, "/dev/%s", disk);
    char out[256];
    run_capture(out, sizeof out,
                "if command -v blkid >/dev/null 2>&1; then blkid %s; "
                "elif [ -x /sbin/blkid ]; then /sbin/blkid %s; "
                "elif [ -x /usr/sbin/blkid ]; then /usr/sbin/blkid %s; "
                "elif [ -x /bin/busybox ]; then /bin/busybox blkid %s; "
                "fi", dev, dev, dev, dev);
    return strstr(out, "LABEL=\"COPPER\"") != NULL ||
           strstr(out, "LABEL=COPPER") != NULL;
}

static int list_spare_disks(char disks[][PERSIST_NAME]) {
    DIR *d = opendir("/sys/block");
    if (!d) return 0;
    struct dirent *de;
    int n = 0;
    while ((de = readdir(d)) != NULL && n < PERSIST_MAX_DISKS) {
        if (de->d_name[0] == '.') continue;
        if (!is_disk_name(de->d_name)) continue;
        if (is_boot_medium(de->d_name)) continue;
        if (is_upper_disk(de->d_name)) continue;
        if (disk_in_use(de->d_name)) continue;
        snprintf(disks[n], PERSIST_NAME, "%.*s", PERSIST_NAME - 1, de->d_name);
        n++;
    }
    closedir(d);

/* The live ISO itself is read-only and must never be formatted. If it was
   booted from a partition on USB, offer only the other unmounted partitions
   on that same device. This lets users keep persistence on the boot stick
   without treating its whole partition table as disposable. The selection
   path always requires an explicit ERASE confirmation. */
    if (boot_media_disk[0]) {
        DIR *blocks = opendir("/sys/block");
        if (!blocks) return n;
        while ((de = readdir(blocks)) != NULL && n < PERSIST_MAX_DISKS) {
            if (de->d_name[0] == '.' || !is_disk_name(de->d_name)) continue;
            if (strcmp(de->d_name, boot_media_disk) == 0 ||
                !is_boot_medium(de->d_name)) continue;

            char disk_path[272];
            snprintf(disk_path, sizeof disk_path, "/sys/block/%s", de->d_name);
            DIR *parts = opendir(disk_path);
            if (!parts) continue;
            struct dirent *part;
            while ((part = readdir(parts)) != NULL && n < PERSIST_MAX_DISKS) {
                if (part->d_name[0] == '.') continue;
                char marker[544];
                snprintf(marker, sizeof marker, "%s/%s/partition",
                         disk_path, part->d_name);
                if (access(marker, F_OK) != 0) continue;
                if (strcmp(part->d_name, boot_media_disk) == 0 ||
                    is_upper_disk(part->d_name) || disk_in_use(part->d_name))
                    continue;
                snprintf(disks[n], PERSIST_NAME, "%.*s",
                         PERSIST_NAME - 1, part->d_name);
                n++;
            }
            closedir(parts);
        }
        closedir(blocks);
    }
    return n;
}

static unsigned long long disk_bytes(const char *disk) {
    char path[128];
    snprintf(path, sizeof path, "/sys/class/block/%s/size", disk);
    FILE *f = fopen(path, "r");
    if (!f) {
        snprintf(path, sizeof path, "/sys/block/%s/size", disk);
        f = fopen(path, "r");
    }
    if (!f) return 0;
    unsigned long long sectors = 0;
    if (fscanf(f, "%llu", &sectors) != 1) sectors = 0;
    fclose(f);
    return sectors * 512;
}

static void disk_size_str(const char *disk, char *out, size_t cap) {
    unsigned long long b = disk_bytes(disk);
    if (b == 0) { out[0] = '\0'; return; }
    if (b >= 1000000000ULL)
        snprintf(out, cap, "%.1f GB", (double)b / 1000000000.0);
    else
        snprintf(out, cap, "%.0f MB", (double)b / 1000000.0);
}

static int wait_key(int secs) {
    struct pollfd p;
    p.fd = STDIN_FILENO;
    p.events = POLLIN;
    p.revents = 0;
    return poll(&p, 1, secs * 1000) > 0;
}

static int persist_seconds(void) {
    const char *s = getenv(PERSIST_SECONDS_ENV);
    if (!s || !*s) return 5;
    int n = atoi(s);
    if (n < 0) n = 0;
    if (n > 60) n = 60;
    return n;
}

static int format_persistence_disk(const char *dev) {
    printf("\nFormatting /dev/%s ...\n", dev);
    fflush(stdout);
/* Search for mkfs.ext4 instead of trusting PATH: it moves between /sbin and
   /usr/sbin. -F accepts a disk with no partitions. */
    char why[1024] = "";
    if (run_capture(why, sizeof why,
                    "if command -v mkfs.ext4 >/dev/null 2>&1; then "
                    "mkfs.ext4 -q -F -L COPPER /dev/%s; "
                    "elif [ -x /sbin/mkfs.ext4 ]; then "
                    "/sbin/mkfs.ext4 -q -F -L COPPER /dev/%s; "
                    "elif [ -x /usr/sbin/mkfs.ext4 ]; then "
                    "/usr/sbin/mkfs.ext4 -q -F -L COPPER /dev/%s; "
                    "else echo 'mkfs.ext4 is not in this image'; exit 127; fi",
                    dev, dev, dev) != 0) {
        printf("Could not format /dev/%s.\n", dev);
        if (why[0]) printf("  %s\n", why);
        printf("Persistence stays off; this session is unaffected.\n");
        return -1;
    }
    run_quiet("/bin/busybox sync");
    return 0;
}

/* The writable layer is the disk's upper/ directory, not the disk root: /init
   mounts the disk on /mnt/upper and hands overlayfs upperdir=/mnt/upper/upper.
   Answers copied to the disk root would sit where no boot ever looks, so the
   wizard writes them into that same subdirectory. PERSIST_UPPER_SUBDIR is the
   one name both sides must agree on; tests/config-gate.sh compares it with the
   upperdir= line in iso/live/init. */
#define PERSIST_UPPER_SUBDIR "upper"
#define PERSIST_CARRY_MNT "/mnt/copper-persist"
/* Test bench: a plain directory stands in for the mounted disk, so the copy
   layout is exercised without a loop device or a real format. */
#define PERSIST_CARRY_ROOT_ENV "COPPER_PERSIST_CARRY_ROOT"
/* The image always carries /bin/busybox; a host test without it points this at
   a shim, so the copy path runs instead of failing on an absent applet. */
#define PERSIST_BUSYBOX_ENV "COPPER_BUSYBOX"

static const char *busybox_path(void) {
    const char *p = getenv(PERSIST_BUSYBOX_ENV);
    return (p && *p) ? p : "/bin/busybox";
}

static int carry_firstboot_answers(const char *dev, const char *user) {
    const char *bench = getenv(PERSIST_CARRY_ROOT_ENV);
    const char *bb = busybox_path();
    const char *mnt = PERSIST_CARRY_MNT;
    int mounted = 0;

    if (bench && *bench) {
        mnt = bench;
    } else {
        run_quiet("%s mkdir -p %s", bb, PERSIST_CARRY_MNT);
        if (run_quiet("%s mount -t ext4 /dev/%s %s", bb, dev, mnt) != 0) {
            printf("(could not reopen /dev/%s to carry your answers across)\n", dev);
            return -1;
        }
        mounted = 1;
    }

    char upper[512];
    int n = snprintf(upper, sizeof upper, "%s/%s", mnt, PERSIST_UPPER_SUBDIR);
    if (n < 0 || (size_t)n >= sizeof upper) {
        printf("(the disk's path is too long to carry your answers across)\n");
        if (mounted) run_quiet("%s umount %s", bb, mnt);
        return -1;
    }
    run_quiet("%s mkdir -p %s/etc %s/home", bb, upper, upper);
/* -a preserves modes so shadow stays private; missing files are skipped. */
    run_quiet("%s cp -a /etc/passwd /etc/shadow /etc/group "
              "/etc/hostname /etc/hosts /etc/localtime /etc/timezone "
              "/etc/copper-firstboot.done /etc/copper-desktop "
              "/etc/copper.conf %s/etc/", bb, upper);
    run_quiet("%s cp -a /home/. %s/home/", bb, upper);
    run_quiet("%s sync", bb);

/* Read the marker back. A copy that did not land is exactly the failure this
   used to report as success, and the next boot then asked everything again. */
    char marker[600];
    n = snprintf(marker, sizeof marker, "%s/etc/copper-firstboot.done", upper);
    int carried = 0;
    if (n > 0 && (size_t)n < sizeof marker) {
        FILE *f = fopen(marker, "r");
        if (f) {
            char who[FIELD_CAP];
            who[0] = '\0';
            if (!fgets(who, sizeof who, f)) who[0] = '\0';
            fclose(f);
            who[strcspn(who, "\r\n")] = '\0';
            carried = who[0] && (user[0] == '\0' || strcmp(who, user) == 0);
        }
    }

    int unmounted = 1;
    if (mounted && run_quiet("%s umount %s", bb, mnt) != 0) {
        unmounted = 0;
        printf("(could not unmount /dev/%s cleanly; a reboot clears it up)\n", dev);
    }
    if (!carried) {
        printf("(your answers did not land on /dev/%s; the next boot asks again)\n", dev);
        return -1;
    }
    if (unmounted)
        printf("Your answers are on it, so the next boot does not ask again.\n");
    return 0;
}

/* Reboot so the disk is live now, after the sync above. The override is for
   tests, which must never reboot their host. */
static void reboot_into_persistence(void) {
    if (getenv(PERSIST_NOREBOOT_ENV)) {
        printf("Reboot to turn persistence on — after that your files are kept.\n");
        return;
    }
    printf("Rebooting now — your files are kept from this point on.\n");
    fflush(stdout);
    run_quiet("/bin/busybox sync");
    reboot(RB_AUTOBOOT);
    /* Only reached if the kernel refused the request. */
    printf("Could not reboot automatically — reboot when you are ready.\n");
}

static int offer_persistence(const char *user) {
    int marker = read_boot_marker();
    if (marker == 0) return 0;

    printf("\n");
    printf("Keeping your files\n");

/* A marker that exists but fails its schema is never guessed at: no scan, no
   list, no format, no carry. */
    if (marker < 0) {
        printf("  The live boot record is malformed, so Copper will not guess which\n");
        printf("  disk is safe to touch. This session runs in RAM; nothing is scanned,\n");
        printf("  formatted or copied.\n");
        return 1;
    }

/* An upper disk already means persistence: say so, instead of printing
   "nothing is saved" right after the reboot that enabled it. */
    if (strcmp(boot_persist_state, "mounted") == 0) {
        printf("  Already on: your files are kept on /dev/%s and are still here\n",
               boot_upper_disk);
        printf("  after a reboot. Nothing to set up.\n");
        return 1;
    }

/* The live session itself recorded why it is in RAM. Off, an invalid selector
   and a named disk that failed all mean the same here: no scan, no format,
   no carry -- the boot command already decided this session stays in RAM. */
    if (strcmp(boot_persist_kind, "off") == 0) {
        printf("  Persistence was disabled by copper.persist=off -- running this\n");
        printf("  session in RAM. Nothing is scanned, formatted or copied.\n");
        return 1;
    }
    if (strcmp(boot_persist_kind, "invalid") == 0) {
        printf("  The copper.persist= value was not valid -- running this session in\n");
        printf("  RAM. Nothing is scanned, formatted or copied.\n");
        return 1;
    }
    if (strcmp(boot_persist_reason, "none") != 0) {
        printf("  The requested persistence disk was not usable (%s) -- running this\n",
               boot_persist_reason);
        printf("  session in RAM. Nothing is scanned, formatted or copied.\n");
        return 1;
    }

    char disks[PERSIST_MAX_DISKS][PERSIST_NAME];
    int n = list_spare_disks(disks);

    if (n == 0) {
        printf("  Copper is running live, so nothing is saved when you reboot, and\n");
        printf("  no unused storage is attached that could change that. Add a spare\n");
        printf("  disk (in VMware: the VM settings), or make a separate partition\n");
        printf("  on the boot USB. Copper can label that partition COPPER while\n");
        printf("  keeping the live boot partition and whole device untouched.\n");
        return 1;
    }

/* One blank or already-COPPER disk is safe to take without a question; reusing
   it was the missing case that forced a needless ERASE on repeat VM boots.
   Two candidates, a disk with files, or a disk with a partition table still go
   to the explicit prompt. */
    if (n == 1 && (disk_is_copper(disks[0]) ||
                   (!is_partition_device(disks[0]) && !disk_has_fs(disks[0]) &&
                    !disk_has_partitions(disks[0])))) {
        int already = disk_is_copper(disks[0]);
        char sz[32];
        disk_size_str(disks[0], sz, sizeof sz);

        if (already) {
            /* Nothing to format, and no countdown: the disk is already a
               persistence disk and there is no destructive act to escape. The
               session that was on it comes back on the next boot. */
            printf("  Already on: your files are kept on /dev/%s and are still\n",
                   disks[0]);
            printf("  here after a reboot. Nothing to set up.\n");
        } else {
            int secs = persist_seconds();
            printf("  Copper is running live, so nothing is saved when you reboot. One\n");
            printf("  empty disk is attached, so Copper formats it and keeps your files\n");
            printf("  on it from now on.\n");
            printf("\n");
            printf("      %-12s %s\n", disks[0], sz);
            printf("\n");
            printf("  Formatting /dev/%s in %d seconds — press Enter to skip.\n",
                   disks[0], secs);
            fflush(stdout);
            if (wait_key(secs)) {
                char skip[8];
                read_line(skip, sizeof skip);
                printf("\nSkipped — this session stays in RAM.\n");
                return 1;
            }
            printf("\n");
            if (format_persistence_disk(disks[0]) != 0) return 1;
            printf("\nDone. /dev/%s is labeled COPPER.\n", disks[0]);
        }

        carry_firstboot_answers(disks[0], user);
        reboot_into_persistence();
        return 1;
    }

    /* More than one candidate, or one that already has files on it: list them
       and make the disk be named and the erasure confirmed. */
    printf("  Copper is running live, so nothing is saved when you reboot. Pick a\n");
    printf("  disk below and it is wiped, formatted and then keeps your files from\n");
    printf("  the next boot on. Press Enter alone to leave everything as it is.\n");
    printf("\n");
    for (int i = 0; i < n; i++) {
        char sz[32];
        disk_size_str(disks[i], sz, sizeof sz);
        printf("      %-12s %s\n", disks[i], sz);
    }
    printf("\n");
    printf("Disk to keep files on [none]: ");
    fflush(stdout);

    char pick[64];
    if (!read_line(pick, sizeof pick) || !pick[0]) {
        printf("Nothing selected — this session stays in RAM.\n");
        return 1;
    }
    const char *dev = pick;
    if (strncmp(dev, "/dev/", 5) == 0) dev += 5;

    int idx = -1;
    for (int i = 0; i < n; i++)
        if (strcmp(disks[i], dev) == 0) { idx = i; break; }
    if (idx < 0) {
        printf("\"%s\" is not one of the disks above — nothing was touched.\n", pick);
        return 1;
    }

    printf("\n  WARNING: /dev/%s will be erased completely.\n", dev);
    printf("  Type ERASE (capital letters) to go ahead: ");
    fflush(stdout);
    char confirm[64];
    if (!read_line(confirm, sizeof confirm) || strcmp(confirm, "ERASE") != 0) {
        printf("Not confirmed — /dev/%s was left alone.\n", dev);
        return 1;
    }

    if (format_persistence_disk(dev) != 0) return 1;
    printf("\nDone. /dev/%s is labeled COPPER.\n", dev);
    carry_firstboot_answers(dev, user);
    reboot_into_persistence();
    return 1;
}

/* Supplementary groups on both fresh setup and a resumed one. A demotion
   recorded as admin=n also removes wheel so the account no longer carries
   sudo/polkit access. _seatd lets the session user reach root-run seatd;
   render/video/input are conventional DRM/input fallback groups when no
   logind/udev ACL applies. Missing supplementary groups are harmless. */
static void apply_groups(const char *user, int want_admin) {
    if (want_admin) {
        run_quiet("/bin/busybox addgroup %s wheel", user);
        (void)add_group_member("wheel", user);
    } else {
        run_quiet("/bin/busybox delgroup %s wheel", user);
        (void)remove_group_member("wheel", user);
    }
    const char *supp[] = {"users", "audio", "video", "render", "input",
                          "dialout", "cdrom", "netdev", "_seatd", NULL};
    for (const char **g = supp; *g; g++) {
/* Missing supplementary groups are harmless; quiet output avoids "bad record" noise. */
        run_quiet("/bin/busybox addgroup %s %s", user, *g);
        (void)add_group_member(*g, user);
    }
}

static void configure_host(const char *host) {
    char line[FIELD_CAP + 2];
    snprintf(line, sizeof line, "%s\n", host);
    if (write_file("/etc/hostname", line, 0644) != 0)
        printf("(could not write /etc/hostname)\n");
    char hosts[FIELD_CAP * 2 + 96];
    snprintf(hosts, sizeof hosts,
             "127.0.0.1 localhost %s\n"
             "::1 localhost ip6-localhost ip6-loopback\n", host);
    if (write_file("/etc/hosts", hosts, 0644) != 0)
        printf("(could not write /etc/hosts)\n");
    if (sethostname(host, strlen(host)) != 0)
        printf("(could not set the hostname to %s)\n", host);
}

static void configure_timezone(const char *tz) {
    char zfile[FIELD_CAP + 64];
    snprintf(zfile, sizeof zfile, "/usr/share/zoneinfo/%s", tz);
    if (access(zfile, R_OK) == 0) {
        char tzline[FIELD_CAP + 2];
        snprintf(tzline, sizeof tzline, "%s\n", tz);
        (void)unlink("/etc/localtime");
        if (symlink(zfile, "/etc/localtime") != 0)
            printf("(could not set /etc/localtime)\n");
        if (write_file("/etc/timezone", tzline, 0644) != 0)
            printf("(could not write /etc/timezone)\n");
    } else {
        printf("(timezone %s not found, staying on UTC)\n", tz);
    }
}

/* Default desktop is xfce, the one in the base image. Settings are defaults
   an advanced user may edit later. */
static void write_desktop_defaults(const char *shell_word,
                                   const char *audio_word) {
    if (write_file("/etc/copper-desktop", "xfce\n", 0644) != 0)
        printf("(could not write /etc/copper-desktop)\n");
    char conf[512];
    snprintf(conf, sizeof conf,
             "# Copper Linux settings (written by the first-boot wizard).\n"
             "# shell=bash|zsh, audio=pulseaudio|pipewire.\n"
             "# systemd is Copper's only init.\n"
             "shell=%s\n"
             "audio=%s\n", shell_word, audio_word);
    if (write_file("/etc/copper.conf", conf, 0644) != 0)
        printf("(could not write /etc/copper.conf)\n");
}

/* A pending record means the account exists but passwords, timezone, groups
   or the done marker were not finished. Resume only when the existing
   account, its primary group name and its home still match the record. */
static int resume_pending(const struct pending_setup *p, const char *name,
                          const char *host, const char *tz,
                          const char *rootpw, const char *userpw,
                          int want_admin) {
    struct passwd *pw = getpwnam(p->user);
    if (!pw) {
        printf("\nThe interrupted setup for %s cannot be resumed: the account is missing.\n",
               p->user);
        return 1;
    }
    if ((int)pw->pw_uid != p->uid || (int)pw->pw_gid != p->gid ||
        strcmp(pw->pw_dir, p->home) != 0) {
        printf("\nThe account %s no longer matches the interrupted setup; nothing was changed.\n",
               p->user);
        return 1;
    }
    struct group *gr = getgrgid((gid_t)p->gid);
    if (!gr || strcmp(gr->gr_name, p->user) != 0) {
        printf("\nThe primary group for %s no longer matches the interrupted setup; nothing was changed.\n",
               p->user);
        return 1;
    }
    struct stat hst;
    if (lstat(p->home, &hst) != 0 || !S_ISDIR(hst.st_mode)) {
        printf("\nThe home directory %s is not usable; nothing was changed.\n",
               p->home);
        return 1;
    }

    if (!ui_fancy) printf("\nFinishing the interrupted setup for %s...\n", p->user);
    draw_progress(0);
    configure_host(host);
    draw_progress(1);
    apply_groups(p->user, want_admin);
    draw_progress(2);

/* Set both passwords here, after the account, not interleaved with progress.
   A failure keeps the pending record and writes no done marker, so the next
   wizard run resumes the same way. */
    int pw_ok = set_password("root", rootpw);
    if (set_password(p->user, userpw) != 0) pw_ok = -1;
    if (pw_ok != 0) {
        printf("\nPasswords could not be set, so setup is not finished.\n");
        printf("The next boot asks again and resumes from here.\n");
        return 1;
    }
    configure_timezone(tz);
    draw_progress(4);

    if (write_done(p->user, name) != 0) {
        printf("(could not write the setup marker)\n");
        return 1;
    }
    if (unlink(FIRSTBOOT_PENDING) != 0)
        printf("(could not clear the interrupted-setup record)\n");
    write_desktop_defaults("bash", "pulseaudio");

/* Offer persistence only after the done-marker, so an interrupt still leaves
   a finished account. Hold the screen only when a page was actually shown. */
    if (offer_persistence(p->user) && ui_fancy) {
        printf("\nPress Enter to continue. ");
        fflush(stdout);
        char hold[8];
        read_line(hold, sizeof hold);
    }

    screen_done(name);
    return 0;
}

int main(void) {
    char name[FIELD_CAP];
    char user[FIELD_CAP];
    char host[FIELD_CAP];
    char tz[FIELD_CAP];
    char rootpw[FIELD_CAP];
    char userpw[FIELD_CAP];

/* Unbuffered stdout: /dev/console is fully buffered, so a prompt with no
   newline stays invisible until something else flushes it. */
    setvbuf(stdout, NULL, _IONBF, 0);

    ui_init();
    banner();

    for (int i = 0; i < F_COUNT; i++) collect(i);

/* EOF means no account at all, never one built from empty buffers. */
    if (stdin_eof) {
        printf("\nNo answers were entered, so no account was set up.\n");
        return 1;
    }

    snprintf(name, sizeof name, "%s",
             fields[F_NAME].value[0] ? fields[F_NAME].value : "friend");
    snprintf(user, sizeof user, "%s", fields[F_USER].value);
    snprintf(host, sizeof host, "%s",
             fields[F_HOST].value[0] ? fields[F_HOST].value : "copperlinux");
    snprintf(tz, sizeof tz, "%s",
             fields[F_TZ].value[0] ? fields[F_TZ].value : "UTC");
    snprintf(rootpw, sizeof rootpw, "%s", fields[F_ROOTPW].value);
    snprintf(userpw, sizeof userpw, "%s", fields[F_USERPW].value);

/* Defaults for the unasked four are constants; every consumer still gets a value. */
    const char *shell_word = "bash";
    const char *shell_path = "/usr/bin/bash";
    const char *audio_word = "pulseaudio";
    int want_admin = !(fields[F_ADMIN].value[0] == 'n' ||
                       fields[F_ADMIN].value[0] == 'N');

/* An interrupted earlier run leaves a pending record. A readable one for this
   login resumes; a different login is refused so two half-built accounts can
   never coexist. A malformed record is refused outright. */
    struct pending_setup pend;
    int pending = read_pending(&pend);
    if (pending < 0) {
        printf("\nThe interrupted-setup record is unreadable; nothing was changed.\n");
        return 1;
    }
    if (pending > 0) {
        if (strcmp(pend.user, user) != 0) {
            printf("\nA setup for %s was interrupted. Run the wizard with %s as the login name.\n",
                   pend.user, pend.user);
            return 1;
        }
        return resume_pending(&pend, name, host, tz, rootpw, userpw,
                              want_admin);
    }

/* An existing account must never be treated as the new user: root is the
   dangerous case, and any system account would be reused and re-chowned. */
    if (getpwnam(user) != NULL) {
        printf("\nThe account %s already exists; nothing was changed.\n", user);
        return 1;
    }
/* Reject any existing group name before either account path can reuse its gid
   (wheel would otherwise grant sudo despite an administrator answer of n). */
    if (getgrnam(user) != NULL) {
        printf("\nThe name %s is already a group; choose another login name.\n",
               user);
        return 1;
    }
    if (!rootpw[0] || !userpw[0]) {
        printf("\nPasswords are required; nothing was changed.\n");
        return 1;
    }
    if (!valid_shell(shell_path)) {
        printf("\nLogin shell %s is not a usable root-owned shell.\n",
               shell_path);
        return 1;
    }

    if (!ui_fancy) printf("\nSetting things up...\n");


    draw_progress(0);
    configure_host(host);
    draw_progress(1);

/* addgroup first: without -G the group must already exist. Use the long
   --disabled-password (short -D is ambiguous on this busybox) and -s bash;
   on failure write the account files directly rather than abort the boot. */
    run_quiet("/bin/busybox addgroup %s", user);
    int owned_gid = -1;
    {
        struct group *own = getgrnam(user);
        if (own && own->gr_gid <= 65535) owned_gid = (int)own->gr_gid;
    }

    char why[1024] = "";
    if (run_capture(why, sizeof why,
                    "/bin/busybox adduser --disabled-password -G %s "
                    "-h /home/%s -s %s %s",
                    user, user, shell_path, user) != 0) {
        printf("(adduser failed, writing the account files directly)\n");
        if (why[0]) printf("  busybox said: %s\n", why);
        if (create_user_direct_impl(user, shell_path, owned_gid) != 0) {
            printf("Couldn't create user %s.\n", user);
            if (owned_gid >= 0) (void)delete_group_entry(user, owned_gid);
            return 1;
        }
    }
    run_quiet("/bin/busybox cp -a /etc/skel/.bashrc /home/%s/.bashrc", user);
    run_quiet("/bin/busybox chown %s:%s /home/%s/.bashrc", user, user, user);
    run_quiet("/bin/busybox cp -a /etc/skel/.zshrc /home/%s/.zshrc", user);
    run_quiet("/bin/busybox chown %s:%s /home/%s/.zshrc", user, user, user);
/* adduser's home inherited the setgid bit on the reviewed image. 0755 is the
   documented mode and matches the direct-account fallback above. */
    run_quiet("/bin/busybox chmod 0755 /home/%s", user);

/* Record the account identity before anything else can fail, so a power cut
   from here on resumes instead of hitting "account already exists". */
    struct passwd *pw = getpwnam(user);
    if (!pw || pw->pw_uid > 65535 || pw->pw_gid > 65535 || !pw->pw_dir[0] ||
        write_pending(user, (int)pw->pw_uid, (int)pw->pw_gid, pw->pw_dir) != 0) {
        printf("(could not record the new account's identity)\n");
        return 1;
    }

    apply_groups(user, want_admin);
    draw_progress(2);

/* Set both passwords here, after the account, not interleaved with progress.
   A failure keeps the pending record and writes no done marker, so the next
   wizard run resumes without rebuilding the account. */
    int pw_ok = set_password("root", rootpw);
    if (set_password(user, userpw) != 0) pw_ok = -1;
    if (pw_ok != 0) {
        printf("\nPasswords could not be set, so setup is not finished.\n");
        printf("The next boot asks again and resumes from here.\n");
        return 1;
    }

    configure_timezone(tz);
    draw_progress(4);

/* Marker line 1 is the login name; line 2 is the display name. */
    if (write_done(user, name) != 0) {
        printf("(could not write the setup marker)\n");
        return 1;
    }
    if (unlink(FIRSTBOOT_PENDING) != 0)
        printf("(could not clear the interrupted-setup record)\n");
    write_desktop_defaults(shell_word, audio_word);

/* Offer persistence only after the done-marker, so an interrupt still leaves
   a finished account. Hold the screen only when a page was actually shown. */
    if (offer_persistence(user) && ui_fancy) {
        printf("\nPress Enter to continue. ");
        fflush(stdout);
        char hold[8];
        read_line(hold, sizeof hold);
    }

    screen_done(name);
    return 0;
}
