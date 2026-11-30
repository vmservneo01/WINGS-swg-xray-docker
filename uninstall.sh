#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
XRAY_DIR="${ROOT_DIR}/xray"

[[ $EUID -eq 0 ]] || { echo "Run: sudo bash uninstall.sh"; exit 1; }

echo "Будет удалена архитектура WINGS-swg-xray-docker."
echo "SWG-panel, Docker Engine и Docker Compose удаляться НЕ будут."
read -r -p "Для подтверждения введите DELETE: " CONFIRM </dev/tty
[[ "$CONFIRM" == "DELETE" ]] || { echo "Отменено."; exit 0; }

# Stop and remove only this project's Xray container and generated config.
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && [[ -f "${XRAY_DIR}/docker-compose.yml" ]]; then
    (cd "$XRAY_DIR" && docker compose down --remove-orphans) || true
fi
rm -f "${XRAY_DIR}/config.json" "${XRAY_DIR}/config.json".bak.*

# Remove only our TPROXY service/rules when our installer marker exists.
if [[ -f /etc/wings-swg-xray-tproxy-managed ]]; then
    systemctl disable --now xray-tproxy-wg.service 2>/dev/null || true
    /usr/local/sbin/xray-tproxy-wg-remove 2>/dev/null || true
    rm -f /etc/systemd/system/xray-tproxy-wg.service
    rm -f /usr/local/sbin/xray-tproxy-wg /usr/local/sbin/xray-tproxy-wg-remove
    rm -f /etc/wings-swg-xray-tproxy-managed
    systemctl daemon-reload
fi

# Remove WireGuard only if it was created by this project.
if [[ -f /etc/wireguard/.wings-swg-xray-managed ]]; then
    systemctl disable --now wg-quick@wg0 2>/dev/null || true
    rm -f /etc/wireguard/wg0.conf \
          /etc/wireguard/server_private.key /etc/wireguard/server_public.key \
          /etc/wireguard/wings_private.key /etc/wireguard/wings_public.key \
          /etc/wireguard/wings.conf \
          /etc/wireguard/.wings-swg-xray-managed
    rm -f /etc/sysctl.d/99-wireguard.conf
    sysctl --system >/dev/null 2>&1 || true
fi

rm -rf "${ROOT_DIR}/.state"
echo "Удаление завершено. Каталог проекта и SWG-panel сохранены."
