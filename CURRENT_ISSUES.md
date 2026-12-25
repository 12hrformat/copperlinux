# Current issues

Evidence comes from the supplied real USB boot log. No additional boot or
hardware commands are required from the reporter.

## Graphics

- Hyprland failed to initialize EGL on the Intel Iris device. The message about
  a kernel older than 4.16 is inconsistent with the reported 6.12.10 release.
  The exact Mesa or kernel interface failure remains unknown. The launcher now
  checks Hyprland's instance log as well as stdout before its software retry.
  Software rendering on this hardware remains unverified.
- Xorg could not open `/dev/tty0`. The launcher now supplies the controlling
  virtual terminal number when launched from a Linux VT as a regular user.
  Whether this resolves the reported failure on the target machine remains
  unverified. A pseudo-terminal cannot supply a Linux VT number.
- Xorg font directory warnings and missing fbdev/vesa modules appeared in the
  log. The server loaded modesetting; those warnings were not the fatal error.

## Wireless

The supplied log reports simulated interfaces and no available networks.
Wireless detection and connection on the physical USB boot remain unverified.
No wireless changes were made in response to this log.

Phone USB tethering is requested. Automatic use of a phone-provided
Ethernet connection remains unimplemented and unverified.

## Verification limits

The reported machine and its graphics hardware are unavailable here. The
launcher changes need an ISO boot on physical hardware for confirmation. The
logs do not establish whether all required graphics libraries were loaded.
