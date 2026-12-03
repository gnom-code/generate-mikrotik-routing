# generate-mikrotik-routing

Генератор конфигурации для **MikroTik RouterOS v7**.

Скрипт строит выборочную маршрутизацию IP и доменов через один или несколько WireGuard-туннелей.

## Структура

```text
.
├── update-routes.sh
├── routes.rsc
├── remove-route.rsc
├── ip_list/
│   ├── telegram
│   └── openai
└── domain_list/
    ├── youtube
    ├── google
    ├── cloudflare
    ├── cloudflare-cn
    └── openai
```

## Главный принцип

**Активные сервисы определяются только `SERVICE_PROFILE`.**

```bash
declare -A SERVICE_PROFILE=(
  [telegram]="de"
  [openai]="de"
  [youtube]="de"
)
```

Файл может лежать в `domain_list/` без записи в `SERVICE_PROFILE` — тогда он не создаёт отдельный маршрут и может использоваться как dependency через `include:`.

Пример:

```text
domain_list/youtube:
include:google
youtube.com
googlevideo.com
```

```text
domain_list/google:
google.com
googleapis.com
```

Достаточно:

```bash
[youtube]="de"
```

`google` автоматически попадёт в `VPN_youtube`. Отдельного `VPN_google` не будет.

Если Google нужен ещё и самостоятельно:

```bash
[google]="de"
```

## V2Fly domain-list-community

Поддерживается формат файлов из:

```text
https://github.com/v2fly/domain-list-community/tree/master/data
```

Поддерживаются:

```text
example.com
domain:example.com
full:api.example.com
keyword:example
regexp:^...$
include:google
include:google @ads @-cn
example.com @ads
example.com &another-list
```

### `include:`

```text
include:google
```

полностью включает список `domain_list/google`.

```text
include:google @ads
```

включает только правила с `@ads`.

```text
include:google @ads @-cn
```

включает правила с `@ads`, но без `@cn`.

### `&affiliation`

В V2Fly `&` относится к конкретному правилу:

```text
example.com &another-list
```

Это добавит `example.com` также в логический список `another-list`.

`&` не является заменой `include:`.

### Атрибуты

Например:

```text
ads.youtube.com @ads
```

По умолчанию правило используется.

Можно глобально исключить атрибуты:

```bash
DOMAIN_EXCLUDE_ATTRS=("ads" "telemetry")
```

## IP-списки

Файлы из `ip_list/` содержат IPv4/CIDR:

```text
91.108.4.0/22
149.154.160.0/20
8.8.8.8
```

Одиночный IPv4 автоматически становится `/32`.

Создаётся:

```text
VPN_<service>
```

Например:

```text
VPN_telegram
```

Дубли IP/CIDR удаляются автоматически после нормализации.

## Доменные правила

Обычный домен:

```text
youtube.com
```

создаётся как DNS FWD с:

```text
match-subdomain=yes
address-list=VPN_youtube
```

`full:` создаётся с:

```text
match-subdomain=no
```

DNS-ответы динамически попадают в `VPN_<service>`.

Клиенты должны использовать MikroTik как DNS.

```routeros
/ip/dns/set allow-remote-requests=yes
```

## WireGuard

Профили:

```bash
declare -A PROFILE_GATEWAY=(
  [de]="10.10.0.1%wg3_vpn"
  [fi]="10.20.0.1%wg4_vpn"
)

declare -A PROFILE_TABLE=(
  [de]="via_de"
  [fi]="via_fi"
)
```

Пример распределения:

```bash
declare -A SERVICE_PROFILE=(
  [telegram]="de"
  [openai]="de"
  [youtube]="fi"
)
```

## DNS

```bash
DOMAIN_DNS="1.1.1.1"
DNS_ROUTE_PROFILE="de"
```

Для DNS создаётся маршрут `/32` через выбранный WG:

```text
1.1.1.1/32 -> WG
```

с `check-gateway=ping`.

При недоступности WG остаётся обычный default route из `main`.

## Маршрутизация

Схема:

```text
DNS/IP list
   ↓
VPN_<service>
   ↓
connection-mark
   ↓
routing-mark
   ↓
via_de / via_fi
   ↓
WireGuard
```

## NAT

Для используемых WG-интерфейсов создаётся:

```routeros
chain=srcnat
out-interface=wg3_vpn
action=masquerade
```

Если аналогичный ручной masquerade уже существует, скрипт его не дублирует.

## FastTrack

При:

```bash
PATCH_FASTTRACK="yes"
```

существующим FastTrack-правилам задаётся:

```text
connection-mark=no-mark
```

VPN-marked соединения не FastTrack'ятся.

## Дедупликация

Скрипт удаляет дубли:

- IPv4/CIDR;
- обычных доменов;
- `full:`;
- `regexp:`;
- результатов после раскрытия `include:`;
- результатов affiliations.

Дополнительно `routes.rsc` проверяет существование address-list/DNS записей перед `add`, поэтому импорт не должен падать на:

```text
already have such entry
```

## Генерация

```bash
chmod +x update-routes.sh
./update-routes.sh
```

Создаются:

```text
routes.rsc
remove-route.rsc
```

если:

```bash
CREATE_UNDO_FILE="yes"
```

Отключить rollback-файл:

```bash
CREATE_UNDO_FILE="no"
```

## Backup перед первым тестом

```routeros
/export file=before-vpn-wg
/system/backup/save name=before-vpn-wg
/ip/route/export file=before-vpn-wg-routes
```

## Применение

```routeros
/import file-name=routes.rsc
```

Все созданные скриптом объекты имеют комментарий:

```text
VPN-WG:...
```

Ручные правила без этого префикса скрипт не удаляет.

## Rollback

```routeros
/import file-name=remove-route.rsc
```

Удаляются созданные проектом:

```text
mangle
NAT
address-list
DNS static
routes
DNS cache
```

по `comment~"^VPN-WG:"`.

### Routing tables

`/routing/table` не имеет comment, поэтому при:

```bash
UNDO_REMOVE_ROUTING_TABLES="yes"
```

`remove-route.rsc` удаляет таблицы по именам из `PROFILE_TABLE`:

```text
vpn_de_wg
vpn_fi_wg
```

Используй `yes`, только если эти таблицы выделены под данный проект.

### FastTrack rollback

FastTrack не создаётся проектом, а изменяется.

При:

```bash
UNDO_RESET_FASTTRACK="yes"
```

rollback выполнит:

```routeros
connection-mark=""
```

Если до проекта у FastTrack был собственный `connection-mark`, установи:

```bash
UNDO_RESET_FASTTRACK="no"
```

и восстанавливай его вручную.

## Проверка

```routeros
/ip/firewall/address-list/print where list~"VPN_"
/ip/dns/static/print where comment~"^VPN-WG:"
/ip/firewall/mangle/print where comment~"^VPN-WG:"
/ip/firewall/nat/print where comment~"^VPN-WG:"
/ip/route/print detail where comment~"^VPN-WG:"
/routing/table/print
```

Проверить конкретный сервис:

```routeros
/ip/firewall/address-list/print where list=VPN_openai
```

Счётчики mangle:

```routeros
/ip/firewall/mangle/print stats where comment~"^VPN-WG:"
```

## Добавление сервиса

Например `google`.

Создать:

```text
domain_list/google
```

или:

```text
ip_list/google
```

Добавить:

```bash
[google]="de"
```

и выполнить:

```bash
./update-routes.sh
```

## Удаление сервиса

Удалить его из:

```bash
SERVICE_PROFILE
```

После следующего:

```bash
./update-routes.sh
```

старые `VPN-WG:*` правила будут очищены и конфигурация будет построена заново.

Сам файл в `domain_list/` можно оставить, если он ещё используется другими списками через `include:`.
