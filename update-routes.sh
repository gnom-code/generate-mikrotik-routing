#!/usr/bin/env bash

set -Eeuo pipefail

###############################################################################
# НАСТРОЙКИ ПО УМОЛЧАНИЮ
###############################################################################

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LISTS_DIR="${SCRIPT_DIR}/lists"

# Настройки подключения к MikroTik.
MIKROTIK_HOST="${MIKROTIK_HOST:-192.168.88.1}"
MIKROTIK_USER="${MIKROTIK_USER:-admin}"
MIKROTIK_PORT="${MIKROTIK_PORT:-22}"

# Параметры создаваемых маршрутов.
COMMENT_PREFIX="VPN-ROUTE"
ROUTING_TABLE="main"
DISTANCE="1"

# Файл создаётся в режиме rsc или при недоступности SSH в режиме auto.
DEFAULT_OUTPUT_FILE="${SCRIPT_DIR}/routes.rsc"

###############################################################################
# СЛУЖЕБНЫЕ ФУНКЦИИ
###############################################################################

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

warning() {
    printf '[%s] ПРЕДУПРЕЖДЕНИЕ: %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

die() {
    printf 'ОШИБКА: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Использование:

  $0 GATEWAY [параметры]

Обязательный аргумент:

  GATEWAY
      Шлюз для создаваемых маршрутов.

      Примеры:
        10.11.11.2%wg_users
        10.11.11.2
        wg_users

Режимы работы:

  --mode auto
      Попытаться применить маршруты через SSH.
      Если SSH недоступен — создать routes.rsc.
      Это режим по умолчанию.

  --mode ssh
      Применить маршруты непосредственно через SSH.
      При ошибке SSH завершить работу с ошибкой.

  --mode rsc
      Не подключаться к MikroTik.
      Только создать файл routes.rsc.

Дополнительные параметры:

  --host ADDRESS
      IP или DNS MikroTik.
      По умолчанию: ${MIKROTIK_HOST}

  --user USER
      SSH-пользователь.
      По умолчанию: ${MIKROTIK_USER}

  --port PORT
      SSH-порт.
      По умолчанию: ${MIKROTIK_PORT}

  --output FILE
      Имя создаваемого RSC-файла.
      По умолчанию: ${DEFAULT_OUTPUT_FILE}

  --lists DIR
      Каталог с файлами *.lst.
      По умолчанию: ${LISTS_DIR}

  -h, --help
      Показать эту справку.

Примеры:

  # Попытаться применить через SSH, иначе создать routes.rsc
  $0 '10.11.11.2%wg_users'

  # Принудительно применить через SSH
  $0 '10.11.11.2%wg_users' --mode ssh --host 192.168.88.1

  # Только создать файл
  $0 '10.11.11.2%wg_users' --mode rsc

  # Создать файл с другим именем
  $0 'wg_users' --mode rsc --output germany-routes.rsc

Переменные окружения:

  MIKROTIK_HOST
  MIKROTIK_USER
  MIKROTIK_PORT
EOF
}

escape_routeros_string() {
    local value="$1"

    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"

    printf '%s' "${value}"
}

validate_ipv4_prefix() {
    local address="$1"

    python3 - "${address}" <<'PY'
import ipaddress
import sys

value = sys.argv[1]

try:
    if "/" in value:
        network = ipaddress.ip_network(value, strict=False)
    else:
        network = ipaddress.ip_network(f"{value}/32", strict=False)

    if network.version != 4:
        raise ValueError("not IPv4")

    print(network.with_prefixlen)
except ValueError:
    sys.exit(1)
PY
}

make_absolute_path() {
    local path="$1"

    if [[ "${path}" == /* ]]; then
        printf '%s' "${path}"
    else
        printf '%s/%s' "${SCRIPT_DIR}" "${path}"
    fi
}

###############################################################################
# РАЗБОР АРГУМЕНТОВ
###############################################################################

if [[ $# -eq 0 ]]; then
    usage
    exit 1
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

GATEWAY="$1"
shift

MODE="auto"
OUTPUT_FILE="${DEFAULT_OUTPUT_FILE}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)
            [[ $# -ge 2 ]] || die "После --mode нужно указать режим"
            MODE="$2"
            shift 2
            ;;

        --host)
            [[ $# -ge 2 ]] || die "После --host нужно указать адрес"
            MIKROTIK_HOST="$2"
            shift 2
            ;;

        --user)
            [[ $# -ge 2 ]] || die "После --user нужно указать пользователя"
            MIKROTIK_USER="$2"
            shift 2
            ;;

        --port)
            [[ $# -ge 2 ]] || die "После --port нужно указать порт"
            MIKROTIK_PORT="$2"
            shift 2
            ;;

        --output)
            [[ $# -ge 2 ]] || die "После --output нужно указать файл"
            OUTPUT_FILE="$2"
            shift 2
            ;;

        --lists)
            [[ $# -ge 2 ]] || die "После --lists нужно указать каталог"
            LISTS_DIR="$2"
            shift 2
            ;;

        -h|--help)
            usage
            exit 0
            ;;

        *)
            die "Неизвестный аргумент: $1"
            ;;
    esac
done

case "${MODE}" in
    auto|ssh|rsc)
        ;;
    *)
        die "Недопустимый режим: ${MODE}. Допустимо: auto, ssh, rsc"
        ;;
esac

[[ -n "${GATEWAY}" ]] ||
    die "Gateway не может быть пустым"

[[ "${MIKROTIK_PORT}" =~ ^[0-9]+$ ]] ||
    die "Некорректный SSH-порт: ${MIKROTIK_PORT}"

OUTPUT_FILE="$(make_absolute_path "${OUTPUT_FILE}")"
LISTS_DIR="$(make_absolute_path "${LISTS_DIR}")"

###############################################################################
# ПРОВЕРКА ОКРУЖЕНИЯ
###############################################################################

command -v python3 >/dev/null 2>&1 ||
    die "Не найден python3"

[[ -d "${LISTS_DIR}" ]] ||
    die "Каталог списков не найден: ${LISTS_DIR}"

shopt -s nullglob
LIST_FILES=("${LISTS_DIR}"/*.lst)
shopt -u nullglob

((${#LIST_FILES[@]} > 0)) ||
    die "В каталоге ${LISTS_DIR} нет файлов *.lst"

###############################################################################
# ГЕНЕРАЦИЯ КОМАНД ROUTEROS
###############################################################################

generate_routeros_script() {
    local output_file="$1"

    local list_file
    local list_name
    local comment
    local line
    local normalized
    local file_routes
    local line_number

    local total_files=0
    local total_routes=0

    : > "${output_file}"

    {
        printf '# Автоматически созданный файл маршрутов MikroTik\n'
        printf '# Gateway: %s\n' "${GATEWAY}"
        printf '# Таблица: %s\n' "${ROUTING_TABLE}"
        printf '# Дата создания: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '\n'

        printf ':put "=== Обновление автоматических маршрутов ==="\n'
        printf '\n'

        # Удаляем только маршруты, ранее созданные этим скриптом.
        printf '/ip/route/remove [find where comment~"^%s:"]\n' \
            "$(escape_routeros_string "${COMMENT_PREFIX}")"

        printf '\n'
    } >> "${output_file}"

    for list_file in "${LIST_FILES[@]}"; do
        list_name="$(basename "${list_file}" .lst)"

        [[ "${list_name}" =~ ^[a-zA-Z0-9._-]+$ ]] ||
            die "Недопустимое имя файла: ${list_file}"

        comment="${COMMENT_PREFIX}:${list_name}"
        file_routes=0
        line_number=0

        log "Обработка списка: ${list_name}"

        {
            printf '# ------------------------------------------------------------\n'
            printf '# Список: %s\n' "${list_name}"
            printf '# ------------------------------------------------------------\n'
        } >> "${output_file}"

        while IFS= read -r line || [[ -n "${line}" ]]; do
            ((line_number += 1))

            # Windows CRLF.
            line="${line//$'\r'/}"

            # Удаляем комментарий после #.
            line="${line%%#*}"

            # Удаляем пробелы и табуляции.
            line="${line//[[:space:]]/}"

            [[ -n "${line}" ]] || continue

            if ! normalized="$(validate_ipv4_prefix "${line}")"; then
                die "Некорректный адрес ${list_file}:${line_number}: ${line}"
            fi

            printf '/ip/route/add dst-address=%s gateway="%s" routing-table=%s distance=%s comment="%s"\n' \
                "${normalized}" \
                "$(escape_routeros_string "${GATEWAY}")" \
                "${ROUTING_TABLE}" \
                "${DISTANCE}" \
                "$(escape_routeros_string "${comment}")" \
                >> "${output_file}"

            ((file_routes += 1))
            ((total_routes += 1))
        done < "${list_file}"

        printf ':put "Загружен список %s: %d маршрутов"\n\n' \
            "$(escape_routeros_string "${list_name}")" \
            "${file_routes}" \
            >> "${output_file}"

        log "  маршрутов: ${file_routes}"

        ((total_files += 1))
    done

    printf ':put "=== Готово: списков %d, маршрутов %d ==="\n' \
        "${total_files}" \
        "${total_routes}" \
        >> "${output_file}"

    GENERATED_FILES="${total_files}"
    GENERATED_ROUTES="${total_routes}"
}

###############################################################################
# SSH
###############################################################################

ssh_available() {
    command -v ssh >/dev/null 2>&1 || return 1

    ssh \
        -p "${MIKROTIK_PORT}" \
        -o BatchMode=yes \
        -o ConnectTimeout=7 \
        -o ConnectionAttempts=1 \
        -o StrictHostKeyChecking=accept-new \
        "${MIKROTIK_USER}@${MIKROTIK_HOST}" \
        ':put "SSH_OK"' \
        2>/dev/null |
        grep -q 'SSH_OK'
}

apply_via_ssh() {
    local script_file="$1"

    log "Применение маршрутов через SSH..."
    log "MikroTik: ${MIKROTIK_USER}@${MIKROTIK_HOST}:${MIKROTIK_PORT}"

    ssh \
        -p "${MIKROTIK_PORT}" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        -o StrictHostKeyChecking=accept-new \
        "${MIKROTIK_USER}@${MIKROTIK_HOST}" \
        < "${script_file}"

    log "Маршруты успешно применены через SSH"
}

###############################################################################
# СОХРАНЕНИЕ RSC
###############################################################################

save_rsc_file() {
    local source_file="$1"

    mkdir -p "$(dirname "${OUTPUT_FILE}")"
    cp -f "${source_file}" "${OUTPUT_FILE}"

    log "Создан файл: ${OUTPUT_FILE}"
    log "Для импорта на MikroTik:"
    log "  /import file-name=$(basename "${OUTPUT_FILE}")"
}

###############################################################################
# ЗАПУСК
###############################################################################

TEMP_FILE="$(mktemp)"
trap 'rm -f "${TEMP_FILE}"' EXIT

generate_routeros_script "${TEMP_FILE}"

log "Обработано списков: ${GENERATED_FILES}"
log "Подготовлено маршрутов: ${GENERATED_ROUTES}"
log "Gateway: ${GATEWAY}"
log "Режим: ${MODE}"

case "${MODE}" in
    ssh)
        command -v ssh >/dev/null 2>&1 ||
            die "Не найден SSH-клиент"

        ssh_available ||
            die "SSH к MikroTik недоступен"

        apply_via_ssh "${TEMP_FILE}"
        ;;

    rsc)
        save_rsc_file "${TEMP_FILE}"
        ;;

    auto)
        if ssh_available; then
            log "SSH доступен"
            apply_via_ssh "${TEMP_FILE}"
        else
            warning "SSH к MikroTik недоступен"
            warning "Маршруты не применены автоматически"
            save_rsc_file "${TEMP_FILE}"
        fi
        ;;
esac