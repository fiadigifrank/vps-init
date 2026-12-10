# vps-init

Bootstrap script for fresh **Debian** servers (`curl | sudo bash` ready).

## What It Does

1. **Preflight:** Verifies root privileges and installs `sudo`, `openssh-server`, and `curl` if missing.
2. **Users & Sudo:** Creates `deploy` and `frank` (idempotent) with `/bin/bash`, `/home/<user>`, and membership in the `sudo` group. Passwords are read from environment variables or prompted securely via `/dev/tty`.
3. **SSH Keys:** Installs `.pub` keys for both `deploy` and `frank` into `~/.ssh/authorized_keys` (without duplicates) and enforces `700` / `600` permissions.
4. **SSH Hardening (with Anti-Lockout Checks):**
   - Refuses to harden SSH if either user's `authorized_keys` is empty.
   - Disables root login (`PermitRootLogin no`) and password authentication (`PasswordAuthentication no`).
   - Sets `MaxAuthTries 3`, `LoginGraceTime 30`, `X11Forwarding no`, and `AllowUsers deploy frank`.
   - Validates syntax (`sshd -t`) and effective configuration (`sshd -T`) before reloading `ssh`.
5. **CLI & Network Tools:** Installs standard ops utilities (`git`, `net-tools`, `wget`, `curl`, `sudo`, `unzip`, `lsof`, `htop`, `mtr`, `vnstat`, `duf`, `nethogs`, `iftop`, `traceroute`, `ncdu`, `autojump`, `tree`, `btop`, `netcat-openbsd`, `apache2-utils`, `jq`), enables `autojump` in both users' `.bashrc`, and safely skips any package unavailable on older Debian releases.
6. **System Hardening & Reliability:**
   - Enables automatic security updates via `unattended-upgrades`.
   - Caps `systemd-journald` disk usage (`200M`, `1month` retention).
   - Sets timezone (default `UTC`, configurable) and enables NTP synchronization.
   - Creates a `2G` `/swapfile` if no swap exists, RAM is `<= 4GB`, and disk space allows (skips in containers).
   - Applies `vm.swappiness=10` and `fq` + `tcp_bbr` congestion control (when kernel supports BBR).
7. **Optional Docker Setup:** Prompts whether to install Docker & Docker Compose (via pinned `install_docker.sh`), adds both `deploy` and `frank` to the `docker` group, and configures log rotation (`50m` x `3`) in `/etc/docker/daemon.json` without overwriting existing logging settings.

---

## Setup Before Pushing (Optional)

You can embed your **public** SSH keys (`.pub`) in [`init.sh`](./init.sh) so you aren't prompted for them on every server:

```bash
DEFAULT_DEPLOY_PUB_KEY="ssh-ed25519 AAAA... deploy"
DEFAULT_FRANK_PUB_KEY="ssh-ed25519 AAAA... frank"
```

> **Security note:** SSH `.pub` keys are safe in a public repo. **Never** commit passwords or private keys (`id_ed25519`, `id_rsa`) to this repository.

---

## Usage

### Interactive (Recommended for Manual Setup)

Prompts for `sudo` passwords (hidden input), any missing `.pub` keys, and whether to install Docker:

```bash
curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | sudo bash
```

For immutable production runs, pin a commit SHA instead of `main`:

```bash
curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/<COMMIT_SHA>/init.sh | sudo bash
```

### Non-Interactive (Environment Variables & Flags)

Note the `-E` on `sudo -E` so environment variables are preserved, and prefix the command with a leading space so bash does not record passwords in `~/.bash_history`:

```bash
 DEPLOY_PASS='StrongPass1!' FRANK_PASS='StrongPass2!' INSTALL_DOCKER=yes \
 curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | sudo -E bash
```

Or pass flags via `bash -s --`:

```bash
curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | \
  sudo bash -s -- --with-docker --deploy-key "ssh-ed25519 AAAA... deploy" --frank-key "ssh-ed25519 AAAA... frank"
```

### Options & Environment Variables

| Option / Env Var | Description |
| :--- | :--- |
| `--deploy-key "<pubkey>"` / `DEPLOY_PUB_KEY` | SSH public key for `deploy` |
| `--frank-key "<pubkey>"` / `FRANK_PUB_KEY` | SSH public key for `frank` |
| `--with-docker` / `--no-docker` / `INSTALL_DOCKER=yes\|no` | Control Docker + Docker Compose install without prompting |
| `--with-tools` / `--no-tools` / `INSTALL_TOOLS=yes\|no` | Control CLI & network utility packages install (default: `yes`) |
| `--timezone "<tz>"` / `TIMEZONE` | Set system timezone, or `"keep"` to leave unchanged (default: `UTC`) |
| `--swap-size <GB>` / `--no-swap` / `SWAP_SIZE_GB` | Swapfile size in GB when RAM `<= 4GB` and no swap exists (default: `2`, `0` to skip) |
| `DEPLOY_PASS` / `FRANK_PASS` | Sudo password for each user (prompted via `/dev/tty` if unset) |
| `-h`, `--help` | Show usage help |

---

## Post-Run Verification

1. **Keep your current `root` SSH session open** until verification passes.
2. Open a new terminal and verify SSH key login for both users:
   ```bash
   ssh deploy@<SERVER_IP>
   ssh frank@<SERVER_IP>
   ```
3. Verify `sudo` and Docker (if installed):
   ```bash
   sudo -v
   docker compose version
   ```
4. Confirm `root` SSH login is rejected:
   ```bash
   ssh root@<SERVER_IP>
   ```
