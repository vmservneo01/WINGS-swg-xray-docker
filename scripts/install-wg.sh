#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

WG_IF="wg0"
WG_PORT="51820"
WG_NET="10.66.66.0/24"
WG_SERVER_ADDR="10.66.66.1/24"
WG_CLIENT_ADDR="10.66.66.2/32"
WG_CLIENT_WINGS_ADDR="10.66.66.2/24"
WG_DIR="/etc/wireguard"
CLIENT_NAME="wings"
MARKER="${WG_DIR}/.wings-swg-xray-managed"

log() { printf '[WireGuard] %s\n' "$*"; }
die() { printf '[WireGuard] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run this script as root."
command -v apt-get >/dev/null 2>&1 || die "Ubuntu/Debian with apt is required."

if [[ -e "${WG_DIR}/${WG_IF}.conf" || -e "${WG_DIR}/server_private.key" ||
      -e "${WG_DIR}/${CLIENT_NAME}_private.key" || -e "${WG_DIR}/${CLIENT_NAME}_public.key" ]]; then
    die "Existing WireGuard configuration or keys found. Refusing to overwrite."
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y wireguard wireguard-tools iptables

WAN_IF="$(ip -4 route show default | awk 'NR==1 {print $5}')"
[[ -n "$WAN_IF" ]] || die "Cannot detect the default-route network interface."

install -d -m 700 "$WG_DIR"

wg genkey | install -m 600 /dev/stdin "${WG_DIR}/server_private.key"
wg pubkey < "${WG_DIR}/server_private.key" | install -m 600 /dev/stdin "${WG_DIR}/server_public.key"

wg genkey | install -m 600 /dev/stdin "${WG_DIR}/${CLIENT_NAME}_private.key"
wg pubkey < "${WG_DIR}/${CLIENT_NAME}_private.key" | install -m 600 /dev/stdin "${WG_DIR}/${CLIENT_NAME}_public.key"

SERVER_PRIVATE="$(<"${WG_DIR}/server_private.key")"
CLIENT_PUBLIC="$(<"${WG_DIR}/${CLIENT_NAME}_public.key")"

cat >/etc/sysctl.d/99-wireguard.conf <<'SYSCTL'
net.ipv4.ip_forward=1
SYSCTL
chmod 644 /etc/sysctl.d/99-wireguard.conf
sysctl --system >/dev/null

cat >"${WG_DIR}/${WG_IF}.conf" <<EOF
[Interface]
Address = ${WG_SERVER_ADDR}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIVATE}
MTU = 1280
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -A POSTROUTING -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -D POSTROUTING -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE

[Peer]
# ${CLIENT_NAME}
PublicKey = ${CLIENT_PUBLIC}
AllowedIPs = ${WG_CLIENT_ADDR}
EOF
chmod 600 "${WG_DIR}/${WG_IF}.conf"
unset SERVER_PRIVATE CLIENT_PUBLIC

# A client profile is stored privately for later secure retrieval/import.
SERVER_PUBLIC="$(<"${WG_DIR}/server_public.key")"
CLIENT_PRIVATE="$(<"${WG_DIR}/${CLIENT_NAME}_private.key")"
cat >"${WG_DIR}/${CLIENT_NAME}.conf" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIVATE}
Address = ${WG_CLIENT_WINGS_ADDR}
DNS = 77.88.8.8
MTU = 1280

[Peer]
PublicKey = ${SERVER_PUBLIC}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = REPLACE_WITH_CURRENT_PUBLIC_IP:56000
PersistentKeepalive = 25
EOF
chmod 600 "${WG_DIR}/${CLIENT_NAME}.conf"
unset CLIENT_PRIVATE SERVER_PUBLIC

systemctl enable --now "wg-quick@${WG_IF}"
touch "$MARKER"
chmod 600 "$MARKER"

log "WireGuard is configured and wg0 is active."
log "WINGS client profile saved to ${WG_DIR}/${CLIENT_NAME}.conf (mode 600)."
log "Server public key saved to ${WG_DIR}/server_public.key."
log "The profile endpoint is a placeholder; set the current public IP and TURN details in WINGS/SWG-panel."
log "No private keys were printed."
