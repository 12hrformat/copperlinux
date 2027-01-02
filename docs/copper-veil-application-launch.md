# Copper Veil application isolation

## Current implementation slice

The Applications tab is a read-only inventory and inspection surface. It discovers visible XDG `.desktop` entries, parses `Exec` as an argument vector without invoking a shell, filters hidden and unavailable entries, and inspects individual executable files by bounded header reads. Supported classifications are ELF, AppImage Type 2 and scripts with an absolute interpreter.

Inspection rejects non-regular files, final-component symlinks, setuid/setgid files, malformed desktop entries, unsupported field codes and oversized inputs. File descriptors use `O_NOFOLLOW` where the platform provides it, and metadata is checked again after opening. Discovery never launches a candidate. Selecting a row only displays metadata.

## Required launch architecture

Application launching is not enabled yet. A correct implementation must not pass a host path directly to the current lease runner: `ProtectHome` and inaccessible host runtime paths intentionally hide the host application and desktop session. Exposing the entire home directory, session bus or runtime directory would undermine isolation.

The launch pipeline must be transactional:

1. Resolve a selected desktop entry to a validated argv vector; expand only supported freedesktop field codes using explicitly supplied file/URI inputs. Never use a shell.
2. Stage the application into a root-controlled per-lease workspace using descriptor-relative, no-symlink path resolution (`openat2` with strict resolution flags or an equivalent audited helper). Enforce file-count, byte, ownership, mode and filesystem-type limits. Reject special files, set-id files, hard-link surprises and mutable source races. Keep the original unchanged.
3. Resolve runtime dependencies. Do not copy arbitrary host libraries or inherit loader variables. Prefer packaged applications with declared runtime closure; otherwise reject unsupported bundles.
4. Launch only from the staged workspace through the existing lease/systemd path, with argv passed intact and the existing Landlock, namespace, cgroup and network controls retained.
5. Provide a narrowly scoped Wayland socket bridge. Do not expose the host session bus, X11 socket/cookie or the full `/run/user/$UID`. If a safe bridge cannot be established, fail closed and explain why.
6. Track the systemd unit and lease as the durable session identity. The UI must display validated state, allow revocation, and reconcile exited units after GUI restart. Cleanup must not remove user data outside the staged workspace.
7. Register desktop `Open With` integration only after the complete pipeline is operational. A menu entry must never imply that isolation succeeded before the unit is verified active.

## Explicit non-goals for this slice

- No application is launched from the Applications tab.
- No host session socket is passed into a Veil unit.
- No `Open With` desktop association is installed yet.
- No fallback silently runs the application outside Veil.

The current tests cover desktop parsing, bounded discovery, ELF/AppImage/script classification, symlink and set-id rejection, GUI tab integration, build packaging and regression gates. Runtime staging and Wayland bridging require their own privileged integration tests before launch can be enabled.
