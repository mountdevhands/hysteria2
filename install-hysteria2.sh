#!/usr/bin/env bash
set -euo pipefail

# ==============================================================
# Hysteria2 installer for Ubuntu 22.04 / 24.04
# Author: mountdevhands
# GitHub: https://github.com/mountdevhands
# ==============================================================


# Features:
# - Prompts for domain/port/password
# - Validates domain format (must be FQDN with at least one dot)
# - Detects server public IPv4 (multi-endpoint fallback)
# - Resolves domain A records and requires they include server public IPv4 (default: stop on mismatch)
# - Obtains Let's Encrypt cert via certbot --standalone
# - Writes /etc/hysteria/config.yaml
# - Creates systemd service and starts it
# - Saves connection URI + Clash Verge YAML to /root
# - QR code output in console for URI
#
# Usage:
#   sudo bash install-hysteria2.sh

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo bash $0"
  exit 1
fi

need_cmd() { command -v "$1" >/dev/null 2>&1; }

fail() { echo "❌ $*" >&2; exit 1; }
info() { echo "ℹ️  $*"; }
ok() { echo "✅ $*"; }
warn() { echo "⚠️  $*"; }

# Strict-ish FQDN validation:
# - must contain at least one dot
# - labels: letters/digits/hyphen, not starting/ending with hyphen
# - TLD length >= 2
is_valid_fqdn() {
  local d="$1"
  [[ "$d" == *.* ]] || return 1
  [[ "${#d}" -le 253 ]] || return 1
  [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

is_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o1 o2 o3 o4
  IFS='.' read -r o1 o2 o3 o4 <<<"$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    ((o >= 0 && o <= 255)) || return 1
  done
  return 0
}

get_public_ipv4() {
  local ip=""
  for url in \
    "https://api.ipify.org" \
    "https://ifconfig.me/ip" \
    "https://icanhazip.com" \
    "https://checkip.amazonaws.com"
  do
    ip="$(curl -4fsS --max-time 6 "$url" 2>/dev/null | tr -d ' \r\n' || true)"
    if is_ipv4 "$ip"; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

resolve_a_records() {
  local domain="$1"
  local ips=""

  if need_cmd dig; then
    ips="$(dig +short A "$domain" 2>/dev/null | tr -d '\r' | awk 'NF' || true)"
  else
    ips="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | awk 'NF' || true)"
  fi

  echo "$ips" | while read -r ip; do
    if is_ipv4 "$ip"; then echo "$ip"; fi
  done | sort -u
}

echo "=== Hysteria2 installer (Ubuntu 22.04/24.04) ==="
echo

read -rp "Domain (FQDN, e.g. sub.example.com): " DOMAIN
DOMAIN="${DOMAIN// /}"
[[ -n "$DOMAIN" ]] || fail "Domain is empty."

case "${DOMAIN,,}" in
  localhost|localhost.*) fail "Domain cannot be localhost." ;;
esac

if ! is_valid_fqdn "$DOMAIN"; then
  fail "Invalid domain format: '$DOMAIN'
You must enter a fully qualified domain name with at least one dot, e.g.:
  example.com
  sub.example.com"
fi

read -rp "Email for Let's Encrypt (recommended, can be empty): " EMAIL
EMAIL="${EMAIL// /}"

read -rp "Listen UDP port [443]: " PORT
PORT="${PORT:-443}"
[[ "$PORT" =~ ^[0-9]+$ ]] || fail "Invalid port: $PORT"
((PORT >= 1 && PORT <= 65535)) || fail "Invalid port: $PORT"

read -rp "Password (leave empty to auto-generate): " PASS
if [[ -z "${PASS}" ]]; then
  if need_cmd openssl; then
    PASS="$(openssl rand -base64 24 | tr -d '\n' | tr '+/' '-_' | tr -d '=')"
  else
    PASS="$(head -c 32 /dev/urandom | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')"
  fi
fi

read -rp "Masquerade URL [https://www.cloudflare.com]: " MASQ
MASQ="${MASQ:-https://www.cloudflare.com}"

echo
info "Installing dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl ca-certificates openssl qrencode

# For dig (nicer DNS resolution); optional
if ! need_cmd dig; then
  apt-get install -y dnsutils >/dev/null 2>&1 || true
fi

echo
info "=== Domain check (A record must point to this server) ==="

SERVER_IP="$(get_public_ipv4 || true)"
if [[ -z "$SERVER_IP" ]]; then
  fail "Could not determine server public IPv4 (curl to external IP services failed).
Fix outbound connectivity/DNS on the server and rerun."
fi
ok "Server public IPv4: $SERVER_IP"

DOMAIN_IPS="$(resolve_a_records "$DOMAIN" || true)"
if [[ -z "$DOMAIN_IPS" ]]; then
  fail "Domain '$DOMAIN' does not resolve to any IPv4 A record.
Create an A record pointing to $SERVER_IP, wait for DNS propagation, then rerun."
fi

echo "Domain A records:"
echo "$DOMAIN_IPS" | sed 's/^/  - /'

if ! echo "$DOMAIN_IPS" | grep -qx "$SERVER_IP"; then
  echo
  warn "Mismatch: '$DOMAIN' does NOT point to this server."
  warn "Expected A record to include: $SERVER_IP"
  echo
  read -rp "Force continue anyway? (NOT recommended) [y/N]: " FORCE
  FORCE="${FORCE:-N}"
  if [[ "${FORCE}" != "y" && "${FORCE}" != "Y" ]]; then
    fail "Exit. Fix DNS and rerun."
  fi
  warn "Continuing by user request..."
else
  ok "OK: domain A record matches server IP."
fi

echo
info "Installing Hysteria2..."
bash <(curl -fsSL https://get.hy2.sh/)

HYST_BIN="$(command -v hysteria || true)"
if [[ -z "${HYST_BIN}" && -x /usr/local/bin/hysteria ]]; then
  HYST_BIN="/usr/local/bin/hysteria"
fi
[[ -n "${HYST_BIN}" ]] || fail "Hysteria binary not found after install."

echo
info "Installing certbot..."
apt-get install -y certbot

echo
info "=== Let's Encrypt certificate ==="
info "Certbot will use standalone mode (HTTP-01)."
info "IMPORTANT: Port 80 must be reachable from the Internet."

systemctl stop nginx >/dev/null 2>&1 || true
systemctl stop apache2 >/dev/null 2>&1 || true
systemctl stop caddy >/dev/null 2>&1 || true

CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
CERT_FULLCHAIN="${CERT_DIR}/fullchain.pem"
CERT_PRIVKEY="${CERT_DIR}/privkey.pem"

if [[ -f "${CERT_FULLCHAIN}" && -f "${CERT_PRIVKEY}" ]]; then
  ok "Existing certificate found for ${DOMAIN}. Skipping issuance."
else
  if [[ -n "${EMAIL}" ]]; then
    certbot certonly --standalone -d "${DOMAIN}" --non-interactive --agree-tos -m "${EMAIL}"
  else
    certbot certonly --standalone -d "${DOMAIN}" --non-interactive --agree-tos --register-unsafely-without-email
  fi
fi

[[ -f "${CERT_FULLCHAIN}" && -f "${CERT_PRIVKEY}" ]] || fail "Certificate files not found after certbot. Check /var/log/letsencrypt/letsencrypt.log"

echo
info "Writing Hysteria2 config..."
install -d -m 0755 /etc/hysteria

cat >/etc/hysteria/config.yaml <<EOF
listen: :${PORT}

tls:
  cert: ${CERT_FULLCHAIN}
  key: ${CERT_PRIVKEY}

auth:
  type: password
  password: "${PASS}"

masquerade:
  type: proxy
  proxy:
    url: ${MASQ}
EOF

echo
info "Creating systemd service..."
cat >/etc/systemd/system/hysteria.service <<EOF
[Unit]
Description=Hysteria2 Server
After=network.target

[Service]
ExecStart=${HYST_BIN} server -c /etc/hysteria/config.yaml
Restart=on-failure
User=root
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now hysteria

echo
info "Opening firewall (if UFW is active)..."
if need_cmd ufw && ufw status 2>/dev/null | grep -qi "Status: active"; then
  ufw allow "${PORT}/udp" >/dev/null
  ok "UFW: allowed ${PORT}/udp"
else
  info "UFW inactive (or not installed). Skipping."
fi

echo
info "Setting up cert auto-renew reload hook..."
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat >/etc/letsencrypt/renewal-hooks/deploy/reload-hysteria.sh <<'EOF'
#!/usr/bin/env bash
set -e
systemctl reload hysteria 2>/dev/null || systemctl restart hysteria
EOF
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-hysteria.sh

echo
info "Generating connection files in /root ..."

URI="hysteria2://${PASS}@${DOMAIN}:${PORT}?sni=${DOMAIN}#Hysteria2"
TXT_FILE="/root/hysteria-${DOMAIN}.txt"
CLASH_FILE="/root/hysteria-${DOMAIN}.yaml"
QR_FILE="/root/hysteria-${DOMAIN}.png"

echo "${URI}" > "${TXT_FILE}"

cat > "${CLASH_FILE}" <<EOF
proxies:
  - name: Hysteria2-${DOMAIN}
    type: hysteria2
    server: ${DOMAIN}
    port: ${PORT}
    password: ${PASS}
    sni: ${DOMAIN}
    skip-cert-verify: false

proxy-groups:
  - name: Proxy
    type: select
    proxies:
      - Hysteria2-${DOMAIN}

rules:
  - MATCH,Proxy
EOF

# QR code PNG
qrencode -o "${QR_FILE}" -s 8 "${URI}"

echo
info "Generating connection files in /root ..."

URI="hysteria2://${PASS}@${DOMAIN}:${PORT}?sni=${DOMAIN}#Hysteria2"
TXT_FILE="/root/hysteria-${DOMAIN}.txt"
CLASH_FILE="/root/hysteria-${DOMAIN}.yaml"

echo "${URI}" > "${TXT_FILE}"

cat > "${CLASH_FILE}" <<EOF
proxies:
  - name: Hysteria2-${DOMAIN}
    type: hysteria2
    server: ${DOMAIN}
    port: ${PORT}
    password: ${PASS}
    sni: ${DOMAIN}
    skip-cert-verify: false

proxy-groups:
  - name: Proxy
    type: select
    proxies:
      - Hysteria2-${DOMAIN}

rules:
  - MATCH,Proxy
EOF

echo
echo "========================================="
echo "✅ Hysteria2 installed successfully"
echo "========================================="
echo
echo "Server (UDP): ${DOMAIN}:${PORT}"
echo "Password: ${PASS}"
echo
echo "Connection URI:"
echo "${URI}"
echo
echo "Saved files:"
echo "  URI:   ${TXT_FILE}"
echo "  Clash: ${CLASH_FILE}"
echo
echo "Scan this QR code:"
echo

qrencode -t ANSIUTF8 "${URI}"

echo
echo
echo "Clash Verge: Profiles -> New -> Local -> Choose file -> select ${CLASH_FILE}"
echo "Then enable: System Proxy + TUN mode and set Global for testing."
echo
echo "Service status (first lines):"
systemctl --no-pager --full status hysteria | sed -n '1,12p'
