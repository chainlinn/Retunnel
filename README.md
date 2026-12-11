# Retunnel

**Zero-intrusion, pure-SSH reverse relay topology controller for macOS.**

Retunnel turns nested one-way SSH topologies (`A → B → C` or cross-branch `A → B` + `A → C`) into a calm, native macOS menu-bar app with an interactive topology canvas — draw a line between any two nodes to grant ephemeral reverse SSH access (`ssh`, `scp`, `sftp`, `rsync`, `git over ssh`), with zero remote installation and automatic TTL teardown.

## Design Principles
- **Zero remote intrusion**: Uses only system `/usr/bin/ssh` (`-L` private `0700` Unix socket + `-R 127.0.0.1:0:...`). Zero remote daemons, zero remote files, zero leftover state.
- **Zero credential custody**: Strictly reuses your existing `~/.ssh/config` and `ssh-agent` (1Password SSH, Touch ID, YubiKey). Never overrides your strict host-key policy.
- **Single primitive (V1)**: Ephemeral reverse SSH bridging only. No bloat.
- **Built-in Auto-Updates**: Checks [GitHub Releases](https://github.com/chainlinn/Retunnel/releases), verifies `SHA256SUMS.txt`, atomically swaps `Retunnel.app`, and relaunches cleanly.

## Install
Download **`Retunnel-macos-arm64.dmg`** from [Releases](https://github.com/chainlinn/Retunnel/releases/latest), double-click to mount, and drag **Retunnel.app** into **Applications**.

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
