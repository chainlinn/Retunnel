# Retunnel

**Zero-intrusion, pure-SSH reverse relay topology controller for macOS.**

Retunnel turns fragmented, one-way SSH setups (`A → B`, `B → C`, or NAT-behind laptops & dev boxes) into a calm native SwiftUI canvas & menu-bar utility. Drag between any two nodes to open an ephemeral reverse SSH loopback tunnel (`ssh`, `scp`, `rsync`, `git over ssh`) with **zero remote installation**, **single-key read-only SSH agent forwarding**, **SSHD host-key identity deduplication**, and **automatic monotonic TTL teardown**.

![Retunnel Topology Preview](preview.jpg)

## Why Retunnel?

When two machines cannot reach each other directly (`A → B` and `A → C`, or `Mac → Jump Host → GPU Box`), connecting `C` back to `B` or `Mac` normally requires manually juggling fragile `-L` / `-R` port forwards, risky `ssh -A` global agent exposure, or installing third-party daemons on production hosts.

Retunnel orchestrates everything cleanly over Apple's built-in `/usr/bin/ssh`:

1. **Star-of-Stars Radial Topology Canvas**
   - Automatically parses `~/.ssh/config` (including `Include`, `Host *` defaults, `ProxyJump`, and `ProxyCommand -W`) into a center-outward radial graph anchored on `This Mac`.
   - Native macOS **two-finger trackpad pan**, **`⌘+Scroll` / pinch zoom**, hover illumination of upstream/downstream chains, and obstacle-aware dashed Bezier relay arcs.
2. **Physical Identity via SSHD Host-Key SHA-256 Fingerprints**
   - Uses `CryptoKit.SHA256` + `~/.ssh/known_hosts` + read-only `/etc/ssh/ssh_host_*_key.pub` probes to deduplicate physical machines across differing aliases/IPs and prevent self-loops back to `This Mac` (`getifaddrs` LAN + Tailscale interface matching).
3. **Real 1st-Hop Outer Discovery (`Scan 1-Hop`)**
   - Discovers 1-hop direct SSH neighbors on reachable jump hosts as dashed ghost cards — automatically filtering out remote `ProxyJump`/`ProxyCommand` cascades, self-loops, and existing physical hosts.
   - Supports both native `ProxyJump` keys on this Mac and **Jump-Key Credential Mode** (borrowing the jump host's live `launchd`/`XDG` `ssh-agent` across the lifetime of the relay).
4. **Single-Key Read-Only `ScopedSSHAgentBridge` (`no ssh -A` Risk)**
   - Instead of exposing your full `ssh-agent` to remote machines, Retunnel spawns an in-process Unix-socket filter (`Sources/RetunnelCore/ScopedSSHAgentBridge.swift`) that:
     - strips `REQUEST_IDENTITIES (11)` down to only the public key(s) matching the target provider host,
     - proxies `SIGN_REQUEST (13)` only for permitted key blobs,
     - rejects all mutating agent opcodes (add/remove/lock), and
     - binds over `-R /tmp/rt-a-xxxx.sock` with `StreamLocalBindUnlink=yes` and `0700` cleanup on exit.
5. **Transparent Multi-Hop Planning & End-to-End Verification**
   - Shows the exact hop-by-hop physical route before & after creation (e.g. `nodeC → jump → This Mac → nodeB · 3 hops`).
   - One-click **Verify** runs a non-interactive end-to-end handshake test through the active reverse port; switcher copies ready-to-run **`SSH`**, **`SCP`**, or **`rsync`** commands (with `NoHostAuthenticationForLocalhost=yes` so ephemeral ports never pollute `known_hosts`).
6. **Bilingual UI (English / 简体中文)**
   - Automatically follows macOS system language (`Locale.preferredLanguages`) with an instant **`EN` / `中`** toggle in both the canvas header and menu bar popover.

---

## Install

Download **`Retunnel-macos-arm64.dmg`** from [Releases](https://github.com/chainlinn/Retunnel/releases/latest), double-click to mount, and drag **Retunnel.app** into **Applications**.

> **First launch on macOS (ad-hoc signed release)**: If macOS Gatekeeper blocks the first launch, run once in Terminal:
> ```bash
> xattr -cr /Applications/Retunnel.app
> ```
> (Or open **System Settings → Privacy & Security → Open Anyway**.)
>
> Built-in auto-updates check [GitHub Releases](https://github.com/chainlinn/Retunnel/releases), verify `SHA256SUMS.txt` against `Retunnel-macos-arm64.zip`, gracefully tear down active tunnels, atomically swap `Retunnel.app`, and relaunch.

---

## Build from Source

```bash
# Run RetunnelCore unit tests (13 checks covering config parsing, HostIdentity,
# 1st-hop discovery, ScopedSSHAgentProxy filtering, and topology graph math)
./scripts/test-core.sh

# Build native macOS Retunnel.app + drag-to-Applications .dmg + .zip + SHA256SUMS.txt
./scripts/build-app.sh --release

# Launch
open dist/Retunnel.app
```

---

## Security & Trust Model

- **Zero remote binaries or persistent state**: Communicates exclusively over standard OpenSSH (`-L` private `0700` Unix socket + `-R 127.0.0.1:0:...`).
- **Loopback bind scope**: Reverse ports explicitly request `127.0.0.1:0`; effective bind scope obeys the remote host's `sshd_config` (`GatewayPorts no` / `clientspecified`).
- **Private keys stay local**: Only signatures for the single permitted public key cross the temporary `StreamLocal` socket, which unlinks automatically on TTL expiry, disconnect, or app quit.
