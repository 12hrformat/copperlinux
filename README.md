
# Copper Linux

<p align="center">
  <img src="Copper-main.png" alt="Copper Linux logo" width="90%" />
</p>

### The next big Linux distro - Copper 

![Repository Size](https://img.shields.io/github/repo-size/12hrformat/copperlinux?style=flat-square&logo=github&color=C59BFF)
![Files](https://img.shields.io/github/directory-file-count/12hrformat/copperlinux?type=file&style=flat-square&color=A66CCD)
![Code Size](https://img.shields.io/github/languages/code-size/12hrformat/copperlinux?style=flat-square&color=C59BFF)
![Latest Release](https://img.shields.io/github/v/release/12hrformat/copperlinux?style=flat-square&color=A66CCD)

An independent Linux distribution built from source. Copper comes with systemd as PID 1, Bash and Zsh, and its own package manager, Ingot. Choose a desktop, install what you need, and help shape what comes next.

before you ask; No it's not based on Debian or Arch or any other pre-built Linux distro, this is **copper** it's independent. Meaning everything is our own (including our pkg manager)

[Website](https://12hrformat.github.io/copperlinux-site/) · [Download Copper](https://github.com/12hrformat/copperlinux/releases/tag/v1.2.0-alpha.1) · [Contribute](https://github.com/12hrformat/copperlinux/issues)

</div>
---

## Take a look

<p align="center">
  <img src="screenshots/copper.webp" alt="Copper Linux desktop" width="90%" />
</p>
<p align="center">
  <img src="screenshots/ss2.png" alt="Copper Linux desktop, second view" width="49%" />
  <img src="screenshots/ss3.png" alt="Copper Linux desktop, third view" width="49%" />
</p>

---

## What is Copper?

Copper is a Linux distribution for people who like to understand their system and make it their own. It is an independent project, built from source by a small team. The goal is straightforward: provide a useful base, give users real choices, and keep building from there.

### What you get

- **Built from source.** Copper is developed as its own distribution, not a re-skin of another distro.
- **systemd.** systemd runs as PID 1.
- **Your shell.** Bash and Zsh are available.
- **Ingot.** A package manager made for Copper, with package installation, removal, updates, dependency handling, and SHA-256 verification.
- **Desktop choice.** XFCE and Niri are included in the current image. Hyprland can be installed separately.
- **Room to contribute.** Copper is open to people who want to test it, report bugs, improve documentation, or work on the system itself.

## Choose your desktop

Copper keeps the desktop choice simple. The current image includes XFCE and Niri; Hyprland is available as an optional install.

| Desktop | Session | How to start |
| --- | --- | --- |
| **XFCE** | X11 | `startxfce` |
| **Niri** | Wayland | `startniri` |
| **Hyprland** | Wayland | Install it with `sudo ingot install hyprland`, then run `starthyprland` |

Desktop sessions are started from the terminal. Run a launcher's `--check` option to check whether its required components are installed without starting the session.

Use `copper-desktop` for automatic desktop fallback. See the
[desktop recovery guide](docs/desktop-recovery.md) for configuration and
troubleshooting, and [third party notices](THIRD_PARTY_NOTICES.md) for licenses.

## Ingot: Copper's package manager

Ingot is Copper's own package manager. It reads the package index, downloads packages, checks their SHA-256 hashes, and installs them. It also supports removing and updating packages, searching, and handling dependencies.

Install a package with:

```sh
sudo ingot install <package-name>
```

Browse the package repository: [12hrformat/copper-ingot-repo](https://github.com/12hrformat/copper-ingot-repo).

## Download Copper

<details open>
<summary><strong>Latest preview: Copper Linux v1.2.0-alpha.1</strong></summary>

The current public build is an **alpha preview** not a complete desktop.

To get the latest iso:

- Go to the "actions" tab.
- Click on the latest workflow.
- Go to the artifacts tab and grab the SHA256 and the copper-iso.zip
- Enjoy!

</details>

For newer builds, check the [Copper Linux Releases page](https://github.com/12hrformat/copperlinux/releases). Pre-release builds may contain bugs and unfinished features.

## Current status

Copper is actively being developed. The current alpha is useful for testing, exploring the project, and trying it in a virtual machine, but it is **not recommended for production-critical systems**.

A few things to know before installing:

- Wi-Fi networking is included in current builds through NetworkManager and iwd, with kernel-discovered wireless drivers and matching firmware staged into the live initramfs. Adapter compatibility still depends on the hardware's driver and firmware being available, and physical-device coverage is being validated. Use `sudo copper-wifi` from a terminal to scan, connect, or create a hotspot.
- USB phone tethering and USB Ethernet support are included through the kernel's USB networking drivers and DHCP hotplug handling; hardware validation is ongoing.
- Hardware compatibility is still being expanded and tested.
- Desktop sessions are launched manually from the terminal.

Check the release notes for changes and updated hardware support between builds.

## Build from source

Want to build Copper yourself? Clone the repository and run the build script on a Linux system with the required build tools installed:

```sh
git clone https://github.com/12hrformat/copperlinux.git
cd copperlinux
sudo bash iso/build.sh
```

The build process and its requirements are documented in [`iso/README.md`](iso/README.md).

## Contributing

Copper is a small project, and contributions are welcome. You do not need to be a maintainer to help.

- Test Copper on real hardware or in a virtual machine and report what works or breaks.
- Fix bugs or improve existing features.
- Improve documentation and setup instructions.
- Help with package submissions, testing, and development.

Start by checking the [open issues](https://github.com/12hrformat/copperlinux/issues). For code changes, open a pull request with a clear explanation of what you changed and how you tested it. Not sure where to start? Open an issue and say what you would like to work on.

## Links

- [Copper Linux website](https://12hrformat.github.io/copperlinux-site/)
- [Source code](https://github.com/12hrformat/copperlinux)
- [Ingot package repository](https://github.com/12hrformat/copper-ingot-repo)
- [Releases and downloads](https://github.com/12hrformat/copperlinux/releases)
- [Discord community](https://discord.gg/qCQdxNV9Va)
- [Contact: 12hrformat@proton.me](mailto:12hrformat@proton.me)

---

<div align="center">

**Copper Linux is built in the open, and there's room to build it with us.**

</div>
