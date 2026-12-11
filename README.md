# Backhop

Zero-intrusion, pure-SSH reverse relay topology controller for macOS.

## Design Principles
- **Zero remote intrusion**: Uses only system `/usr/bin/ssh` (`-L` / `-R 127.0.0.1:0:...`). Zero remote daemons, zero remote files, zero leftover state.
- **Zero credential custody**: Strictly reuses your existing `~/.ssh/config` and `ssh-agent` (including 1Password / Touch ID / YubiKey).
- **Single primitive (V1)**: Reverse SSH bridging between any two nodes (`A ↔ B`, multi-hop `A ↔ C`, or cross-branch `B ↔ C` through your Mac). Once SSH connects, `ssh`, `scp`, `sftp`, `rsync`, and `git over ssh` all work natively.
- **Ephemeral by default**: Mandatory TTL (`15m / 30m / 1h / 2h`) with automatic teardown, loopback-only binds (`127.0.0.1`), and one-click Kill All.

## Build & Run
```bash
# Run unit tests
swift test

# Build native macOS Backhop.app bundle into dist/Backhop.app
./scripts/build-app.sh

# Launch
open dist/Backhop.app
```
