#!/usr/bin/env bash
#
# sebctl - SEB Server installer and management CLI
# Supported target: Ubuntu Server 22.04 / 24.04, x86_64
# Uses the official SafeExamBrowser seb-server-setup repository.
#
# IMPORTANT:
# - Review the official SEB Server documentation and release notes before production use.
# - This script deliberately does not guess or overwrite unknown .env variables.
# - HTTPS must be configured using the official SSL bundle or a separately managed
#   reverse proxy with valid certificates.
#
set -Eeuo pipefail
umask 077

APP="sebctl"
INSTALL_ROOT="/opt/sebserver"
REPO_DIR="${INSTALL_ROOT}/seb-server-setup"
REPO_URL="https://github.com/SafeExamBrowser/seb-server-setup.git"
REPO_BRANCH="v3.0-latest"

# Official production bundled Docker Hub deployment directory
DEPLOY_DIR="${REPO_DIR}/docker/prod/bundled/dockerhub"
ENV_FILE="${DEPLOY_DIR}/.env"
SECRETS_DIR="${INSTALL_ROOT}/secrets"
CREDENTIALS_FILE="${SECRETS_DIR}/credentials.txt"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

info(){ echo -e "${BLUE}[INFO]${NC} $*"; }
ok(){ echo -e "${GREEN}[OK]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARNING]${NC} $*"; }
err(){ echo -e "${RED}[ERROR]${NC} $*" >&2; }
die(){ err "$*"; exit 1; }

usage(){
cat <<'EOF'
sebctl - SEB Server installer and management CLI

Usage:
  sudo ./sebctl.sh install [--domain seb.example.com]
  sudo ./sebctl.sh configure [--domain seb.example.com]
  sudo ./sebctl.sh start
  sudo ./sebctl.sh stop
  sudo ./sebctl.sh restart
  sudo ./sebctl.sh status
  sudo ./sebctl.sh logs [service]
  sudo ./sebctl.sh update
  sudo ./sebctl.sh backup [destination]
  sudo ./sebctl.sh doctor
  sudo ./sebctl.sh help

Examples:
  sudo ./sebctl.sh install --domain seb.example.com
  sudo ./sebctl.sh status
  sudo ./sebctl.sh logs
  sudo ./sebctl.sh backup /var/backups/sebserver

The installer does not automatically enable UFW, to avoid locking out SSH.
Open the required ports in your cloud firewall/security group as well.
EOF
}

require_root(){
  [[ "${EUID}" -eq 0 ]] || die "Run as root, for example: sudo $0 install"
}

check_os(){
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release."
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu 22.04/24.04 is required."
  case "${VERSION_ID:-}" in
    22.04|24.04) ok "Detected Ubuntu ${VERSION_ID}." ;;
    *) die "Unsupported Ubuntu version: ${VERSION_ID:-unknown}. Use 22.04 or 24.04." ;;
  esac
  [[ "$(uname -m)" == "x86_64" ]] || warn "Architecture is $(uname -m); confirm official SEB image support."
}

install_base_packages(){
  info "Installing required host packages..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl git gnupg openssl python3 ufw jq
}

install_docker(){
  if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    info "Installing Docker Engine and Docker Compose plugin..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
      -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc

    # shellcheck disable=SC1091
    source /etc/os-release
    local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
    [[ -n "$codename" ]] || die "Could not determine Ubuntu release codename."

    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
      "$(dpkg --print-architecture)" "$codename" \
      > /etc/apt/sources.list.d/docker.list

    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin
  fi

  systemctl enable --now docker
  docker --version
  docker compose version
  ok "Docker is ready."
}

check_resources(){
  info "Checking server resources..."
  printf 'CPU cores: '; nproc
  printf 'Memory: '; free -h | awk '/Mem:/ {print $2}'
  printf 'Available root disk: '; df -h / | awk 'NR==2 {print $4}'
  local ram_mb disk_available_gb
  ram_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  disk_available_gb="$(df -BG / | awk 'NR==2 {gsub(/G/,"",$4); print $4}')"
  (( ram_mb >= 30000 )) || warn "This host has less than 30 GB RAM. Check official production sizing before using it for exams."
  (( disk_available_gb >= 100 )) || warn "Less than 100 GB free disk is available. Check expected exam load and storage needs."
}

clone_or_update_repo(){
  install -d -m 0755 "$INSTALL_ROOT"

  if [[ -d "${REPO_DIR}/.git" ]]; then
    info "SEB setup repository already exists."
    git -C "$REPO_DIR" fetch --tags origin
    git -C "$REPO_DIR" checkout "$REPO_BRANCH"
    git -C "$REPO_DIR" pull --ff-only origin "$REPO_BRANCH"
  else
    info "Cloning official SEB Server setup repository..."
    git clone --depth 1 --branch "$REPO_BRANCH" "$REPO_URL" "$REPO_DIR"
  fi

  [[ -d "$DEPLOY_DIR" ]] || die "Expected official deployment directory not found: $DEPLOY_DIR. Check the selected upstream release and its directory layout."
  [[ -f "$ENV_FILE" ]] || die "Official .env file not found at $ENV_FILE. Do not create a guessed .env; inspect the release documentation."
  ok "Official production deployment files found."
}

set_env_value(){
  # Safely replace an existing KEY= line, or append it if absent.
  # Values are generated or validated to contain no newlines.
  local key="$1" value="$2" file="$3"
  local tmp
  tmp="$(mktemp)"
  KEY="$key" VALUE="$value" python3 - "$file" "$tmp" <<'PY'
import os, sys
from pathlib import Path

source = Path(sys.argv[1])
target = Path(sys.argv[2])
key = os.environ["KEY"]
value = os.environ["VALUE"]
lines = source.read_text().splitlines()
prefix = key + "="
out = []
found = False

for line in lines:
    if line.startswith(prefix):
        if not found:
            out.append(prefix + value)
            found = True
        # Drop duplicate definitions of the same key.
    else:
        out.append(line)

if not found:
    out.append(prefix + value)

target.write_text("\n".join(out) + "\n")
PY
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

configure_seb(){
  [[ -f "$ENV_FILE" ]] || die "SEB .env file not found. Run install first."
  local domain="${1:-}"
  if [[ -z "$domain" ]]; then
    read -rp "SEB Server DNS name (e.g. seb.example.com): " domain
  fi
  [[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || die "Invalid domain. Enter a DNS hostname without https:// or a path."

  local seb_password db_password
  read -rsp "SEB Server encryption password (leave blank to generate): " seb_password; echo
  [[ -n "$seb_password" ]] || seb_password="$(openssl rand -hex 32)"
  read -rsp "Database superuser password (leave blank to generate): " db_password; echo
  [[ -n "$db_password" ]] || db_password="$(openssl rand -hex 32)"

  # Preserve the upstream .env before modifying it.
  # Apply restrictive permissions first so neither the backup nor intermediate
  # updates expose secrets if the upstream file is readable by other users.
  chmod 600 "$ENV_FILE"
  cp -a "$ENV_FILE" "${ENV_FILE}.backup.$(date +%Y%m%d-%H%M%S)"

  # These are the expected variables used by this deployment configuration.
  # If the upstream release changes its variable names, inspect its .env/docs.
  set_env_value "SEBSERVER_PWD" "$seb_password" "$ENV_FILE"
  set_env_value "DB_SA_PWD" "$db_password" "$ENV_FILE"
  set_env_value "DNS_NAME" "$domain" "$ENV_FILE"
  chmod 600 "$ENV_FILE"

  install -d -m 0700 "$SECRETS_DIR"
  cat > "$CREDENTIALS_FILE" <<EOF
SEB_SERVER_DOMAIN=${domain}
SEBSERVER_PWD=${seb_password}
DB_SA_PWD=${db_password}
EOF
  chmod 600 "$CREDENTIALS_FILE"

  ok "Configuration saved."
  warn "Keep ${CREDENTIALS_FILE} in a secure, separately backed-up location."
  warn "Do not change the SEB encryption password after the server has initialized."
}

check_compose(){
  [[ -d "$DEPLOY_DIR" ]] || die "SEB Server deployment not found. Run install first."
  [[ -f "$ENV_FILE" ]] || die "SEB Server .env file is missing."
  docker compose version >/dev/null 2>&1 || die "Docker Compose plugin is not installed."
}

install_seb(){
  require_root
  check_os

  local domain=""
  while (($#)); do
    case "$1" in
      --domain)
        [[ $# -ge 2 ]] || die "--domain requires a hostname."
        domain="$2"; shift 2 ;;
      -h|--help) usage; return ;;
      *) die "Unknown install option: $1" ;;
    esac
  done

  banner
  install_base_packages
  check_resources
  install_docker
  clone_or_update_repo
  configure_seb "$domain"

  info "Validating Docker Compose configuration..."
  (cd "$DEPLOY_DIR" && docker compose config --quiet)

  info "Pulling official SEB Server images..."
  (cd "$DEPLOY_DIR" && docker compose pull)

  read -rp "Start SEB Server containers now? [y/N]: " answer
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    (cd "$DEPLOY_DIR" && docker compose up -d)
    ok "SEB Server containers have been started."
    (cd "$DEPLOY_DIR" && docker compose ps)
    warn "Inspect the official logs/documentation for the initial administrator account and change its password."
  else
    info "Images are ready. Start later with: sudo $APP start"
  fi

  cat <<EOF

Installation preparation completed.

Deployment directory: ${DEPLOY_DIR}
Credentials file:     ${CREDENTIALS_FILE}

Next:
  1. Point your DNS A/AAAA record to this server.
  2. Allow required ports in your cloud firewall/security group.
  3. Configure HTTPS using the official SSL deployment option or a properly
     configured reverse proxy.
  4. Run: sudo $APP status

EOF
}

compose(){
  require_root
  check_compose
  (cd "$DEPLOY_DIR" && docker compose "$@")
}

status_seb(){
  require_root
  check_compose
  (cd "$DEPLOY_DIR" && docker compose ps)
}

logs_seb(){
  require_root
  check_compose
  local service="${1:-}"
  if [[ -n "$service" ]]; then
    (cd "$DEPLOY_DIR" && docker compose logs -f --tail=200 "$service")
  else
    (cd "$DEPLOY_DIR" && docker compose logs -f --tail=200)
  fi
}

update_seb(){
  require_root
  check_compose
  warn "Review official release notes and take a database backup before upgrading."
  read -rp "Continue with repository/image update? [y/N]: " answer
  [[ "$answer" =~ ^[Yy]$ ]] || { info "Update cancelled."; return; }

  git -C "$REPO_DIR" fetch --tags origin
  git -C "$REPO_DIR" checkout "$REPO_BRANCH"
  git -C "$REPO_DIR" pull --ff-only origin "$REPO_BRANCH"

  (cd "$DEPLOY_DIR" && docker compose pull && docker compose up -d)
  ok "Update command completed. Check service status and logs."
}

backup_seb(){
  require_root
  check_compose

  local destination="${1:-/var/backups/sebserver}"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  install -d -m 0700 "$destination"

  # Safe baseline backup: preserve deployment configuration and secrets.
  # This is NOT a database dump.
  tar -czf "${destination}/sebserver-config-${stamp}.tar.gz" \
    -C "$INSTALL_ROOT" \
    seb-server-setup secrets

  chmod 600 "${destination}/sebserver-config-${stamp}.tar.gz"
  ok "Configuration backup created: ${destination}/sebserver-config-${stamp}.tar.gz"
  warn "This command does not back up the live database or uploaded exam data. Follow the official database and volume backup procedure."
}

doctor_seb(){
  echo "===== SEB SERVER HOST DIAGNOSTICS ====="
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    echo "OS: ${PRETTY_NAME:-unknown}"
  fi
  echo "Architecture: $(uname -m)"
  echo "CPU cores: $(nproc)"
  echo "Memory:"; free -h
  echo "Disk:"; df -h /
  echo
  docker --version 2>/dev/null || echo "Docker: missing"
  docker compose version 2>/dev/null || echo "Docker Compose: missing"
  systemctl is-active docker 2>/dev/null || true
  if [[ -d "$DEPLOY_DIR" ]]; then
    echo "SEB deployment directory: present"
    if [[ -f "$ENV_FILE" ]]; then echo "SEB .env: present"; else echo "SEB .env: missing"; fi
    if docker compose version >/dev/null 2>&1; then
      (cd "$DEPLOY_DIR" && docker compose ps) || true
    fi
  else
    echo "SEB deployment: not installed"
  fi
}

main(){
  local command="${1:-help}"
  shift || true

  case "$command" in
    install) install_seb "$@" ;;
    configure)
      require_root
      local domain=""
      while (($#)); do
        case "$1" in
          --domain) [[ $# -ge 2 ]] || die "--domain requires a hostname"; domain="$2"; shift 2 ;;
          *) die "Unknown configure option: $1" ;;
        esac
      done
      configure_seb "$domain"
      ;;
    start) compose up -d ;;
    stop) compose stop ;;
    restart) compose restart ;;
    status) status_seb ;;
    logs) logs_seb "${1:-}" ;;
    update) update_seb ;;
    backup) backup_seb "${1:-/var/backups/sebserver}" ;;
    doctor) doctor_seb ;;
    help|-h|--help) usage ;;
    *) usage; die "Unknown command: $command" ;;
  esac
}

main "$@"
