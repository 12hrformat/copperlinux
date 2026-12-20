# Third party notices

Copper contains and builds software from other projects. Each component keeps
its own license and attribution.

## Desktop configurations

- `anime-girl.png` is a user-supplied Hyprland wallpaper. Its artist and
  redistribution terms have not been provided. Confirm those terms before
  redistributing the image.
- The optional Hyprland configuration package is based on
  [ML4W Dotfiles](https://github.com/mylinuxforwork/dotfiles), published under
  [GPL-3.0](https://github.com/mylinuxforwork/dotfiles/blob/main/LICENSE).
  The Copper overlay is marked GPL-3.0-only. The license text is included in
  [GPL-3.0.txt](iso/rootfs-overlay/usr/share/doc/copper/licenses/GPL-3.0.txt).
- The Niri skeleton is vendored from
  [copper-niriconfig](https://github.com/12hrformat/copper-niriconfig).
  The source revision and archive digest are recorded in `iso/build.sh`.
  Consult that repository for its terms before redistributing changes.
- The Blacklight theme includes its license in
  [COPYING](iso/rootfs-overlay/usr/share/themes/Blacklight/COPYING).
- Font Awesome Free and Material Icons include their notices in their
  respective directories under `iso/rootfs-overlay/usr/share/fonts`.

## System and package contents

The ISO includes upstream software and distributions' packaged components.
See the respective upstream projects and package copyright files for their
terms. Package publishers should include license and copyright notices with
each payload and provide corresponding source where required by its license.
The [build guide](iso/README.md) describes the sources and build stages.

This notice does not set a license for all of Copper. A project wide license
requires a decision from the copyright holders.
