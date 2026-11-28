# /etc/profile.d/copper-tmpdir.sh -- a private executable temp directory.
#
# /tmp is deliberately mounted nosuid,nodev,noexec so a planted file there
# cannot be run. Some runtimes (Bun/OpenTUI, Electron unpackers) ignore that and
# extract a shared object into their TMPDIR, then mmap it PROT_EXEC; on Copper
# that failed with "failed to map segment from shared object". Give each login
# its own 0700 directory under $HOME instead. It is on the writable overlay, so
# executables work, and it is not shared with other users. An explicit TMPDIR
# set by the user or a service is left alone.
if [ -z "${TMPDIR:-}" ] && [ -n "${HOME:-}" ]; then
    COPPER_TMP=$HOME/.copper-tmp
    mkdir -p "$COPPER_TMP" 2>/dev/null || COPPER_TMP=$HOME
    chmod 700 "$COPPER_TMP" 2>/dev/null || :
    export TMPDIR=$COPPER_TMP
fi
