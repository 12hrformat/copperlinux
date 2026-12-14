# copperinstaller

`copperinstaller` is Copper's archinstall-inspired setup utility. It is not a
port of archinstall: Copper has no Python, no Arch chroot installer and no Arch
package manager.

It gives you:

- a staged user table with `add-user`, `passwd`, `admin` and `delete-user`;
- a keyboard layout step (Default/US now; more coming soon);
- an interactive **iwctl-first** network section: scan and choose Wi‑Fi, start
  an iwctl hotspot, use a NetworkManager hotspot fallback, or select wired
  Ethernet;
- a package list read from the Ingot index, installed through `ingot install`;
- no location, repository-mirror or keyboard-region menu.

Every staged change is saved to `/etc/copperinstaller.conf` (mode `0600`) so
you can stop and continue later. The interactive **Start** action prints the
whole settings block and asks `Are you sure? These are your current settings:`
before applying anything. Network actions connect as you use that section, so
setup stays online, and Start shows/reapplies the saved network choices.

Run `sudo copperinstaller` for the interactive menu, or use one of the direct
commands:

```sh
sudo copperinstaller users
sudo copperinstaller keyboard
sudo copperinstaller network
sudo copperinstaller add-user alice --admin
sudo copperinstaller passwd alice
sudo copperinstaller admin alice
sudo copperinstaller delete-user alice
sudo copperinstaller select-packages
sudo copperinstaller install curl git
sudo copperinstaller save
sudo copperinstaller start
```

Package name in Ingot: `copperinstaller`.
