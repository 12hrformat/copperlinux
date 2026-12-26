# Current issues

Evidence comes from the supplied real USB boot log. No additional boot or
hardware commands are required from the reporter.

## Graphics

- Hyprland failed to initialize EGL on the Intel Iris device (PCI `8086:a7ac`).
  The message about a kernel older than 4.16 comes from Mesa's `iris_screen.c`
  when `I915_PARAM_HAS_CONTEXT_ISOLATION` is unavailable on the DRM fd; it is
  not a kernel version check and is inconsistent with the reported 6.12.10
  release. It means the fd was not backed by a working `i915` binding, so Mesa
  could not load Iris and `libEGL` reported `failed to create dri2 screen`.
  The launcher now checks Hyprland's instance log as well as stdout before its
  software retry, recognizes the Iris failure message, and forces both
  `LIBGL_ALWAYS_SOFTWARE` and `GBM_ALWAYS_SOFTWARE` so Mesa's GBM backend
  reaches `kms_swrast` instead of Iris. Why `i915` was unusable on this boot
  (including whether GPU firmware or library consistency played a part) and
  whether software rendering works on this hardware remain unverified.
- Xorg could not open `/dev/tty0`. The console autologin has no PAM/logind
  session, so `/dev/tty0` stays root-owned `0600` for the desktop user; Xorg's
  `linux_parse_vt_settings()` opens `/dev/tty0` unless an explicit `vtN` is
  given. The launcher now supplies an explicit VT to non-root Xorg: the
  controlling Linux virtual terminal when there is one, otherwise `vt1` (the
  console VT that autologins the desktop user). Whether this resolves the
  reported failure on the target machine remains unverified.
- Xorg font directory warnings and missing fbdev/vesa modules appeared in the
  log. The server loaded modesetting; those warnings were not the fatal error.

## Wireless

The supplied log reports `hwsim0` and `wlan1`/`wlan2` with simulated
`02:00:00:00:*` MAC addresses, which are `mac80211_hwsim` virtual radios, not
physical Wi-Fi hardware; "No networks available" is expected on those devices.
The current kernel config disables `MAC80211_HWSIM` and `VIRT_WIFI`, so the
booted ISO predates that change. Wireless detection and connection on the
physical USB boot remain unverified. No further wireless changes were made in
response to this log.

Phone USB tethering is requested. Automatic use of a phone-provided
Ethernet connection remains unimplemented and unverified.

## Input

The `startniri` log shows libinput dropping two event nodes of the Lenovo
wireless mouse because they lack `ID_INPUT_*` udev records. The remaining
keyboard and mouse nodes were accepted and Niri started. No input changes were
made in response to this log.

## Verification limits

The reported machine and its graphics hardware are unavailable here. The
launcher changes need an ISO boot on physical hardware for confirmation. The
logs do not establish whether all required graphics libraries were loaded.
