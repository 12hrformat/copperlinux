# The account wizard hands tty1 to agetty. On the user's first login, start the
# default desktop in that account's session; tty2 through tty6 remain text VTs.
if [ -t 0 ] && [ "$(tty 2>/dev/null)" = /dev/tty1 ] && [ -x /usr/bin/startxfce ]; then
    exec /usr/bin/startxfce
fi
