/*
 * copper-veil-pty: reliable PTY proxy for `copper-veil lease run`.
 *
 * systemd-run 255's `--pty --wait` mode races fast-exiting units: the unit
 * can finish before systemd-run has attached its PTY forwarder, losing the
 * session output and leaving systemd-run stuck in its event loop forever.
 * This helper owns the PTY instead.  It allocates a fresh pseudo-terminal,
 * tells systemd-run (which just waits for the unit) to connect the unit's
 * standard streams to that terminal via TTYPath, and forwards bytes between
 * our own stdin/stdout and the master side until the unit has exited and all
 * buffered output has been drained.
 *
 * Usage:
 *   copper-veil-pty -- <systemd-run args...>
 *
 * The helper prepends StandardInput/Output/Error=tty and TTYPath=<slave> to
 * the supplied systemd-run arguments, then executes `systemd-run` (found via
 * PATH, which the CLI sets to a fixed root-owned path).  There is no shell.
 *
 * Exit codes:
 *   2    usage error (missing `--`, no arguments, or --pty/--pipe supplied)
 *   125  local PTY setup / fork / wait failure
 *   otherwise the exit status reported by systemd-run (128+signal if it was
 *   killed by a signal)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define BUF_SIZE 65536
#define RETRY_MS 20
#define POLL_MS 100

static volatile sig_atomic_t got_term = 0;
static volatile sig_atomic_t got_winch = 0;

static void on_term(int sig) {
    got_term = sig;
}

static void on_winch(int sig) {
    (void)sig;
    got_winch = 1;
}

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int write_all(int fd, const unsigned char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && errno == EAGAIN) {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            int r = poll(&pfd, 1, 100);
            if (r < 0 && errno != EINTR)
                return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static void usage(void) {
    static const char msg[] =
        "usage: copper-veil-pty -- <systemd-run arguments...>\n";
    (void)write_all(STDERR_FILENO, (const unsigned char *)msg, sizeof(msg) - 1);
}

struct term_state {
    int in_saved;
    int out_saved;
    struct termios in_attr;
    struct termios out_attr;
};

static void term_raw(struct term_state *ts) {
    struct termios raw;
    memset(ts, 0, sizeof(*ts));

    if (tcgetattr(STDIN_FILENO, &ts->in_attr) == 0)
        ts->in_saved = 1;
    if (tcgetattr(STDOUT_FILENO, &ts->out_attr) == 0)
        ts->out_saved = 1;

    if (ts->in_saved) {
        raw = ts->in_attr;
        cfmakeraw(&raw);
        if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) != 0)
            ts->in_saved = 0;
    }
    if (ts->out_saved) {
        raw = ts->out_attr;
        cfmakeraw(&raw);
        if (tcsetattr(STDOUT_FILENO, TCSANOW, &raw) != 0)
            ts->out_saved = 0;
    }
}

static void term_restore(struct term_state *ts) {
    if (ts->in_saved) {
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &ts->in_attr);
        ts->in_saved = 0;
    }
    if (ts->out_saved) {
        (void)tcsetattr(STDOUT_FILENO, TCSANOW, &ts->out_attr);
        ts->out_saved = 0;
    }
}

static int get_winsize(struct winsize *ws) {
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, ws) == 0)
        return 0;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, ws) == 0)
        return 0;
    return -1;
}

static int child_exit_code(int status) {
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    if (WIFSIGNALED(status))
        return 128 + WTERMSIG(status);
    return 125;
}

int main(int argc, char **argv) {
    int master = -1;
    pid_t child = -1;
    char *slave_copy = NULL;
    char **child_argv = NULL;
    struct term_state terms;
    struct sigaction sa;
    struct winsize ws, last_ws;
    int have_ws = 0;
    int status = 0;
    int child_done = 0;
    int child_rc = 125;
    int stdin_eof = 0, stdout_dead = 0;
    int master_eof = 0, master_write_dead = 0;
    int saw_data = 0, saw_slave = 0, master_paused = 0;
    int64_t retry_at = 0;
    unsigned char inbuf[BUF_SIZE], outbuf[BUF_SIZE];
    size_t in_len = 0, out_len = 0;
    int i;

    if (argc < 3 || strcmp(argv[1], "--") != 0) {
        usage();
        return 2;
    }
    for (i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--") == 0)
            break;
        if (strcmp(argv[i], "--pty") == 0 || strcmp(argv[i], "--pipe") == 0) {
            static const char msg[] =
                "copper-veil-pty: --pty/--pipe must not be passed to the proxy\n";
            (void)write_all(STDERR_FILENO, (const unsigned char *)msg,
                            sizeof(msg) - 1);
            return 2;
        }
    }

    master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0) {
        fprintf(stderr, "copper-veil-pty: posix_openpt: %s\n", strerror(errno));
        return 125;
    }
    if (grantpt(master) != 0 || unlockpt(master) != 0) {
        fprintf(stderr, "copper-veil-pty: cannot unlock pty: %s\n", strerror(errno));
        close(master);
        return 125;
    }
    {
        char *name = ptsname(master);
        if (name == NULL || name[0] == '\0') {
            fprintf(stderr, "copper-veil-pty: ptsname: %s\n", strerror(errno));
            close(master);
            return 125;
        }
        slave_copy = strdup(name);
        if (slave_copy == NULL) {
            fprintf(stderr, "copper-veil-pty: out of memory\n");
            close(master);
            return 125;
        }
    }

    {
        int flags = fcntl(master, F_GETFL, 0);
        if (flags < 0 || fcntl(master, F_SETFL, flags | O_NONBLOCK) < 0) {
            fprintf(stderr, "copper-veil-pty: cannot make pty nonblocking: %s\n",
                    strerror(errno));
            close(master);
            free(slave_copy);
            return 125;
        }
    }

    if (get_winsize(&last_ws) == 0) {
        have_ws = 1;
        (void)ioctl(master, TIOCSWINSZ, &last_ws);
    }

    /* systemd-run argv: fixed binary name, four stdio properties carrying the
     * freshly allocated slave path, then the CLI-supplied options/command. */
    child_argv = calloc((size_t)argc + 8, sizeof(char *));
    if (child_argv == NULL) {
        fprintf(stderr, "copper-veil-pty: out of memory\n");
        close(master);
        free(slave_copy);
        return 125;
    }
    {
        int n = 0;
        child_argv[n++] = (char *)"systemd-run";
        child_argv[n++] = (char *)"--property=StandardInput=tty";
        child_argv[n++] = (char *)"--property=StandardOutput=tty";
        child_argv[n++] = (char *)"--property=StandardError=tty";
        {
            char prop[512];
            int w = snprintf(prop, sizeof(prop), "--property=TTYPath=%s", slave_copy);
            if (w <= 0 || (size_t)w >= sizeof(prop)) {
                fprintf(stderr, "copper-veil-pty: pty path too long\n");
                close(master);
                free(slave_copy);
                free(child_argv);
                return 125;
            }
            child_argv[n] = strdup(prop);
            if (child_argv[n] == NULL) {
                fprintf(stderr, "copper-veil-pty: out of memory\n");
                close(master);
                free(slave_copy);
                free(child_argv);
                return 125;
            }
            n++;
        }
        for (i = 2; i < argc; i++)
            child_argv[n++] = argv[i];
        child_argv[n] = NULL;
    }

    memset(&sa, 0, sizeof(sa));
    sigemptyset(&sa.sa_mask);
    sa.sa_handler = SIG_IGN;
    (void)sigaction(SIGPIPE, &sa, NULL);

    child = fork();
    if (child < 0) {
        fprintf(stderr, "copper-veil-pty: fork: %s\n", strerror(errno));
        close(master);
        free(slave_copy);
        free(child_argv[4]);
        free(child_argv);
        return 125;
    }
    if (child == 0) {
        int nullfd;
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        sigemptyset(&dfl.sa_mask);
        dfl.sa_handler = SIG_DFL;
        (void)sigaction(SIGPIPE, &dfl, NULL);
        (void)sigaction(SIGINT, &dfl, NULL);
        (void)sigaction(SIGTERM, &dfl, NULL);
        (void)sigaction(SIGHUP, &dfl, NULL);
        (void)sigaction(SIGWINCH, &dfl, NULL);

        close(master);
        nullfd = open("/dev/null", O_RDWR | O_CLOEXEC);
        if (nullfd < 0)
            _exit(127);
        if (dup2(nullfd, STDIN_FILENO) < 0 || dup2(nullfd, STDOUT_FILENO) < 0)
            _exit(127);
        if (nullfd > STDERR_FILENO)
            close(nullfd);
        execvp("systemd-run", child_argv);
        fprintf(stderr, "copper-veil-pty: exec systemd-run: %s\n", strerror(errno));
        _exit(127);
    }

    free(child_argv[4]);
    free(child_argv);
    child_argv = NULL;
    free(slave_copy);
    slave_copy = NULL;

    /* Child is running.  Install handlers that make poll return EINTR so we
     * can notice external termination and window-size changes promptly.  A
     * keyboard ^C in raw mode is forwarded as a byte to the session's slave
     * terminal, where its line discipline delivers SIGINT to the unit. */
    memset(&sa, 0, sizeof(sa));
    sigemptyset(&sa.sa_mask);
    sa.sa_handler = on_term;
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGTERM, &sa, NULL);
    (void)sigaction(SIGHUP, &sa, NULL);
    sa.sa_handler = on_winch;
    (void)sigaction(SIGWINCH, &sa, NULL);

    term_raw(&terms);

    while (!child_done) {
        struct pollfd pfds[3];
        nfds_t nfds = 0;
        int idx_in = -1, idx_out = -1, idx_master = -1;
        int timeout = POLL_MS;
        int r;
        int64_t now;

        if (got_term) {
            close(master);
            master = -1;
            kill(child, SIGTERM);
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            child_rc = 128 + got_term;
            child_done = 1;
            break;
        }

        if (got_winch) {
            got_winch = 0;
            if (get_winsize(&ws) == 0) {
                if (!have_ws || ws.ws_row != last_ws.ws_row ||
                    ws.ws_col != last_ws.ws_col) {
                    last_ws = ws;
                    have_ws = 1;
                    (void)ioctl(master, TIOCSWINSZ, &ws);
                }
            }
        }

        if (master_paused) {
            now = now_ms();
            if (now >= retry_at)
                master_paused = 0;
            else {
                int64_t rem = retry_at - now;
                if (rem < 1)
                    rem = 1;
                if (rem < timeout)
                    timeout = (int)rem;
            }
        }

        if (!stdin_eof && in_len < sizeof(inbuf)) {
            idx_in = (int)nfds;
            pfds[nfds].fd = STDIN_FILENO;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (!stdout_dead && out_len > 0) {
            idx_out = (int)nfds;
            pfds[nfds].fd = STDOUT_FILENO;
            pfds[nfds].events = POLLOUT;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (!master_eof && !master_paused) {
            int want_read = out_len < sizeof(outbuf);
            int want_write = in_len > 0 && !master_write_dead;
            if (want_read || want_write) {
                idx_master = (int)nfds;
                pfds[nfds].fd = master;
                pfds[nfds].events = (short)((want_read ? POLLIN : 0) |
                                            (want_write ? POLLOUT : 0));
                pfds[nfds].revents = 0;
                nfds++;
            }
        }

        r = poll(nfds > 0 ? pfds : NULL, nfds, timeout);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            fprintf(stderr, "copper-veil-pty: poll: %s\n", strerror(errno));
            close(master);
            master = -1;
            kill(child, SIGTERM);
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            term_restore(&terms);
            return 125;
        }

        if (r == 0 && idx_master >= 0 && pfds[idx_master].revents == 0) {
            /* A real timeout while the master is being polled means a slave
             * is open (no slave makes the master report EIO/HUP at once). */
            saw_slave = 1;
        }

        if (idx_in >= 0 && (pfds[idx_in].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            if (pfds[idx_in].revents & (POLLIN | POLLHUP)) {
                ssize_t n = read(STDIN_FILENO, inbuf + in_len, sizeof(inbuf) - in_len);
                if (n > 0)
                    in_len += (size_t)n;
                else if (n == 0)
                    stdin_eof = 1;
                else if (errno == EAGAIN || errno == EINTR)
                    ;
                else if (errno == EIO || errno == EPIPE || errno == ENXIO ||
                         errno == EBADF || errno == ECONNRESET)
                    stdin_eof = 1;
                /* Other read errors: stop consuming local input rather than
                 * killing a running confined session. */
                else
                    stdin_eof = 1;
            } else {
                stdin_eof = 1;
            }
        }

        if (idx_master >= 0 && (pfds[idx_master].revents & POLLOUT) &&
            in_len > 0 && !master_write_dead) {
            ssize_t n = write(master, inbuf, in_len);
            if (n > 0) {
                memmove(inbuf, inbuf + n, in_len - (size_t)n);
                in_len -= (size_t)n;
            } else if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
                ;
            } else if (n < 0) {
                /* The session side is gone; input can no longer be delivered. */
                master_write_dead = 1;
                in_len = 0;
            }
        }

        if (idx_master >= 0 &&
            (pfds[idx_master].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            for (;;) {
                ssize_t n;
                if (out_len >= sizeof(outbuf))
                    break;
                n = read(master, outbuf + out_len, sizeof(outbuf) - out_len);
                if (n > 0) {
                    out_len += (size_t)n;
                    saw_data = 1;
                    continue;
                }
                if (n == 0) {
                    if (saw_data || saw_slave)
                        master_eof = 1;
                    else {
                        master_paused = 1;
                        retry_at = now_ms() + RETRY_MS;
                    }
                    break;
                }
                if (errno == EINTR)
                    continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK)
                    break;
                if (errno == EIO) {
                    if (saw_data || saw_slave)
                        master_eof = 1;
                    else {
                        /* No slave has opened the terminal yet.  Do not
                         * mistake that initial state for end-of-output: back
                         * off, then poll again (and do a final drain after
                         * systemd-run exits). */
                        master_paused = 1;
                        retry_at = now_ms() + RETRY_MS;
                    }
                    break;
                }
                /* Unexpected PTY read error: treat as end of session output
                 * and let systemd-run's exit status decide the result. */
                master_eof = 1;
                break;
            }
        }

        if (idx_out >= 0 && (pfds[idx_out].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            if (out_len > 0 && !stdout_dead) {
                ssize_t n = write(STDOUT_FILENO, outbuf, out_len);
                if (n > 0) {
                    memmove(outbuf, outbuf + n, out_len - (size_t)n);
                    out_len -= (size_t)n;
                } else if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
                    ;
                } else {
                    stdout_dead = 1;
                    out_len = 0;
                }
            }
        }
        if (stdout_dead)
            out_len = 0;

        {
            pid_t w = waitpid(child, &status, WNOHANG);
            if (w == child) {
                child_done = 1;
                child_rc = child_exit_code(status);
            } else if (w < 0 && errno == ECHILD) {
                child_done = 1;
                child_rc = 125;
            }
        }
    }

    if (child_done && master >= 0) {
        /* systemd-run has exited, so the unit is finished.  Drain whatever is
         * still buffered in the PTY master (including when the unit wrote and
         * exited before we ever observed the slave open).  Then flush stdout
         * while the terminal is still in raw mode so bytes are unchanged. */
        for (;;) {
            ssize_t n;
            if (out_len >= sizeof(outbuf)) {
                if (!stdout_dead && write_all(STDOUT_FILENO, outbuf, out_len) != 0) {
                    stdout_dead = 1;
                    out_len = 0;
                } else if (!stdout_dead) {
                    out_len = 0;
                } else {
                    out_len = 0;
                }
            }
            n = read(master, outbuf + out_len, sizeof(outbuf) - out_len);
            if (n > 0) {
                out_len += (size_t)n;
                continue;
            }
            if (n == 0)
                break;
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                /* Give the PTY one short scheduling slice, then stop if still
                 * empty; systemd-run already reaped the unit. */
                struct pollfd pfd = { .fd = master, .events = POLLIN };
                int pr = poll(&pfd, 1, 20);
                if (pr > 0)
                    continue;
                break;
            }
            break; /* EIO: all slave handles closed and output drained */
        }
        if (out_len > 0 && !stdout_dead) {
            if (write_all(STDOUT_FILENO, outbuf, out_len) != 0)
                stdout_dead = 1;
            out_len = 0;
        }
        close(master);
        master = -1;
    }

    term_restore(&terms);
    return child_rc;
}
