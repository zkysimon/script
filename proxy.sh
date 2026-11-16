#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_NAME="$(basename "$0")"
XRAY_INSTALL_URL="${XRAY_INSTALL_URL:-https://github.com/XTLS/Xray-install/raw/main/install-release.sh}"
CONFIG_FILE="/usr/local/etc/xray/config.json"
RESULT_FILE="/root/xray-xhttp-reality.txt"
CLIENT_FILE="/root/xray-xhttp-reality-client.json"

PORT=""
SERVER_ADDRESS=""
REALITY_TARGET="auto"
REALITY_SNI=""
XHTTP_PATH=""
UUID=""
SHORT_ID=""
SPIDER_X=""
NO_FIREWALL=0
LIST_DESTS=0
OS_PRETTY="unknown"
SERVICE_USER=""
SERVICE_GROUP=""

# Built-in REALITY targets. In auto mode the script probes these from the
# server and picks the fastest one that supports TLS 1.3 + H2 + X25519.
# Prefer large sites that are not behind Cloudflare: REALITY forwards
# unauthenticated fallback traffic to the target, so a Cloudflare-backed
# target can turn your server into a relay for Cloudflare.
REALITY_CANDIDATES=(
  "www.apple.com:443"
  "www.icloud.com:443"
  "swdist.apple.com:443"
  "www.microsoft.com:443"
  "www.amazon.com:443"
  "www.samsung.com:443"
  "www.tesla.com:443"
  "www.nvidia.com:443"
  "www.adobe.com:443"
  "www.oracle.com:443"
  "www.ibm.com:443"
  "www.lovelive-anime.jp:443"
)

usage() {
  cat <<EOF
Xray VLESS + XHTTP + REALITY one-key installer.

Supported systems:
  Debian/Ubuntu, RHEL/CentOS/Rocky/Alma/Fedora, Arch, openSUSE.
  systemd is required.

Usage:
  sudo bash ${SCRIPT_NAME} [options]

Options:
  --host <ip-or-domain>       Server address written to the VLESS link.
  --port <port>               Listen port. Default: 443 if free, else 8443,
                              else a random free high port.
  --dest <domain:port|auto>   REALITY target. Default: auto.
                              auto probes the built-in list and picks the
                              fastest reachable target. Probing is done from
                              the server; if a particular SNI is blocked for
                              your clients, choose a target manually.
  --sni <domain>              REALITY serverName. Default: domain part of
                              the chosen --dest.
  --path </path>              XHTTP path. Default: random path.
  --uuid <uuid>               VLESS UUID. Default: random UUID.
  --short-id <hex>            REALITY shortId. Default: random 16-char hex.
  --spider-x </path>          REALITY spiderX for client config/link. Default: random path.
  --no-firewall               Do not touch ufw/firewalld even if active.
  --list-dests                List built-in REALITY targets and exit.
  -h, --help                  Show this help.

Examples:
  sudo bash ${SCRIPT_NAME}
  sudo bash ${SCRIPT_NAME} --host vpn.example.com --port 443
  sudo bash ${SCRIPT_NAME} --dest www.apple.com:443 --sni www.apple.com

Note:
  Re-running regenerates UUID, REALITY keys, shortId, path and spiderX
  unless you pass them explicitly. The old server config is backed up.
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

require_value() {
  local option="$1"
  local value="${2:-}"
  if [[ -z "${value}" || "${value}" == --* ]]; then
    die "${option} requires a value."
  fi
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Please run as root: sudo bash ${SCRIPT_NAME}"
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host)
        require_value "$1" "${2:-}"
        SERVER_ADDRESS="${2:-}"
        shift 2
        ;;
      --port)
        require_value "$1" "${2:-}"
        PORT="${2:-}"
        [[ "${PORT}" == "auto" ]] && PORT=""
        shift 2
        ;;
      --dest)
        require_value "$1" "${2:-}"
        REALITY_TARGET="${2:-}"
        shift 2
        ;;
      --sni)
        require_value "$1" "${2:-}"
        REALITY_SNI="${2:-}"
        shift 2
        ;;
      --path)
        require_value "$1" "${2:-}"
        XHTTP_PATH="${2:-}"
        shift 2
        ;;
      --uuid)
        require_value "$1" "${2:-}"
        UUID="${2:-}"
        shift 2
        ;;
      --short-id)
        require_value "$1" "${2:-}"
        SHORT_ID="${2:-}"
        shift 2
        ;;
      --spider-x)
        require_value "$1" "${2:-}"
        SPIDER_X="${2:-}"
        shift 2
        ;;
      --no-firewall)
        NO_FIREWALL=1
        shift
        ;;
      --list-dests)
        LIST_DESTS=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

list_dests() {
  echo "Built-in REALITY targets:"
  printf '  %s\n' "${REALITY_CANDIDATES[@]}"
}

detect_os() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_PRETTY="${PRETTY_NAME:-${ID:-unknown}}"
  fi

  if ! command -v systemctl >/dev/null 2>&1; then
    die "systemd is required. Alpine/OpenRC and non-systemd containers are not supported."
  fi

  log "Detected system: ${OS_PRETTY}"
}

run_pkg_update_install() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ca-certificates curl openssl unzip iproute2 coreutils util-linux
    return 0
  fi

  if command -v dnf >/dev/null 2>&1; then
    dnf install -y ca-certificates curl openssl unzip iproute coreutils util-linux gawk
    return 0
  fi

  if command -v yum >/dev/null 2>&1; then
    yum install -y ca-certificates curl openssl unzip iproute coreutils util-linux gawk
    return 0
  fi

  if command -v pacman >/dev/null 2>&1; then
    pacman -Sy --needed --noconfirm ca-certificates curl openssl unzip iproute2 coreutils util-linux gawk
    return 0
  fi

  if command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive refresh
    zypper --non-interactive install ca-certificates curl openssl unzip iproute2 coreutils util-linux gawk
    return 0
  fi

  die "No supported package manager found. Supported: apt, dnf, yum, pacman, zypper."
}

install_dependencies() {
  log "Installing base dependencies"
  run_pkg_update_install
}

install_xray() {
  log "Installing or upgrading Xray-core"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  if ! curl -fsSL "${XRAY_INSTALL_URL}" -o "${tmp_dir}/install-release.sh"; then
    rm -rf "${tmp_dir}"
    die "Failed to download Xray installer."
  fi
  if ! bash "${tmp_dir}/install-release.sh" install; then
    rm -rf "${tmp_dir}"
    die "Xray installer failed."
  fi
  rm -rf "${tmp_dir}"

  if ! command -v xray >/dev/null 2>&1; then
    die "xray command was not found after installation."
  fi
}

random_hex() {
  local bytes="$1"
  openssl rand -hex "${bytes}"
}

port_listening() {
  local port="$1"
  ss -H -ltn 2>/dev/null | awk -v p="${port}" '
    $4 ~ "[:.]" p "$" { found = 1 }
    END { exit(found ? 0 : 1) }
  '
}

port_in_use() {
  local port="$1"
  local listeners
  listeners="$(ss -H -ltnp 2>/dev/null | awk -v p="${port}" '$4 ~ "[:.]" p "$" {print}')"

  # No listener at all: the port is free.
  if [[ -z "${listeners}" ]]; then
    return 1
  fi

  # A previous Xray instance on this port is fine; the script will restart it.
  if ! grep -qv '"xray"' <<<"${listeners}"; then
    return 1
  fi

  return 0
}

random_port() {
  local candidate
  for _ in $(seq 1 100); do
    candidate="$(shuf -i 20000-65000 -n 1)"
    if ! port_in_use "${candidate}"; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

select_port() {
  if ! port_in_use 443; then
    PORT=443
    return 0
  fi

  log "Port 443 is already in use; trying 8443"
  if ! port_in_use 8443; then
    PORT=8443
    return 0
  fi

  log "Port 8443 is already in use; picking a random free high port"
  PORT="$(random_port)" || die "Failed to find a free high port."
}

detect_public_address() {
  local ip=""
  local urls=(
    "https://api.ipify.org"
    "https://ifconfig.me/ip"
    "https://icanhazip.com"
  )

  for url in "${urls[@]}"; do
    ip="$(curl -fsS4 --max-time 8 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done

  for url in "${urls[@]}"; do
    ip="$(curl -fsS6 --max-time 8 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^[0-9a-fA-F:.]+$ && "${ip}" == *:* ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done

  printf '%s\n' "YOUR_SERVER_IP"
}

domain_from_target() {
  local target="$1"
  printf '%s\n' "${target%%:*}"
}

normalize_path() {
  local value="$1"
  if [[ -z "${value}" ]]; then
    die "Path cannot be empty."
  fi
  if [[ "${value}" != /* ]]; then
    value="/${value}"
  fi
  printf '%s\n' "${value}"
}

validate_inputs() {
  REALITY_TARGET="${REALITY_TARGET#http://}"
  REALITY_TARGET="${REALITY_TARGET#https://}"
  REALITY_TARGET="${REALITY_TARGET%/}"

  if [[ -n "${PORT}" ]]; then
    if [[ ! "${PORT}" =~ ^[0-9]+$ ]]; then
      die "--port must be a number."
    fi
    PORT="$((10#${PORT}))"
    if (( PORT < 1 || PORT > 65535 )); then
      die "--port must be between 1 and 65535."
    fi
    if port_in_use "${PORT}"; then
      die "Port ${PORT} is already in use."
    fi
  fi

  if [[ "${REALITY_TARGET}" != "auto" ]]; then
    if [[ "${REALITY_TARGET}" == \[* ]]; then
      die "--dest does not support IPv6 literals; use a domain:port."
    fi
    if [[ "${REALITY_TARGET}" != *:* ]]; then
      REALITY_TARGET="${REALITY_TARGET}:443"
    fi
    local target_host target_port
    target_host="$(domain_from_target "${REALITY_TARGET}")"
    target_port="${REALITY_TARGET##*:}"
    if [[ -z "${target_host}" ]]; then
      die "--dest must look like domain:port, for example www.microsoft.com:443."
    fi
    if [[ ! "${target_port}" =~ ^[0-9]+$ ]]; then
      die "--dest port must be a number."
    fi
    target_port="$((10#${target_port}))"
    if (( target_port < 1 || target_port > 65535 )); then
      die "--dest port must be between 1 and 65535."
    fi
  fi

  if [[ -n "${REALITY_SNI}" && ! "${REALITY_SNI}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    die "--sni must be a valid domain name."
  fi

  if [[ -n "${SHORT_ID}" && ! "${SHORT_ID}" =~ ^[0-9a-fA-F]{2,16}$ ]]; then
    die "--short-id must be even-length hex, 2 to 16 chars."
  fi

  if [[ -n "${SHORT_ID}" && $(( ${#SHORT_ID} % 2 )) -ne 0 ]]; then
    die "--short-id length must be even."
  fi
}

generate_values() {
  log "Generating config values"

  if [[ -z "${PORT}" ]]; then
    select_port
  fi

  if [[ -z "${SERVER_ADDRESS}" ]]; then
    SERVER_ADDRESS="$(detect_public_address)"
    if [[ "${SERVER_ADDRESS}" == "YOUR_SERVER_IP" ]]; then
      log "Warning: could not detect the public IP; pass --host <ip-or-domain>."
    fi
  fi

  if [[ -z "${XHTTP_PATH}" ]]; then
    XHTTP_PATH="/$(random_hex 8)"
  fi
  XHTTP_PATH="$(normalize_path "${XHTTP_PATH}")"

  if [[ -z "${UUID}" ]]; then
    UUID="$(xray uuid)"
  fi

  if [[ -z "${SHORT_ID}" ]]; then
    SHORT_ID="$(random_hex 8)"
  fi

  if [[ -z "${SPIDER_X}" ]]; then
    SPIDER_X="/$(random_hex 4)"
  fi
  SPIDER_X="$(normalize_path "${SPIDER_X}")"

  log "Listen port: ${PORT}"
}

openssl_supports_tls13() {
  openssl s_client -help 2>&1 | grep -E -- '-tls1_3' >/dev/null
}

probe_target() {
  local target="$1"
  local host="${target%%:*}"
  local port="${target##*:}"
  local start end elapsed out

  if openssl_supports_tls13; then
    start="$(date +%s%N)"
    if ! out="$(timeout 5 openssl s_client \
      -connect "${host}:${port}" \
      -servername "${host}" \
      -tls1_3 \
      -alpn h2 </dev/null 2>&1)"; then
      return 1
    fi
    end="$(date +%s%N)"

    grep -q 'New, TLSv1.3' <<<"${out}" || return 1
    grep -qi 'ALPN protocol:[[:space:]]*h2' <<<"${out}" || return 1
    grep -qiE 'Server Temp Key:[[:space:]]*X25519|Negotiated TLS1.3 group:[[:space:]]*X25519' <<<"${out}" || return 1
    grep -qiE 'Verification: OK|Verify return code: 0' <<<"${out}" || return 1

    elapsed=$(( (end - start) / 1000000 ))
  else
    # Older OpenSSL (e.g. CentOS 7) has no TLS 1.3 support. Fall back to
    # Xray's own TLS client so the probe still verifies TLS 1.3.
    start="$(date +%s%N)"
    if ! out="$(timeout 8 xray tls ping "${host}:${port}" 2>&1)"; then
      return 1
    fi
    end="$(date +%s%N)"

    local sni_out
    sni_out="$(sed -n '/Pinging with SNI/,$p' <<<"${out}")"
    grep -q 'TLS Version:[[:space:]]*TLS 1.3' <<<"${sni_out}" || return 1
    elapsed=$(( (end - start) / 2000000 ))
  fi

  printf '%s\n' "${elapsed}"
}

select_reality_target() {
  # --sni without --dest means "use that SNI as the target".
  if [[ -n "${REALITY_SNI}" && "${REALITY_TARGET}" == "auto" ]]; then
    REALITY_TARGET="${REALITY_SNI}:443"
  fi

  if [[ "${REALITY_TARGET}" != "auto" ]]; then
    if [[ -z "${REALITY_SNI}" ]]; then
      REALITY_SNI="$(domain_from_target "${REALITY_TARGET}")"
    fi
    log "Using REALITY target: ${REALITY_TARGET} (SNI: ${REALITY_SNI})"
    return 0
  fi

  log "Probing built-in REALITY targets (TLS 1.3 + H2 + X25519)"
  local results=()
  local target ms
  for target in "${REALITY_CANDIDATES[@]}"; do
    if ms="$(probe_target "${target}")"; then
      printf '    %-32s %s ms\n' "${target}" "${ms}"
      results+=("$(printf '%06d %s' "${ms}" "${target}")")
    else
      printf '    %-32s failed\n' "${target}"
    fi
  done

  if [[ "${#results[@]}" -eq 0 ]]; then
    die "No REALITY target passed the TLS 1.3/H2/X25519 probe. Check outbound TCP 443, the system clock/CA store, or pass --dest <domain:port>."
  fi

  local best
  best="$(printf '%s\n' "${results[@]}" | sort -n | sed -n '1p')"
  REALITY_TARGET="${best#* }"
  REALITY_SNI="$(domain_from_target "${REALITY_TARGET}")"
  log "Selected REALITY target: ${REALITY_TARGET} (SNI: ${REALITY_SNI})"
}

generate_x25519() {
  local output
  output="$(xray x25519)"
  PRIVATE_KEY="$(awk -F':[[:space:]]*' '/^(Private key|PrivateKey):/ {print $2; exit}' <<<"${output}")"
  PUBLIC_KEY="$(awk -F':[[:space:]]*' '/^(Public key|PublicKey|Password \(PublicKey\)|Password):/ {print $2; exit}' <<<"${output}")"

  if [[ -z "${PRIVATE_KEY}" || -z "${PUBLIC_KEY}" ]]; then
    echo "${output}" >&2
    die "Failed to parse xray x25519 output."
  fi
}

detect_service_identity() {
  local user="" group="" show=""

  if show="$(systemctl show -p User xray 2>/dev/null)"; then
    user="${show#User=}"
    [[ -z "${user}" ]] && user="root"
  else
    if id -u xray >/dev/null 2>&1; then
      user="xray"
    elif id -u nobody >/dev/null 2>&1; then
      user="nobody"
    else
      user="root"
    fi
  fi

  if show="$(systemctl show -p Group xray 2>/dev/null)"; then
    group="${show#Group=}"
  fi

  if [[ -z "${group}" ]]; then
    group="$(id -gn "${user}" 2>/dev/null || true)"
  fi
  if [[ -z "${group}" ]]; then
    group="${user}"
  fi

  SERVICE_USER="${user}"
  SERVICE_GROUP="${group}"
  log "Xray service runs as ${SERVICE_USER}:${SERVICE_GROUP}"
}

backup_existing_config() {
  if [[ -f "${CONFIG_FILE}" ]]; then
    local backup_file
    backup_file="${CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S).$$"
    cp -a "${CONFIG_FILE}" "${backup_file}"
    log "Existing config backed up to ${backup_file}"
  fi
}

write_server_config() {
  log "Writing server config to ${CONFIG_FILE}"
  local config_dir
  config_dir="$(dirname "${CONFIG_FILE}")"
  if [[ ! -d "${config_dir}" ]]; then
    install -d -m 750 "${config_dir}"
  fi
  # Only tighten the dedicated Xray config directory; never chmod/chown a
  # shared parent such as /etc or /tmp.
  if [[ "${config_dir}" == "/usr/local/etc/xray" ]]; then
    chmod 750 "${config_dir}"
    if ! chown "root:${SERVICE_GROUP}" "${config_dir}" 2>/dev/null; then
      log "Warning: cannot set group ${SERVICE_GROUP} on ${config_dir}; using 0755"
      chmod 755 "${config_dir}"
    fi
  fi
  backup_existing_config

  cat > "${CONFIG_FILE}" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-xhttp-reality",
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "${XHTTP_PATH}"
        },
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${REALITY_TARGET}",
          "serverNames": [
            "${REALITY_SNI}"
          ],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": [
            "${SHORT_ID}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF

  # The systemd unit runs Xray as xray:xray (or nobody:nogroup on older
  # installs). Match that user/group instead of hard-coding nogroup.
  if ! chown "root:${SERVICE_GROUP}" "${CONFIG_FILE}" 2>/dev/null; then
    log "Warning: cannot set group ${SERVICE_GROUP} on ${CONFIG_FILE}; falling back to 0644"
    chown root:root "${CONFIG_FILE}" 2>/dev/null || true
    chmod 644 "${CONFIG_FILE}"
  else
    chmod 640 "${CONFIG_FILE}"
  fi
}

verify_config_readable() {
  if [[ "${SERVICE_USER}" == "root" ]]; then
    return 0
  fi

  if command -v runuser >/dev/null 2>&1; then
    if ! runuser -u "${SERVICE_USER}" -g "${SERVICE_GROUP}" -- test -r "${CONFIG_FILE}"; then
      ls -l "${CONFIG_FILE}" >&2 || true
      namei -l "${CONFIG_FILE}" >&2 || true
      die "Config ${CONFIG_FILE} is not readable by service user ${SERVICE_USER}. Check ownership and directory permissions."
    fi
    log "Config is readable by service user ${SERVICE_USER}"
  else
    log "Warning: runuser not found; skipping service-user readability check"
  fi
}

ensure_low_port_capability() {
  if (( PORT >= 1024 )); then
    return 0
  fi

  if [[ "${SERVICE_USER}" == "root" ]]; then
    return 0
  fi

  local caps="" bounds=""
  caps="$(systemctl show -p AmbientCapabilities xray 2>/dev/null || true)"
  bounds="$(systemctl show -p CapabilityBoundingSet xray 2>/dev/null || true)"
  if [[ "${caps}" == *CAP_NET_BIND_SERVICE* ]]; then
    if [[ -z "${bounds}" || "${bounds}" == "CapabilityBoundingSet=" || "${bounds}" == *CAP_NET_BIND_SERVICE* ]]; then
      return 0
    fi
  fi

  log "Granting CAP_NET_BIND_SERVICE to xray for low port ${PORT}"
  install -d -m 755 /etc/systemd/system/xray.service.d
  cat > /etc/systemd/system/xray.service.d/20-bind-low-port.conf <<EOF
[Service]
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
EOF
  systemctl daemon-reload
}

urlencode() {
  local string="$1"
  local encoded=""
  local pos char
  for ((pos = 0; pos < ${#string}; pos++)); do
    char="${string:${pos}:1}"
    case "${char}" in
      [-_.~a-zA-Z0-9])
        encoded+="${char}"
        ;;
      *)
        printf -v encoded '%s%%%02X' "${encoded}" "'${char}"
        ;;
    esac
  done
  printf '%s\n' "${encoded}"
}

host_for_uri() {
  local host="$1"
  if [[ "${host}" == *:* && "${host}" != \[*\] ]]; then
    printf '[%s]\n' "${host}"
  else
    printf '%s\n' "${host}"
  fi
}

build_vless_uri() {
  local uri_host query name
  uri_host="$(host_for_uri "${SERVER_ADDRESS}")"
  query="encryption=none"
  query+="&security=reality"
  query+="&sni=$(urlencode "${REALITY_SNI}")"
  query+="&fp=chrome"
  query+="&pbk=$(urlencode "${PUBLIC_KEY}")"
  query+="&sid=$(urlencode "${SHORT_ID}")"
  query+="&spx=$(urlencode "${SPIDER_X}")"
  query+="&type=xhttp"
  query+="&path=$(urlencode "${XHTTP_PATH}")"
  name="$(urlencode "xhttp-reality-${SERVER_ADDRESS}")"
  printf 'vless://%s@%s:%s?%s#%s\n' "${UUID}" "${uri_host}" "${PORT}" "${query}" "${name}"
}

write_client_outputs() {
  local vless_uri
  vless_uri="$(build_vless_uri)"

  log "Writing client outputs"
  cat > "${CLIENT_FILE}" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {
        "udp": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${SERVER_ADDRESS}",
            "port": ${PORT},
            "users": [
              {
                "id": "${UUID}",
                "encryption": "none",
                "flow": ""
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "${XHTTP_PATH}"
        },
        "security": "reality",
        "realitySettings": {
          "serverName": "${REALITY_SNI}",
          "password": "${PUBLIC_KEY}",
          "shortId": "${SHORT_ID}",
          "spiderX": "${SPIDER_X}",
          "fingerprint": "chrome"
        }
      }
    },
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ]
}
EOF

  cat > "${RESULT_FILE}" <<EOF
Xray VLESS + XHTTP + REALITY

Server address: ${SERVER_ADDRESS}
Port: ${PORT}
UUID: ${UUID}
Transport: xhttp
XHTTP path: ${XHTTP_PATH}
REALITY target: ${REALITY_TARGET}
REALITY serverName/SNI: ${REALITY_SNI}
REALITY publicKey: ${PUBLIC_KEY}
REALITY shortId: ${SHORT_ID}
REALITY spiderX: ${SPIDER_X}

VLESS URI:
${vless_uri}

Server config:
${CONFIG_FILE}

Client JSON:
${CLIENT_FILE}
EOF

  chmod 600 "${RESULT_FILE}" "${CLIENT_FILE}"

  echo
  echo "==================== XHTTP + REALITY ===================="
  cat "${RESULT_FILE}"
  echo "=========================================================="
  echo
}

configure_firewall() {
  if [[ "${NO_FIREWALL}" -eq 1 ]]; then
    return 0
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -E "Status: active" >/dev/null; then
    log "Opening TCP ${PORT} in ufw"
    ufw allow "${PORT}/tcp"
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    log "Opening TCP ${PORT} in firewalld"
    firewall-cmd --permanent --add-port="${PORT}/tcp"
    firewall-cmd --reload
  fi
}

validate_and_start() {
  log "Validating Xray config"
  if ! xray run -test -config "${CONFIG_FILE}"; then
    die "Xray config validation failed."
  fi

  log "Starting Xray service"
  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl reset-failed xray >/dev/null 2>&1 || true
  systemctl restart xray || true

  local i
  for i in $(seq 1 20); do
    if systemctl is-active --quiet xray && port_listening "${PORT}"; then
      break
    fi
    sleep 0.25
  done

  if ! systemctl is-active --quiet xray; then
    systemctl status xray --no-pager -l >&2 || true
    journalctl -u xray -n 100 --no-pager >&2 || true
    die "Xray service failed to start."
  fi

  if ! port_listening "${PORT}"; then
    journalctl -u xray -n 100 --no-pager >&2 || true
    die "Xray is running but not listening on TCP ${PORT}."
  fi

  log "Xray is listening on TCP ${PORT}"
}

main() {
  parse_args "$@"

  if [[ "${LIST_DESTS}" -eq 1 ]]; then
    list_dests
    exit 0
  fi

  need_root
  detect_os
  install_dependencies
  install_xray
  detect_service_identity
  validate_inputs
  generate_values
  select_reality_target
  generate_x25519
  write_server_config
  verify_config_readable
  ensure_low_port_capability
  configure_firewall
  validate_and_start
  write_client_outputs

  log "Done. If the VPS provider has a security group, also open TCP ${PORT} there."
}

main "$@"
