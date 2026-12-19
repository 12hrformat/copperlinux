#!/usr/bin/env python3
"""
Drive the real first-boot wizard through a pty and answer every question.

Runs inside a mount namespace where /etc is a copy (see tests/account.sh), so the
account files it writes land somewhere disposable instead of on the build host's
real /etc. That isolation is not optional: the wizard writes /etc/passwd
directly, and on an ordinary CI runner or WSL account that file belongs to root.

Prompt-driven, not timer-driven. A timer-driven version sends an answer every
0.8 seconds regardless of what is on screen, so the first answer lands on the
splash animation and every later one shifts up a field: the run reports
"Your name = copperbox, Username = rootpw1", which looks exactly like a product
bug and is not one. It never reaches account creation, and the assertions then
"pass" against three empty files.

So: wait for the exact prompt, then answer it. The prompts are copied from the
FIELD table in iso/firstboot/copper-firstboot.c, not guessed.

Prints the whole transcript, because when this fails the reason is always in
what was asked and what it said back.
"""
import fcntl
import math
import os
import pty
import re
import select
import signal
import struct
import sys
import termios
import time

BIN = sys.argv[1]

# (prompt text as it appears on the status line, what to type)
STEPS = [
    ("What should Copper call you?", "Boot Tester"),
    ("Pick a login name",             "bo"),
    ("Name this machine",             "copperbox"),
    ("Set the root password",         "rootpw1"),
    ("Type it once more to be sure",  "rootpw1"),
    ("Set your own password",         "userpw1"),
    ("Type it once more to be sure",  "userpw1"),
    ("Give this account administrator rights?", "y"),
    ("Timezone, e.g. Europe/London",  "UTC"),
]

# Tests can drive a non-administrator account (FIRSTBOOT_ADMIN=n or y).
_admin_answer = os.environ.get("FIRSTBOOT_ADMIN")
if _admin_answer is not None:
    STEPS = [(p, _admin_answer if p.startswith("Give this account") else a)
             for p, a in STEPS]

# Tests can choose the login name too (plain-mode prompt runs).
_login_name = os.environ.get("FIRSTBOOT_USER")
if _login_name is not None:
    STEPS = [(p, _login_name if p.startswith("Pick a login name") else a)
             for p, a in STEPS]

# Extra prompts to answer after the form, each "prompt|answer". account.sh
# passes none and gets exactly the old run; tests/persist.sh uses them to drive
# the persistence page, whose prompts differ from run to run (a disk may or may
# not be picked, and the confirmation only appears when one is).
for _arg in sys.argv[2:]:
    _prompt, _, _answer = _arg.partition("|")
    STEPS.append((_prompt, _answer))

try:
    _timeout = float(os.environ.get("COPPER_FIRSTBOOT_TIMEOUT", "120"))
except ValueError:
    print("=== invalid COPPER_FIRSTBOOT_TIMEOUT: not a number", flush=True)
    sys.exit(3)
if not math.isfinite(_timeout) or _timeout <= 0:
    print("=== invalid COPPER_FIRSTBOOT_TIMEOUT: must be finite and > 0",
          flush=True)
    sys.exit(3)

# Plain mode: same ordered answers, no pty. Used to exercise prompts shown when
# stdin/stdout is not a terminal (for example the administrator y/n question).
if os.environ.get("FIRSTBOOT_PLAIN"):
    import subprocess
    payload = "\n".join(answer for _, answer in STEPS) + "\n"
    try:
        proc = subprocess.run([BIN], input=payload, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True,
                              start_new_session=True, timeout=_timeout)
    except subprocess.TimeoutExpired as exc:
        print("=== plain run timed out")
        if exc.stdout:
            print(exc.stdout if isinstance(exc.stdout, str)
                  else exc.stdout.decode("utf-8", "replace"))
        sys.exit(3)
    print("=== transcript ===")
    for line in proc.stdout.splitlines():
        if line.rstrip():
            print(f"  | {line.rstrip()}")
    print(f"\n=== plain run exit {proc.returncode}")
    sys.exit(proc.returncode)

master, slave = pty.openpty()

# 100x30: big enough that the wizard does not have to truncate anything, so a
# layout problem shows up as a prompt problem rather than as a wrapped screen.
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))

pid = os.fork()
if pid == 0:
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    os.close(master)
    os.close(slave)
    os.environ["TERM"] = "xterm"
    os.execv(BIN, [BIN])
    os._exit(127)

os.close(slave)

out = bytearray()
step = 0
search_from = 0
sent_at = 0.0
deadline = time.time() + _timeout
exited = False
timed_out = False
eof = False
status = None

while not exited:
    remaining = deadline - time.time()
    if remaining <= 0:
        timed_out = True
        break
    if eof:
        # The child side closed; give it a moment to be reaped.
        time.sleep(min(0.05, remaining))
        readable = []
    else:
        readable, _, _ = select.select([master], [], [], min(0.2, remaining))
    if readable:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            chunk = b""
        if chunk:
            out += chunk
        else:
            eof = True

    # Answer only when the prompt we are waiting for has appeared since the last
    # answer, and only once the wizard has been quiet, so a redraw in progress
    # cannot catch the answer mid-flight.
    if step < len(STEPS) and not eof:
        want, answer = STEPS[step]
        window = out[search_from:].decode("utf-8", "replace")
        # strip escapes so a prompt broken across cursor moves still matches
        flat = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", " ", window)
        if want in flat and time.time() - sent_at > 0.35:
            try:
                os.write(master, answer.encode() + b"\r")
            except OSError:
                break
            step += 1
            search_from = len(out)
            sent_at = time.time()
            continue

    done, st = os.waitpid(pid, os.WNOHANG)
    if done == pid:
        exited = True
        status = st
        for _ in range(30):
            r, _, _ = select.select([master], [], [], 0.1)
            if not r:
                break
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        break

if not exited:
    timed_out = True
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass

text = out.decode("utf-8", "replace")

print("=== transcript ===")
for line in text.splitlines():
    clean = line.rstrip()
    if clean:
        print(f"  | {clean}")

print()
print(f"=== answered {step} of {len(STEPS)} prompts"
      f"{'  (killed at timeout)' if timed_out else ''}")
if timed_out:
    print(f"=== TIMEOUT: process did not exit within {_timeout:g}s and was killed")
    sys.exit(4)

if step < len(STEPS):
    print(f"=== NEVER SAW: {STEPS[step][0]!r}")
    sys.exit(2)
if not os.WIFEXITED(status):
    signo = os.WTERMSIG(status) if os.WIFSIGNALED(status) else 0
    print(f"=== child ended abnormally (signal {signo})")
    sys.exit(5)
rc = os.WEXITSTATUS(status)
if rc != 0:
    print(f"=== child exited nonzero: {rc}")
    sys.exit(rc)
sys.exit(0)