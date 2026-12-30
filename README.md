<h1 align="center">Copper Linux - Official Github repository</h1>

<p align="center">
  <img src="Copper-main.png" alt="Copper Linux logo" width="90%" />
</p>

<p align="center">
  An independent Linux distribution. Built from source.
</p>

<p align="center">
  <img src="https://img.shields.io/github/v/release/12hrformat/copperlinux?include_prereleases&style=flat-square&color=C59BFF" />
  <img src="https://img.shields.io/github/repo-size/12hrformat/copperlinux?style=flat-square&color=A66CCD" />
  <img src="https://img.shields.io/github/license/12hrformat/copperlinux?style=flat-square&color=C59BFF" />
</p>

<p align="center">
  <a href="#what-is-copper">About</a> •
  <a href="#choose-your-desktop">Desktop</a> •
  <a href="#ingot-coppers-package-manager">Ingot</a> •
  <a href="#liquidmetal-graphical-software-center">LiquidMetal</a> •
  <a href="#networking-and-connectivity">Networking</a> •
  <a href="#audio-support">Audio</a> •
  <a href="#live-usb-support">Live USB</a> •
  <a href="#download-copper">Download</a> •
  <a href="#build-from-source">Build</a> •
  <a href="#contributing">Contribute</a> •
  <a href="#links">Links</a>
</p>

Copper is an independent Linux distribution built from source. It features systemd as PID 1, Bash and Zsh, its own package manager (Ingot), and multiple desktop environments.

**No, Copper isn't based on Arch, Debian, Ubuntu, or another pre-built distribution. It's Copper.**

<p align="center">
  <a href="https://12hrformat.github.io/copperlinux-site/">Website</a> •
  <a href="https://github.com/12hrformat/copperlinux/releases/latest">Download</a> •
  <a href="https://github.com/12hrformat/copperlinux/issues">Contribute</a>
</p>

---

## 📸 Take a look

<p align="center">
  <img src="screenshots/copper.webp" alt="Copper Linux desktop" width="90%" />
</p><p align="center">
  <img src="screenshots/ss2.png" alt="Copper Linux desktop" width="49%" />
  <img src="screenshots/ss3.png" alt="Copper Linux desktop" width="49%" />
</p>---

## What is Copper?

Copper is a Linux distribution for people who want to understand their operating system and make it their own.

The project focuses on independence, flexibility, and giving users control over their computing environment.

What you get

- Built from source: An independent distribution, not a reskin of another Linux distro.
- systemd: systemd runs as PID 1.
- Shells: Bash and Zsh.
- Ingot: Copper's own package manager.
- LiquidMetal: a GTK graphical software center powered by Ingot.
- Desktop choice: XFCE and Niri included in the current image.
- Hardware support: Networking and audio support, with compatibility continuing to expand.
- Open development: Contributions, testing, and feedback are welcome.

## 🖥️ Choose your desktop

Copper currently provides two desktop-session options.

Desktop| Session| Launch command
XFCE| X11| "startxfce"
Niri| Wayland| "startniri"
Hyprland| Wayland| Optional installation

Install Hyprland separately:
```
sudo ingot install hyprland
starthyprland
```

More coming soon!

Use "copper-desktop" for automatic desktop fallback. Desktop launchers also support a "--check" option to verify their required components.

See the [desktop recovery guide](docs/desktop-recovery.md).

---

## 📦 Ingot: Copper's package manager

Ingot is Copper's own package manager, developed specifically for the distribution.

It handles package retrieval, integrity verification, installation, and dependency management.

Features

- Package installation and removal.
- Package updates.
- Dependency handling.
- Package searching and information.
- SHA-256 package integrity verification.
- Copper's own package repository.

Usage

Install a package:
```
sudo ingot install <package-name>
```
Update packages:
```
sudo ingot update
```
Browse the repository:

[12hrformat/copper-ingot-repo](https://github.com/12hrformat/copper-ingot-repo)

---

## LiquidMetal: graphical software center

LiquidMetal is Copper's GTK 3 software center, built on top of Ingot. It
provides a graphical way to discover packages, inspect signed metadata, view
installed packages, check for updates, and request package installation or
removal with Polkit authentication. Ingot remains responsible for signature
verification, payload integrity and transactional system changes.

Launch it from the application menu or run:

```sh
liquidmetal
```

LiquidMetal does not silently apply updates. Update checks and package changes
are explicitly initiated by the user.

See the [LiquidMetal architecture and test guide](docs/liquidmetal.md).

---

## 🌐 Networking and connectivity

Copper includes networking support for both wired and wireless connections.

Wi-Fi

Wireless networking is supported through NetworkManager and iwd.

The current implementation includes:

- Wireless network discovery.
- Connecting to wireless networks.
- Kernel-discovered wireless drivers.
- Matching firmware staged into the live initramfs.
- Hotspot functionality through the Copper Wi-Fi utility.

Launch the Wi-Fi utility:

```
iwctl
```

Additional connectivity

- USB phone tethering.
- USB Ethernet.
- DHCP hotplug handling.
- Wired Ethernet networking.

Hardware compatibility depends on available drivers and firmware. Testing across different physical devices is ongoing.

---

## 🔊 Audio support

Copper Beta introduces working audio output in the tested configurations.

Audio functionality has been demonstrated in the desktop environment, including testing under VMware.

Hardware compatibility is still being evaluated, and functionality across all audio devices is not guaranteed.

---

## 💿 Live USB support

Copper Linux has been tested booting directly from a USB drive.

You can explore the operating system without installing it to your internal storage.

The tested Live USB environment includes:

- Booting Copper from removable USB media.
- Accessing the desktop environment.
- Testing Wi-Fi connectivity.
- Testing audio functionality.

#### Persistence status

Live USB persistence is still under development.

Changes made during a live session may not survive a reboot. The current implementation has limitations depending on the boot and storage configuration.

Do not rely on the current Live USB session for permanent storage of important files.

---

## 📥 Download Copper

<badge>Latest preview: v1.2.0-beta.1</badge>

Copper Linux is currently in beta.

[**Download the latest release →**](https://github.com/12hrformat/copperlinux/releases/latest)

You can also browse previous releases and their accompanying changelogs.

Before installing

- Copper is experimental software.
- Hardware compatibility is still expanding.
- Live USB persistence is incomplete.
- Some desktop sessions require manual launching.
- Bugs and unexpected behavior should be expected.

We recommend testing Copper in a virtual machine or on spare hardware before using it as your primary operating system.

---

## 🛠️ Build from source

Want to build Copper yourself?

Clone the repository:
```
git clone https://github.com/12hrformat/copperlinux.git
cd copperlinux
```
Start the build:
```
sudo bash iso/build.sh
```
For build dependencies, configuration, and additional instructions, see:

[iso/README.md](iso/README.md)

---

## 🤝 Contributing

Copper is an open-source project, and contributions are welcome.

You can help by:

- Testing Copper on physical hardware and virtual machines.
- Reporting bugs and compatibility problems.
- Improving existing functionality.
- Contributing to Ingot and its package repository.
- Improving documentation.
- Working on hardware support and system development.

Check the [open issues](https://github.com/12hrformat/copperlinux/issues) or submit a pull request.

---

## 🔗 Links

Resource| Link
Official website| [Copper Linux](https://12hrformat.github.io/copperlinux-site/)
Source code| [GitHub](https://github.com/12hrformat/copperlinux)
Downloads| [Releases](https://github.com/12hrformat/copperlinux/releases)
Package manager repository| [Copper Ingot Repository](https://github.com/12hrformat/copper-ingot-repo)
Issues| [Report a bug](https://github.com/12hrformat/copperlinux/issues)
Contact| 12hrformat@proton.me

---

<p align="center">Copper Linux is built in the open.

Understand your system. Control your environment. Build something independent.

🟠

</p>
