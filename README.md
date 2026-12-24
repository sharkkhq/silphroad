# Silph Road

**Reach your home desktop from your laptop as `desktop.road`, wherever you are.**

Silph Road puts your Linux devices on a private, encrypted network you control. SSH into a workstation, find a teammate's Abra server, or use a home service without exposing it to the public internet. No cloud account required.

Devices connect directly when they can. When they can't, your self-hosted hub relays encrypted traffic. You decide which devices can join and who can connect to whom.

## Install

On each Linux device (x86-64 or ARM64, systemd and TUN), run this as your regular user:

```sh
curl -fsSL https://raw.githubusercontent.com/sharkkhq/silphroad/main/scripts/install.sh | sh
```

The [installer](scripts/install.sh) downloads the latest release, checks its SHA-256 checksum, then asks for `sudo` to install. Everyday commands run without `sudo`.

## Join a Road

Need a network first? [Start your own hub](GUIDE.md#connect-a-device) or ask your Road administrator for the hub address and public key.

```sh
silphroad up road.example.com
```

Replace `road.example.com` with your hub's hostname or IP. Compare the **full hub key** before accepting. Leave the terminal open while the administrator checks your device key and approves you in the [dashboard](GUIDE.md#dashboard-and-one-command-installation) or with `silphroad approve <device-name>`. Once approved, your device reconnects automatically after a reboot.

## Connect by name

```sh
silphroad status       # See your devices and connection paths
silphroad services     # Find shared services
silphroad ssh desktop  # Connect to a permitted device named desktop
```

For incoming SSH, run `silphroad ssh enable` on the destination with OpenSSH Server installed. Other apps can use `desktop.road` directly.

**No hub?** The [standalone preview](GUIDE.md#standalone-mesh-offline-preview) connects devices on a LAN even without internet. It currently requires manual setup.

Silph Road is experimental and hasn't been audited for production use.

[Setup and troubleshooting](GUIDE.md) · [Updates](GUIDE.md#versioning-and-updates) · [Releases](https://github.com/sharkkhq/silphroad/releases) · [Changelog](CHANGELOG.md) · [Wishlist](TODO.md)
