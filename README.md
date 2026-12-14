# APISIX перед ClickHouse

Один процесс APISIX 3.21 в режиме standalone: маршруты в [conf/apisix.yaml](conf/apisix.yaml), без etcd и без Admin UI. Правки в YAML подхватываются сами (раз в секунду). Почему каждая настройка такая и какие у неё ещё есть поля — в [FULL.md](FULL.md).

Шлюз сначала проверяет заголовок `X-App-Key` (Consumer `app-default` и копии под другие приложения), затем Keycloak JWT по JWKS и передаёт тот же `Authorization: Bearer` в HTTP-интерфейс ClickHouse. Нативный порт 9000 не проксируется. Права на SQL задаёт ClickHouse по claim `groups`. Частота и число одновременных запросов считаются по паре «приложение + `sub`» (`RATE_LIMIT_COUNT`, `RATE_LIMIT_CONN`). Ноды ClickHouse эту квоту не умножают.

## Запуск на ноде

Образы, которые нужно привезти заранее (`docker load`): `apache/apisix:3.21.0-debian`. Плагины уже внутри образа APISIX, при старте ничего не скачивается.

```sh
cp .env.example .env
# заполнить адреса Keycloak, ClickHouse, Kafka и коллектора SigNoz
docker compose up -d
```

После смены переменных из `${{...}}` в `apisix.yaml` (upstream, таймауты, `KEYCLOAK_SSL_VERIFY`, лимиты, коллектор) нужен перезапуск APISIX. Строки Keycloak и Kafka через `$ENV://` читаются из окружения процесса.

Keycloak: у клиента Audience mapper, чтобы `aud` access token содержал `client_id`. Группы кладутся в claim `groups` (client scope Group Membership, `full.path=false`). Тот же claim ClickHouse читает как `groups_claim`, `expected_audience` равен `KEYCLOAK_CLIENT_ID`.

Kafka SASL или TLS: допиши блок в `kafka-logger` внутри `conf/apisix.yaml` (см. [доку плагина](https://apisix.apache.org/docs/apisix/plugins/kafka-logger/)). Ключ приёма SigNoz: поле `collector.request_headers` в `plugin_metadata` для `opentelemetry`.

## Локальный стенд

Keycloak, Kafka, SigNoz 0.129 и nginx вместо ClickHouse. SigNoz поднимает свой ClickHouse только как хранилище телеметрии.

```sh
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d
```

- шлюз: [http://localhost:9080](http://localhost:9080)
- Keycloak: [http://localhost:8088](http://localhost:8088) (admin / admin)
- пользователи запросов: `anna` / `anna` (группа `clickhouse-admin`) и `boris` / `boris` (`clickhouse-analyst`)
- SigNoz: [http://localhost:8080](http://localhost:8080)

Токен для проверки нужно брать внутри docker-сети, с Host `keycloak:8080`, иначе `iss` не совпадёт с discovery. Это делает `scripts/smoke.sh`.

SigNoz при первом старте качает маленький бинарник histogram-quantile с GitHub. На машине без интернета этот локальный стенд не поднимается. Сам шлюз на такой машине работает, если образ APISIX уже загружен.

## Наблюдаемость

Трейсы APISIX сам отправляет на `SIGNOZ_OTLP_ENDPOINT` (OTLP/HTTP, к адресу дописывается `/v1/traces`). Метрики коллектор забирает сам с `:9091/apisix/prometheus/metrics`. Фрагмент job: [observability/signoz-scrape.yaml](observability/signoz-scrape.yaml). В локальном коллекторе job уже добавлен.

В Kafka одна JSON-запись на запрос, без тела ответа и без секрета `X-App-Key`. Кто спросил — `consumer`, `sub`, `username`, `groups` (как отдал openid-connect: массив групп в base64). Текст SQL в поле `query` только если он был в query string (`?query=`). `trace_id` в той же записи совпадает с трейсом в SigNoz.

## Офлайн

На ноде без интернета в рантайме шлюз ходит только в Keycloak (JWKS), ClickHouse, Kafka и коллектор SigNoz. Все эти адреса внутренние.
