# Retunnel

**Zero-intrusion, pure-SSH reverse relay topology controller for macOS.**

Retunnel turns nested one-way SSH topologies (`A → B → C` or cross-branch `A → B` + `A → C`) into a calm, native macOS menu-bar app with an interactive topology canvas — draw a line between any two nodes to grant ephemeral reverse SSH access (`ssh`, `scp`, `sftp`, `rsync`, `git over ssh`), with zero remote installation and automatic TTL teardown.

## Design Principles
- **Zero remote intrusion**: Uses only system `/usr/bin/ssh` (`-L` private `0700` Unix socket + `-R 127.0.0.1:0:...`). Zero remote daemons, zero remote files, zero leftover state.
- **Scoped passwordless agent relay**: Optionally bridges a read-only, single-key-scoped SSH Agent Unix socket back to the consumer so `ssh` / `scp` / `rsync` / `git` work without typing passwords or exposing other Mac keys — private keys never leave your Mac, and signing dies instantly on disconnect.
- **Zero `known_hosts` clutter**: Generated commands use `-o NoHostAuthenticationForLocalhost=yes` for ephemeral loopback ports.
- **Apple-style Radial Topology**: Center-outward concentric orbital canvas anchored on `This Mac` — grab any node and drag directly to any target to connect.
- **Built-in Auto-Updates**: Checks [GitHub Releases](https://github.com/chainlinn/Retunnel/releases), verifies `SHA256SUMS.txt`, atomically swaps `Retunnel.app`, and relaunches cleanly.

## Install
Download **`Retunnel-macos-arm64.dmg`** from [Releases](https://github.com/chainlinn/Retunnel/releases/latest), double-click to mount, and drag **Retunnel.app** into **Applications**.

> **First launch on macOS (ad-hoc signed release)**: If macOS Gatekeeper blocks the first launch, run once in Terminal:
> ```bash
> xattr -cr /Applications/Retunnel.app
> ```
> (Or open **System Settings → Privacy & Security → Open Anyway**.)
>
> In-app auto-update uses `Retunnel-macos-arm64.zip` + `SHA256SUMS.txt` published alongside every release.
> Note: Requests remote loopback bind (`127.0.0.1`); effective bind scope follows the target host's `sshd_config` (`GatewayPorts no` / `clientspecified`).

## Build from Source
```bash
# Run core tests
./scripts/test-core.sh

# Build native macOS Retunnel.app + classic drag-to-Applications .dmg + .zip + SHA256SUMS.txt
./scripts/build-app.sh --release

# Launch
open dist/Retunnel.app
```
