# Login shell on the virtual console. The wizard-created account is
# autologged in by copper-console.service; the desktop is opt-in now.
# Run `startxfce` (or pick a desktop from the menu) when a GUI is wanted.
# Do not exec it here: tty1 is meant to be a usable shell.
# Copper's autologin console creates this directory before login (PAM is not
# involved); audio and desktop session services use it for their private sockets.
uid=$(id -u 2>/dev/null) || uid=
if [ -n "$uid" ] && [ -d "/run/user/$uid" ] && [ ! -L "/run/user/$uid" ]; then
    XDG_RUNTIME_DIR=/run/user/$uid
    export XDG_RUNTIME_DIR
fi
