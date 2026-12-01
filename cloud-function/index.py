import os
import json
import random
import logging
import requests

LOG = logging.getLogger()
LOG.setLevel(logging.INFO)

VK_API = "https://api.vk.com/method"
YC_API = "https://compute.api.cloud.yandex.net/compute/v1/instances"
VK_API_VERSION = "5.131"
TIMEOUT = 15


def env_required(name):
    value = os.environ.get(name)
    if not value:
        raise RuntimeError(f"Missing environment variable: {name}")
    return value


def get_allowed_ids():
    raw = env_required("ALLOWED_VK_IDS")
    return {
        int(item.strip())
        for item in raw.split(",")
        if item.strip()
    }


def parse_body(event):
    body = event.get("body", {})

    if isinstance(body, str):
        body = json.loads(body or "{}")

    return body


def get_iam_token(context):
    token = getattr(context, "token", None)

    if isinstance(token, dict):
        token = token.get("access_token")

    if not token:
        raise RuntimeError("IAM token unavailable")

    return token


def yc_headers(token):
    return {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
    }


def get_instance(token, instance_id):
    response = requests.get(
        f"{YC_API}/{instance_id}",
        headers=yc_headers(token),
        timeout=TIMEOUT,
    )

    response.raise_for_status()
    return response.json()


def start_instance(token, instance_id):
    response = requests.post(
        f"{YC_API}/{instance_id}:start",
        headers=yc_headers(token),
        timeout=TIMEOUT,
    )

    response.raise_for_status()
    return response


def get_public_ip(instance):
    for interface in instance.get("networkInterfaces", []):
        nat = (
            interface.get("primaryV4Address", {})
            .get("oneToOneNat", {})
        )

        address = nat.get("address")

        if address:
            return address

    return None


def send_vk_message(user_id, message, token):
    keyboard = {
        "one_time": False,
        "inline": False,
        "buttons": [
            [
                {
                    "action": {
                        "type": "text",
                        "label": "Запуск сервера",
                    },
                    "color": "positive",
                },
                {
                    "action": {
                        "type": "text",
                        "label": "Статус",
                    },
                    "color": "primary",
                },
            ]
        ],
    }

    data = {
        "user_id": user_id,
        "message": message,
        "keyboard": json.dumps(
            keyboard,
            ensure_ascii=False,
        ),
        "random_id": random.randint(1, 2_000_000_000),
        "v": VK_API_VERSION,
        "access_token": token,
    }

    response = requests.post(
        f"{VK_API}/messages.send",
        data=data,
        timeout=TIMEOUT,
    )

    response.raise_for_status()

    result = response.json()

    if "error" in result:
        raise RuntimeError(
            result["error"].get("error_msg", "VK API error")
        )


def handler(event, context):

    # Конфигурация
    try:
        confirmation = env_required("VK_CONFIRMATION")
        vk_token = env_required("VK_TOKEN")
        instance_id = env_required("VM_INSTANCE_ID")
        permitted_ids = get_allowed_ids()

        body = parse_body(event)

    except Exception:
        LOG.exception("Configuration or request error")
        return {
            "statusCode": 400,
            "body": "Bad Request",
        }

    # Callback API confirmation
    if body.get("type") == "confirmation":
        return {
            "statusCode": 200,
            "body": confirmation,
        }

    # Обрабатываем только новые сообщения
    if body.get("type") != "message_new":
        return {
            "statusCode": 200,
            "body": "ok",
        }

    # Извлекаем данные сообщения
    try:
        message = body["object"]["message"]
        user_id = int(message["from_id"])
        text = (message.get("text") or "").lower().strip()

    except Exception:
        LOG.exception("Malformed VK message")
        return {
            "statusCode": 200,
            "body": "ok",
        }

    # Проверка доступа
    if user_id not in permitted_ids:
        return {
            "statusCode": 200,
            "body": "ok",
        }

    try:
        iam_token = get_iam_token(context)

        # ==============================
        # ЗАПУСК СЕРВЕРА
        # ==============================

        if text in {
            "запуск сервера",
            "запуск",
            "старт",
            "включи",
        }:

            instance = get_instance(
                iam_token,
                instance_id,
            )

            status = instance.get("status", "UNKNOWN")

            if status == "RUNNING":

                send_vk_message(
                    user_id,
                    "✅ Сервер уже запущен.\n"
                    "Используйте кнопку «Статус» "
                    "для получения актуального IP.",
                    vk_token,
                )

            elif status == "STARTING":

                send_vk_message(
                    user_id,
                    "⏳ Сервер уже запускается.\n"
                    "Пожалуйста, ожидайте.",
                    vk_token,
                )

            elif status == "STOPPING":

                send_vk_message(
                    user_id,
                    "⚠️ Сервер останавливается.\n"
                    "Повторный запуск пока невозможен.",
                    vk_token,
                )

            elif status == "STOPPED":

                try:
                    start_instance(
                        iam_token,
                        instance_id,
                    )

                    send_vk_message(
                        user_id,
                        "🚀 Запрос на запуск отправлен.\n"
                        "Подождите несколько минут, "
                        "затем нажмите «Статус».",
                        vk_token,
                    )

                except requests.HTTPError as error:

                    # Возможна гонка запросов:
                    # облако уже приняло другой запрос запуска.
                    code = (
                        error.response.status_code
                        if error.response is not None
                        else None
                    )

                    if code in (409, 429):

                        send_vk_message(
                            user_id,
                            "⏳ Запуск уже обрабатывается "
                            "или облако временно занято.\n"
                            "Пожалуйста, ожидайте.",
                            vk_token,
                        )

                    else:
                        raise

            else:

                send_vk_message(
                    user_id,
                    f"⚠️ Неизвестное состояние сервера: {status}",
                    vk_token,
                )

        # ==============================
        # СТАТУС СЕРВЕРА
        # ==============================

        elif text in {
            "статус",
            "статус сервера",
        }:

            instance = get_instance(
                iam_token,
                instance_id,
            )

            status = instance.get("status", "UNKNOWN")

            if status == "RUNNING":

                ip_address = get_public_ip(instance)

                if ip_address:

                    send_vk_message(
                        user_id,
                        "✅ Сервер работает!\n\n"
                        f"🌐 Динамический IP: {ip_address}",
                        vk_token,
                    )

                else:

                    send_vk_message(
                        user_id,
                        "✅ Сервер запущен.\n"
                        "Но публичный IP пока не появился.\n"
                        "Повторите проверку позже.",
                        vk_token,
                    )

            elif status == "STARTING":

                send_vk_message(
                    user_id,
                    "⏳ Сервер запускается.\n"
                    "Подождите и проверьте статус ещё раз.",
                    vk_token,
                )

            elif status == "STOPPING":

                send_vk_message(
                    user_id,
                    "💤 Сервер останавливается.",
                    vk_token,
                )

            elif status == "STOPPED":

                send_vk_message(
                    user_id,
                    "🔴 Сервер выключен.",
                    vk_token,
                )

            else:

                send_vk_message(
                    user_id,
                    f"📊 Состояние сервера: {status}",
                    vk_token,
                )

        # ==============================
        # НЕИЗВЕСТНАЯ КОМАНДА
        # ==============================

        else:

            send_vk_message(
                user_id,
                "Используйте кнопки "
                "«Запуск сервера» и «Статус».",
                vk_token,
            )

    except requests.RequestException:

        LOG.exception("API request error")

        try:
            send_vk_message(
                user_id,
                "❌ Ошибка обращения к API.\n"
                "Попробуйте позже.",
                vk_token,
            )

        except Exception:
            LOG.exception("Failed to send error message")

    except Exception:

        LOG.exception("Handler error")

        try:
            send_vk_message(
                user_id,
                "❌ Ошибка обработки запроса.",
                vk_token,
            )

        except Exception:
            LOG.exception("Failed to send error message")

    return {
        "statusCode": 200,
        "body": "ok",
    }