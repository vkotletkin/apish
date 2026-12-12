# APISIX перед ClickHouse

Один процесс APISIX 3.21 (прокси и Admin API) и локальный etcd на той же ноде. UI: [http://localhost:9180/ui/](http://localhost:9180/ui/), ключ `ADMIN_KEY` (локально по умолчанию `local-admin-key`).

Шлюз проверяет Keycloak JWT по JWKS и передаёт тот же `Authorization: Bearer` в HTTP-интерфейс ClickHouse. Нативный порт 9000 не проксируется. Права на SQL задаёт ClickHouse по claim `groups`. Шлюз ограничивает только частоту: у каждого `sub` свой счётчик, потолок берётся из первой подходящей группы в `RATE_LIMIT_RULES`.

## Запуск на ноде

Образы, которые нужно привезти заранее (`docker load`): `apache/apisix:3.21.0-debian` и `quay.io/coreos/etcd:v3.5.17`. Плагины уже внутри образа APISIX, при старте ничего не скачивается.

```sh
cp .env.example .env
# заполнить адреса Keycloak, ClickHouse, Kafka и коллектора SigNoz
docker compose up -d
```

Пока маршрута `clickhouse-query` нет, сервис `bootstrap` один раз записывает его в etcd. Повторный старт правки из UI не затирает. Сброс к файлам из репозитория:

```sh
BOOTSTRAP_FORCE=1 docker compose run --rm bootstrap
```

После смены `CLICKHOUSE_UPSTREAM`, порта Kafka, `SIGNOZ_OTLP_ENDPOINT` или `KEYCLOAK_SSL_VERIFY` нужен тот же сброс: эти поля записываются в etcd числом или адресом. Строки Keycloak, хост Kafka и лимиты читаются из окружения процесса (`$ENV://` и `os.getenv`), для них достаточно перезапуска APISIX.

Keycloak: у клиента Audience mapper, чтобы `aud` access token содержал `client_id`. Группы кладутся в claim `groups` (client scope Group Membership, `full.path=false`). Тот же claim ClickHouse читает как `groups_claim`, `expected_audience` равен `KEYCLOAK_CLIENT_ID`.

## Локальный стенд

Keycloak, Kafka, SigNoz 0.129 и nginx вместо ClickHouse. SigNoz поднимает свой ClickHouse только как хранилище телеметрии.

```sh
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d
```

- шлюз: [http://localhost:9080](http://localhost:9080)
- UI: [http://localhost:9180/ui/](http://localhost:9180/ui/)
- Keycloak: [http://localhost:8088](http://localhost:8088) (admin / admin)
- пользователи запросов: `anna` / `anna` (группа `clickhouse-admin`, 600/мин) и `boris` / `boris` (`clickhouse-analyst`, 120/мин)
- SigNoz: [http://localhost:8080](http://localhost:8080)

Токен для проверки нужно брать внутри docker-сети, с Host `keycloak:8080`, иначе `iss` не совпадёт с discovery. Это делает `scripts/smoke.sh`.

SigNoz при первом старте качает маленький бинарник histogram-quantile с GitHub. На машине без интернета этот локальный стенд не поднимается. Сам шлюз на такой машине работает, если образы APISIX и etcd уже загружены.

## Наблюдаемость

Трейсы APISIX сам отправляет на `SIGNOZ_OTLP_ENDPOINT` (OTLP/HTTP, к адресу дописывается `/v1/traces`). Метрики коллектор забирает сам с `:9091/apisix/prometheus/metrics`. Фрагмент job: [observability/signoz-scrape.yaml](observability/signoz-scrape.yaml). В локальном коллекторе job уже добавлен.

В Kafka одна JSON-запись на запрос, без тела ответа. Текст запроса в поле `query`, кто спросил — `sub`, `username`, `groups`. Ключ партиции плагин задать из `sub` не умеет, группировка отчёта идёт по полю в JSON. `trace_id` в той же записи совпадает с трейсом в SigNoz.

## Офлайн

На ноде без интернета в рантайме шлюз ходит только в etcd, Keycloak (JWKS), ClickHouse, Kafka и коллектор SigNoz. Все эти адреса внутренние.
