#!/usr/bin/env python3

import json
import os
import subprocess
import sys
import time
from pathlib import Path

CHAIN = os.getenv("TPROXY_CHAIN", "XRAY_WG")
IDLE_SECONDS = int(os.getenv("IDLE_SECONDS", "600"))
GRACE_SECONDS = int(os.getenv("GRACE_SECONDS", "300"))
STATE_DIR = Path(os.getenv(
    "STATE_DIR",
    "/var/lib/tproxy-idle-shutdown"
))
STATE_FILE = STATE_DIR / "state.json"


def log(message):
    print(message, flush=True)


def get_boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def get_uptime():
    return float(Path("/proc/uptime").read_text().split()[0])


def get_tproxy_packets():
    result = subprocess.run(
        ["iptables","-t","mangle", "-nvx", "-L", CHAIN],
        capture_output=True,
        text=True,
        check=True,
        timeout=10
    )

    total = 0

    for line in result.stdout.splitlines():
        columns = line.split()

        # Формат строки iptables:
        # pkts bytes target prot opt in out source destination
        if len(columns) >= 3 and columns[2] == "TPROXY":
            total += int(columns[0])

    return total


def load_state():
    try:
        with STATE_FILE.open("r") as f:
            return json.load(f)
    except FileNotFoundError:
        return None


def save_state(state):
    STATE_DIR.mkdir(parents=True, exist_ok=True)

    temp_file = STATE_FILE.with_suffix(".tmp")

    with temp_file.open("w") as f:
        json.dump(state, f)

    os.replace(temp_file, STATE_FILE)


def stop_vm():
    log("Простой достиг лимита. Выполняю shutdown -h now")

    subprocess.run(
        ["shutdown", "-h", "now"],
        check=True,
        timeout=30
    )


def main():
    try:
        boot_id = get_boot_id()
        uptime = get_uptime()

        if uptime < GRACE_SECONDS:
            log(
                f"Защитная пауза после загрузки: "
                f"{int(GRACE_SECONDS - uptime)} сек."
            )
            return

        packets = get_tproxy_packets()
        now = time.time()

        state = load_state()

        # Первый запуск или новая загрузка ВМ:
        # начинаем отсчёт простоя заново.
        if (
            not state
            or state.get("boot_id") != boot_id
            or "last_packets" not in state
            or "last_activity" not in state
        ):
            state = {
                "boot_id": boot_id,
                "last_packets": packets,
                "last_activity": now
            }
            save_state(state)
            log("Начат отсчёт времени бездействия.")
            return

        previous_packets = int(state["last_packets"])

        # Счётчик увеличился — была активность.
        # Счётчик уменьшился — вероятно, цепочка или правила
        # пересоздавались. В этом случае тоже начинаем отсчёт заново.
        if packets != previous_packets:
            state["last_packets"] = packets
            state["last_activity"] = now
            save_state(state)

            if packets > previous_packets:
                log("Обнаружена активность TPROXY. Таймер простоя сброшен.")
            else:
                log("Счётчик пакетов уменьшился. Таймер простоя сброшен.")

            return

        idle_for = now - float(state["last_activity"])

        log(
            f"Активности нет {int(idle_for)} сек. "
            f"Лимит: {IDLE_SECONDS} сек."
        )

        if idle_for >= IDLE_SECONDS:
            stop_vm()

    except Exception as e:
        # При любой ошибке ВМ не выключаем.
        log(f"Ошибка монитора. Остановка отменена: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
