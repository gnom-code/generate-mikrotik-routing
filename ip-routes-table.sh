#!/usr/bin/env bash
set -Eeuo pipefail

###############################################################################
# MikroTik IP-only route generator
#
# Что делает:
# - читает IPv4/CIDR из каталога ./list;
# - обрабатывает только файлы БЕЗ точки в имени:
#     telegram      -> используется
#     telegram.lst  -> игнорируется
#     telegram.off  -> игнорируется
# - одиночный IP автоматически преобразует в /32;
# - удаляет дубли внутри списков;
# - генерирует ./routes.rsc с обычными /ip/route;
# - перед добавлением новых маршрутов удаляет только маршруты,
#   созданные этим скриптом по COMMENT_PREFIX;
# - ручные маршруты MikroTik не затрагивает.
#
# Настройка:
#   GATEWAY="10.10.0.1%wg3_vpn"
#
# Пример ./list/telegram:
#   91.108.4.0/22
#   149.154.160.0/20
#   8.8.8.8
#
# Запуск:
#   chmod +x update-routes.sh
#   ./update-routes.sh
#
# Импорт на MikroTik:
#   /import file-name=routes.rsc
###############################################################################

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LIST_DIR="${SCRIPT_DIR}/ip_list"
OUTPUT_FILE="${SCRIPT_DIR}/iproutes.rsc"

COMMENT_PREFIX="VPN-ROUTE"
GATEWAY="10.10.0.1%wg3_vpn"

log(){ printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die(){ printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

escape_ros() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//\$/\\\$}"
  printf '%s' "$s"
}

command -v python3 >/dev/null 2>&1 || die "Не найден python3"
mkdir -p "$LIST_DIR"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
ROUTES_TSV="${TMP_DIR}/routes.tsv"
: > "$ROUTES_TSV"

mapfile -t ACTIVE_FILES < <(
  find "$LIST_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
    | awk 'index($0, ".") == 0 && $0 ~ /^[A-Za-z0-9_-]+$/ {print}' \
    | sort -u
)

mapfile -t IGNORED_FILES < <(
  find "$LIST_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
    | awk 'index($0, ".") != 0 || $0 !~ /^[A-Za-z0-9_-]+$/ {print}' \
    | sort -u
)

((${#ACTIVE_FILES[@]} > 0)) || die "В $LIST_DIR нет активных файлов"

for service in "${ACTIVE_FILES[@]}"; do
  python3 - "$service" "${LIST_DIR}/${service}" >> "$ROUTES_TSV" <<'PY'
import ipaddress, sys
service, path = sys.argv[1], sys.argv[2]
seen = set()

with open(path, encoding="utf-8-sig") as f:
    for lineno, raw in enumerate(f, 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        try:
            net = ipaddress.ip_network(line if "/" in line else f"{line}/32", strict=False)
        except ValueError as e:
            raise SystemExit(f"{path}:{lineno}: некорректный IPv4/CIDR '{line}': {e}")
        if net.version != 4:
            raise SystemExit(f"{path}:{lineno}: IPv6 пока не поддерживается: '{line}'")
        seen.add(net.with_prefixlen)

for value in sorted(seen, key=lambda x: (int(ipaddress.ip_network(x).network_address), ipaddress.ip_network(x).prefixlen)):
    print(f"{service}\t{value}")
PY
done

sort -u -o "$ROUTES_TSV" "$ROUTES_TSV"

{
  printf '# AUTO GENERATED - MikroTik RouterOS v7\n\n'
  printf ':put "=== %s: start ==="\n' "$(escape_ros "$COMMENT_PREFIX")"
  printf '/ip/route/remove [find where comment~"^%s:"]\n' "$(escape_ros "$COMMENT_PREFIX")"

  while IFS=$'\t' read -r service network; do
    [[ -n "${service:-}" && -n "${network:-}" ]] || continue
    printf ':onerror e in={ /ip/route/add dst-address="%s" gateway="%s" comment="%s:%s" } do={ :put ("SKIP route %s: " . $e) }\n' \
      "$(escape_ros "$network")" \
      "$(escape_ros "$GATEWAY")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$service")" \
      "$(escape_ros "$network")"
  done < "$ROUTES_TSV"

  printf ':put "=== %s: done ==="\n' "$(escape_ros "$COMMENT_PREFIX")"
} > "$OUTPUT_FILE"

TOTAL_COUNT="$(wc -l < "$ROUTES_TSV" | tr -d ' ')"

log "Создан: $OUTPUT_FILE"
log "Gateway: $GATEWAY"
log "Активных списков: ${#ACTIVE_FILES[@]}"
log "Уникальных маршрутов: $TOTAL_COUNT"

if ((${#IGNORED_FILES[@]} > 0)); then
  log "Игнорируются в list: ${IGNORED_FILES[*]}"
fi

printf '\n'
for service in "${ACTIVE_FILES[@]}"; do
  count="$(awk -F '\t' -v s="$service" '$1 == s {c++} END {print c+0}' "$ROUTES_TSV")"
  printf '  %-16s ROUTES=%s\n' "$service" "$count"
done

printf '\nImport:\n  /import file-name=%s\n' "$(basename "$OUTPUT_FILE")"
