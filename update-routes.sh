#!/usr/bin/env bash
set -Eeuo pipefail

###############################################################################
# generate-mikrotik-routing
# RouterOS v7
###############################################################################

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

IP_LIST_DIR="${SCRIPT_DIR}/ip_list"
DOMAIN_LIST_DIR="${SCRIPT_DIR}/domain_list"

OUTPUT_FILE="${SCRIPT_DIR}/routes.rsc"
UNDO_FILE="${SCRIPT_DIR}/remove-route.rsc"

###############################################################################
# SETTINGS
###############################################################################

# Все созданные скриптом объекты получают этот префикс в comment.
COMMENT_PREFIX="VPN-WG"

# DNS, через который RouterOS будет резолвить domain_list.
DOMAIN_DNS="1.1.1.1"

# Через какой WG-профиль вести DOMAIN_DNS/32.
DNS_ROUTE_PROFILE="de"

# LAN interface-list для policy routing.
LAN_INTERFACE_LIST="LAN"

# Патчить существующие fasttrack-connection:
# connection-mark=no-mark
PATCH_FASTTRACK="yes"

# Создавать remove-route.rsc:
# yes / no
CREATE_UNDO_FILE="yes"

# remove-route.rsc удалит routing tables из PROFILE_TABLE по имени.
# Оставляй yes, если via_de/via_fi выделены именно под этот проект.
UNDO_REMOVE_ROUTING_TABLES="yes"

# FastTrack создаётся НЕ этим скриптом, а только изменяется.
# "yes" сбросит connection-mark у fasttrack в пустое значение при rollback.
# Если до проекта FastTrack имел собственный connection-mark — поставь "no".
UNDO_RESET_FASTTRACK="yes"

# V2Fly attributes, которые нужно исключить из итогового списка.
# Например:
# DOMAIN_EXCLUDE_ATTRS=("ads" "telemetry")
DOMAIN_EXCLUDE_ATTRS=()

###############################################################################
# WG PROFILES
###############################################################################

declare -A PROFILE_GATEWAY=(
  [de]="10.10.0.1%wg3_vpn"
  # [fi]="10.20.0.1%wg4_vpn"
)

declare -A PROFILE_TABLE=(
  [de]="vpn_de_wg"
  # [fi]="vpn_fi_wg"
)

###############################################################################
# ACTIVE SERVICES
#
# Только сервисы из SERVICE_PROFILE являются самостоятельными маршрутами.
#
# Файлы domain_list/*, на которые ссылаются include:, НЕ нужно добавлять
# в SERVICE_PROFILE. Они автоматически используются как dependencies.
#
# Пример:
#
# domain_list/youtube:
#   include:google
#
# domain_list/google:
#   google.com
#
# Достаточно:
#   [youtube]="de"
#
# [google]="de" нужен только если google должен быть самостоятельным сервисом.
###############################################################################

declare -A SERVICE_PROFILE=(
  [anthropic]="de"
  [cloudflare]="de"
  [discord]="de"
  [instagram]="de"
  [openai]="de"
  [other]="de"
  [pornhub]="de"
  [xhamster]="de"
  [telegram]="de"
  [youtube]="de"

  # [meta]="de"
  # [google]="de"
)

###############################################################################
# HELPERS
###############################################################################

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
  printf 'ОШИБКА: %s\n' "$*" >&2
  exit 1
}

escape_ros() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  # RouterOS использует $ для подстановки переменных даже внутри строк.
  # В regex якорь конца строки должен попасть в .rsc как \$.
  s="${s//\$/\\\$}"
  printf '%s' "$s"
}

service_list_name() {
  printf 'VPN_%s' "$1"
}

connection_mark_name() {
  printf 'VPN_CONN_%s' "$1"
}

wg_interface_from_gateway() {
  local g="$1"
  [[ "$g" == *%* ]] || die "Gateway '$g' должен иметь вид IP%interface"
  printf '%s' "${g#*%}"
}

###############################################################################
# PRECHECK
###############################################################################

command -v python3 >/dev/null 2>&1 || die "Не найден python3"

mkdir -p "$IP_LIST_DIR" "$DOMAIN_LIST_DIR"

declare -A ACTIVE_SERVICES=()

for service in "${!SERVICE_PROFILE[@]}"; do
  profile="${SERVICE_PROFILE[$service]}"

  [[ -n "${PROFILE_GATEWAY[$profile]:-}" ]] ||
    die "Нет PROFILE_GATEWAY[$profile] для $service"

  [[ -n "${PROFILE_TABLE[$profile]:-}" ]] ||
    die "Нет PROFILE_TABLE[$profile] для $service"

  ACTIVE_SERVICES["$service"]=1
done

[[ -n "${PROFILE_GATEWAY[$DNS_ROUTE_PROFILE]:-}" ]] ||
  die "Нет PROFILE_GATEWAY[$DNS_ROUTE_PROFILE]"

[[ -n "${PROFILE_TABLE[$DNS_ROUTE_PROFILE]:-}" ]] ||
  die "Нет PROFILE_TABLE[$DNS_ROUTE_PROFILE]"

((${#ACTIVE_SERVICES[@]} > 0)) || die "SERVICE_PROFILE пуст"

###############################################################################
# TEMP FILES
###############################################################################

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

IP_TSV="${TMP_DIR}/ip.tsv"
DOMAIN_TSV="${TMP_DIR}/domain.tsv"
DOMAIN_DEPENDENCIES="${TMP_DIR}/domain_dependencies.tsv"
USED_PROFILES_FILE="${TMP_DIR}/profiles.txt"
WG_INTERFACES_FILE="${TMP_DIR}/wg_interfaces.txt"

: > "$IP_TSV"
: > "$DOMAIN_TSV"
: > "$DOMAIN_DEPENDENCIES"
: > "$USED_PROFILES_FILE"
: > "$WG_INTERFACES_FILE"

###############################################################################
# IP LISTS
#
# Только сервисы из SERVICE_PROFILE.
# Дедупликация после нормализации IPv4/CIDR.
###############################################################################

for service in $(printf '%s\n' "${!ACTIVE_SERVICES[@]}" | sort); do
  file="${IP_LIST_DIR}/${service}"
  [[ -f "$file" ]] || continue

  python3 - "$service" "$file" >> "$IP_TSV" <<'PY'
import ipaddress
import sys

service, path = sys.argv[1], sys.argv[2]
seen = set()

with open(path, encoding="utf-8-sig") as f:
    for lineno, raw in enumerate(f, 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue

        try:
            net = ipaddress.ip_network(
                line if "/" in line else f"{line}/32",
                strict=False
            )
        except ValueError as e:
            raise SystemExit(
                f"{path}:{lineno}: некорректный IPv4/CIDR '{line}': {e}"
            )

        if net.version != 4:
            raise SystemExit(
                f"{path}:{lineno}: IPv6 пока не поддерживается: '{line}'"
            )

        seen.add(net.with_prefixlen)

for value in sorted(
    seen,
    key=lambda x: (
        int(ipaddress.ip_network(x).network_address),
        ipaddress.ip_network(x).prefixlen
    )
):
    print(f"{service}\t{value}")
PY
done

sort -u -o "$IP_TSV" "$IP_TSV"

###############################################################################
# DOMAIN LISTS / V2FLY
#
# Поддерживается:
#   example.com
#   domain:example.com
#   full:api.example.com
#   keyword:example
#   regexp:^...$
#   include:google
#   include:google @ads @-cn
#   example.com @ads
#   example.com &some-list
#
# ВАЖНО:
# &target в V2Fly является affiliation конкретного domain rule.
# Это НЕ alias для include.
#
# Все файлы dependency хранятся обычными именами БЕЗ .off.
# Наличие файла в domain_list НЕ делает его активным сервисом.
# Активность задаёт только SERVICE_PROFILE.
###############################################################################

EXCLUDE_ATTRS_CSV=""
if ((${#DOMAIN_EXCLUDE_ATTRS[@]} > 0)); then
  EXCLUDE_ATTRS_CSV="$(IFS=,; echo "${DOMAIN_EXCLUDE_ATTRS[*]}")"
fi

ROOT_SERVICES_CSV="$(
  printf '%s\n' "${!ACTIVE_SERVICES[@]}" | sort | paste -sd, -
)"

python3 - \
  "$DOMAIN_LIST_DIR" \
  "$ROOT_SERVICES_CSV" \
  "$EXCLUDE_ATTRS_CSV" \
  "$DOMAIN_DEPENDENCIES" \
  > "$DOMAIN_TSV" <<'PY'
from __future__ import annotations

import os
import re
import sys
from dataclasses import dataclass, field
from typing import Dict, List, Set, Tuple

base_dir = sys.argv[1]
root_services = [x for x in sys.argv[2].split(",") if x]
exclude_attrs = {x.lower() for x in sys.argv[3].split(",") if x}
dependency_report = sys.argv[4]

DOMAIN_RE = re.compile(
    r"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    r"(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*)$",
    re.I,
)

SITE_RE = re.compile(r"^[A-Za-z0-9_!+.-]+$")


@dataclass(frozen=True)
class Entry:
    kind: str
    value: str
    attrs: frozenset[str] = field(default_factory=frozenset)


@dataclass(frozen=True)
class Inclusion:
    source: str
    must: frozenset[str] = field(default_factory=frozenset)
    ban: frozenset[str] = field(default_factory=frozenset)


def strip_comment(s: str) -> str:
    return s.split("#", 1)[0].strip()


def normalize_domain(value: str, source: str, lineno: int) -> str:
    d = value.strip().lower().rstrip(".")

    if d.startswith("*."):
        d = d[2:]

    # V2Fly допускает single-label domains/TLD, например "youtube".
    if not d or not DOMAIN_RE.fullmatch(d):
        raise ValueError(
            f"{source}:{lineno}: некорректный domain: '{value}'"
        )

    return d


def normalize_site(value: str, source: str, lineno: int) -> str:
    name = value.strip()
    if not name or not SITE_RE.fullmatch(name):
        raise ValueError(
            f"{source}:{lineno}: некорректное имя списка: '{value}'"
        )
    return name


def regex_for_keyword(value: str) -> str:
    # V2Fly keyword = substring match.
    return ".*" + re.escape(value.lower()) + ".*"


def adapt_regexp(value: str) -> str:
    # Базовая адаптация Go/RE2 shorthand к RouterOS DNS regexp.
    # RouterOS DNS regexp не принимает POSIX-классы вида [[:space:]].
    #
    # DNS-имя по определению не содержит whitespace, поэтому:
    #   \S  -> .        (любой символ DNS-имени)
    #   \s  -> [ ]      (практически никогда не совпадёт с DNS hostname)
    #
    # Остальные shorthand заменяем простыми character classes.
    value = value.replace(r"\d", "[0-9]")
    value = value.replace(r"\D", "[^0-9]")
    value = value.replace(r"\w", "[a-z0-9_]")
    value = value.replace(r"\W", "[^a-z0-9_]")
    value = value.replace(r"\s", "[ ]")
    value = value.replace(r"\S", ".")
    return value.lower()


def parse_domain_rule(
    line: str,
    source: str,
    lineno: int,
) -> Tuple[Entry, List[str]]:
    parts = line.split()
    if not parts:
        raise ValueError(f"{source}:{lineno}: пустое правило")

    rule = parts[0]
    attrs: Set[str] = set()
    affiliations: List[str] = []

    for part in parts[1:]:
        if part.startswith("@") and len(part) > 1:
            attrs.add(part[1:].lower())
        elif part.startswith("&") and len(part) > 1:
            affiliations.append(
                normalize_site(part[1:], source, lineno)
            )
        else:
            raise ValueError(
                f"{source}:{lineno}: неизвестное поле '{part}'"
            )

    if rule.startswith("domain:"):
        kind = "domain"
        value = normalize_domain(rule[7:], source, lineno)

    elif rule.startswith("full:"):
        kind = "full"
        value = normalize_domain(rule[5:], source, lineno)

    elif rule.startswith("keyword:"):
        keyword = rule[8:].strip()
        if not keyword:
            raise ValueError(f"{source}:{lineno}: пустой keyword")
        kind = "regexp"
        value = regex_for_keyword(keyword)

    elif rule.startswith("regexp:"):
        regexp = rule[7:].strip()
        if not regexp:
            raise ValueError(f"{source}:{lineno}: пустой regexp")
        kind = "regexp"
        value = adapt_regexp(regexp)

    else:
        kind = "domain"
        value = normalize_domain(rule, source, lineno)

    return Entry(kind, value, frozenset(attrs)), affiliations


def parse_include(
    line: str,
    source: str,
    lineno: int,
) -> Inclusion:
    parts = line.split()
    target = parts[0][len("include:"):]
    target = normalize_site(target, source, lineno)

    must: Set[str] = set()
    ban: Set[str] = set()

    for part in parts[1:]:
        if not part.startswith("@") or len(part) <= 1:
            raise ValueError(
                f"{source}:{lineno}: include принимает только @attributes"
            )

        attr = part[1:].lower()
        if attr.startswith("-"):
            if len(attr) == 1:
                raise ValueError(
                    f"{source}:{lineno}: пустой отрицательный attribute"
                )
            ban.add(attr[1:])
        else:
            must.add(attr)

    return Inclusion(
        source=target,
        must=frozenset(must),
        ban=frozenset(ban),
    )


# Все списки строим сразу, чтобы affiliation &target работал корректно:
# rule в одном файле может добавить запись в другой список.
direct_entries: Dict[str, List[Entry]] = {}
inclusions: Dict[str, List[Inclusion]] = {}
known_files: Set[str] = set()

for filename in sorted(os.listdir(base_dir)):
    path = os.path.join(base_dir, filename)

    if not os.path.isfile(path):
        continue

    # Файлы с расширением/точкой считаем отключёнными/служебными.
    if "." in filename:
        continue

    known_files.add(filename)
    direct_entries.setdefault(filename, [])
    inclusions.setdefault(filename, [])

    with open(path, encoding="utf-8-sig") as f:
        for lineno, raw in enumerate(f, 1):
            line = strip_comment(raw)
            if not line:
                continue

            if line.startswith("include:"):
                inclusions[filename].append(
                    parse_include(line, path, lineno)
                )
                continue

            entry, affs = parse_domain_rule(line, path, lineno)
            direct_entries[filename].append(entry)

            # V2Fly affiliation: добавить ЭТО правило также в target list.
            for target in affs:
                direct_entries.setdefault(target, []).append(entry)
                inclusions.setdefault(target, [])


memo: Dict[str, Tuple[Entry, ...]] = {}


def resolve(name: str, stack: Tuple[str, ...] = ()) -> Tuple[Entry, ...]:
    if name in memo:
        return memo[name]

    if name in stack:
        raise ValueError(
            "циклический include: " + " -> ".join(stack + (name,))
        )

    # Список может существовать только как affiliation target
    # и не иметь собственного файла — это допустимо.
    if name not in direct_entries and name not in inclusions:
        raise FileNotFoundError(
            f"не найден dependency domain_list/{name}"
        )

    result: List[Entry] = list(direct_entries.get(name, []))
    next_stack = stack + (name,)

    for inc in inclusions.get(name, []):
        child_entries = resolve(inc.source, next_stack)

        for entry in child_entries:
            if inc.must and not inc.must.issubset(entry.attrs):
                continue
            if inc.ban and entry.attrs.intersection(inc.ban):
                continue
            result.append(entry)

    # На этом уровне сохраняем attrs, т.к. они могут понадобиться
    # родительскому include-фильтру.
    unique = sorted(
        set(result),
        key=lambda e: (e.kind, e.value, tuple(sorted(e.attrs))),
    )
    memo[name] = tuple(unique)
    return memo[name]


dependencies: Set[Tuple[str, str]] = set()


def collect_dependencies(root: str) -> None:
    seen: Set[str] = set()

    def walk(name: str) -> None:
        if name in seen:
            return
        seen.add(name)

        for inc in inclusions.get(name, []):
            dependencies.add((root, inc.source))
            walk(inc.source)

    walk(root)


output: List[Tuple[str, str, str]] = []

for root in root_services:
    # Domain root может отсутствовать, если сервис только IP-based.
    # Но если есть affiliation target без файла, resolve сможет его собрать.
    if (
        root not in known_files
        and root not in direct_entries
        and root not in inclusions
    ):
        continue

    collect_dependencies(root)

    rules = resolve(root)

    # Глобальный фильтр attrs.
    filtered = [
        e for e in rules
        if not e.attrs.intersection(exclude_attrs)
    ]

    # Для RouterOS attrs уже не нужны.
    # Дедупликация конечных правил по kind/value.
    final = sorted({(e.kind, e.value) for e in filtered})

    for kind, value in final:
        output.append((root, kind, value))

for root, kind, value in sorted(set(output)):
    print(f"{root}\t{kind}\t{value}")

with open(dependency_report, "w", encoding="utf-8") as f:
    for root, dep in sorted(dependencies):
        f.write(f"{root}\t{dep}\n")
PY

sort -u -o "$DOMAIN_TSV" "$DOMAIN_TSV"

###############################################################################
# CHECK ACTIVE SERVICES
###############################################################################

for service in $(printf '%s\n' "${!ACTIVE_SERVICES[@]}" | sort); do
  has_ip="no"
  has_domain="no"

  if grep -q "^${service}"$'\t' "$IP_TSV" 2>/dev/null; then
    has_ip="yes"
  fi

  if grep -q "^${service}"$'\t' "$DOMAIN_TSV" 2>/dev/null; then
    has_domain="yes"
  fi

  if [[ "$has_ip" == "no" && "$has_domain" == "no" ]]; then
    die "Активный сервис '$service' не дал ни IP-, ни domain-правил"
  fi
done

###############################################################################
# USED PROFILES + WG INTERFACES
###############################################################################

for service in "${!ACTIVE_SERVICES[@]}"; do
  printf '%s\n' "${SERVICE_PROFILE[$service]}" >> "$USED_PROFILES_FILE"
done

printf '%s\n' "$DNS_ROUTE_PROFILE" >> "$USED_PROFILES_FILE"
sort -u -o "$USED_PROFILES_FILE" "$USED_PROFILES_FILE"

while IFS= read -r profile; do
  [[ -n "$profile" ]] || continue
  wg_interface_from_gateway "${PROFILE_GATEWAY[$profile]}"
  printf '\n'
done < "$USED_PROFILES_FILE" \
  | sed '/^$/d' \
  | sort -u \
  > "$WG_INTERFACES_FILE"

###############################################################################
# GENERATE routes.rsc
###############################################################################

TMP_RSC="${TMP_DIR}/routes.rsc"

{
  printf '# ============================================================\n'
  printf '# AUTO GENERATED - MikroTik RouterOS v7\n'
  printf '# Generated: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  printf '# Prefix: %s\n' "$COMMENT_PREFIX"
  printf '# ============================================================\n\n'

  printf ':put "=== %s: start ==="\n\n' "$(escape_ros "$COMMENT_PREFIX")"

  ###########################################################################
  # CLEANUP PREVIOUS GENERATED OBJECTS
  ###########################################################################

  printf '# Cleanup previous generated objects\n'

  printf '/ip/firewall/mangle/remove [find where comment~"^%s:"]\n' \
    "$(escape_ros "$COMMENT_PREFIX")"

  printf '/ip/firewall/nat/remove [find where comment~"^%s:"]\n' \
    "$(escape_ros "$COMMENT_PREFIX")"

  printf '/ip/firewall/address-list/remove [find where comment~"^%s:IP:"]\n' \
    "$(escape_ros "$COMMENT_PREFIX")"

  printf '/ip/dns/static/remove [find where comment~"^%s:DOMAIN:"]\n' \
    "$(escape_ros "$COMMENT_PREFIX")"

  printf '/ip/route/remove [find where comment~"^%s:ROUTE:"]\n' \
    "$(escape_ros "$COMMENT_PREFIX")"

  printf '/ip/dns/cache/flush\n\n'

  ###########################################################################
  # ROUTING TABLES + DEFAULT ROUTES
  ###########################################################################

  printf '# Routing tables and WG default routes\n'

  while IFS= read -r profile; do
    [[ -n "$profile" ]] || continue

    table="${PROFILE_TABLE[$profile]}"
    gateway="${PROFILE_GATEWAY[$profile]}"

    printf ':if ([:len [/routing/table/find where name="%s"]] = 0) do={ /routing/table/add name="%s" fib }\n' \
      "$(escape_ros "$table")" \
      "$(escape_ros "$table")"

    printf '/ip/route/add dst-address=0.0.0.0/0 gateway="%s" routing-table="%s" distance=1 comment="%s:ROUTE:TABLE:%s"\n' \
      "$(escape_ros "$gateway")" \
      "$(escape_ros "$table")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$profile")"

  done < "$USED_PROFILES_FILE"

  printf '\n'

  ###########################################################################
  # DNS ROUTE
  ###########################################################################

  dns_gateway="${PROFILE_GATEWAY[$DNS_ROUTE_PROFILE]}"

  printf '# DNS route through WG; main default remains fallback\n'

  printf '/ip/route/add dst-address=%s/32 gateway="%s" routing-table=main distance=1 check-gateway=ping comment="%s:ROUTE:DNS"\n\n' \
    "$(escape_ros "$DOMAIN_DNS")" \
    "$(escape_ros "$dns_gateway")" \
    "$(escape_ros "$COMMENT_PREFIX")"

  ###########################################################################
  # NAT
  ###########################################################################

  printf '# NAT for WG interfaces\n'

  while IFS= read -r iface; do
    [[ -n "$iface" ]] || continue

    # Если аналогичный ручной masquerade уже существует — не дублируем его.
    printf ':if ([:len [/ip/firewall/nat/find where chain=srcnat and out-interface="%s" and action=masquerade]] = 0) do={ /ip/firewall/nat/add chain=srcnat out-interface="%s" action=masquerade comment="%s:NAT:%s" }\n' \
      "$(escape_ros "$iface")" \
      "$(escape_ros "$iface")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$iface")"

  done < "$WG_INTERFACES_FILE"

  printf '\n'

  ###########################################################################
  # STATIC IP LISTS
  ###########################################################################

  printf '# Static IP/CIDR address-lists\n'

  while IFS=$'\t' read -r service address; do
    [[ -n "${service:-}" && -n "${address:-}" ]] || continue

    list_name="$(service_list_name "$service")"

    # Двойная защита:
    # 1. генератор уже удалил дубли;
    # 2. RouterOS onerror не даст импорту остановиться,
    #    если такая запись уже существует вручную/динамически.
    printf ':onerror e in={ /ip/firewall/address-list/add list="%s" address="%s" comment="%s:IP:%s" } do={ :put ("SKIP address-list %s %s: " . $e) }\n' \
      "$(escape_ros "$list_name")" \
      "$(escape_ros "$address")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$service")" \
      "$(escape_ros "$list_name")" \
      "$(escape_ros "$address")"

  done < "$IP_TSV"

  printf '\n'

  ###########################################################################
  # DNS STATIC
  ###########################################################################

  printf '# DNS static FWD -> dynamic address-list\n'

  while IFS=$'\t' read -r service kind value; do
    [[ -n "${service:-}" && -n "${kind:-}" && -n "${value:-}" ]] || continue

    list_name="$(service_list_name "$service")"

    case "$kind" in
      domain)
        printf ':if ([:len [/ip/dns/static/find where name="%s"]] = 0) do={ /ip/dns/static/add name="%s" type=FWD forward-to="%s" match-subdomain=yes address-list="%s" comment="%s:DOMAIN:%s" } else={ :put "WARNING: SKIP DNS name=%s already exists" }
' \
          "$(escape_ros "$value")" \
          "$(escape_ros "$value")" \
          "$(escape_ros "$DOMAIN_DNS")" \
          "$(escape_ros "$list_name")" \
          "$(escape_ros "$COMMENT_PREFIX")" \
          "$(escape_ros "$service")" \
          "$(escape_ros "$value")"
        ;;

      full)
        printf ':if ([:len [/ip/dns/static/find where name="%s"]] = 0) do={ /ip/dns/static/add name="%s" type=FWD forward-to="%s" match-subdomain=no address-list="%s" comment="%s:DOMAIN:%s" } else={ :put "WARNING: SKIP DNS name=%s already exists" }
' \
          "$(escape_ros "$value")" \
          "$(escape_ros "$value")" \
          "$(escape_ros "$DOMAIN_DNS")" \
          "$(escape_ros "$list_name")" \
          "$(escape_ros "$COMMENT_PREFIX")" \
          "$(escape_ros "$service")" \
          "$(escape_ros "$value")"
        ;;

      regexp)
        printf ':if ([:len [/ip/dns/static/find where regexp="%s"]] = 0) do={ /ip/dns/static/add regexp="%s" type=FWD forward-to="%s" address-list="%s" comment="%s:DOMAIN:%s" } else={ :put "WARNING: SKIP DNS regexp=%s already exists" }
' \
          "$(escape_ros "$value")" \
          "$(escape_ros "$value")" \
          "$(escape_ros "$DOMAIN_DNS")" \
          "$(escape_ros "$list_name")" \
          "$(escape_ros "$COMMENT_PREFIX")" \
          "$(escape_ros "$service")" \
          "$(escape_ros "$value")"
        ;;

      *)
        die "Неизвестный domain kind: $kind"
        ;;
    esac

  done < "$DOMAIN_TSV"

  printf '\n'

  ###########################################################################
  # MANGLE
  ###########################################################################

  printf '# Mangle: destination list -> connection mark\n'

  for service in $(printf '%s\n' "${!ACTIVE_SERVICES[@]}" | sort); do
    profile="${SERVICE_PROFILE[$service]}"
    list_name="$(service_list_name "$service")"
    conn_mark="$(connection_mark_name "$profile")"

    printf '/ip/firewall/mangle/add chain=prerouting in-interface-list="%s" dst-address-list="%s" connection-mark=no-mark action=mark-connection new-connection-mark="%s" passthrough=yes comment="%s:MANGLE:SERVICE:%s"\n' \
      "$(escape_ros "$LAN_INTERFACE_LIST")" \
      "$(escape_ros "$list_name")" \
      "$(escape_ros "$conn_mark")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$service")"

  done

  printf '\n# Mangle: connection mark -> routing mark\n'

  while IFS= read -r profile; do
    [[ -n "$profile" ]] || continue

    table="${PROFILE_TABLE[$profile]}"
    conn_mark="$(connection_mark_name "$profile")"

    printf '/ip/firewall/mangle/add chain=prerouting in-interface-list="%s" connection-mark="%s" dst-address-type=!local action=mark-routing new-routing-mark="%s" passthrough=no comment="%s:MANGLE:ROUTE:%s"\n' \
      "$(escape_ros "$LAN_INTERFACE_LIST")" \
      "$(escape_ros "$conn_mark")" \
      "$(escape_ros "$table")" \
      "$(escape_ros "$COMMENT_PREFIX")" \
      "$(escape_ros "$profile")"

  done < "$USED_PROFILES_FILE"

  printf '\n'

  ###########################################################################
  # FASTTRACK
  ###########################################################################

  if [[ "$PATCH_FASTTRACK" == "yes" ]]; then
    printf '# Exclude marked VPN connections from FastTrack\n'
    printf ':foreach i in=[/ip/firewall/filter/find where action=fasttrack-connection] do={ /ip/firewall/filter/set $i connection-mark=no-mark }\n\n'
  fi

  ###########################################################################
  # DIAGNOSTICS
  ###########################################################################

  printf ':if ([/ip/dns/get allow-remote-requests] = false) do={ :put "WARNING: set /ip/dns allow-remote-requests=yes" }\n'

  printf ':if ([:len [/interface/list/find where name="%s"]] = 0) do={ :put "WARNING: interface-list %s not found" }\n' \
    "$(escape_ros "$LAN_INTERFACE_LIST")" \
    "$(escape_ros "$LAN_INTERFACE_LIST")"

  printf '\n:put "=== %s: done ==="\n' "$(escape_ros "$COMMENT_PREFIX")"

} > "$TMP_RSC"

mv "$TMP_RSC" "$OUTPUT_FILE"

###############################################################################
# GENERATE remove-route.rsc
###############################################################################

if [[ "$CREATE_UNDO_FILE" == "yes" ]]; then
  TMP_UNDO="${TMP_DIR}/remove-route.rsc"

  {
    printf '# ============================================================\n'
    printf '# AUTO GENERATED ROLLBACK\n'
    printf '# Removes configuration generated by update-routes.sh\n'
    printf '# Prefix: %s\n' "$COMMENT_PREFIX"
    printf '# ============================================================\n\n'

    printf ':put "=== %s rollback: start ==="\n\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    # Удаляем всё созданное скриптом и имеющее COMMENT_PREFIX.
    printf '/ip/firewall/mangle/remove [find where comment~"^%s:"]\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    printf '/ip/firewall/nat/remove [find where comment~"^%s:"]\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    printf '/ip/firewall/address-list/remove [find where comment~"^%s:"]\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    printf '/ip/dns/static/remove [find where comment~"^%s:"]\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    printf '/ip/route/remove [find where comment~"^%s:"]\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

    printf '/ip/dns/cache/flush\n\n'

    # FastTrack существовал до проекта; скрипт его только изменяет.
    if [[ "$PATCH_FASTTRACK" == "yes" && "$UNDO_RESET_FASTTRACK" == "yes" ]]; then
      printf '# Restore FastTrack connection-mark to empty value\n'
      printf ':foreach i in=[/ip/firewall/filter/find where action=fasttrack-connection] do={ /ip/firewall/filter/set $i connection-mark="" }\n\n'
    fi

    # /routing/table не поддерживает comment, поэтому удалить можно только по имени.
    if [[ "$UNDO_REMOVE_ROUTING_TABLES" == "yes" ]]; then
      printf '# Remove project routing tables by name\n'

      while IFS= read -r profile; do
        [[ -n "$profile" ]] || continue
        table="${PROFILE_TABLE[$profile]}"

        printf ':if ([:len [/routing/table/find where name="%s"]] > 0) do={ /routing/table/remove [find where name="%s"] }\n' \
          "$(escape_ros "$table")" \
          "$(escape_ros "$table")"

      done < "$USED_PROFILES_FILE"

      printf '\n'
    fi

    printf ':put "=== %s rollback: done ==="\n' \
      "$(escape_ros "$COMMENT_PREFIX")"

  } > "$TMP_UNDO"

  mv "$TMP_UNDO" "$UNDO_FILE"
else
  rm -f "$UNDO_FILE"
fi

###############################################################################
# REPORT: ignored files
###############################################################################

mapfile -t IGNORED_IP_FILES < <(
  find "$IP_LIST_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
    | awk 'index($0, ".") != 0 {print}' \
    | sort -u
)

mapfile -t IGNORED_DOMAIN_FILES < <(
  find "$DOMAIN_LIST_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
    | awk 'index($0, ".") != 0 {print}' \
    | sort -u
)

###############################################################################
# SUMMARY
###############################################################################

IP_COUNT="$(wc -l < "$IP_TSV" | tr -d ' ')"
DOMAIN_COUNT="$(wc -l < "$DOMAIN_TSV" | tr -d ' ')"

log "Создан: $OUTPUT_FILE"

if [[ "$CREATE_UNDO_FILE" == "yes" ]]; then
  log "Создан rollback: $UNDO_FILE"
fi

log "Активных services: ${#ACTIVE_SERVICES[@]}"
log "Уникальных IP/CIDR: $IP_COUNT"
log "Уникальных domain rules: $DOMAIN_COUNT"

if ((${#IGNORED_IP_FILES[@]} > 0)); then
  log "Игнорируются в ip_list: ${IGNORED_IP_FILES[*]}"
fi

if ((${#IGNORED_DOMAIN_FILES[@]} > 0)); then
  log "Игнорируются в domain_list: ${IGNORED_DOMAIN_FILES[*]}"
fi

if [[ -s "$DOMAIN_DEPENDENCIES" ]]; then
  log "Domain include dependencies:"
  awk -F '\t' '{printf "  %s <- %s\n", $1, $2}' "$DOMAIN_DEPENDENCIES" >&2
fi

printf '\n'

for service in $(printf '%s\n' "${!ACTIVE_SERVICES[@]}" | sort); do
  profile="${SERVICE_PROFILE[$service]}"

  ip_count="$(
    awk -F '\t' -v s="$service" '$1 == s {c++} END {print c+0}' "$IP_TSV"
  )"

  domain_count="$(
    awk -F '\t' -v s="$service" '$1 == s {c++} END {print c+0}' "$DOMAIN_TSV"
  )"

  printf '  %-16s -> %-8s IP=%-5s DOMAIN=%s\n' \
    "$service" \
    "$profile" \
    "$ip_count" \
    "$domain_count"
done

printf '\nImport:\n'
printf '  /import file-name=%s\n' "$(basename "$OUTPUT_FILE")"

if [[ "$CREATE_UNDO_FILE" == "yes" ]]; then
  printf '\nRollback:\n'
  printf '  /import file-name=%s\n' "$(basename "$UNDO_FILE")"
fi
