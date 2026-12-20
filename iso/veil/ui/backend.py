"""Copper Veil unprivileged GUI backend.

This module is pure standard-library Python. It never runs a shell and never
accepts an executable path from the caller: every privileged action goes
through the fixed argv [/usr/bin/pkexec, /usr/bin/copper-veil, ...] with a
sanitized environment. All command output is parsed strictly and bounded.
"""

import math
import os
import re
import selectors
import signal
import subprocess
import time

PKEXEC = "/usr/bin/pkexec"
COPPER_VEIL = "/usr/bin/copper-veil"
PASSWD_PATH = "/etc/passwd"
DEFAULT_TIMEOUT = 120.0
MAX_OUTPUT_BYTES = 32 * 1024 * 1024

# Only session/display variables needed by the polkit authentication agent are
# passed through. COPPER_VEIL_* and every other caller variable are dropped.
ALLOWED_ENV = (
    "DISPLAY",
    "WAYLAND_DISPLAY",
    "XAUTHORITY",
    "XDG_RUNTIME_DIR",
    "XDG_SESSION_TYPE",
    "XDG_SESSION_ID",
    "XDG_SEAT",
    "XDG_VTNR",
    "XDG_CURRENT_DESKTOP",
    "XDG_SESSION_DESKTOP",
    "DESKTOP_SESSION",
    "DBUS_SESSION_BUS_ADDRESS",
)
FIXED_PATH = "/usr/sbin:/usr/bin:/sbin:/bin"

_DOMAIN_RE = re.compile(r"[a-z][a-z0-9-]{0,31}", re.ASCII)
_OWNER_RE = re.compile(r"[A-Za-z0-9_.-]{1,32}", re.ASCII)
_ACCOUNT_RE = re.compile(r"[A-Za-z0-9_.-]{1,32}", re.ASCII)
_HANDOFF_NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", re.ASCII)
_UUID_RE = re.compile(
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
    re.ASCII,
)
_DURATION_RE = re.compile(r"([0-9]{1,6})([smh]?)", re.ASCII)
_COUNT_RE = re.compile(r"[0-9]{1,32}", re.ASCII)
_DIGITS_RE = re.compile(r"[0-9]+", re.ASCII)
_UINT12_RE = re.compile(r"[0-9]{1,12}", re.ASCII)
_LOWER_HEX64_RE = re.compile(r"[0-9a-f]{64}", re.ASCII)
_PATH_COMPONENT_RE = re.compile(r"[A-Za-z0-9._-]+", re.ASCII)
_SCOPES_RE = re.compile(r"[A-Za-z0-9._,-]+", re.ASCII)
_YESNO = ("yes", "no")
_NETWORKS = ("none", "local", "internet")
_PERSISTENCES = ("persistent", "ephemeral")
_LEASE_STATES = ("issued", "active", "used", "revoked", "expired", "revoking")
_LEDGER_EVENTS = (
    "domain.create",
    "domain.destroy",
    "domain.vanish",
    "policy.modify",
    "lease.grant",
    "lease.run",
    "lease.revoke",
    "lease.expire",
    "handoff.copy",
    "handoff.deny",
)
_LEDGER_RESULTS = ("ok", "failed", "denied", "timeout", "revoked")

LEASE_LIST_KEYS = (
    "id",
    "domain",
    "state",
    "network",
    "persistence",
    "owner",
    "reusable",
    "expires_at",
)
LEASE_SHOW_KEYS = (
    "id",
    "domain",
    "purpose",
    "network",
    "persistence",
    "owner",
    "uid",
    "gid",
    "state",
    "issued_at",
    "expires_at",
    "reusable",
    "claimed_at",
    "unit",
    "gate",
)
DOMAIN_ROW_KEYS = ("name", "root", "owner", "network", "persistence", "id")
LEDGER_KEYS = (
    "timestamp",
    "event",
    "domain",
    "lease",
    "network",
    "persistence",
    "name",
    "size",
    "sha256",
    "result",
    "detail",
)


class VeilError(Exception):
    """A failed Copper Veil operation with a stable machine-readable kind."""

    def __init__(self, kind, message):
        super().__init__(message)
        self.kind = kind
        self.message = message


class ValidationError(VeilError):
    """Input rejected before any privileged command is started."""

    def __init__(self, message):
        super().__init__("invalid-input", message)


def _out_bad(message):
    raise VeilError("invalid-output", message)


def _is_str(value):
    return isinstance(value, str)


def _printable_ascii(value, minimum=0, maximum=256):
    if not _is_str(value):
        return False
    if len(value) < minimum or len(value) > maximum:
        return False
    for ch in value:
        code = ord(ch)
        if code < 32 or code > 126:
            return False
    return True


def _is_abs_clean_path(value):
    if not _is_str(value) or not value.startswith("/") or value == "/":
        return False
    if len(value) > 4096 or "\x00" in value:
        return False
    parts = value[1:].split("/")
    for part in parts:
        if part in ("", ".", ".."):
            return False
        if not _PATH_COMPONENT_RE.fullmatch(part):
            return False
    return True


def _digits(value, maximum=None):
    if not _is_str(value) or not value:
        return False
    if maximum is not None and len(value) > maximum:
        return False
    return _DIGITS_RE.fullmatch(value) is not None


def validate_domain(value):
    if not _is_str(value) or not _DOMAIN_RE.fullmatch(value):
        raise ValidationError("invalid domain name")
    return value


def validate_network(value):
    if not _is_str(value) or value not in _NETWORKS:
        raise ValidationError("network must be none, local or internet")
    return value


def validate_persistence(value):
    if not _is_str(value) or value not in _PERSISTENCES:
        raise ValidationError("persistence must be persistent or ephemeral")
    return value


def validate_uuid(value):
    if not _is_str(value) or not _UUID_RE.fullmatch(value):
        raise ValidationError("invalid lease UUID")
    return value


def validate_purpose(value):
    if not _printable_ascii(value, 1, 256):
        raise ValidationError("purpose must be 1..256 printable ASCII characters")
    return value


def validate_duration(value):
    if not _is_str(value):
        raise ValidationError("duration must be 1..86400 seconds (N, Ns, Nm, Nh)")
    match = _DURATION_RE.fullmatch(value)
    if match is None:
        raise ValidationError("duration must be 1..86400 seconds (N, Ns, Nm, Nh)")
    number = int(match.group(1), 10)
    mult = {"": 1, "s": 1, "m": 60, "h": 3600}[match.group(2)]
    seconds = number * mult
    if seconds < 1 or seconds > 86400:
        raise ValidationError("duration must be 1..86400 seconds (N, Ns, Nm, Nh)")
    return seconds


def validate_handoff_name(value):
    if not _is_str(value) or not _HANDOFF_NAME_RE.fullmatch(value):
        raise ValidationError("invalid handoff file name")
    return value


def validate_count(value):
    if isinstance(value, bool):
        raise ValidationError("count must be an integer in 1..100000")
    if isinstance(value, int):
        number = value
    elif _is_str(value) and _COUNT_RE.fullmatch(value):
        number = int(value, 10)
    else:
        raise ValidationError("count must be an integer in 1..100000")
    if number < 1 or number > 100000:
        raise ValidationError("count must be an integer in 1..100000")
    return number


def validate_bool(value, label="flag"):
    if not isinstance(value, bool):
        raise ValidationError("%s must be true or false" % label)
    return value


def eligible_local_account(username):
    """Mirror the CLI's exact single 7-field /etc/passwd lookup."""
    if not _is_str(username) or not _ACCOUNT_RE.fullmatch(username):
        return False
    try:
        with open(PASSWD_PATH, "rb") as handle:
            data = handle.read(8 * 1024 * 1024 + 1)
    except OSError:
        return False
    if len(data) > 8 * 1024 * 1024:
        return False
    target = username.encode("ascii")
    matches = 0
    bad = False
    uid = gid = b""
    for line in data.split(b"\n"):
        parts = line.split(b":")
        if parts[0] != target:
            continue
        matches += 1
        if len(parts) != 7:
            bad = True
            continue
        uid = parts[2]
        gid = parts[3]
    if matches != 1 or bad:
        return False
    if not re.fullmatch(rb"[1-9][0-9]*", uid):
        return False
    if not re.fullmatch(rb"[1-9][0-9]*", gid):
        return False
    try:
        uid_n = int(uid, 10)
        gid_n = int(gid, 10)
    except ValueError:
        return False
    return 1000 <= uid_n <= 65534 and 1 <= gid_n <= 65534


def validate_owner(value):
    if not _is_str(value) or not _OWNER_RE.fullmatch(value):
        raise ValidationError("owner must be an eligible local account name")
    if not eligible_local_account(value):
        raise ValidationError("owner is not an eligible local account")
    return value


# ---------------------------------------------------------------- process runner


def sanitized_env():
    env = {}
    for key in ALLOWED_ENV:
        value = os.environ.get(key)
        if isinstance(value, str) and "\x00" not in value:
            env[key] = value
    env["PATH"] = FIXED_PATH
    env["LC_ALL"] = "C"
    return env


def _terminate_process_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        pass
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=2.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def run_bounded(argv, env, timeout=DEFAULT_TIMEOUT, max_bytes=MAX_OUTPUT_BYTES):
    """Run a fixed argv with a deadline and a hard combined output byte cap."""
    if not isinstance(argv, (list, tuple)) or not argv:
        raise ValueError("argv must be a non-empty sequence")
    for item in argv:
        if not _is_str(item) or "\x00" in item:
            raise ValueError("argv items must be strings without NUL")
    if not isinstance(env, dict):
        raise ValueError("env must be a dict")
    if isinstance(timeout, bool) or not isinstance(timeout, (int, float)):
        raise ValueError("timeout must be a positive number")
    timeout = float(timeout)
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("timeout must be a positive number")
    if isinstance(max_bytes, bool) or not isinstance(max_bytes, int) or max_bytes < 1:
        raise ValueError("max_bytes must be a positive integer")

    try:
        proc = subprocess.Popen(
            list(argv),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            close_fds=True,
            start_new_session=True,
            bufsize=0,
        )
    except (OSError, ValueError):
        raise VeilError("spawn-failed", "cannot start helper process") from None

    selector = selectors.DefaultSelector()
    streams = (proc.stdout, proc.stderr)
    buffers = {proc.stdout: bytearray(), proc.stderr: bytearray()}
    failure = None
    returncode = None
    total = 0
    try:
        for stream in streams:
            try:
                stream_fd = stream.fileno()
            except (OSError, ValueError):
                raise VeilError("spawn-failed", "helper stream is unavailable") from None
            os.set_blocking(stream_fd, False)
            selector.register(stream, selectors.EVENT_READ)
        deadline = time.monotonic() + timeout
        while selector.get_map():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                failure = VeilError("timeout", "helper command timed out")
                break
            try:
                events = selector.select(remaining)
            except OSError:
                events = []
            if not events:
                if time.monotonic() >= deadline:
                    failure = VeilError("timeout", "helper command timed out")
                    break
                continue
            for key, _mask in events:
                stream = key.fileobj
                try:
                    chunk = os.read(key.fd, 65536)
                except BlockingIOError:
                    continue
                except OSError:
                    failure = VeilError("invalid-output", "cannot read helper output")
                    break
                if not chunk:
                    try:
                        selector.unregister(stream)
                    except (KeyError, ValueError):
                        pass
                    try:
                        stream.close()
                    except OSError:
                        pass
                    continue
                total += len(chunk)
                if total > max_bytes:
                    failure = VeilError(
                        "output-limit", "helper output exceeded the safety limit"
                    )
                    break
                buffers[stream].extend(chunk)
            if failure is not None:
                break
        if failure is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0 and proc.poll() is None:
                failure = VeilError("timeout", "helper command timed out")
            else:
                try:
                    returncode = proc.wait(timeout=max(0.0, remaining))
                except subprocess.TimeoutExpired:
                    failure = VeilError("timeout", "helper command timed out")
        if failure is not None:
            _terminate_process_group(proc)
            raise failure
        if returncode is None:
            returncode = proc.wait(timeout=1.0)
    finally:
        try:
            selector.close()
        except Exception:
            pass
        for stream in streams:
            try:
                selector.unregister(stream)
            except Exception:
                pass
            try:
                stream.close()
            except Exception:
                pass
        if proc.poll() is None:
            _terminate_process_group(proc)

    try:
        stdout = bytes(buffers[proc.stdout]).decode("utf-8", "strict")
        stderr = bytes(buffers[proc.stderr]).decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise VeilError("invalid-output", "helper output was not valid UTF-8") from None
    if "\x00" in stdout or "\x00" in stderr:
        raise VeilError("invalid-output", "helper output contained a NUL byte")
    return returncode, stdout, stderr


def _error_summary(stderr):
    lines = []
    for line in stderr.splitlines():
        text = "".join(ch if 32 <= ord(ch) <= 126 else " " for ch in line).strip()
        if text:
            lines.append(text)
    if not lines:
        return ""
    return lines[-1][:500]


def run_privileged_raw(args, timeout=DEFAULT_TIMEOUT, max_bytes=MAX_OUTPUT_BYTES):
    """Invoke the fixed pkexec + root CLI argv. Returns (rc, stdout, stderr)."""
    argv = [PKEXEC, COPPER_VEIL] + list(args)
    try:
        returncode, stdout, stderr = run_bounded(
            argv, sanitized_env(), timeout=timeout, max_bytes=max_bytes
        )
    except VeilError as exc:
        if exc.kind == "spawn-failed":
            raise VeilError(
                "auth-failed", "cannot execute the privileged helper"
            ) from None
        raise
    if returncode == 126:
        raise VeilError(
            "auth-cancelled", "authorization was cancelled or dismissed"
        )
    if returncode == 127:
        raise VeilError(
            "auth-failed", "authorization failed or copper-veil could not be executed"
        )
    return returncode, stdout, stderr


def _run_ok(args):
    returncode, stdout, stderr = run_privileged_raw(args)
    if returncode == 0:
        return stdout
    detail = _error_summary(stderr)
    if returncode == 2:
        kind = "usage-error"
        fallback = "copper-veil rejected the request (status 2)"
    else:
        kind = "command-failed"
        fallback = "copper-veil exited with status %d" % returncode
    raise VeilError(kind, detail or fallback)


# ------------------------------------------------------------- strict parsers


def _lines_nonempty(text, label):
    if not _is_str(text) or text == "":
        _out_bad("%s output is empty" % label)
    if "\x00" in text or "\r" in text:
        _out_bad("%s output contains a forbidden byte" % label)
    if not text.endswith("\n"):
        _out_bad("%s output lacks a trailing newline" % label)
    lines = text[:-1].split("\n")
    if any(line == "" for line in lines):
        _out_bad("%s output contains an empty line" % label)
    return lines


def _lines_allow_empty(text, label):
    if not _is_str(text):
        _out_bad("%s output is not text" % label)
    if text == "":
        return []
    return _lines_nonempty(text, label)


def _ordered_kv_line(line, keys, label):
    if not _is_str(line) or line == "":
        _out_bad("%s line is empty" % label)
    if line.startswith(" ") or line.endswith(" ") or "  " in line:
        _out_bad("%s line has invalid spacing" % label)
    parts = line.split(" ")
    if len(parts) != len(keys):
        _out_bad("%s line has the wrong field count" % label)
    result = {}
    for part, key in zip(parts, keys):
        prefix = key + "="
        if not part.startswith(prefix):
            _out_bad("%s line has unexpected field order" % label)
        value = part[len(prefix):]
        if value == "" or "\x00" in value:
            _out_bad("%s field %s is empty" % (label, key))
        result[key] = value
    return result


def _prefixed_kv_line(text, prefix, keys, label):
    lines = _lines_nonempty(text, label)
    if len(lines) != 1:
        _out_bad("%s output must be one line" % label)
    head = prefix + " "
    if not lines[0].startswith(head):
        _out_bad("%s output has an unexpected prefix" % label)
    return _ordered_kv_line(lines[0][len(head):], keys, label)


def _out_domain(value, label="domain"):
    if not _is_str(value) or not _DOMAIN_RE.fullmatch(value):
        _out_bad("invalid %s" % label)


def _out_uuid(value, label="lease id"):
    if not _is_str(value) or not _UUID_RE.fullmatch(value):
        _out_bad("invalid %s" % label)


def _out_network(value):
    if not _is_str(value) or value not in _NETWORKS:
        _out_bad("invalid network in output")


def _out_persistence(value):
    if not _is_str(value) or value not in _PERSISTENCES:
        _out_bad("invalid persistence in output")


def _out_owner(value):
    if not _is_str(value) or not _ACCOUNT_RE.fullmatch(value):
        _out_bad("invalid owner in output")


def _out_path(value, label="path"):
    if not _is_abs_clean_path(value):
        _out_bad("invalid %s in output" % label)


def _out_uint(value, label, maximum_digits=None, minimum=None):
    if not _digits(value, maximum_digits):
        _out_bad("invalid %s" % label)
    number = int(value, 10)
    if minimum is not None and number < minimum:
        _out_bad("invalid %s" % label)
    return number


def _out_yesno(value, label):
    if not _is_str(value) or value not in _YESNO:
        _out_bad("invalid %s" % label)


def _parse_domain_row(line):
    row = _ordered_kv_line(line, DOMAIN_ROW_KEYS, "domain row")
    _out_domain(row["name"], "domain name")
    _out_path(row["root"], "domain root")
    _out_owner(row["owner"])
    _out_network(row["network"])
    _out_persistence(row["persistence"])
    _out_uuid(row["id"], "domain id")
    return row


def parse_lease_row(line):
    row = _ordered_kv_line(line, LEASE_LIST_KEYS, "lease row")
    _out_uuid(row["id"])
    _out_domain(row["domain"])
    if row["state"] not in _LEASE_STATES:
        _out_bad("invalid lease state")
    _out_network(row["network"])
    _out_persistence(row["persistence"])
    _out_owner(row["owner"])
    _out_yesno(row["reusable"], "lease reusable flag")
    _out_uint(row["expires_at"], "lease expiry", 12)
    return row


def parse_ledger_row(line):
    if not _is_str(line) or "\t" not in line:
        _out_bad("ledger row is not tab separated")
    parts = line.split("\t")
    if len(parts) != len(LEDGER_KEYS):
        _out_bad("ledger row does not have 11 fields")
    row = dict(zip(LEDGER_KEYS, parts))
    for key in LEDGER_KEYS:
        value = row[key]
        if not _is_str(value) or not _printable_ascii(value, 0, 4096):
            _out_bad("ledger row field %s contains invalid bytes" % key)
    stamp = row["timestamp"]
    if len(stamp) < 10 or len(stamp) > 32 or not _digits(stamp):
        _out_bad("invalid ledger timestamp")
    if int(stamp, 10) < 1700000000:
        _out_bad("implausible ledger timestamp")
    event = row["event"]
    if event not in _LEDGER_EVENTS:
        _out_bad("invalid ledger event")
    _out_domain(row["domain"])
    if row["lease"] != "-":
        _out_uuid(row["lease"], "ledger lease")
    _out_network(row["network"])
    _out_persistence(row["persistence"])
    if row["result"] not in _LEDGER_RESULTS:
        _out_bad("invalid ledger result")
    name = row["name"]
    size = row["size"]
    sha256 = row["sha256"]
    detail = row["detail"]
    if event == "handoff.copy":
        if not _HANDOFF_NAME_RE.fullmatch(name):
            _out_bad("invalid handoff name in ledger")
        _out_uint(size, "handoff size")
        if not _LOWER_HEX64_RE.fullmatch(sha256):
            _out_bad("invalid handoff sha256 in ledger")
        if row["result"] != "ok":
            _out_bad("handoff.copy ledger result must be ok")
        if not detail.startswith("from=") or not _DOMAIN_RE.fullmatch(detail[5:]):
            _out_bad("invalid handoff.copy detail in ledger")
    elif event == "handoff.deny":
        if not _HANDOFF_NAME_RE.fullmatch(name):
            _out_bad("invalid handoff name in ledger")
        if size != "-" or sha256 != "-":
            _out_bad("invalid handoff.deny ledger fields")
        if row["result"] != "denied":
            _out_bad("handoff.deny ledger result must be denied")
        if not detail.startswith("reason=") or len(detail) <= 7:
            _out_bad("invalid handoff.deny detail in ledger")
    else:
        if name != "-" or size != "-" or sha256 != "-":
            _out_bad("non-handoff ledger row has unexpected file fields")
    return row


def parse_ledger_text(text):
    rows = []
    for line in _lines_allow_empty(text, "ledger"):
        rows.append(parse_ledger_row(line))
    return rows


def parse_lease_show(text):
    lines = _lines_nonempty(text, "lease show")
    if len(lines) != len(LEASE_SHOW_KEYS):
        _out_bad("lease show output does not have 15 lines")
    values = {}
    for line, key in zip(lines, LEASE_SHOW_KEYS):
        prefix = key + "="
        if not line.startswith(prefix):
            _out_bad("lease show field order is invalid")
        value = line[len(prefix):]
        if "\x00" in value or "\r" in value:
            _out_bad("lease show field contains a forbidden byte")
        values[key] = value
    _out_uuid(values["id"])
    lease_id = values["id"]
    _out_domain(values["domain"])
    if not _printable_ascii(values["purpose"], 1, 256):
        _out_bad("invalid lease purpose")
    _out_network(values["network"])
    _out_persistence(values["persistence"])
    _out_owner(values["owner"])
    uid = _out_uint(values["uid"], "lease uid", 12)
    gid = _out_uint(values["gid"], "lease gid", 12)
    if uid < 1000 or uid > 65534:
        _out_bad("lease uid out of range")
    if gid < 1 or gid > 65534:
        _out_bad("lease gid out of range")
    state = values["state"]
    if state not in _LEASE_STATES:
        _out_bad("invalid lease state")
    issued = _out_uint(values["issued_at"], "issued_at", 12)
    expires = _out_uint(values["expires_at"], "expires_at", 12)
    if issued < 1700000000:
        _out_bad("implausible issued_at")
    if expires <= issued or expires - issued > 86400:
        _out_bad("invalid lease duration")
    _out_yesno(values["reusable"], "reusable flag")
    if state in ("active", "revoking"):
        claimed = _out_uint(values["claimed_at"], "claimed_at", 12)
        del claimed
        if values["unit"] != "copper-veil-" + lease_id:
            _out_bad("active lease unit mismatch")
    else:
        if values["claimed_at"] != "-" or values["unit"] != "-":
            _out_bad("settled lease has stale claim fields")
    gate = values["gate"]
    _out_path(gate, "lease gate")
    if not gate.endswith("/leases/" + lease_id + ".gate"):
        _out_bad("lease gate path mismatch")
    return values


def parse_snapshot(text, count):
    count = validate_count(count)
    lines = _lines_nonempty(text, "snapshot")
    if len(lines) < 2:
        _out_bad("snapshot is truncated")
    if lines[0] != "snapshot=1":
        _out_bad("snapshot header is invalid")
    if lines[1] != "@status":
        _out_bad("snapshot status section is missing")
    index = 2
    status = {}
    for key in (
        "state_dir",
        "run_dir",
        "workspace",
        "lib",
        "domains",
        "leases",
        "ledger_bytes",
        "ledger_events",
        "ledger_pending",
    ):
        if index >= len(lines):
            _out_bad("snapshot status is truncated")
        prefix = key + "="
        if not lines[index].startswith(prefix):
            _out_bad("snapshot status field order is invalid")
        value = lines[index][len(prefix):]
        if key in ("state_dir", "run_dir", "workspace", "lib"):
            _out_path(value, "status " + key)
            status[key] = value
        elif key in ("domains", "leases", "ledger_events"):
            status[key] = _out_uint(value, "status " + key)
        else:
            status[key] = _out_uint(value, "status " + key)
        index += 1
    if index >= len(lines):
        _out_bad("snapshot Landlock status is missing")
    if lines[index].startswith("landlock_abi="):
        abi = _out_uint(lines[index][len("landlock_abi="):], "landlock ABI")
        index += 1
        if index >= len(lines) or not lines[index].startswith("landlock_scopes="):
            _out_bad("snapshot Landlock scopes are missing")
        scopes = lines[index][len("landlock_scopes="):]
        if not _SCOPES_RE.fullmatch(scopes):
            _out_bad("invalid Landlock scopes")
        landlock = {"degraded": False, "abi": abi, "scopes": scopes}
        index += 1
    else:
        if lines[index] != "landlock=unavailable":
            _out_bad("snapshot Landlock status is invalid")
        index += 1
        if index >= len(lines) or not lines[index].startswith("landlock_scopes="):
            _out_bad("snapshot Landlock scopes are missing")
        scopes = lines[index][len("landlock_scopes="):]
        if not _SCOPES_RE.fullmatch(scopes):
            _out_bad("invalid Landlock scopes")
        landlock = {"degraded": True, "abi": None, "scopes": scopes}
        index += 1
    if index >= len(lines) or lines[index] != "@domains":
        _out_bad("snapshot domains section is missing")
    index += 1
    domains = []
    domain_names = set()
    while index < len(lines) and lines[index] != "@leases":
        row = _parse_domain_row(lines[index])
        if row["name"] in domain_names:
            _out_bad("duplicate domain in snapshot")
        domain_names.add(row["name"])
        domains.append(row)
        index += 1
    if index >= len(lines) or lines[index] != "@leases":
        _out_bad("snapshot leases section is missing")
    index += 1
    leases = []
    lease_ids = set()
    while index < len(lines) and lines[index] != "@ledger":
        row = parse_lease_row(lines[index])
        if row["id"] in lease_ids:
            _out_bad("duplicate lease in snapshot")
        lease_ids.add(row["id"])
        leases.append(row)
        index += 1
    if index >= len(lines) or lines[index] != "@ledger":
        _out_bad("snapshot ledger section is missing")
    index += 1
    ledger = []
    while index < len(lines):
        ledger.append(parse_ledger_row(lines[index]))
        index += 1
    if len(domains) != status["domains"]:
        _out_bad("snapshot domain count does not match its rows")
    if len(leases) != status["leases"]:
        _out_bad("snapshot lease count does not match its rows")
    if (status["ledger_bytes"] == 0) != (status["ledger_events"] == 0):
        _out_bad("snapshot ledger byte/event counts disagree")
    expected_rows = min(count, status["ledger_events"])
    if len(ledger) != expected_rows:
        _out_bad("snapshot ledger row count does not match its status")
    return {
        "version": 1,
        "status": status,
        "landlock": landlock,
        "domains": domains,
        "leases": leases,
        "ledger": ledger,
        "count": count,
    }


# ----------------------------------------------------------- public operations


def create_domain(name, owner, network, persistence):
    validate_domain(name)
    validate_owner(owner)
    validate_network(network)
    validate_persistence(persistence)
    out = _run_ok(
        [
            "create",
            name,
            "--user",
            owner,
            "--network",
            network,
            "--persistence",
            persistence,
        ]
    )
    line = _lines_nonempty(out, "create")
    if len(line) != 1:
        _out_bad("create output must be one line")
    parsed = _ordered_kv_line(line[0], DOMAIN_ROW_KEYS, "create")
    _out_domain(parsed["name"])
    _out_path(parsed["root"], "domain root")
    _out_owner(parsed["owner"])
    _out_network(parsed["network"])
    _out_persistence(parsed["persistence"])
    _out_uuid(parsed["id"], "domain id")
    if (
        parsed["name"] != name
        or parsed["owner"] != owner
        or parsed["network"] != network
        or parsed["persistence"] != persistence
    ):
        _out_bad("create output does not match the request")
    return parsed


def list_domains():
    out = _run_ok(["list"])
    rows = []
    names = set()
    for line in _lines_allow_empty(out, "list"):
        row = _parse_domain_row(line)
        if row["name"] in names:
            _out_bad("duplicate domain in list output")
        names.add(row["name"])
        rows.append(row)
    return rows


def show_domain(name):
    validate_domain(name)
    out = _run_ok(["show", name])
    lines = _lines_nonempty(out, "show")
    keys = (
        "name",
        "root",
        "workspace",
        "owner",
        "network",
        "persistence",
        "live_leases",
        "id",
    )
    if len(lines) != len(keys):
        _out_bad("show output has the wrong line count")
    values = {}
    for line, key in zip(lines, keys):
        prefix = key + "="
        if not line.startswith(prefix):
            _out_bad("show output field order is invalid")
        values[key] = line[len(prefix):]
    if values["name"] != name:
        _out_bad("show output names a different domain")
    _out_path(values["root"], "domain root")
    _out_path(values["workspace"], "domain workspace")
    _out_owner(values["owner"])
    _out_network(values["network"])
    _out_persistence(values["persistence"])
    _out_uint(values["live_leases"], "live lease count")
    _out_uuid(values["id"], "domain id")
    return values


def set_network(name, network, domain_id=None):
    validate_domain(name)
    validate_network(network)
    args = ["set-network", name, network]
    if domain_id is not None:
        validate_uuid(domain_id)
        args.extend(["--id", domain_id])
    out = _run_ok(args)
    lines = _lines_nonempty(out, "set-network")
    if len(lines) != 1:
        _out_bad("set-network output must be one line")
    parsed = _ordered_kv_line(lines[0], ("name", "network", "result"), "set-network")
    if parsed["name"] != name or parsed["network"] != network:
        _out_bad("set-network output does not match the request")
    if parsed["result"] not in ("ok", "unchanged"):
        _out_bad("set-network output has an invalid result")
    return parsed


def destroy_domain(name, domain_id=None):
    validate_domain(name)
    args = ["destroy", name, "--yes"]
    if domain_id is not None:
        validate_uuid(domain_id)
        args.extend(["--id", domain_id])
    out = _run_ok(args)
    parsed = _prefixed_kv_line(
        out, "destroyed", ("name", "persistence"), "destroy"
    )
    if parsed["name"] != name:
        _out_bad("destroy output names a different domain")
    _out_persistence(parsed["persistence"])
    return parsed


def vanish_domain(name, domain_id=None):
    validate_domain(name)
    args = ["vanish", name, "--yes"]
    if domain_id is not None:
        validate_uuid(domain_id)
        args.extend(["--id", domain_id])
    out = _run_ok(args)
    parsed = _prefixed_kv_line(out, "vanished", ("name", "persistence"), "vanish")
    if parsed["name"] != name or parsed["persistence"] != "ephemeral":
        _out_bad("vanish output does not match the request")
    return parsed


def grant_lease(domain, purpose, duration, reusable=False, domain_id=None):
    validate_domain(domain)
    validate_purpose(purpose)
    validate_duration(duration)
    validate_bool(reusable, "reusable")
    args = [
        "lease",
        "grant",
        domain,
        "--purpose",
        purpose,
        "--duration",
        duration,
    ]
    if reusable:
        args.append("--reusable")
    if domain_id is not None:
        validate_uuid(domain_id)
        args.extend(["--id", domain_id])
    out = _run_ok(args)
    lines = _lines_nonempty(out, "lease grant")
    if len(lines) != 1:
        _out_bad("lease grant output must be one line")
    parsed = _ordered_kv_line(
        lines[0],
        (
            "id",
            "domain",
            "network",
            "persistence",
            "owner",
            "state",
            "expires_at",
            "reusable",
        ),
        "lease grant",
    )
    _out_uuid(parsed["id"])
    _out_domain(parsed["domain"])
    _out_network(parsed["network"])
    _out_persistence(parsed["persistence"])
    _out_owner(parsed["owner"])
    if parsed["state"] != "issued":
        _out_bad("lease grant output is not in issued state")
    _out_uint(parsed["expires_at"], "lease expiry", 12)
    _out_yesno(parsed["reusable"], "lease reusable flag")
    if parsed["domain"] != domain or parsed["reusable"] != ("yes" if reusable else "no"):
        _out_bad("lease grant output does not match the request")
    return parsed


def list_leases():
    out = _run_ok(["lease", "list"])
    rows = []
    ids = set()
    for line in _lines_allow_empty(out, "lease list"):
        row = parse_lease_row(line)
        if row["id"] in ids:
            _out_bad("duplicate lease in lease list output")
        ids.add(row["id"])
        rows.append(row)
    return rows


def show_lease(lease_id):
    validate_uuid(lease_id)
    out = _run_ok(["lease", "show", lease_id])
    parsed = parse_lease_show(out)
    if parsed["id"] != lease_id:
        _out_bad("lease show output names a different lease")
    return parsed


def revoke_lease(lease_id):
    validate_uuid(lease_id)
    out = _run_ok(["lease", "revoke", lease_id])
    parsed = _prefixed_kv_line(out, "revoked", ("id", "domain", "state"), "revoke")
    _out_uuid(parsed["id"])
    _out_domain(parsed["domain"])
    if parsed["id"] != lease_id or parsed["state"] != "revoked":
        _out_bad("lease revoke output does not match the request")
    return parsed


def lease_run_hint(lease_id):
    validate_uuid(lease_id)
    return "sudo /usr/bin/copper-veil lease run %s -- <program> [args...]" % lease_id


def handoff(source, destination, name, source_id=None, destination_id=None):
    validate_domain(source)
    validate_domain(destination)
    validate_handoff_name(name)
    if source == destination:
        raise ValidationError("source and destination domains must differ")
    args = [
        "handoff",
        "--from",
        source,
        "--to",
        destination,
        "--name",
        name,
        "--yes",
    ]
    if source_id is not None:
        validate_uuid(source_id)
        args.extend(["--from-id", source_id])
    if destination_id is not None:
        validate_uuid(destination_id)
        args.extend(["--to-id", destination_id])
    out = _run_ok(args)
    parsed = _prefixed_kv_line(
        out, "ok", ("name", "from", "to", "size", "sha256"), "handoff"
    )
    if parsed["name"] != name or parsed["from"] != source or parsed["to"] != destination:
        _out_bad("handoff output does not match the request")
    _out_uint(parsed["size"], "handoff size")
    if not _LOWER_HEX64_RE.fullmatch(parsed["sha256"]):
        _out_bad("handoff output has an invalid sha256")
    return parsed


def show_ledger(count=50):
    count = validate_count(count)
    out = _run_ok(["ledger", "show", str(count)])
    return parse_ledger_text(out)


def rotate_ledger():
    out = _run_ok(["ledger", "rotate"])
    if out == "ledger rotated\n":
        return {"rotated": True, "message": "ledger rotated"}
    if out == "ledger is empty; nothing rotated\n":
        return {"rotated": False, "message": "ledger is empty; nothing rotated"}
    _out_bad("unexpected ledger rotate output")


def clear_ledger():
    out = _run_ok(["ledger", "clear", "--yes"])
    if out != "ledger cleared\n":
        _out_bad("unexpected ledger clear output")
    return {"message": "ledger cleared"}


RECONCILE_KEYS = (
    "pending",
    "committed",
    "uncommitted",
    "unverifiable",
    "appended",
    "duplicate",
)


def reconcile_ledger():
    out = _run_ok(["ledger", "reconcile"])
    parsed = _prefixed_kv_line(out, "reconcile", RECONCILE_KEYS, "reconcile")
    values = {}
    for key in RECONCILE_KEYS:
        values[key] = _out_uint(parsed[key], "reconcile " + key)
    if values["committed"] != values["appended"] + values["duplicate"]:
        _out_bad("reconcile committed count is inconsistent")
    if (
        values["pending"]
        != values["committed"] + values["uncommitted"] + values["unverifiable"]
    ):
        _out_bad("reconcile pending count is inconsistent")
    return values


def snapshot(count=50):
    count = validate_count(count)
    returncode, stdout, stderr = run_privileged_raw(["snapshot", str(count)])
    if returncode not in (0, 1):
        detail = _error_summary(stderr)
        if returncode == 2:
            raise VeilError(
                "usage-error",
                detail or "copper-veil rejected the snapshot request",
            )
        raise VeilError(
            "command-failed",
            detail or "copper-veil exited with status %d" % returncode,
        )
    if returncode == 1 and stdout == "":
        detail = _error_summary(stderr)
        raise VeilError(
            "command-failed", detail or "copper-veil snapshot failed"
        )
    parsed = parse_snapshot(stdout, count)
    if returncode == 0 and parsed["landlock"]["degraded"]:
        _out_bad("snapshot reported success while Landlock was unavailable")
    if returncode == 1 and not parsed["landlock"]["degraded"]:
        _out_bad("snapshot reported failure without degraded Landlock")
    return parsed
