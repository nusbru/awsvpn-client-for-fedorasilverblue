# AWS VPN Client for Immutable Linux (Distrobox)

Run the AWS VPN Client on Fedora Atomic desktops (Bluefin, Silverblue, Kinoite, etc.) using a rootful distrobox container with Ubuntu 24.04.

## Why

The AWS VPN Client ships only as a `.deb` package and expects `systemd` services, which don't work directly on immutable/atomic Fedora systems. This script wraps the entire client inside a privileged distrobox container while keeping VPN connectivity (tun0, routes, and DNS) visible on the host.

## Prerequisites

- **distrobox** installed on the host
- **podman** (or docker) as the container runtime
- `.ovpn` profile(s) placed in the same directory as the script

## Usage

```bash
./aws-vpn-distrobox.sh <command>
```

| Command     | Description                                          |
|-------------|------------------------------------------------------|
| `setup`     | Create the container and install the AWS VPN Client  |
| `start`     | Start the backend service and open the GUI           |
| `stop`      | Stop the backend service and the GUI                 |
| `status`    | Show current state (container, service, VPN, DNS)    |
| `reset`     | Remove and recreate the container from scratch       |
| `uninstall` | Remove the container and all associated data         |

## Quick Start

```bash
# 1. First-time setup (creates container + installs AWS VPN Client)
./aws-vpn-distrobox.sh setup

# 2. Start the VPN client GUI
./aws-vpn-distrobox.sh start

# 3. Import your .ovpn profile from /vpn-config/ inside the client GUI
```

## How It Works

1. **Setup** creates a rootful distrobox container (`aws-vpn`) based on Ubuntu 24.04 with `--privileged`, `NET_ADMIN`, and access to `/dev/net/tun`. It installs the AWS VPN Client `.deb` package and creates stub scripts for `systemctl` and `resolvectl` so the client runs without real systemd.

2. **Start** launches the backend service (`ACVC.GTK.Service`) and opens the GTK GUI, forwarding the host's Wayland/X11 display. A background monitor watches for `tun0` to come up and then propagates the VPN's DNS servers to the host via `resolvectl` (or falls back to editing `/etc/resolv.conf`).

3. **Stop** kills the VPN processes inside the container and restores the host's original DNS configuration.

## DNS Handling

Since the container uses host networking, the VPN tunnel (`tun0`) and routes are directly visible on the host. DNS is the exception — the stub `resolvectl` inside the container writes DNS servers to shared files, and the host-side script picks them up and applies them via `systemd-resolved` or `/etc/resolv.conf`.

## File Structure

```
.
├── aws-vpn-distrobox.sh   # Main script
├── *.ovpn                 # VPN profiles (git-ignored)
└── README.md
```

Temporary files created at runtime (auto-cleaned on stop):
- `.vpn-dns-servers` — DNS servers pushed by the VPN
- `.vpn-dns-domains` — DNS search domains
- `.vpn-dns-iface` — Interface name
