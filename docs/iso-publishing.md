# Building and publishing the desktop ISO

The **Build and publish Copper Linux ISO** workflow runs on pushes to
`main` and can also be started from the Actions tab. It calls the ISO
build workflow, including its boot checks, and publishes the resulting
artifact to the newest published release. Prereleases are included.

The build downloads the pinned Hyprland and desktop application
payloads automatically. Niri and XFCE are staged by the ISO build.
`iso/hyprland-runtime.lock` and `iso/desktop-apps.lock` record the
additional Ingot payloads used by the desktops. Users do not need to
install these apps after boot.

The release contains `copper.iso` and its SHA-256 checksum. If the ISO
exceeds GitHub's per-asset size limit, the workflow publishes
`copper.iso.part-*` and checksums instead. Concatenate the parts in
filename order to recover `copper.iso`.

The ISO includes the desktop applications and their pinned dependencies.
Other packages in the Ingot repository remain available through Ingot.
