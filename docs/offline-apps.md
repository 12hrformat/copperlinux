# Offline applications in the ISO

The ISO includes the desktop runtime and a selection of ordinary applications
from Ingot. Examples include mpv, Neovim, tmux, htop and Atril. The optional
selection is recorded in `iso/optional-apps.lock`.

During ISO creation, each optional archive is downloaded and checked against
its pinned SHA-256. If the download or extraction fails, the build skips that
package and any optional packages that depend on it. The image contains a
report at `/usr/share/copper/optional-apps-report.txt`. Required desktop
packages still have to be present for the build to succeed.

To update the selection, add the archive name, SHA-256, URL, package name and
comma separated dependencies to the lock file. Use `-` for no dependencies.
Place dependencies before the packages that use them. The package metadata in
the Ingot repository supplies the archive URL and hash.

The selection is maintained explicitly. New Ingot packages are not included
automatically.
