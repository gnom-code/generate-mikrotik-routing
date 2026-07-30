# MikroTik Route List Generator

Bash-скрипт создаёт статические маршруты MikroTik на основе файлов `*.lst`.

Маршруты можно:

- применить напрямую через SSH;
- сохранить в файл `routes.rsc`;
- автоматически применить через SSH, а при недоступности SSH создать `routes.rsc`.

## Структура

```text
mikrotik-routes/
├── update-routes.sh
└── lists/
    ├── telegram.lst
    ├── youtube.lst
    └── test.lst
```

## Формат списков

Каждый файл `*.lst` содержит IP-адреса или сети:

```text
# Комментарий

91.108.4.0/22
91.108.8.0/22
149.154.160.0/20
1.1.1.1
```

Пустые строки и строки с `#` игнорируются.

Одиночные IP автоматически преобразуются в `/32`.

## Комментарии маршрутов

Имя файла используется в комментарии маршрута:

```text
telegram.lst → AUTO-ROUTE:telegram
youtube.lst  → AUTO-ROUTE:youtube
```

Перед обновлением удаляются все старые маршруты с префиксом:

```text
AUTO-ROUTE:
```

Ручные маршруты без этого префикса не изменяются.

## Запуск

Сделать скрипт исполняемым:

```bash
chmod +x update-routes.sh
```

### Автоматический режим

Скрипт попробует применить маршруты через SSH. Если SSH недоступен, создаст `routes.rsc`.

```bash
./update-routes.sh '10.11.11.2%wg_users'
```

### Только SSH

```bash
./update-routes.sh \
  '10.11.11.2%wg_users' \
  --mode ssh \
  --host 192.168.88.1 \
  --user admin
```

### Только создание RSC

```bash
./update-routes.sh \
  '10.11.11.2%wg_users' \
  --mode rsc
```

С указанием имени файла:

```bash
./update-routes.sh \
  '10.11.11.2%wg_users' \
  --mode rsc \
  --output germany-routes.rsc
```

## Gateway

Первый аргумент — шлюз для всех создаваемых маршрутов.

Примеры:

```text
10.11.11.2%wg_users
10.11.11.2
wg_users
```

Для WireGuard рекомендуется явно указывать IP peer и интерфейс:

```text
10.11.11.2%wg_users
```

## Параметры

```text
--mode auto|ssh|rsc
--host IP_OR_DNS
--user USER
--port PORT
--output FILE
--lists DIRECTORY
```

## Настройки через переменные окружения

```bash
export MIKROTIK_HOST="192.168.88.1"
export MIKROTIK_USER="admin"
export MIKROTIK_PORT="22"
```

После этого:

```bash
./update-routes.sh '10.11.11.2%wg_users'
```

## Импорт RSC

Загрузить файл на MikroTik через WinBox или WebFig, затем выполнить:

```routeros
/import file-name=routes.rsc
```

## Требования

На Linux должны быть установлены:

```text
bash
python3
ssh
```

SSH необходим только для режимов `auto` и `ssh`.
