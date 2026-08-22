# update-routes-keenetic.sh

Скрипт создаёт и обновляет статические маршруты KeeneticOS из файлов `*.lst`.

## Структура

```text
keenetic-routes/
├── update-routes-keenetic.sh
└── lists/
    ├── telegram.lst
    ├── youtube.lst
    └── discord.lst
```

## Формат `*.lst`

```text
91.108.4.0/22
149.154.160.0/20
1.1.1.1
```

Пустые строки и `#` комментарии игнорируются. Одиночные IP преобразуются в `/32`.

## Запуск

```bash
chmod +x update-routes-keenetic.sh
```

Через SSH:

```bash
./update-routes-keenetic.sh Wireguard0 \
  --mode ssh \
  --host 192.168.1.1 \
  --user admin
```

Автоматический режим:

```bash
./update-routes-keenetic.sh Wireguard0
```

Если SSH недоступен, создаётся:

```text
routes-keenetic.cli
```

Только создать CLI-файл:

```bash
./update-routes-keenetic.sh Wireguard0 --mode cli
```

## Переменные окружения

```bash
export KEENETIC_HOST="192.168.1.1"
export KEENETIC_USER="admin"
export KEENETIC_PORT="22"
```

## Обновление маршрутов

Скрипт хранит ранее управляемые маршруты в:

```text
.keenetic-routes.state
```

```text
новые CIDR    → ip route ...
удалённые     → no ip route ...
без изменений → ничего не делает
```

После применения выполняется:

```text
system configuration save
```

Скрипт запускается на Linux-хосте, маршруты применяются к Keenetic через SSH CLI.
