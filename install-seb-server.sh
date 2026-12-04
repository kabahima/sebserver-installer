#!/usr/bin/env bash
# SEB Server 3.0 installer for Ubuntu Server 22.04/24.04 (x86_64), bundled_ssl setup.
# Usage: sudo bash install-seb-server.sh seb.example.ac.ug admin@example.ac.ug
# Before running: DNS A record -> this server's public IP, and ports 80/443 reachable.
set -euo pipefail

DOMAIN="${1:-}"
EMAIL="${2:-}"
BASE=/opt/sebserver
REPO="$BASE/seb-server-setup"
DIR="$REPO/docker/prod/bundled_ssl"

die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
trap 'echo "ERROR: install failed on line $LINENO. Fix the issue and re-run this script (it is safe to re-run)." >&2' ERR

[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -n $DOMAIN && -n $EMAIL ]] || die "usage: sudo bash $0 <domain> <email>"
[[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "invalid domain (no https:// or slashes)"
[[ $EMAIL =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] || die "invalid email"

step "Checking system compatibility"
# OS: Ubuntu 20.04+
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || echo "WARNING: this script is tested on Ubuntu; you are running ${PRETTY_NAME:-unknown}. Continuing anyway." >&2
  ver=${VERSION_ID%%.*}
  (( ${ver:-0} >= 20 )) || die "Ubuntu 20.04 or newer required (found $VERSION_ID)"
else
  die "/etc/os-release not found; not a modern Linux system"
fi
[[ $(uname -m) == x86_64 ]] || die "use an x86_64 system, not Arm (SEB Server images are amd64)"

# CPU: 2+ cores (4 recommended)
cores=$(nproc 2>/dev/null || echo 1)
(( cores >= 2 )) || die "SEB Server needs at least 2 CPU cores (found $cores)"
echo "CPU cores: $cores"

# RAM: 4 GB minimum (Docker + MariaDB + webservice + GUI)
kb_total=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
mb_total=$(( kb_total / 1024 ))
(( mb_total >= 3500 )) || die "SEB Server needs at least 4 GB RAM (found ${mb_total} MB). Upgrade the machine first."
echo "RAM: ${mb_total} MB"

# Disk: 20 GB free in the target filesystem
free_gb=$(df -BG --output=avail /opt 2>/dev/null | tail -n1 | tr -dc '0-9')
[[ -n $free_gb ]] || free_gb=$(df -BG --output=avail / | tail -n1 | tr -dc '0-9')
(( ${free_gb:-0} >= 20 )) || die "only ${free_gb:-0} GB free on /opt; at least 20 GB needed"
echo "Disk free: ${free_gb} GB"

# Virtualization: Docker needs a non-restricted environment
if [[ -d /proc/vz ]] && [[ ! -e /proc/user_beancounters ]]; then
  echo "WARNING: OpenVZ detected; Docker may not work here." >&2
fi

step "Installing system components"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
  ca-certificates curl gnupg git openssl jq dnsutils \
  apt-transport-https software-properties-common

# Docker Engine from Docker's official apt repository (supports Ubuntu 20.04-24.04)
if ! command -v docker >/dev/null; then
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$UBUNTU_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker
# docker compose plugin present? (compose v2 is required by this script)
docker compose version >/dev/null 2>&1 || die "docker compose v2 not available; install docker-compose-plugin"

step "Verifying DNS for $DOMAIN"
command -v dig >/dev/null || { apt-get update >/dev/null; apt-get install -y -qq dnsutils >/dev/null; }
# Follow the whole CNAME chain so Cloudflare/Route53 aliases work too.
ip=$(dig +short "$DOMAIN" A | tail -n 1)
[[ -n $ip ]] || die "no A record found for $DOMAIN; point it at this server's public IP first"
# Detect this server's public IP: local interface first, else the network's view.
local_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)
[[ $ip == "$local_ip" ]] || local_ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com) || local_ip=""
if [[ -n $local_ip && $ip != "$local_ip" ]]; then
  die "$DOMAIN resolves to $ip but this server appears to be $local_ip. Fix the A record before continuing."
fi

step "Checking firewall"
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp && ufw allow 443/tcp
  echo "ufw: ports 80 and 443 allowed."
else
  echo "ufw is not active. If ports 80/443 are blocked elsewhere (cloud security group, router), open them now."
fi

step "Installing certbot"
apt-get install -y certbot python3-certbot-nginx 2>/dev/null || apt-get install -y certbot

step "Downloading setup files"
mkdir -p "$BASE"
[[ -d $REPO ]] || git clone -b v3.0-latest https://github.com/SafeExamBrowser/seb-server-setup.git "$REPO"
cd "$DIR"
[[ -f docker-compose.yml ]] || die "docker-compose.yml not found in $DIR; has the repo layout changed?"

step "Writing settings"
cp -a .env ".env.bak.$(date +%Y%m%d%H%M%S)"
# Randomize only when still at upstream defaults, so re-runs keep real passwords.
if grep -Eq '^(SEBSERVER_PWD|DB_SA_PWD)=(somePW)?$' .env; then
  sed -i "s/^SEBSERVER_PWD=.*/SEBSERVER_PWD=$(openssl rand -hex 24)/" .env
  sed -i "s/^DB_SA_PWD=.*/DB_SA_PWD=$(openssl rand -hex 24)/" .env
else
  echo "Existing passwords kept."
fi
# Fill in any missing keys with sane defaults (upstream may add keys over time).
# SEBSERVER_PWD / DB_SA_PWD: do NOT change after first start, they encrypt existing data.
default_envs=(
  "SEBSERVER_PWD=$(openssl rand -hex 24)"
  "DB_SA_PWD=$(openssl rand -hex 24)"
  "DB_VOLUME_NAME=seb-server-mariadb"
  "DNS_NAME=$DOMAIN"
  "SEBSERVER_VERSION=v3.0-stable"
)
for kv in "${default_envs[@]}"; do
  key=${kv%%=*}
  if grep -q "^$key=" .env; then
    if [[ $key == DNS_NAME ]]; then sed -i "s/^DNS_NAME=.*/DNS_NAME=$DOMAIN/" .env; fi
  else
    printf '%s\n' "$kv" >> .env
    echo "Added default: $kv"
  fi
done
chmod 600 .env

# Upstream publishes only 8080, but nginx serves 80/443
sed -i 's/^\( *\)- 8080:8080 *$/\1- "80:80"\n\1- "443:443"/' docker-compose.yml
grep -q '"443:443"' docker-compose.yml || die "could not set proxy ports; check docker-compose.yml"

# Replaces upstream app.conf (unclosed server block, wrong GUI host name)
{
cat <<NGINX
ssl_session_cache   shared:SSL:10m;
ssl_session_timeout 10m;

server {
    listen 80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}

server {
    listen              443 ssl http2;
    server_name         $DOMAIN;
    charset             utf-8;
    access_log          off;
    keepalive_timeout   70;
    ssl_certificate     /sebserver/config/certs/fullchain.pem;
    ssl_certificate_key /sebserver/config/certs/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
NGINX
for pair in "/ seb-guiservice:3000" "/seb-web/ seb-webservice:8080" "/sps-web/ sps-webservice:8090"; do
  read -r path upstream <<<"$pair"
  cat <<NGINX

    location $path {
        proxy_pass http://$upstream/;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Host \$server_name;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 90;
    }
NGINX
done
echo "}"
} > config/nginx/app.conf

step "Getting HTTPS certificate"
HOOK=/etc/letsencrypt/renewal-hooks/deploy/seb-server.sh
mkdir -p "$(dirname "$HOOK")"
cat > "$HOOK" <<HOOKEOF
#!/bin/sh
# Only act on renewals for this server's certificate.
case " \$RENEWED_DOMAINS " in
  *" $DOMAIN "*) ;;
  *) exit 0 ;;
esac
install -D -m 644 /etc/letsencrypt/live/$DOMAIN/fullchain.pem $DIR/config/nginx/certs/fullchain.pem
install -D -m 600 /etc/letsencrypt/live/$DOMAIN/privkey.pem $DIR/config/nginx/certs/privkey.pem
docker restart seb-server-proxy || true
HOOKEOF
chmod 755 "$HOOK"
# The pre-hook frees port 80 (the proxy owns it once running); the deploy hook
# copies the new certs and reloads the proxy, so automatic renewal just works.
certbot certonly --standalone --non-interactive --agree-tos --keep-until-expiring \
  -m "$EMAIL" -d "$DOMAIN" \
  --pre-hook "docker stop seb-server-proxy || true" \
  --post-hook "docker start seb-server-proxy || true"
"$HOOK"

step "Effective environment settings"
# Show the final values; secrets are masked.
sed -E \
  -e 's/^((SEBSERVER_PWD|DB_SA_PWD)=).*/\1********/' \
  -e 's/^((ENCRYPTION_PWD|PASSWORD|PWD|PASS)[A-Z_]*=).*/\1********/' \
  .env

step "Starting SEB Server"
docker compose config -q
docker compose pull
docker compose up -d
docker restart seb-server-proxy >/dev/null

step "Waiting for first start (up to 5 minutes)"
line=""
for _ in $(seq 60); do
  line=$(docker logs seb-webservice 2>&1 | grep 'initial admin-account' || true)
  [[ -n $line ]] && break
  sleep 5
done

docker compose ps
echo
echo "URL: https://$DOMAIN"
if [[ -n $line ]]; then
  echo "$line"
  echo "Log in and change this password now."
else
  echo "Admin password not found yet. It may still be starting; check later with:"
  echo "  sudo docker logs seb-webservice | grep 'initial admin-account'"
fi
echo
echo "Back up $DIR/.env somewhere safe, off this server (it holds the DB and admin secrets)."
