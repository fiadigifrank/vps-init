#!/usr/bin/env bash
#
# vps-init: Bootstrap a fresh Debian VPS with `deploy` and `frank` sudo users,
# SSH key-only authentication, root SSH disabled, and optional Docker setup.
#
# Usage Examples:
#   1. Interactive run (prompts for passwords, missing SSH keys, and Docker):
#      curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | sudo bash
#
#   2. Non-interactive run with env vars (prefix with a space to skip bash history):
#       DEPLOY_PASS='StrongPass1!' FRANK_PASS='StrongPass2!' INSTALL_DOCKER=yes \
#       curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | sudo -E bash
#
#   3. Pass options via bash -s --:
#      curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/main/init.sh | \
#      sudo bash -s -- --with-docker --deploy-key "ssh-ed25519 AAAA... deploy"
#
#   4. Pin to a specific commit SHA (recommended for immutable production runs):
#      curl -fsSL https://raw.githubusercontent.com/fiadigifrank/vps-init/<COMMIT_SHA>/init.sh | sudo bash

set -euo pipefail

# ------------------------------------------------------------------------------
# Configuration (Safe to commit: public keys & pinned script URL only.
# NEVER hardcode passwords or private keys in this file.)
# ------------------------------------------------------------------------------

# Paste your public keys below (e.g. "ssh-ed25519 AAAA... deploy").
# Leave empty to pass via env/flags or enter interactively during execution.
DEFAULT_DEPLOY_PUB_KEY=""
DEFAULT_FRANK_PUB_KEY=""

DOCKER_INSTALL_URL="https://raw.githubusercontent.com/fiadigifrank/aabbcc/0ccc4863e1a7079cc4c34b4eb5356fe0c0f87544/shell/install_docker.sh"
SSHD_DROPIN_FILE="/etc/ssh/sshd_config.d/00-vps-init-hardening.conf"
SSHD_MAIN_CONFIG="/etc/ssh/sshd_config"

TARGET_USERS=("deploy" "frank")

UTILITY_PACKAGES=(
  git net-tools wget curl sudo unzip lsof htop mtr vnstat duf
  nethogs iftop traceroute ncdu autojump tree btop
  netcat-openbsd apache2-utils jq
)

# Runtime state (populated from env vars / CLI args / prompts)
DEPLOY_PUB_KEY="${DEPLOY_PUB_KEY:-$DEFAULT_DEPLOY_PUB_KEY}"
FRANK_PUB_KEY="${FRANK_PUB_KEY:-$DEFAULT_FRANK_PUB_KEY}"
DEPLOY_PASS="${DEPLOY_PASS:-}"
FRANK_PASS="${FRANK_PASS:-}"
INSTALL_DOCKER="${INSTALL_DOCKER:-}"
INSTALL_TOOLS="${INSTALL_TOOLS:-yes}"
TIMEZONE="${TIMEZONE:-UTC}"
SWAP_SIZE_GB="${SWAP_SIZE_GB:-2}"

APT_UPDATED="false"
DOCKER_TMP_SCRIPT=""
SSHD_BACKUP_FILE=""
SSHD_CONFIG_MODE=""

# ------------------------------------------------------------------------------
# Logging & Cleanup Helpers
# ------------------------------------------------------------------------------

log_info() {
  printf '\033[1;34m[INFO]\033[0m %s\n' "$*"
}

log_ok() {
  printf '\033[1;32m[OK]\033[0m   %s\n' "$*"
}

log_warn() {
  printf '\033[1;33m[WARN]\033[0m %s\n' "$*"
}

log_err() {
  printf '\033[1;31m[ERR]\033[0m  %s\n' "$*" >&2
}

cleanup() {
  if [[ -n "$DOCKER_TMP_SCRIPT" && -f "$DOCKER_TMP_SCRIPT" ]]; then
    rm -f "$DOCKER_TMP_SCRIPT"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: init.sh [OPTIONS]

Options:
  --deploy-key "<pubkey>"   SSH public key for user 'deploy'
  --frank-key "<pubkey>"    SSH public key for user 'frank'
  --with-docker             Install Docker & Docker Compose without prompting
  --no-docker               Skip Docker installation without prompting
  --with-tools              Install CLI & network utility packages (default)
  --no-tools                Skip CLI & network utility packages
  --timezone "<tz>"         Set system timezone (default: UTC, or "keep")
  --swap-size <GB>          Swapfile size in GB if <=4GB RAM & no swap (default: 2, 0=skip)
  --no-swap                 Disable swapfile creation
  -h, --help                Show this help message

Environment Variables:
  DEPLOY_PASS               Password for 'deploy' (prompted via /dev/tty if unset)
  FRANK_PASS                Password for 'frank' (prompted via /dev/tty if unset)
  DEPLOY_PUB_KEY            SSH public key for 'deploy'
  FRANK_PUB_KEY             SSH public key for 'frank'
  INSTALL_DOCKER            yes|no (prompted via /dev/tty if unset)
  INSTALL_TOOLS             yes|no (default: yes)
  TIMEZONE                  Timezone name or "keep" (default: UTC)
  SWAP_SIZE_GB              Swap size in GB, 0 to disable (default: 2)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --deploy-key)
        [[ $# -ge 2 ]] || { log_err "--deploy-key requires a value"; exit 1; }
        DEPLOY_PUB_KEY="$2"
        shift 2
        ;;
      --frank-key)
        [[ $# -ge 2 ]] || { log_err "--frank-key requires a value"; exit 1; }
        FRANK_PUB_KEY="$2"
        shift 2
        ;;
      --with-docker)
        INSTALL_DOCKER="yes"
        shift
        ;;
      --no-docker)
        INSTALL_DOCKER="no"
        shift
        ;;
      --with-tools)
        INSTALL_TOOLS="yes"
        shift
        ;;
      --no-tools)
        INSTALL_TOOLS="no"
        shift
        ;;
      --timezone)
        [[ $# -ge 2 ]] || { log_err "--timezone requires a value"; exit 1; }
        TIMEZONE="$2"
        shift 2
        ;;
      --swap-size)
        [[ $# -ge 2 ]] || { log_err "--swap-size requires a value"; exit 1; }
        if [[ ! "$2" =~ ^[0-9]+$ ]]; then
          log_err "--swap-size must be a non-negative integer (GB)"
          exit 1
        fi
        SWAP_SIZE_GB="$2"
        shift 2
        ;;
      --no-swap)
        SWAP_SIZE_GB="0"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        log_err "Unknown option: $1"
        usage
        exit 1
        ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# Preflight & OS Checks
# ------------------------------------------------------------------------------

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_err "This script must be run as root (e.g. curl ... | sudo bash)."
    exit 1
  fi
}

require_tty_for_prompt() {
  local what="$1"
  if [[ ! -r /dev/tty ]]; then
    log_err "Cannot prompt for $what because /dev/tty is unavailable. Supply it via environment variables or flags."
    exit 1
  fi
}

detect_admin_group_and_ssh_service() {
  ADMIN_GROUP="sudo"
  SSH_SERVICE="ssh"

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-debian}" in
      debian|ubuntu|linuxmint|pop)
        ADMIN_GROUP="sudo"
        SSH_SERVICE="ssh"
        ;;
      rhel|centos|rocky|almalinux|ol|fedora)
        ADMIN_GROUP="wheel"
        SSH_SERVICE="sshd"
        ;;
      *)
        if getent group wheel >/dev/null 2>&1 && ! getent group sudo >/dev/null 2>&1; then
          ADMIN_GROUP="wheel"
          SSH_SERVICE="sshd"
        fi
        ;;
    esac
  fi
}

apt_update_once() {
  if [[ "$APT_UPDATED" != "true" ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED="true"
  fi
}

ensure_base_packages() {
  if ! command -v apt-get >/dev/null 2>&1; then
    return 0
  fi

  local missing=()
  command -v sudo >/dev/null 2>&1 || missing+=("sudo")
  command -v sshd >/dev/null 2>&1 || missing+=("openssh-server")
  command -v curl >/dev/null 2>&1 || missing+=("curl")

  if [[ ${#missing[@]} -gt 0 ]]; then
    log_info "Installing missing base packages: ${missing[*]}"
    apt_update_once
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
  fi
}

install_utility_packages() {
  local choice="${INSTALL_TOOLS,,}"
  case "$choice" in
    n|no|false|0)
      log_info "Skipping utility packages installation."
      return 0
      ;;
  esac

  if ! command -v apt-get >/dev/null 2>&1; then
    log_warn "apt-get not found; skipping utility packages installation."
    return 0
  fi

  log_info "Updating apt index and checking utility packages..."
  apt_update_once

  local available=()
  local unavailable=()
  local pkg
  for pkg in "${UTILITY_PACKAGES[@]}"; do
    if apt-cache show "$pkg" >/dev/null 2>&1; then
      available+=("$pkg")
    else
      unavailable+=("$pkg")
    fi
  done

  if [[ ${#unavailable[@]} -gt 0 ]]; then
    log_warn "Packages unavailable in current apt repos (skipping): ${unavailable[*]}"
  fi

  if [[ ${#available[@]} -gt 0 ]]; then
    log_info "Installing utility packages: ${available[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${available[@]}"
    log_ok "Utility packages installed."
  fi

  configure_autojump_for_users
}

configure_autojump_for_users() {
  local autojump_script="/usr/share/autojump/autojump.sh"
  if [[ ! -r "$autojump_script" ]]; then
    return 0
  fi

  local user
  for user in "${TARGET_USERS[@]}"; do
    local home_dir bashrc
    home_dir="$(user_home_dir "$user")"
    bashrc="$home_dir/.bashrc"
    touch "$bashrc"
    chown "$user:$(id -gn "$user")" "$bashrc"

    if grep -qF "$autojump_script" "$bashrc"; then
      log_info "autojump already configured in $bashrc."
    else
      cat <<'EOF' >> "$bashrc"

# Enable autojump (added by vps-init)
[ -r /usr/share/autojump/autojump.sh ] && . /usr/share/autojump/autojump.sh
EOF
      log_ok "Enabled autojump in $bashrc."
    fi
  done
}

# ------------------------------------------------------------------------------
# User & Sudo Provisioning
# ------------------------------------------------------------------------------

user_has_password() {
  local user="$1"
  local status
  status="$(passwd -S "$user" 2>/dev/null | awk '{print $2}' || true)"
  [[ "$status" == "P" ]]
}

prompt_password_for_user() {
  local user="$1"
  local existing_ok="false"
  local p1="" p2=""

  if user_has_password "$user"; then
    existing_ok="true"
  fi

  require_tty_for_prompt "password for '$user'"

  while true; do
    if [[ "$existing_ok" == "true" ]]; then
      printf "Enter sudo password for '%s' (leave blank to keep existing): " "$user" >/dev/tty
    else
      printf "Enter sudo password for '%s': " "$user" >/dev/tty
    fi
    IFS= read -rsp "" p1 </dev/tty
    printf "\n" >/dev/tty

    if [[ -z "$p1" ]]; then
      if [[ "$existing_ok" == "true" ]]; then
        log_info "Keeping existing password for '$user'."
        return 0
      fi
      log_warn "Password cannot be empty for a new user."
      continue
    fi

    printf "Confirm password for '%s': " "$user" >/dev/tty
    IFS= read -rsp "" p2 </dev/tty
    printf "\n" >/dev/tty

    if [[ "$p1" != "$p2" ]]; then
      log_warn "Passwords did not match. Please try again."
      continue
    fi

    printf '%s:%s\n' "$user" "$p1" | chpasswd
    unset p1 p2
    log_ok "Password updated for '$user'."
    return 0
  done
}

user_home_dir() {
  local user="$1"
  local home_dir
  home_dir="$(getent passwd "$user" | cut -d: -f6 || true)"
  printf '%s' "${home_dir:-/home/$user}"
}

provision_user() {
  local user="$1"
  local password="$2"

  if id -u "$user" >/dev/null 2>&1; then
    log_info "User '$user' already exists; ensuring home directory and bash shell."
    usermod -s /bin/bash "$user"
    local home_dir
    home_dir="$(user_home_dir "$user")"
    if [[ ! -d "$home_dir" ]]; then
      mkhomedir_helper "$user" 2>/dev/null || {
        mkdir -p "$home_dir"
        chown "$user:$(id -gn "$user")" "$home_dir"
      }
    fi
  else
    log_info "Creating user '$user'..."
    useradd -m -d "/home/$user" -s /bin/bash "$user"
    log_ok "Created user '$user'."
  fi

  if ! getent group "$ADMIN_GROUP" >/dev/null 2>&1; then
    groupadd "$ADMIN_GROUP"
  fi
  usermod -aG "$ADMIN_GROUP" "$user"
  log_ok "Added '$user' to '$ADMIN_GROUP' group."

  if [[ -n "$password" ]]; then
    printf '%s:%s\n' "$user" "$password" | chpasswd
    log_ok "Password set for '$user' from environment."
  else
    prompt_password_for_user "$user"
  fi
}

# ------------------------------------------------------------------------------
# SSH Authorized Keys
# ------------------------------------------------------------------------------

is_valid_ssh_pubkey() {
  local key="$1"
  [[ "$key" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]
}

resolve_ssh_pubkey() {
  local user="$1"
  local key="$2"

  # Trim leading/trailing whitespace
  key="$(printf '%s' "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

  while [[ -z "$key" ]] || ! is_valid_ssh_pubkey "$key"; do
    if [[ -n "$key" ]]; then
      log_warn "Invalid SSH public key format for '$user'."
    fi
    require_tty_for_prompt "SSH public key for '$user'"
    printf "Paste SSH public key (.pub) for '%s': " "$user" >/dev/tty
    IFS= read -r key </dev/tty
    key="$(printf '%s' "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  done

  printf '%s' "$key"
}

install_ssh_key() {
  local user="$1"
  local pubkey="$2"
  local home_dir
  home_dir="$(user_home_dir "$user")"
  local ssh_dir="$home_dir/.ssh"
  local auth_file="$ssh_dir/authorized_keys"

  mkdir -p "$ssh_dir"
  touch "$auth_file"

  if grep -qxF "$pubkey" "$auth_file"; then
    log_info "SSH public key already present for '$user'."
  else
    printf '%s\n' "$pubkey" >> "$auth_file"
    log_ok "Added SSH public key for '$user'."
  fi

  chown -R "$user:$(id -gn "$user")" "$ssh_dir"
  chmod 700 "$ssh_dir"
  chmod 600 "$auth_file"
}

verify_all_authorized_keys_nonempty() {
  local user
  for user in "${TARGET_USERS[@]}"; do
    local auth_file
    auth_file="$(user_home_dir "$user")/.ssh/authorized_keys"
    if [[ ! -s "$auth_file" ]]; then
      log_err "Safety abort: $auth_file is empty or missing. Refusing to disable root/password SSH login."
      exit 1
    fi
  done
}

# ------------------------------------------------------------------------------
# SSH Hardening
# ------------------------------------------------------------------------------

kbd_interactive_directive() {
  local sshd_ver major minor
  sshd_ver="$(sshd -V 2>&1 | sed -n 's/.*OpenSSH_\([0-9]*\.[0-9]*\).*/\1/p' | head -n1 || true)"
  major="${sshd_ver%%.*}"
  minor="${sshd_ver#*.}"

  if [[ -n "$major" && -n "$minor" ]] && (( major > 8 || (major == 8 && minor >= 7) )); then
    printf 'KbdInteractiveAuthentication no'
  else
    printf 'ChallengeResponseAuthentication no'
  fi
}

rollback_ssh_config() {
  if [[ "$SSHD_CONFIG_MODE" == "dropin" ]]; then
    rm -f "$SSHD_DROPIN_FILE"
  elif [[ "$SSHD_CONFIG_MODE" == "main" && -n "$SSHD_BACKUP_FILE" && -f "$SSHD_BACKUP_FILE" ]]; then
    cp -a "$SSHD_BACKUP_FILE" "$SSHD_MAIN_CONFIG"
  fi
}

reload_ssh_service() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$SSH_SERVICE" 2>/dev/null; then
    systemctl reload "$SSH_SERVICE"
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || systemctl restart "$SSH_SERVICE"
  else
    service "$SSH_SERVICE" reload 2>/dev/null || service ssh reload 2>/dev/null || service sshd reload
  fi
}

apply_main_ssh_config() {
  local hardening_block="$1"
  SSHD_CONFIG_MODE="main"
  SSHD_BACKUP_FILE="${SSHD_MAIN_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$SSHD_MAIN_CONFIG" "$SSHD_BACKUP_FILE"
  log_info "Backed up $SSHD_MAIN_CONFIG to $SSHD_BACKUP_FILE"

  local tmp_cfg
  tmp_cfg="$(mktemp)"
  grep -Ev '^[[:space:]]*(# Managed by vps-init|PermitRootLogin|PubkeyAuthentication|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|MaxAuthTries|LoginGraceTime|X11Forwarding|AllowUsers)[[:space:]]*' "$SSHD_MAIN_CONFIG" > "$tmp_cfg" || true
  {
    printf '%s\n\n' "$hardening_block"
    cat "$tmp_cfg"
  } > "$SSHD_MAIN_CONFIG"
  rm -f "$tmp_cfg"
  chmod 644 "$SSHD_MAIN_CONFIG"
}

verify_effective_ssh_config() {
  local effective
  effective="$(sshd -T -C user=root,host=localhost,addr=127.0.0.1)"
  grep -q '^permitrootlogin no$' <<<"$effective" &&
    grep -q '^passwordauthentication no$' <<<"$effective" &&
    grep -q '^pubkeyauthentication yes$' <<<"$effective"
}

harden_ssh() {
  local kbd_line
  kbd_line="$(kbd_interactive_directive)"

  local hardening_block
  hardening_block="$(cat <<EOF
# Managed by vps-init
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
${kbd_line}
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowUsers deploy frank
EOF
)"

  if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_MAIN_CONFIG"; then
    SSHD_CONFIG_MODE="dropin"
    mkdir -p /etc/ssh/sshd_config.d
    printf '%s\n' "$hardening_block" > "$SSHD_DROPIN_FILE"
    chmod 644 "$SSHD_DROPIN_FILE"
    log_info "Wrote SSH hardening drop-in: $SSHD_DROPIN_FILE"

    if sshd -t && ! verify_effective_ssh_config; then
      log_warn "Existing rules in $SSHD_MAIN_CONFIG shadowed drop-in; applying hardening directly to $SSHD_MAIN_CONFIG."
      rm -f "$SSHD_DROPIN_FILE"
      apply_main_ssh_config "$hardening_block"
    fi
  else
    apply_main_ssh_config "$hardening_block"
  fi

  if ! sshd -t; then
    log_err "sshd -t failed! Rolling back SSH configuration..."
    rollback_ssh_config
    exit 1
  fi

  if ! verify_effective_ssh_config; then
    log_err "Effective sshd configuration did not enforce root/password lockdown. Rolling back..."
    rollback_ssh_config
    exit 1
  fi

  reload_ssh_service
  log_ok "SSH hardened and reloaded (root disabled, key-only auth for: deploy, frank)."
}

# ------------------------------------------------------------------------------
# System Security Updates, Journald, Time/NTP, Swap & Sysctl
# ------------------------------------------------------------------------------

configure_unattended_upgrades() {
  if ! command -v apt-get >/dev/null 2>&1; then
    return 0
  fi

  log_info "Configuring unattended-upgrades for automatic security patches..."
  apt_update_once
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades

  cat <<'EOF' > /etc/apt/apt.conf.d/20auto-upgrades
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  chmod 644 /etc/apt/apt.conf.d/20auto-upgrades

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
  fi
  log_ok "Automatic security updates enabled."
}

configure_journald() {
  if [[ ! -d /etc/systemd ]]; then
    return 0
  fi

  mkdir -p /etc/systemd/journald.conf.d
  cat <<'EOF' > /etc/systemd/journald.conf.d/00-vps-init.conf
[Journal]
SystemMaxUse=200M
MaxRetentionSec=1month
EOF
  chmod 644 /etc/systemd/journald.conf.d/00-vps-init.conf

  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-journald 2>/dev/null; then
    systemctl restart systemd-journald || true
  fi
  log_ok "Configured journald log cap (200M, 1 month retention)."
}

configure_time_and_ntp() {
  if ! command -v timedatectl >/dev/null 2>&1; then
    return 0
  fi

  if [[ -n "$TIMEZONE" && "${TIMEZONE,,}" != "keep" ]]; then
    if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
      timedatectl set-timezone "$TIMEZONE" 2>/dev/null || true
      log_ok "Timezone set to '$TIMEZONE'."
    else
      log_warn "Timezone '$TIMEZONE' not found in /usr/share/zoneinfo; keeping current timezone."
    fi
  fi

  if command -v apt-get >/dev/null 2>&1; then
    if ! systemctl list-unit-files systemd-timesyncd.service >/dev/null 2>&1 &&
       ! systemctl list-unit-files chrony.service >/dev/null 2>&1; then
      apt_update_once
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd-timesyncd || true
    fi
  fi

  timedatectl set-ntp true >/dev/null 2>&1 || true
  log_ok "NTP time synchronization enabled."
}

ensure_swap() {
  if [[ "${SWAP_SIZE_GB:-0}" -le 0 ]]; then
    log_info "Swap creation disabled."
    return 0
  fi

  if swapon --show --noheadings 2>/dev/null | grep -q .; then
    log_info "Swap is already active; skipping swapfile creation."
    return 0
  fi

  if [[ -e /swapfile ]]; then
    log_info "/swapfile already exists; skipping swapfile creation."
    return 0
  fi

  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
    log_info "Container environment detected; skipping swapfile creation."
    return 0
  fi

  local mem_mb free_gb
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$mem_mb" -gt 4096 ]]; then
    log_info "System has ${mem_mb}MB RAM (>4GB); skipping swapfile creation."
    return 0
  fi

  free_gb="$(df -BG --output=avail / 2>/dev/null | tail -n1 | tr -dc '0-9' || echo 0)"
  if [[ "$free_gb" -lt $((SWAP_SIZE_GB + 4)) ]]; then
    log_warn "Only ${free_gb}GB free on /; skipping ${SWAP_SIZE_GB}G swapfile to preserve disk space."
    return 0
  fi

  log_info "Creating ${SWAP_SIZE_GB}G swapfile..."
  if ! fallocate -l "${SWAP_SIZE_GB}G" /swapfile 2>/dev/null; then
    dd if=/dev/zero of=/swapfile bs=1M count="$((SWAP_SIZE_GB * 1024))" status=none
  fi
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null

  if ! swapon /swapfile 2>/dev/null; then
    # Fallback to zero-filled allocation for filesystems where fallocate swap fails
    rm -f /swapfile
    dd if=/dev/zero of=/swapfile bs=1M count="$((SWAP_SIZE_GB * 1024))" status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    if ! swapon /swapfile 2>/dev/null; then
      rm -f /swapfile
      log_warn "Unable to activate swapfile on this host; continuing without swap."
      return 0
    fi
  fi

  if ! grep -qE '^[[:space:]]*/swapfile[[:space:]]+' /etc/fstab; then
    printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
  fi
  log_ok "Created and activated ${SWAP_SIZE_GB}G swapfile."
}

configure_sysctl() {
  if [[ ! -d /etc/sysctl.d ]]; then
    return 0
  fi

  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
    log_info "Container environment detected; skipping kernel sysctl tuning."
    return 0
  fi

  modprobe tcp_bbr 2>/dev/null || true

  local sysctl_file="/etc/sysctl.d/99-vps-init.conf"
  {
    printf '# Managed by vps-init\n'
    printf 'vm.swappiness = 10\n'
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      printf 'net.core.default_qdisc = fq\n'
      printf 'net.ipv4.tcp_congestion_control = bbr\n'
    fi
  } > "$sysctl_file"
  chmod 644 "$sysctl_file"

  sysctl -p "$sysctl_file" >/dev/null 2>&1 || true
  log_ok "Applied sysctl tuning ($sysctl_file)."
}

# ------------------------------------------------------------------------------
# Optional Docker & Docker Compose Setup
# ------------------------------------------------------------------------------

download_file() {
  local url="$1"
  local dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$url"
  else
    log_err "Neither curl nor wget is installed."
    return 1
  fi
}

maybe_install_docker() {
  local answer="${INSTALL_DOCKER,,}"

  if [[ -z "$answer" ]]; then
    require_tty_for_prompt "Docker installation choice"
    printf "Do you also want to install Docker and Docker Compose and grant access to deploy and frank? [y/N]: " >/dev/tty
    IFS= read -r answer </dev/tty
    answer="${answer,,}"
  fi

  case "$answer" in
    y|yes|true|1)
      log_info "Downloading Docker installer from pinned commit..."
      DOCKER_TMP_SCRIPT="$(mktemp /tmp/install_docker.XXXXXX.sh)"
      download_file "$DOCKER_INSTALL_URL" "$DOCKER_TMP_SCRIPT"
      chmod 700 "$DOCKER_TMP_SCRIPT"

      log_info "Running install_docker.sh..."
      if [[ -r /dev/tty ]]; then
        bash "$DOCKER_TMP_SCRIPT" </dev/tty
      else
        bash "$DOCKER_TMP_SCRIPT"
      fi

      if ! getent group docker >/dev/null 2>&1; then
        groupadd docker
      fi

      local user
      for user in "${TARGET_USERS[@]}"; do
        usermod -aG docker "$user"
        log_ok "Granted 'docker' group access to '$user'."
      done

      if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now docker >/dev/null 2>&1 || true
      fi

      configure_docker_logging
      log_ok "Docker & Docker Compose setup complete."
      ;;
    ""|n|no|false|0)
      log_info "Skipping Docker installation."
      ;;
    *)
      log_warn "Unrecognized answer '$answer'; skipping Docker installation."
      ;;
  esac
}

configure_docker_logging() {
  local daemon_json="/etc/docker/daemon.json"
  mkdir -p /etc/docker

  if [[ -f "$daemon_json" ]]; then
    if ! command -v jq >/dev/null 2>&1; then
      log_warn "$daemon_json already exists and jq is unavailable; skipping Docker log rotation update."
      return 0
    fi

    if ! jq empty "$daemon_json" >/dev/null 2>&1; then
      log_warn "$daemon_json is not valid JSON; leaving existing file untouched."
      return 0
    fi

    if jq -e 'has("log-driver") or has("log-opts")' "$daemon_json" >/dev/null 2>&1; then
      log_info "Docker logging already configured in $daemon_json; keeping existing settings."
      return 0
    fi

    local tmp_json
    tmp_json="$(mktemp)"
    jq '. + {"log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "3"}}' "$daemon_json" > "$tmp_json"
    mv "$tmp_json" "$daemon_json"
    chmod 644 "$daemon_json"
  else
    cat <<'EOF' > "$daemon_json"
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
EOF
    chmod 644 "$daemon_json"
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
    systemctl restart docker || true
  fi
  log_ok "Configured Docker log rotation (json-file, 50m x 3) in $daemon_json."
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------

main() {
  parse_args "$@"
  require_root
  detect_admin_group_and_ssh_service
  ensure_base_packages

  # Resolve and validate both SSH public keys before modifying system state
  DEPLOY_PUB_KEY="$(resolve_ssh_pubkey "deploy" "$DEPLOY_PUB_KEY")"
  FRANK_PUB_KEY="$(resolve_ssh_pubkey "frank" "$FRANK_PUB_KEY")"

  provision_user "deploy" "$DEPLOY_PASS"
  unset DEPLOY_PASS
  provision_user "frank" "$FRANK_PASS"
  unset FRANK_PASS

  install_ssh_key "deploy" "$DEPLOY_PUB_KEY"
  install_ssh_key "frank" "$FRANK_PUB_KEY"
  verify_all_authorized_keys_nonempty

  harden_ssh
  install_utility_packages
  configure_unattended_upgrades
  configure_journald
  configure_time_and_ntp
  ensure_swap
  configure_sysctl
  maybe_install_docker

  printf '\n'
  log_ok "Bootstrap complete!"
  cat <<'EOF'
Next steps (IMPORTANT):
  1. Keep THIS root session open until you verify login in a new terminal.
  2. Test SSH key login:
       ssh deploy@<YOUR_SERVER_IP>
       ssh frank@<YOUR_SERVER_IP>
  3. Verify sudo (and docker if installed):
       sudo -v
       docker compose version
EOF
}

main "$@"
