#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${ROOT_DIR}/.state"
LOG_FILE="${STATE_DIR}/installer.log"
WG_INSTALLER="${ROOT_DIR}/scripts/install-wg.sh"
TPROXY_INSTALL="${ROOT_DIR}/scripts/xray-tproxy-wg"
TPROXY_REMOVE="${ROOT_DIR}/scripts/xray-tproxy-wg-remove"
TPROXY_UNIT="${ROOT_DIR}/systemd/xray-tproxy-wg.service"
XRAY_DIR="${ROOT_DIR}/xray"
XRAY_CONFIG="${XRAY_DIR}/config.json"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

# Never enable shell tracing here: secrets are read during this script.
exec 3>&1
exec > >(tee -a "$LOG_FILE" >/dev/null) 2>&1

say() { printf '%s\n' "$*" >&3; }
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
fail() { say "ОШИБКА: $*"; log "ERROR: $*"; exit 1; }
ask_yes_no() {
    local prompt="$1" answer
    while true; do
        read -r -p "$prompt [y/N]: " answer </dev/tty
        case "${answer,,}" in
            y|yes|д|да) return 0 ;;
            n|no|н|нет|"") return 1 ;;
            *) say "Введите y или n." ;;
        esac
    done
}
read_secret() {
    local prompt="$1" value
    read -r -s -p "$prompt: " value </dev/tty
    printf '\n' >&3
    REPLY="$value"
}
read_value() {
    local prompt="$1" value
    read -r -p "$prompt: " value </dev/tty
    REPLY="$value"
}

[[ $EUID -eq 0 ]] || fail "Запустите: sudo bash auto.sh"
[[ -r /etc/os-release ]] || fail "Не удалось определить ОС."
. /etc/os-release
[[ "${ID:-}" == "ubuntu" || "${ID:-}" == "debian" || " ${ID_LIKE:-} " == *" debian "* ]] || fail "Поддерживаются только Ubuntu/Debian."
command -v apt-get >/dev/null 2>&1 || fail "Не найден apt-get."

say "=== WINGS-swg-xray-docker: установка ==="
say "Проект: ${ROOT_DIR}"
say "Логи установщика сохраняются без введённых секретов: ${LOG_FILE}"

# Docker check/install
say ""
say "=== Docker и Compose ==="
if ask_yes_no "Проверить и при необходимости установить Docker/Compose?"; then
    if command -v docker >/dev/null 2>&1; then
        say "Docker уже установлен — повторная установка не требуется."
    else
        say "Docker не найден. Устанавливаем из репозиториев ОС."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update >>"$LOG_FILE" 2>&1
        if ! apt-get install -y docker.io docker-compose-v2 >>"$LOG_FILE" 2>&1; then
            apt-get install -y docker.io docker-compose-plugin >>"$LOG_FILE" 2>&1 || fail "Не удалось установить Docker и Compose из apt."
        fi
    fi
    if command -v docker >/dev/null 2>&1; then
        systemctl enable --now docker >>"$LOG_FILE" 2>&1 || fail "Не удалось запустить Docker."
    fi
    if docker compose version >/dev/null 2>&1; then
        say "Docker Compose plugin доступен."
    elif command -v docker-compose >/dev/null 2>&1; then
        say "Найден docker-compose (standalone). Для этого проекта требуется Compose v2: docker compose."
        fail "Установите Compose v2 и повторите запуск."
    else
        fail "Docker Compose v2 не найден."
    fi
else
    command -v docker >/dev/null 2>&1 || fail "Docker отсутствует, а установка отклонена."
    docker compose version >/dev/null 2>&1 || fail "Compose v2 отсутствует."
fi

# SWG-panel detection according to the selected deployment type.
say ""
say "=== Проверка SWG-panel ==="
say "Выберите способ, которым установлена SWG-panel:"
say "1) Docker"
say "2) На хосте (systemd)"
read -r -p "Ваш выбор [1/2]: " PANEL_MODE </dev/tty
case "$PANEL_MODE" in
  1)
    command -v docker >/dev/null 2>&1 || fail "Docker недоступен для проверки SWG-panel."
    PANEL_MATCH="$(docker ps -a --format '{{.Names}} {{.Image}}' | grep -iE 'swg[-_]?panel|swgpanel' || true)"
    if [[ -z "$PANEL_MATCH" ]]; then
        read -r -p "Не нашли контейнер по имени/образу. Введите точное имя контейнера SWG-panel (пусто — отмена): " PANEL_CONTAINER </dev/tty
        [[ -n "$PANEL_CONTAINER" ]] || fail "SWG-panel не обнаружена. Установка остановлена."
        docker inspect "$PANEL_CONTAINER" >/dev/null 2>&1 || fail "Контейнер '$PANEL_CONTAINER' не найден. Установка остановлена."
    else
        say "Найдена SWG-panel в Docker: ${PANEL_MATCH}"
    fi
    ;;
  2)
    PANEL_MATCH="$(systemctl list-unit-files --type=service --no-legend | awk '{print $1}' | grep -iE 'swg[-_]?panel|swgpanel' || true)"
    if [[ -z "$PANEL_MATCH" ]]; then
        read -r -p "Не нашли systemd-службу автоматически. Введите имя службы (например swg-panel.service; пусто — отмена): " PANEL_SERVICE </dev/tty
        [[ -n "$PANEL_SERVICE" ]] || fail "SWG-panel не обнаружена. Установка остановлена."
        systemctl cat "$PANEL_SERVICE" >/dev/null 2>&1 || fail "Служба '$PANEL_SERVICE' не найдена. Установка остановлена."
    else
        say "Найдена служба SWG-panel: ${PANEL_MATCH}"
    fi
    ;;
  *) fail "Нужно выбрать 1 или 2." ;;
esac
say "Напоминание: SWG-panel должна работать в роли Master."

# WireGuard
say ""
say "=== WireGuard ==="
if systemctl is-active --quiet wg-quick@wg0 && [[ -f /etc/wireguard/wg0.conf ]]; then
    say "wg0 уже настроен и запущен — ключи не генерируем."
elif [[ -f /etc/wireguard/wg0.conf ]]; then
    say "Найдена существующая конфигурация wg0, но интерфейс не активен."
    if ask_yes_no "Попробовать запустить существующий wg0?"; then
        systemctl enable --now wg-quick@wg0 >>"$LOG_FILE" 2>&1 || fail "Не удалось запустить существующий wg0."
    else
        fail "Остановка: существующий wg0 оставлен без изменений."
    fi
else
    say "WireGuard ещё не настроен."
    bash "$WG_INSTALLER" >>"$LOG_FILE" 2>&1 || fail "Установка WireGuard завершилась ошибкой. Подробности: ${LOG_FILE}"
fi

# TPROXY
say ""
say "=== TPROXY ==="
if [[ ! -x /usr/local/sbin/xray-tproxy-wg ]]; then
    install -m 755 "$TPROXY_INSTALL" /usr/local/sbin/xray-tproxy-wg
    install -m 755 "$TPROXY_REMOVE" /usr/local/sbin/xray-tproxy-wg-remove
    install -m 644 "$TPROXY_UNIT" /etc/systemd/system/xray-tproxy-wg.service
    touch /etc/wings-swg-xray-tproxy-managed
    chmod 600 /etc/wings-swg-xray-tproxy-managed
else
    say "Скрипт TPROXY уже установлен — повторно не перезаписываем."
    if [[ ! -f /etc/systemd/system/xray-tproxy-wg.service ]]; then
        install -m 644 "$TPROXY_UNIT" /etc/systemd/system/xray-tproxy-wg.service
    fi
fi
systemctl daemon-reload
systemctl enable --now xray-tproxy-wg.service >>"$LOG_FILE" 2>&1 || fail "Не удалось запустить службу TPROXY."

# Xray config generation/update
say ""
say "=== Параметры Xray / Hysteria2 ==="
if [[ -f "$XRAY_CONFIG" ]]; then
    say "Найден существующий config.json."
    if ! ask_yes_no "Перенастроить Xray? Будет создана резервная копия config.json."; then
        say "Существующий конфиг Xray оставлен без изменений."
    else
        cp -a "$XRAY_CONFIG" "${XRAY_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
        GENERATE_XRAY=1
    fi
else
    GENERATE_XRAY=1
fi

if [[ "${GENERATE_XRAY:-0}" == "1" ]]; then
    read_value "IP или домен Hysteria2-сервера" ; HY_IP="$REPLY"
    read_value "SNI" ; HY_SNI="$REPLY"
    read_value "SHA-256 pinnedPeerCertSha256" ; HY_PIN="$REPLY"
    read_secret "Hysteria2 auth" ; HY_AUTH="$REPLY"

    [[ -n "$HY_IP" && -n "$HY_SNI" && -n "$HY_PIN" && -n "$HY_AUTH" ]] || fail "Все параметры Hysteria2 обязательны."
    [[ "$HY_IP" =~ ^[A-Za-z0-9._:-]+$ ]] || fail "Недопустимый формат IP/домена."
    [[ "$HY_SNI" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Недопустимый формат SNI."
    [[ "$HY_PIN" =~ ^[A-Fa-f0-9+/=_:-]+$ ]] || fail "Недопустимый формат SHA-256 fingerprint."

    export HY_IP HY_SNI HY_PIN HY_AUTH XRAY_CONFIG
    python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["XRAY_CONFIG"])
cfg = {
 "log":{"access":"/dev/stdout","error":"/dev/stderr","loglevel":"debug"},
 "dns":{"servers":[{"address":"77.88.8.8","domains":["domain:ru","domain:su"],"skipFallback":True},"1.1.1.1"],"queryStrategy":"UseIPv4"},
 "inbounds":[
  {"tag":"socks-in","listen":"127.0.0.1","port":10808,"protocol":"socks","settings":{"auth":"noauth","udp":True}},
  {"tag":"tproxy-in","listen":"0.0.0.0","port":12345,"protocol":"dokodemo-door","settings":{"network":"tcp,udp","followRedirect":True},"sniffing":{"enabled":True,"destOverride":["http","tls"],"routeOnly":True},"streamSettings":{"sockopt":{"tproxy":"tproxy"}}}
 ],
 "outbounds":[
  {"tag":"proxy-out","protocol":"hysteria","settings":{"version":2,"address":os.environ["HY_IP"],"port":443},
   "streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":os.environ["HY_SNI"],"alpn":["h3"],"pinnedPeerCertSha256":os.environ["HY_PIN"]},"hysteriaSettings":{"version":2,"auth":os.environ["HY_AUTH"]}}},
  {"tag":"dns-out","protocol":"dns","settings":{"rules":[{"action":"hijack"}]}},
  {"tag":"direct","protocol":"freedom","settings":{}}
 ],
 "routing":{"domainStrategy":"AsIs","rules":[
  {"type":"field","inboundTag":["tproxy-in"],"port":53,"outboundTag":"dns-out"},
  {"type":"field","domain":["domain:ru","domain:su"],"outboundTag":"direct"},
  {"type":"field","inboundTag":["socks-in","tproxy-in"],"outboundTag":"proxy-out"}
 ]}
}
p.parent.mkdir(parents=True, exist_ok=True)
tmp = p.with_suffix(".json.tmp")
tmp.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
os.chmod(tmp, 0o600)
tmp.replace(p)
PY
    unset HY_AUTH
    unset HY_IP HY_SNI HY_PIN
    say "config.json создан с правами 600. Секреты не выводились."
fi

# Validate JSON and run Compose from the project directory.
command -v python3 >/dev/null 2>&1 || fail "python3 отсутствует."
python3 -m json.tool "$XRAY_CONFIG" >/dev/null || fail "config.json содержит ошибку JSON."
chmod 600 "$XRAY_CONFIG"
(
  cd "$XRAY_DIR"
  docker compose -f docker-compose.yml up -d
) >>"$LOG_FILE" 2>&1 || fail "Не удалось запустить Xray через Docker Compose."
sleep 2
docker inspect -f '{{.State.Running}}' xray-proxy 2>/dev/null | grep -qx true || fail "Контейнер xray-proxy не запущен."

touch "${STATE_DIR}/installation-complete"
chmod 600 "${STATE_DIR}/installation-complete"
say ""
say "=== Установка серверной части завершена ==="
say "Проверка: wg0, TPROXY и контейнер xray-proxy запущены."
say "Далее в SWG-panel (Master) подключите Peer 10.66.66.2 и создайте TURN-прокси."
say "Для импорта WINGS используйте защищённый профиль: /etc/wireguard/wings.conf"
say "В профиле замените Endpoint REPLACE_WITH_CURRENT_PUBLIC_IP на актуальный адрес сервера."
say "Не публикуйте приватные ключи или config.json."
