#!/usr/bin/env bash
set -euo pipefail

XRAY_INSTALL_CMD='bash -c "$(curl -L https://raw.githubusercontent.com/XTLS/Xray-install/046d9aa2432b3a6241d73c3684ef4e512974b594/install-release.sh)" @ install --version 1.8.24'
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
NGINX_SNIPPET_DIR="/etc/nginx/conf.d"
DEFAULT_DOMAIN="www.googletagmanager.com"
DEFAULT_CLIENT_FP="chrome"
DEFAULT_FLOW="xtls-rprx-vision"
DEFAULT_PROXY_DIRECT_PORT="10000"
DEFAULT_PROXY_JUMP_PORT="10001"
DEFAULT_GATE_DIRECT_PORT="443"
DEFAULT_GATE_JUMP_PORT="8443"
DEFAULT_PROXY_DIRECT_PATH="/websocket-422"
DEFAULT_PROXY_JUMP_PATH="/websocket-835"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
blue()  { printf '\033[36m%s\033[0m\n' "$*"; }

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    red "Run this script as root."
    exit 1
  fi
}

ask() {
  local prompt="$1"
  local default="${2-}"
  local value
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " value || true
    printf '%s' "${value:-$default}"
  else
    read -r -p "$prompt: " value || true
    printf '%s' "$value"
  fi
}

ask_secret() {
  local prompt="$1"
  local default="${2-}"
  local value
  if [[ -n "$default" ]]; then
    read -r -s -p "$prompt [$default hidden]: " value || true
    echo
    printf '%s' "${value:-$default}"
  else
    read -r -s -p "$prompt: " value || true
    echo
    printf '%s' "$value"
  fi
}

confirm() {
  local prompt="$1"
  local default="${2:-Y}"
  local reply
  local hint="Y/n"
  [[ "$default" == "N" ]] && hint="y/N"
  read -r -p "$prompt [$hint]: " reply || true
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[Yy]$ ]]
}

ensure_xray() {
  if [[ -x "$XRAY_BIN" ]]; then
    green "Xray already installed: $($XRAY_BIN version | head -n1)"
    return
  fi

  yellow "Installing Xray 1.8.24..."
  eval "$XRAY_INSTALL_CMD"
  green "Xray installed: $($XRAY_BIN version | head -n1)"
}

gen_uuid() {
  "$XRAY_BIN" uuid
}

gen_short_id() {
  openssl rand -hex 8
}

gen_x25519_pair() {
  "$XRAY_BIN" x25519
}

extract_private_key() {
  awk -F': ' '/Private key:/ {print $2}' <<<"$1"
}

extract_public_key() {
  awk -F': ' '/Public key:/ {print $2}' <<<"$1"
}

ensure_dir() {
  mkdir -p "$(dirname "$1")"
}

save_file() {
  local path="$1"
  local content="$2"
  ensure_dir "$path"
  printf '%s\n' "$content" > "$path"
}

restart_xray() {
  systemctl daemon-reload || true
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl restart xray
  systemctl --no-pager --full status xray | sed -n '1,8p'
}

build_vless_reality_uri() {
  local uuid="$1" host="$2" port="$3" pbk="$4" sni="$5" sid="$6" remark="$7" fp="$8" flow="$9"
  python3 - <<'PY2' "$uuid" "$host" "$port" "$pbk" "$sni" "$sid" "$remark" "$fp" "$flow"
import sys
from urllib.parse import urlencode, quote
uuid, host, port, pbk, sni, sid, remark, fp, flow = sys.argv[1:]
params = {
    'type': 'tcp',
    'security': 'reality',
    'pbk': pbk,
    'fp': fp,
    'sni': sni,
    'sid': sid,
    'spx': '/',
    'flow': flow,
}
print(f"vless://{uuid}@{host}:{port}?{urlencode(params)}#{quote(remark)}")
PY2
}

build_vless_ws_tls_uri() {
  local uuid="$1" host="$2" port="$3" path="$4" remark="$5" sni="$6"
  python3 - <<'PY2' "$uuid" "$host" "$port" "$path" "$remark" "$sni"
import sys
from urllib.parse import urlencode, quote
uuid, host, port, path, remark, sni = sys.argv[1:]
params = {
    'type': 'ws',
    'security': 'tls',
    'path': path,
    'host': host,
    'sni': sni,
}
print(f"vless://{uuid}@{host}:{port}?{urlencode(params)}#{quote(remark)}")
PY2
}

prompt_or_generate_uuid() {
  local prompt="$1"
  local current
  current=$(ask "$prompt (leave empty to generate)" "")
  if [[ -z "$current" ]]; then
    current=$(gen_uuid)
    green "Generated UUID: $current" >&2
  fi
  printf '%s' "$current"
}

prompt_or_generate_shortid() {
  local prompt="$1"
  local current
  current=$(ask "$prompt (leave empty to generate)" "")
  if [[ -z "$current" ]]; then
    current=$(gen_short_id)
    green "Generated shortId: $current" >&2
  fi
  printf '%s' "$current"
}

prompt_or_generate_x25519() {
  local label="$1"
  local private_key public_key pair
  private_key=$(ask_secret "$label privateKey (leave empty to generate)" "")
  if [[ -z "$private_key" ]]; then
    pair=$(gen_x25519_pair)
    private_key=$(extract_private_key "$pair")
    public_key=$(extract_public_key "$pair")
    green "Generated $label key pair." >&2
    echo "  privateKey: $private_key" >&2
    echo "  publicKey : $public_key" >&2
  else
    public_key=$(ask "$label publicKey / password (required if privateKey entered manually)" "")
    if [[ -z "$public_key" ]]; then
      red "Public key is required when private key is entered manually." >&2
      exit 1
    fi
  fi
  printf '%s|%s' "$private_key" "$public_key"
}

render_proxy_config() {
  local proxy_direct_uuid="$1"
  local proxy_direct_port="$2"
  local proxy_direct_path="$3"
  local proxy_jump_uuid="$4"
  local proxy_jump_port="$5"
  local proxy_jump_path="$6"
  local gate_ip="$7"
  local gate_jump_port="$8"
  local gate_jump_uuid="$9"
  local gate_server_name="${10}"
  local gate_public_key="${11}"
  local gate_short_id="${12}"
  local flow="${13}"

  cat <<EOF
{
  "log": {
    "loglevel": "info"
  },
  "routing": {
    "rules": [
      {
        "inboundTag": ["client-to-gate"],
        "outboundTag": "to-gate"
      },
      {
        "inboundTag": ["client-direct"],
        "outboundTag": "direct"
      }
    ],
    "domainStrategy": "AsIs"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": ${proxy_direct_port},
      "protocol": "vless",
      "tag": "client-direct",
      "settings": {
        "clients": [
          {
            "id": "${proxy_direct_uuid}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "${proxy_direct_path}"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": ${proxy_jump_port},
      "protocol": "vless",
      "tag": "client-to-gate",
      "settings": {
        "clients": [
          {
            "id": "${proxy_jump_uuid}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "${proxy_jump_path}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "tag": "to-gate",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${gate_ip}",
            "port": ${gate_jump_port},
            "users": [
              {
                "id": "${gate_jump_uuid}",
                "encryption": "none",
                "flow": "${flow}"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "fingerprint": "${DEFAULT_CLIENT_FP}",
          "serverName": "${gate_server_name}",
          "publicKey": "${gate_public_key}",
          "shortId": "${gate_short_id}",
          "spiderX": "/"
        }
      }
    },
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ]
}
EOF
}

render_gate_config() {
  local gate_direct_port="$1"
  local gate_direct_uuid="$2"
  local gate_direct_email="$3"
  local gate_direct_dest="$4"
  local gate_direct_server_name="$5"
  local gate_direct_private_key="$6"
  local gate_direct_short_id="$7"
  local gate_jump_port="$8"
  local gate_jump_uuid="$9"
  local gate_jump_dest="${10}"
  local gate_jump_server_name="${11}"
  local gate_jump_private_key="${12}"
  local gate_jump_short_id="${13}"
  local flow="${14}"

  cat <<EOF
{
  "log": {
    "loglevel": "info"
  },
  "routing": {
    "rules": [],
    "domainStrategy": "AsIs"
  },
  "inbounds": [
    {
      "port": ${gate_direct_port},
      "protocol": "vless",
      "tag": "gate-direct",
      "settings": {
        "clients": [
          {
            "id": "${gate_direct_uuid}",
            "email": "${gate_direct_email}",
            "flow": "${flow}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${gate_direct_dest}",
          "xver": 0,
          "serverNames": ["${gate_direct_server_name}"],
          "privateKey": "${gate_direct_private_key}",
          "minClientVer": "",
          "maxClientVer": "",
          "maxTimeDiff": 0,
          "shortIds": ["${gate_direct_short_id}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      }
    },
    {
      "port": ${gate_jump_port},
      "protocol": "vless",
      "tag": "from-proxy",
      "settings": {
        "clients": [
          {
            "id": "${gate_jump_uuid}",
            "flow": "${flow}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${gate_jump_dest}",
          "xver": 0,
          "serverNames": ["${gate_jump_server_name}"],
          "privateKey": "${gate_jump_private_key}",
          "minClientVer": "",
          "maxClientVer": "",
          "maxTimeDiff": 0,
          "shortIds": ["${gate_jump_short_id}"]
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ]
}
EOF
}

render_proxy_nginx_snippet() {
  local server_name="$1"
  local direct_path="$2"
  local direct_port="$3"
  local jump_path="$4"
  local jump_port="$5"

  cat <<EOF
# Include this inside the existing server { ... } block that already listens on 443.
# Example: include /etc/nginx/conf.d/xray-proxy-locations.conf;

location ${direct_path} {
    proxy_pass http://127.0.0.1:${direct_port};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host ${server_name};
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_read_timeout 86400;
}

location ${jump_path} {
    proxy_pass http://127.0.0.1:${jump_port};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host ${server_name};
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_read_timeout 86400;
}
EOF
}

show_proxy_summary() {
  local public_host="$1"
  local proxy_direct_uuid="$2"
  local proxy_direct_path="$3"
  local proxy_jump_uuid="$4"
  local proxy_jump_path="$5"
  local gate_ip="$6"
  local gate_jump_port="$7"
  local gate_jump_uuid="$8"
  local gate_server_name="$9"
  local gate_public_key="${10}"
  local gate_short_id="${11}"

  local direct_uri jump_uri
  direct_uri=$(build_vless_ws_tls_uri "$proxy_direct_uuid" "$public_host" 443 "$proxy_direct_path" "proxy-direct" "$public_host")
  jump_uri=$(build_vless_ws_tls_uri "$proxy_jump_uuid" "$public_host" 443 "$proxy_jump_path" "proxy-via-gate" "$public_host")

  echo
  green "Saved Xray config to ${XRAY_CONFIG}"
  echo
  blue "Client URLs for this proxy:"
  echo "Direct via proxy:"
  echo "$direct_uri"
  echo
  echo "Via gate through this proxy:"
  echo "$jump_uri"
  echo
  blue "Parameters expected by this proxy for gate outbound:"
  echo "gate_ip=${gate_ip}"
  echo "gate_jump_port=${gate_jump_port}"
  echo "gate_jump_uuid=${gate_jump_uuid}"
  echo "gate_server_name=${gate_server_name}"
  echo "gate_public_key=${gate_public_key}"
  echo "gate_short_id=${gate_short_id}"
}

show_gate_summary() {
  local public_host="$1"
  local gate_direct_port="$2"
  local gate_direct_uuid="$3"
  local gate_direct_public_key="$4"
  local gate_direct_server_name="$5"
  local gate_direct_short_id="$6"
  local gate_jump_port="$7"
  local gate_jump_uuid="$8"
  local gate_jump_public_key="$9"
  local gate_jump_server_name="${10}"
  local gate_jump_short_id="${11}"

  local direct_uri jump_uri
  direct_uri=$(build_vless_reality_uri "$gate_direct_uuid" "$public_host" "$gate_direct_port" "$gate_direct_public_key" "$gate_direct_server_name" "$gate_direct_short_id" "gate-direct" "$DEFAULT_CLIENT_FP" "$DEFAULT_FLOW")
  jump_uri=$(build_vless_reality_uri "$gate_jump_uuid" "$public_host" "$gate_jump_port" "$gate_jump_public_key" "$gate_jump_server_name" "$gate_jump_short_id" "gate-from-proxy" "$DEFAULT_CLIENT_FP" "$DEFAULT_FLOW")

  echo
  green "Saved Xray config to ${XRAY_CONFIG}"
  echo
  blue "Client URL for direct connection to gate:"
  echo "$direct_uri"
  echo
  blue "Parameters to use on proxies for chained outbound to gate:"
  echo "gate_ip=${public_host}"
  echo "gate_jump_port=${gate_jump_port}"
  echo "gate_jump_uuid=${gate_jump_uuid}"
  echo "gate_server_name=${gate_jump_server_name}"
  echo "gate_public_key=${gate_jump_public_key}"
  echo "gate_short_id=${gate_jump_short_id}"
  echo
  blue "Reference VLESS URL for gate jump inbound:"
  echo "$jump_uri"
}

setup_proxy() {
  local public_host proxy_direct_uuid proxy_jump_uuid proxy_direct_path proxy_jump_path
  local proxy_direct_port proxy_jump_port gate_ip gate_jump_port gate_jump_uuid gate_server_name gate_public_key gate_short_id
  local config nginx_snippet_path nginx_snippet server_name

  public_host=$(ask "Proxy public host or IP for client links and nginx Host" "")
  [[ -n "$public_host" ]] || { red "Public host or IP is required."; exit 1; }

  proxy_direct_uuid=$(prompt_or_generate_uuid "Proxy direct inbound UUID")
  proxy_jump_uuid=$(prompt_or_generate_uuid "Proxy jump inbound UUID")
  proxy_direct_path=$(ask "Proxy direct websocket path" "$DEFAULT_PROXY_DIRECT_PATH")
  proxy_jump_path=$(ask "Proxy jump websocket path" "$DEFAULT_PROXY_JUMP_PATH")
  proxy_direct_port=$(ask "Proxy direct local inbound port" "$DEFAULT_PROXY_DIRECT_PORT")
  proxy_jump_port=$(ask "Proxy jump local inbound port" "$DEFAULT_PROXY_JUMP_PORT")

  gate_ip=$(ask "Gate IP or host for chained outbound" "")
  [[ -n "$gate_ip" ]] || { red "Gate IP or host is required."; exit 1; }
  gate_jump_port=$(ask "Gate jump inbound port" "$DEFAULT_GATE_JUMP_PORT")
  gate_jump_uuid=$(prompt_or_generate_uuid "Gate jump UUID used by this proxy")
  gate_server_name=$(ask "Gate REALITY serverName" "$DEFAULT_DOMAIN")
  gate_public_key=$(ask "Gate REALITY publicKey/password" "")
  [[ -n "$gate_public_key" ]] || { red "Gate REALITY public key is required."; exit 1; }
  gate_short_id=$(prompt_or_generate_shortid "Gate REALITY shortId")

  config=$(render_proxy_config \
    "$proxy_direct_uuid" "$proxy_direct_port" "$proxy_direct_path" \
    "$proxy_jump_uuid" "$proxy_jump_port" "$proxy_jump_path" \
    "$gate_ip" "$gate_jump_port" "$gate_jump_uuid" \
    "$gate_server_name" "$gate_public_key" "$gate_short_id" "$DEFAULT_FLOW")

  save_file "$XRAY_CONFIG" "$config"
  restart_xray

  if confirm "Generate nginx location snippet for this proxy?" Y; then
    server_name=$(ask "Nginx server_name / host for proxy locations" "$public_host")
    nginx_snippet=$(render_proxy_nginx_snippet "$server_name" "$proxy_direct_path" "$proxy_direct_port" "$proxy_jump_path" "$proxy_jump_port")
    nginx_snippet_path="${NGINX_SNIPPET_DIR}/xray-proxy-locations.conf"
    save_file "$nginx_snippet_path" "$nginx_snippet"
    green "Saved nginx snippet to ${nginx_snippet_path}"
    yellow "Include this snippet inside your existing server { ... } block and reload nginx manually."
  fi

  show_proxy_summary "$public_host" "$proxy_direct_uuid" "$proxy_direct_path" "$proxy_jump_uuid" "$proxy_jump_path" "$gate_ip" "$gate_jump_port" "$gate_jump_uuid" "$gate_server_name" "$gate_public_key" "$gate_short_id"
}

setup_gate() {
  local public_host gate_direct_port gate_jump_port gate_direct_uuid gate_jump_uuid gate_direct_email
  local gate_direct_dest gate_jump_dest gate_direct_server_name gate_jump_server_name gate_direct_short_id gate_jump_short_id
  local direct_pair jump_pair gate_direct_private_key gate_direct_public_key gate_jump_private_key gate_jump_public_key
  local config

  public_host=$(ask "Gate public host or IP for client links" "")
  [[ -n "$public_host" ]] || { red "Public host or IP is required."; exit 1; }

  gate_direct_port=$(ask "Gate direct inbound port" "$DEFAULT_GATE_DIRECT_PORT")
  gate_jump_port=$(ask "Gate jump inbound port" "$DEFAULT_GATE_JUMP_PORT")

  gate_direct_uuid=$(prompt_or_generate_uuid "Gate direct inbound UUID")
  gate_jump_uuid=$(prompt_or_generate_uuid "Gate jump inbound UUID")

  gate_direct_email=$(ask "Gate direct inbound email label" "direct@$(hostname -s)")
  gate_direct_dest=$(ask "Gate direct REALITY dest host:port" "${DEFAULT_DOMAIN}:443")
  gate_jump_dest=$(ask "Gate jump REALITY dest host:port" "${DEFAULT_DOMAIN}:443")
  gate_direct_server_name=$(ask "Gate direct REALITY serverName" "$DEFAULT_DOMAIN")
  gate_jump_server_name=$(ask "Gate jump REALITY serverName" "$DEFAULT_DOMAIN")
  gate_direct_short_id=$(prompt_or_generate_shortid "Gate direct REALITY shortId")
  gate_jump_short_id=$(prompt_or_generate_shortid "Gate jump REALITY shortId")

  direct_pair=$(prompt_or_generate_x25519 "Gate direct REALITY")
  gate_direct_private_key=${direct_pair%%|*}
  gate_direct_public_key=${direct_pair##*|}

  jump_pair=$(prompt_or_generate_x25519 "Gate jump REALITY")
  gate_jump_private_key=${jump_pair%%|*}
  gate_jump_public_key=${jump_pair##*|}

  config=$(render_gate_config \
    "$gate_direct_port" "$gate_direct_uuid" "$gate_direct_email" "$gate_direct_dest" "$gate_direct_server_name" "$gate_direct_private_key" "$gate_direct_short_id" \
    "$gate_jump_port" "$gate_jump_uuid" "$gate_jump_dest" "$gate_jump_server_name" "$gate_jump_private_key" "$gate_jump_short_id" "$DEFAULT_FLOW")

  save_file "$XRAY_CONFIG" "$config"
  restart_xray

  show_gate_summary "$public_host" "$gate_direct_port" "$gate_direct_uuid" "$gate_direct_public_key" "$gate_direct_server_name" "$gate_direct_short_id" "$gate_jump_port" "$gate_jump_uuid" "$gate_jump_public_key" "$gate_jump_server_name" "$gate_jump_short_id"
}

main() {
  require_root
  ensure_xray

  blue "Select server role"
  local role
  role=$(ask "Enter role: proxy or gate" "proxy")
  case "$role" in
    proxy) setup_proxy ;;
    gate)  setup_gate ;;
    *) red "Unknown role: $role"; exit 1 ;;
  esac
}

main "$@"
