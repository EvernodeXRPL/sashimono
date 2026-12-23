# Sashimono Agent

## What's here?

A C++ version of sashimono agent

## Installing or Upgrading a Host

Each GitHub release publishes `setup.sh`, `installer.tar.gz`, `setup-jshelper.tar.gz`, and `SHA256SUMS` (with `setup.sh` pre-configured for the repository that published the release).

### Upgrade an Existing Evernode Host

Preserves your host account, configuration, and running contract instances:

```bash
curl -fsSL https://github.com/<owner>/<repo>/releases/download/<tag>/setup.sh -o /tmp/setup.sh
sudo bash /tmp/setup.sh update
```

- **Non-interactive / quiet upgrade:** `sudo bash /tmp/setup.sh update -q`
- **Verify release checksum first (optional):**
  ```bash
  curl -fsSL https://github.com/<owner>/<repo>/releases/download/<tag>/SHA256SUMS -o /tmp/SHA256SUMS
  (cd /tmp && sha256sum -c --ignore-missing SHA256SUMS)
  ```
- **Subsequent updates:** After upgrading once, `/usr/bin/evernode` tracks that release channel automatically:
  ```bash
  sudo evernode update
  ```
  *(Pin a specific release tag with `sudo RELEASE_TAG=<tag> evernode update`, or test a local build with `sudo LOCAL_INSTALLER_DIR=/path/to/build bash ./installer/setup.sh update`.)*

### Fresh Host Install (Ubuntu 20.04 / 22.04 / 24.04 LTS — 24.04 Recommended)

```bash
curl -fsSL https://github.com/<owner>/<repo>/releases/download/<tag>/setup.sh -o /tmp/setup.sh
sudo bash /tmp/setup.sh install
```

### Verify Host Hardening After Install / Upgrade

```bash
sudo evernode hosthardening status
```

## What's New in v1.0.1 (Compared to v1.0.0)

- **Image Input Sanitization & Command-Injection Protection:** Replaces `mb-xrpl/lib/sashi-cli.js` shell `exec()` with shell-free `execFile()`, validates both the full raw `image` string (`util::is_safe_image_input`) and stripped OCI reference (`util::is_valid_docker_image_ref`) before any shell invocation, POSIX single-quotes every shell argument across `sagent` and `sashi-cli` (`util::shell_quote`), enforces strict per-switch validation in `user-install.sh` (including post-decode `--env--` checks), never `source`s tenant `env.vars` in host `.bashrc`, and JSON-escapes `sashi list` output.
- **Flexible Tenant Configuration (`--` Image Switches) & Extended Length Support:** Adds `--` image-tag switches for custom internal port mapping (with duplicate-port rejection), environment variables (blocking host-reserved keys), Swarm secrets, custom volumes/devices, reverse-proxy domains/subdomains, SSL/CrowdSec controls, custom `--contract--` commands, delegated `--extend--` / `--access--` policies, and security tiers — supporting `>128`-character flag strings (`BUFFER_SIZE = 8192`). See [`docs/image-tag-settings.md`](docs/image-tag-settings.md).
- **Root-Owned Per-Instance State & Helper Architecture:** Stores per-instance state, configuration, and added feature files (`container.cfg`, `env.vars`, `env_vars_update.sh`, `ssl.env`, `npm_resources`, `image_digest`, `instance_publickey`, `domain_ssl_update.log`, `0700` `docker/config.json`, and cleanup scripts) under root-owned `/etc/sashimono/users/<user>/` and `/etc/sashimono/cleanup/` outside tenant-writable `/home/<user>`, and writes container-visible `/contract/env.vars` and `/contract/tls/*` atomically via privilege-dropped (`0644`) writes to eliminate root symlink/TOCTOU races while keeping files readable by non-root container UIDs.
- **Host-Level OS Hardening (`dependencies/host-hardening.sh` & `evernode hosthardening` CLI):** Automatic AppArmor confinement for `evernode_api` (`sashimono-evernode-api`) and SSH/TTY logins (`sashimono-ssh-guard` with `ix` inheritance and `attach_disconnected` for rootless `docker.sock`), irreversible Yama `kernel.yama.ptrace_scope=3`, `0600 root:root` API permissions, unconfined session diagnostics (`close-sessions`), and CLI management (`evernode hosthardening status|apply|close-sessions|remove`). See [`docs/host-hardening.md`](docs/host-hardening.md).
- **Per-Instance LAN Isolation Firewall (`dependencies/user-firewall.sh`) & Full Cleanup:** Atomic per-user `inet` nftables tables blocking RFC1918/LAN, loopback, link-local/metadata, CGNAT, multicast, NPMplus admin `:81`, and SSH `:22` from tenant UIDs (allowing proxy `80`/`443` and host DNS while preserving `dscp_steer`/`dscp_ct`), persisted across reboots without overwriting `/etc/nftables.conf`, with full teardown on rollback or uninstall.
- **Direct 1st-Boot Docker Swarm Mode, Encrypted Secrets, `--autolock` & AuthZ Firewall:** Boots Docker Swarm services (or standalone containers for `--swarm--false` / reputation instances) directly from validated root-owned `container.cfg` with opt-in `NET_ADMIN` (`docker.allow_net_admin` / `evernode config instance netadmin`). Includes standalone `dependencies/swarm_autolock.py` (`mlockall`, `PR_SET_DUMPABLE=0`, NaCl `crypto_box_seal` + optional SSRF-guarded RSA-OAEP unlock API with confinement pre-check) and per-instance rootless Docker AuthZ plugin `dependencies/authz.py` (restart-proof 1-shot create/init locks, `DELETE /services/` block, and strict spec-diff validation on `/services/{id}/update`).
- **Quota-Checked Image Pulling, Layer Filtering & Bounded Cache via `crane`:** Replaces the frozen image downloader with SHA-256-verified `crane` (pre-installed at host setup/upgrade time from official `google/go-containerregistry`, with `docker pull` fallback) that checks `linux/amd64` manifest size against tenant disk quota before pulling, strips `/dev/console` entries for rootless compatibility, caches tarballs by digest with an LRU disk cap (`IMAGE_CACHE_CAP_KB`), and enforces configurable pull/create timeouts (`sa.cfg` `"timeouts"`, 8-minute default).
- **Custom Domains, Reverse-Proxy Routing & Hardened SSL/DNS-01 Stack:** Standalone root-owned `dependencies/domain_ssl_update.sh` & bundled POSIX `dependencies/dns_evernode.sh` v.99 supporting DNS TXT ownership verification, subdomain blacklist and host-label hijack protection, 2-digit slot (`00`–`99`) fallback routing, cross-Evernode encrypted SSL sync with pure-bash SSRF CIDR pinning and safe PEM zip extraction, pre-installed SHA-256-verified `acme.sh` DNS-01 (with real DNS API error reporting) + HTTP-01 fallback, wildcard key protection, LAN-IP-masked tenant SSL logs, and `forward_host:forward_port`-verified proxy updates/deletes.
- **Agent (`sagent`), Message Board (`mb-xrpl`) & `sashi` CLI Upgrades:** Swarm-aware lifecycle (`start`, `stop`, `remove`, `status`, `sashi attach`, `sashi logs`, and `sashi -u/--user`), delegated `--extend--` lease-extension authorization (`terminateLease` remains strictly owner-only), unencrypted `messageKey` fallback, optional `reserveEmptyRepSlot` guard, direct `owner_pubkey` passing, and mapped tenant install error codes (`acquireError`).
- **Ubuntu 20.04 / 22.04 / 24.04 Compatibility (`v1.0.1`), Supply-Chain Verification & Release CI:** Static rootless Docker `27.0.1`, verified cgroup v1 + cgroup v2 resource limits applied before user linger/session start, safe group/user disk quotas without mutating `/etc/fstab`, Ubuntu 24.04 `rootlesskit` AppArmor `userns` support, SHA-256 verification on all install-time upstream dependencies (zero runtime code downloads), secure `mktemp -d` installer helpers, quiet (`-q`) mode with `transfer` → `install` chaining, GCC 13 + Ubuntu 24.04 HotPocket `0.6.5` Dockerfiles, and automated GitHub Actions release builds.

## Libraries

- Crypto - Libsodium https://github.com/jedisct1/libsodium
- jsoncons (for JSON and BSON) - https://github.com/danielaparker/jsoncons
- Reader Writer Queue - https://github.com/cameron314/readerwriterqueue
- Concurrent Queue - https://github.com/cameron314/concurrentqueue
- Boost Stacktrace - https://www.boost.org

## Setting up Sashimono Agent development environment

Tested on Ubuntu 20.04 / 22.04 / 24.04 LTS

1. Run `sudo ./installer/prereq.sh`
1. Reboot the machine.
1. Run `./dev-setup.sh`

### Contract instance resource limits (cgroups)

Both cgroup v1 and cgroup v2 hosts are supported. The cgroup version is detected at runtime (`stat -fc %T /sys/fs/cgroup/` returns `cgroup2fs` on cgroup v2, hybrid setups are treated as cgroup v1).

- **cgroup v1** - The cgroup rules engine (`cgrulesengd`) moves processes of the `sashiuser` group into per-user `<user>-cg` cgroups created by `user-cgcreate.sh`.
- **cgroup v2** - Per-instance limits are applied on the systemd user slice of each instance user (`/etc/systemd/system/user-<uid>.slice.d/override.conf`). The cgroup rules engine is not used.

In both cases the `sashimono-cgcreate` service re-applies the limits at system startup.

### Contract instance network restrictions (nftables)

`user-firewall.sh` applies a per-instance nftables table (`inet docker_filter_<uid>`) that blocks the instance's traffic to the host, the LAN, private networks, cloud metadata and multicast (IPv4 and IPv6). Replies to inbound connections, DNS, the instance and web ports on the host's own addresses, and HTTP/HTTPS (80/443) to a configured proxy are allowed while keeping the NPMplus admin port (`:81`) and SSH (`:22`) blocked from tenant UIDs.

The rules are applied by `user-install.sh` when an instance is created, and the `sashimono-firewall` service re-applies them for all instances at system startup (and whenever `nftables.service` is restarted or reloaded). Nothing is written to `/etc/nftables.conf`.

### Host security hardening & image-tag settings

- **Host hardening (`host-hardening.sh`)** — Applies AppArmor confinement for `evernode_api` (`sashimono-evernode-api`) and SSH/console logins (`sashimono-ssh-guard` on `sshd` and `/bin/login`), locks `kernel.yama.ptrace_scope=3`, restricts API file permissions, and integrates with RSA-PSS signed Integrity Checks and optional Confidential Compute (AMD SEV-SNP / Intel TDX) attestation. See [`docs/host-hardening.md`](docs/host-hardening.md).
- **Image-tag settings (`--switch--value`)** — Full syntax reference for per-instance port mapping, domains/SSL, Swarm security levels (`--seclevel--`), secrets (`--sec--`), access/extension delegation (`--access--`, `--extend--`), and reserved environment variables. See [`docs/image-tag-settings.md`](docs/image-tag-settings.md).

## Build Sashimono Agent

1. Run `git submodule update --init --recursive` to clone the bootstrap contract for first time.
1. Run `cmake .` (You only have to do this once)
1. Run `make` (Sashimono agent binary 'sagent' and dependencies will be placed in build directory)

## Build Sashimono installer

Run `make installer` ('installer.tar.gz' will be placed in build directory)

## Run Sashimono

1. `./build/sagent new <data_dir> <ip> <init_peer_port> <init_user_port> <docker_registry_port(optional[0])> <instant_count> <cpu_us> <ram_kbytes> <swap_kbytes> <disk_kbytes>` (This will create the Sashimono config in build directory. You only have to do this once)
   1. Example: `sudo ./build/sagent new ./build 127.0.0.1 22861 26201 36525 39064 0 3 900000 1048576 3145728 5242880`
1. `sudo ./build/sagent run`

## Sashimono Client

- Replace the sashimono-client.key file created inside dataDir in the first run by the key file found on this [link](https://geveoau.sharepoint.com/:u:/g/EX5U8SxYyM5Anyq2rAcMXtkBEOO_XWT7hCo30SGIsDAyLg?e=LycwQx). This is because we have hardcoded the pubkey in message board. This will generate the same pubkey we have hardcoded.
- A sample **bundle.zip** bundle can be found [here](https://geveoau.sharepoint.com/:u:/g/EdurCbuttzdCnuQCyIb0SKEBWq4j9LKdgAIjJvt3zwueew?e=lPYfMG).

## XRPL message board

1. Node app which is listening to the host xrpl account.
1. `cd mb-xrpl && npm install` (You only have to do this once)
1. `node app.js new [address] [secretPath] [governorAddress] [domain or ip] [leaseAmount] [rippledServer] [ipv6Subnet] [ipv6Interface] [network]` will create new config files called `mb-xrpl.cfg` and `secret.cfg`
1. `node app.js betagen [governerAddress] [domain or ip] [leaseAmount]` will generate beta host account and populate the configs.
1. `node app.js register [countryCode] [cpuMicroSec] [ramKb] [swapKb] [diskKb] [totalInstanceCount] [cpuModel] [cpuCount] [cpuSpeed] [emailAddress] [description(optional)]` will register the host on Evernode.
1. `node app.js deregister` will deregister the host from Evernode.
1. `node app.js upgrade` will upgrade message board data.
1. `node app.js` will start the message board with ixrpl account data.
1. Optional environment `MB_DEV=1` for dev mode, if not given it'll be prod mode.
1. Optional environment `MB_FILE_LOG=1` will keep logging in a log file inside log directory (used for debugging).
1. Optional environment `MB_DATA_DIR=. node app.js` will read the config files(both 'mb-xrpl.cfg' and 'secret.cfg') from same level of hierarchy.
1. This will listen to redeems on the configured host xrpl account.
1. If sashimono agent and sashi CLI is up, this will issue instance management commands to the CLI.
1. Responses data will be encrypted with redeem transaction account's pubkey and sent back to it as a transaction.

## Code structure

Code is divided into subsystems via namespaces.

**comm::** Handles socket related functionality.

**conf::** Handles configuration. Loads and holds the central configuration object. Used by most of the subsystems.

**crypto::** Handles cryptographic activities. Wraps libsodium and offers convenience functions.

**hp::** Contains hotpocket instance management related helper functions.

**hpfs::** Contains hpfs instance management related helper functions.

**msg::** Extract message data from received raw messages.

**salog::** Handles logging. Creates and prints the logs according to the configured log section in the json config.

**sqlite::** Contains sqlite database management related helper functions.

**util::** Contains shared data structures/helper functions used by multiple subsystems.
