# Шлюз APISIX перед ClickHouse

Режим не менялся: один процесс APISIX 3.21, `deployment.role: data_plane`, `config_provider: yaml`. Маршруты, Consumers и upstream лежат в [conf/apisix.yaml](conf/apisix.yaml), параметры процесса — в [conf/config.yaml](conf/config.yaml). Файл перечитывается сам. Admin API и etcd не используются.

Короткое «зачем» стоит комментарием рядом с настройкой. Здесь — полный список полей того, что включено, и то, что оставлено по умолчанию.

Версия схем — ветка `release/3.21` репозитория apache/apisix, тот же ряд, что образ `apache/apisix:3.21.0-debian`.

## Порядок запроса

Клиентский запрос к ClickHouse проходит так.

1. `GET /health` — ответ `ok` от плагина mocking. Ключ, JWT и ClickHouse не нужны. Так устроены пробы k3s: мёртвый ClickHouse не рестартует шлюз.
2. Всё остальное. Сначала `key-auth` проверяет заголовок `X-App-Key`. Ключа нет или такого Consumer нет — `401`, до Keycloak запрос не доходит.
3. Затем `openid-connect` проверяет JWT по JWKS. Токена нет или он не сходится — `401`.
4. Тот же `Authorization: Bearer` уходит в HTTP-интерфейс ClickHouse. Заголовки `X-ClickHouse-User` и `X-ClickHouse-Key` с клиента снимаются, чтобы клиент не подменил пользователя CH. `hide_credentials: true` снимает и `X-App-Key`.
5. На маршруте `/*` после успешной проверки считаются `limit-count` и `limit-conn`. На `/ping` лимита нет, чтобы проверка не съедала квоту.

Оба плагина аутентификации работают в фазе rewrite. У `openid-connect` priority `2599`, у `key-auth` по умолчанию `2500`. Большее число выполняется раньше, поэтому без поправки Keycloak спросился бы до ключа. На маршрутах у `key-auth` стоит `_meta.priority: 2600` — сразу перед JWT и после `uri-blocker` (`2900`), который по-прежнему закрывает `/play` и `/dashboard`.

Документация: [Plugin](https://apisix.apache.org/docs/apisix/terminology/plugin/), [key-auth](https://apisix.apache.org/docs/apisix/plugins/key-auth/), [openid-connect](https://apisix.apache.org/docs/apisix/plugins/openid-connect/).

`/ping` через шлюз требует ту же пару. Активная проверка самого шлюза ходит на `GET /ping` ноды ClickHouse напрямую из блока `checks`, не через этот маршрут.

## Consumer и группа

Consumer — это приложение, которому выдали `X-App-Key`. В живом конфиге один пример, `app-default`. Секрет лежит в `${{APP_DEFAULT_KEY}}`, не в git. Новое приложение — копия блока и своя переменная. Маршрут трогать не нужно: `key-auth` на маршруте ищет ключ среди всех Consumers.

Группа в рабочем конфиге не используется. [Consumer Group](https://apisix.apache.org/docs/apisix/terminology/consumer-group/) выносит общий набор плагинов на несколько Consumers. Лимит, который висит только на группе, — один счётчик на всех в группе: активное приложение съедает остаток остальных. Тот же плагин на Consumer перекрывает группу, а плагин на Consumer или группе перекрывает одноимённый плагин маршрута. Разбор с примерами: [Rate limiting by Consumer and Consumer Group](https://apisix.apache.org/blog/2024/07/25/different-rate-limits-apisix/).

Закомментированный `consumer_groups` в `conf/apisix.yaml` — каркас. Чтобы им воспользоваться, раскомментировать блок, у нужного Consumer добавить `group_id: shared-quota` и помнить, что `limit-count` группы заменит квоту маршрута для этих приложений.

Поля Consumer, которые использует APISIX:

| Поле | Зачем | У нас |
| --- | --- | --- |
| `username` | Имя. Попадает в `$consumer_name` и в ключ квоты | `app-default`, дальше свои имена |
| `plugins` | Плагины этого приложения | Только `key-auth.key` |
| `group_id` | Привязка к группе | Не задан |
| `labels` | Метки, на лимит не влияют | Не заданы |
| `desc` | Подпись | Не задана |

У `key-auth` на Consumer одно обязательное поле `key` — секрет. Оно шифруется, только если включено шифрование полей и есть etcd; в standalone YAML секрет лежит как есть, поэтому он берётся из env.

Поля `key-auth` на маршруте (не на Consumer):

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `header` | `apikey` | `X-App-Key` |
| `query` | `apikey` | `x-app-key-not-in-query`, чтобы `?apikey=` не был вторым входом |
| `hide_credentials` | `false` | `true`, заголовок не уходит в ClickHouse |
| `realm` | строка realm для `WWW-Authenticate` | не задан, остаётся значение схемы |
| `anonymous_consumer` | нет | не задан: без ключа будет 401, а не аноним |
| `_meta.priority` | priority плагина, `2500` | `2600`, чтобы ключ шёл раньше JWT |
| `_meta.disable` | `false` | не задан |
| `_meta.filter` | нет | не задан |

`_meta` — общая надстройка любого плагина, не поле схемы key-auth: [Plugin common configuration](https://apisix.apache.org/docs/apisix/terminology/plugin/#plugin-common-configuration).

## Лимит на пару приложение + пользователь

`limit-count` и `limit-conn` стоят на маршруте `clickhouse-query`, не на Consumer. Ключ счётчика:

```yaml
key_type: var_combination
key: "$consumer_name $http_x_consumer_sub"
```

`$consumer_name` — имя приложения, которое нашлось по `X-App-Key`. В счётчик не кладётся сам секрет. `$http_x_consumer_sub` — claim `sub`, его выставляет `openid-connect` заголовком `X-Consumer-Sub` через `upstream_headers` (`core.request.set_header`). Лимиты выполняются в фазе access, priority `1003` и `1002`, то есть после rewrite, где ключ и JWT уже проверены.

Один пользователь Keycloak в двух приложениях получает две квоты. Два пользователя одного приложения тоже не делят счётчик. Число пока одно на все такие пары: `RATE_LIMIT_COUNT` (60 за 60 секунд) и `RATE_LIMIT_CONN` (8 одновременных).

Счётчик живёт в памяти процесса APISIX и увеличивается до выбора ноды ClickHouse. Три реплики ClickHouse в round-robin потолок не умножают. Пока шлюз один, потолок ровно 60 и 8. Умножение появляется только от числа процессов APISIX: у каждого свой `policy: local`. Воркеры Nginx внутри одного пода делят один shared dict, на их число лимит не умножается. Три пода из [deploy/k3s/apisix.yaml](deploy/k3s/apisix.yaml) дают до трёх потолков, если запросы одной пары приходят на все три ноды. Клиент, который всегда попадает на один под, видит один потолок.

### limit-count

Документация: [limit-count](https://apisix.apache.org/docs/apisix/plugins/limit-count/). Priority `1002`.

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `count` | обязателен в одиночном режиме | `${{RATE_LIMIT_COUNT:=60}}` |
| `time_window` | обязателен, секунды | `60` |
| `window_type` | `fixed` | не задан, фиксированное окно |
| `key` | `remote_addr` | `$consumer_name $http_x_consumer_sub` |
| `key_type` | `var` | `var_combination` (`var`, `var_combination`, `constant`) |
| `group` | нет | не задан. Одинаковый `group` на разных маршрутах делит один счётчик |
| `policy` | `local` | `local`. Ещё есть `redis`, `redis-cluster`, `redis-sentinel` |
| `rejected_code` | `503` | `429` |
| `rejected_msg` | нет | `rate limit exceeded` |
| `allow_degradation` | `false` | `false`: если счётчик сломается, запрос не пропускаем |
| `show_limit_quota_header` | `true` | `true`: `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset` |
| `sync_interval` | `-1` (без отложенной синхронизации) | не задан. Имеет смысл для Redis |
| `rules` | нет | не задан. Альтернатива одиночным `count`/`time_window`: несколько правил в одном плагине |

Имена заголовков квоты меняются через metadata плагина, не через маршрут: `limit_header`, `remaining_header`, `reset_header`. Мы их не переопределяем.

Поля, которые появляются только при `policy: redis` (обязателен `redis_host`):

| Поле | По умолчанию |
| --- | --- |
| `redis_host` | нет, обязателен |
| `redis_port` | `6379` |
| `redis_username` | нет |
| `redis_password` | нет |
| `redis_database` | `0` |
| `redis_timeout` | `1000` мс |
| `redis_ssl` | `false` |
| `redis_ssl_verify` | `false` |
| `redis_server_name` | нет |
| `redis_keepalive_timeout` | `10000` мс |
| `redis_keepalive_pool` | `100` |

`policy: redis-cluster` вместо хоста требует `redis_cluster_nodes` (список `host:port`) и `redis_cluster_name`, плюс `redis_password`, `redis_timeout`, `redis_cluster_ssl`, `redis_cluster_ssl_verify`, `redis_keepalive_timeout`, `redis_keepalive_pool`. `policy: redis-sentinel` описан в той же схеме плагина: список `redis_sentinels` и имя мастера. В конфиг Redis не включён. Чтобы потолок был один на все поды шлюза, на маршруте меняется только `policy` и дописывается блок Redis; ключ `$consumer_name $http_x_consumer_sub` остаётся.

### limit-conn

Документация: [limit-conn](https://apisix.apache.org/docs/apisix/plugins/limit-conn/). Priority `1003`, фаза access. Счётчик уменьшается в фазе log, когда запрос закончился.

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `conn` | обязателен | `${{RATE_LIMIT_CONN:=8}}` |
| `burst` | обязателен | `0`, сверх `conn` никого не держим в очереди |
| `default_conn_delay` | обязателен, секунды | `0.1` |
| `only_use_default_delay` | `false` | `true`: задержка не растёт от лишних соединений |
| `key` | обязателен | та же связка, что у `limit-count` |
| `key_type` | `var` | `var_combination` |
| `policy` | `local` | `local`. Ещё `redis` и `redis-cluster`. Sentinel у этого плагина в схеме 3.21 нет |
| `rejected_code` | `503` | `429` |
| `rejected_msg` | нет | `too many concurrent queries` |
| `allow_degradation` | `false` | `false` |
| `rules` | нет | не задан |

Для `policy: redis` и `redis-cluster` поля те же, что у `limit-count`, плюс `key_ttl` (по умолчанию `3600` секунд) — сколько Redis помнит ключ одновременности.

### Другое число для одного приложения

На Consumer `app-default` закомментированы `limit-count` и `limit-conn` с ключом `http_x_consumer_sub` (`key_type: var`). Счётчик такого блока принадлежит конкретному Consumer, поэтому приложения не пересекаются, а пользователи внутри него по-прежнему разделены по `sub`.

Это не второй счётчик поверх маршрута. Один и тот же плагин на Consumer заменяет плагин маршрута для запросов этого приложения. Раскомментировать блок — значит задать этому приложению своё число и перестать использовать связку маршрута. Остальные приложения остаются на маршрутной квоте.

У `limit-count` нет значения «бесконечно». Чтобы шлюз не резал конкретное приложение, плагин на нём не включают и не держат его на маршруте для этих запросов. Маршрутный плагин при этом продолжит действовать на всех, у кого своего блока нет.

## ClickHouse: балансировка и проверка

Именованный upstream `clickhouse`. На него ссылаются маршрут запросов и `/ping`, поэтому проверка одна, а не копия на каждом маршруте.

Документация upstream: [Upstream](https://apisix.apache.org/docs/apisix/terminology/upstream/). Проверка: [Health Check](https://apisix.apache.org/docs/apisix/tutorials/health-check/).

| Поле | У нас |
| --- | --- |
| `type` | `roundrobin`. Другие варианты схемы: `chash`, `ewma`, `least_conn` |
| `scheme` | `${{CLICKHOUSE_SCHEME:=http}}` |
| `pass_host` | `node`: в CH уходит Host конкретной ноды. Ещё бывают `pass` и `rewrite` |
| `upstream_host` | не задан. Нужен только при `pass_host: rewrite` |
| `retries` | `0`, пока в списке один хост. После включения второй и третьей реплики поставить число запасных хостов (для трёх нод это 2) |
| `retry_timeout` | не задан |
| `timeout.connect` / `send` / `read` | `2` / `${{UPSTREAM_SEND_TIMEOUT:=60}}` / `${{UPSTREAM_READ_TIMEOUT:=300}}` |
| `nodes` | одна рабочая запись `${{CLICKHOUSE_UPSTREAM}}` с весом `1`. Под ней закомментированы вторая и третья реплики ClickHouse. Равные веса делят запросы поровну. Это не поды шлюза и не отдельные счётчики лимита |
| `hash_on`, `key` | не заданы, нужны для `chash` |
| `keepalive_pool` | не задан, пул соединений Nginx по умолчанию |
| `tls` | не задан |
| `checks` | активная и пассивная, ниже |

Активная проверка: `GET /ping`, успех только `200`, таймаут 2 секунды, интервал 5 секунд, одна удача возвращает ноду, три HTTP-ошибки, два обрыва TCP или три таймаута вынимают её.

Пассивная смотрит ответы настоящих запросов. В `unhealthy.http_statuses` стоят `502`, `503`, `504`. Кода `500` там нет. У ClickHouse ошибка запроса (синтаксис, права, лимит памяти запроса) часто приходит как HTTP 500 и заголовок `X-ClickHouse-Exception-Code`. Если считать 500 болезнью ноды, один кривой запрос вынет хост из пула. При одном хосте шлюз перестанет слать трафик вообще.

Остальные поля проверки, которые мы не меняли, и их значения по умолчанию в схеме 3.21:

Активная:

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `type` | `http` | `http`. Ещё `https`, `tcp` |
| `timeout` | `1` | `2` |
| `concurrency` | `10` | не задан |
| `host` | хост ноды | не задан |
| `port` | порт ноды | не задан |
| `http_method` | `GET` | не задан |
| `http_path` | `/` | `/ping` |
| `http_req_body` | пусто | не задан |
| `https_verify_certificate` | `true` | не задан |
| `req_headers` | нет | не задан |
| `healthy.interval` | `1` | `5` |
| `healthy.http_statuses` | `200, 302` | только `200` |
| `healthy.successes` | `2` | `1` |
| `unhealthy.interval` | `1` | `5` |
| `unhealthy.http_statuses` | `429, 404, 500, 501, 502, 503, 504, 505` | `502, 503, 504` |
| `unhealthy.http_failures` | `5` | `3` |
| `unhealthy.tcp_failures` | `2` | `2` |
| `unhealthy.timeouts` | `3` | `3` |

Пассивная:

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `type` | `http` | `http` |
| `healthy.http_statuses` | все 2xx и 3xx | только `200` |
| `healthy.successes` | `5` | `5` |
| `unhealthy.http_statuses` | `429, 500, 503` | `502, 503, 504` |
| `unhealthy.http_failures` | `5` | `5` |
| `unhealthy.tcp_failures` | `2` | `2` |
| `unhealthy.timeouts` | `7` | `3` |

Схема требует блок `active`. Пассивная без активной не принимается.

### Есть ли у ClickHouse health endpoint

Да. HTTP-интерфейс, [раздел health-check](https://clickhouse.com/docs/interfaces/http): `GET http://<хост>:8123/ping` не требует пользователя и пароля, тело `Ok.` с переводом строки, статус 200. Это проверка, что процесс слушает HTTP, а не что запрос с кредами выполнится. `GET /` отвечает тем же `Ok.`, но в документации ClickHouse для проб указан `/ping`. `GET /replicas_status` показывает отставание реплики, это не «процесс жив». `SELECT 1` для балансировщика не используем: ему нужны креды, и ошибка запроса снова выглядит как 500.

Нативный порт 9000 шлюз не проксирует и HTTP-пробы на нём нет.

## OpenID Connect

Документация: [openid-connect](https://apisix.apache.org/docs/apisix/plugins/openid-connect/). Priority `2599`, фаза rewrite. Обязательны `client_id` и `discovery`.

Мы проверяем bearer JWT по JWKS и кладём проверенные claims в заголовки, которые потом читают лимит и Kafka. Токен клиента в `Authorization` не подменяем.

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `client_id` | нет | `${{KEYCLOAK_CLIENT_ID}}` |
| `client_secret` | нет | `${{KEYCLOAK_CLIENT_SECRET}}` |
| `discovery` | нет | `${{KEYCLOAK_DISCOVERY}}` |
| `scope` | `openid` | не задан |
| `ssl_verify` | `true` | `${{KEYCLOAK_SSL_VERIFY:=true}}` |
| `timeout` | `3` секунды | не задан |
| `bearer_only` | `false` | `true`: нет редиректа на логин, только заголовок Authorization |
| `use_jwks` | `false` | `true`: подпись по JWKS из discovery, без introspection |
| `public_key` | нет | не задан |
| `token_signing_alg_values_expected` | нет | не задан |
| `realm` | `apisix` | `${{KEYCLOAK_REALM}}`. Это строка `WWW-Authenticate`, не имя realm в URL. Имя realm уже внутри discovery |
| `claim_validator.audience.claim` | `aud` | `aud` |
| `claim_validator.audience.required` | `false` | `true` |
| `claim_validator.audience.match_with_client_id` | `false` | `true`: `aud` должен содержать `client_id` |
| `claim_validator.issuer.valid_issuers` | issuer из discovery | не задан |
| `unauth_action` | `auth` | не задан. При `bearer_only: true` неавторизованный запрос не уходит редиректом на IdP |
| `set_access_token_header` | `true` | `false`: не переписываем Authorization своим заголовком |
| `access_token_in_authorization_header` | `false` | `true`: если заголовок токена когда-нибудь включат, он останется в Authorization, а не в `X-Access-Token` |
| `set_id_token_header` | `true` | `false` |
| `set_raw_id_token_header` | `false` | не задан |
| `set_userinfo_header` | `true` | `false` |
| `set_refresh_token_header` | `false` | не задан |
| `upstream_headers` | нет | `sub`, `preferred_username`, `email`, `groups`, `azp` в `X-Consumer-*` |
| `logout_path` | `/logout` | не задан |
| `redirect_uri` | к URI дописывается `/.apisix/redirect` | не задан, bearer-only им не пользуется |
| `post_logout_redirect_uri` | нет | не задан |
| `introspection_endpoint` | из discovery | не задан |
| `introspection_endpoint_auth_method` | `client_secret_basic` | не задан |
| `token_endpoint_auth_method` | `client_secret_basic` | не задан |
| `introspection_interval` | `0` | не задан |
| `introspection_expiry_claim` | нет | не задан |
| `introspection_addon_headers` | нет | не задан |
| `required_scopes` | нет | не задан |
| `claim_schema` | нет | не задан |
| `use_pkce` | `false` | не задан |
| `use_nonce` | `false` | не задан |
| `session` | нет | не задан. Для bearer-only сессия браузера не нужна |
| `par` | выключен | не задан. Вложенные поля: `enabled`, `endpoint`, `endpoint_auth_method` |
| `dpop` | выключен | не задан. Вложенные поля: `enabled`, `signing_alg` (`ES256`), `private_key`, `public_jwk` |
| `proxy_opts` | нет | не задан |
| `authorization_params` | нет | не задан |
| `client_rsa_private_key` | нет | не задан |
| `client_rsa_private_key_id` | нет | не задан |
| `client_jwt_assertion_expires_in` | `60` | не задан |
| `client_jwt_assertion_alg` | нет | не задан |
| `client_jwt_assertion_audience` | нет | не задан |
| `renew_access_token_on_expiry` | `true` | не задан |
| `access_token_expires_in` | нет | не задан |
| `access_token_expires_leeway` | `0` | не задан |
| `refresh_session_interval` | нет | не задан |
| `iat_slack` | `120` | не задан |
| `accept_none_alg` | `false` | не задан |
| `accept_unsupported_alg` | `true` | не задан, остаётся поведение плагина |
| `force_reauthorize` | `false` | не задан |
| `revoke_tokens_on_logout` | `false` | не задан |
| `jwk_expires_in` | `86400` | не задан |
| `jwt_verification_cache_ignore` | `false` | не задан |
| `cache_segment` | нет | не задан |

У `session`, если его включить, обязателен `secret` (от 16 символов). Остальные поля сессии: `cookie_name`, `cookie_path`, `cookie_domain`, `cookie_secure`, `cookie_http_only`, `cookie_same_site`, `idling_timeout`, `rolling_timeout`, `absolute_timeout`, `storage` (`cookie` или `redis`), устаревший `cookie.lifetime`. Для `storage: redis` обязателен объект `redis` с `host`, `port`, `username`, `password`, `database`, `prefix`, `ssl`, `ssl_verify`, `server_name`, таймаутами.

Элемент `upstream_headers`: `header` (имя заголовка) и `path` (путь по claim, по одному ключу на уровень вложенности).

## Остальные плагины маршрута

### request-id

[request-id](https://apisix.apache.org/docs/apisix/plugins/request-id/). Priority `12015`. Стоит только на маршруте запросов.

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `header_name` | `X-Request-Id` | `X-Request-Id` |
| `include_in_response` | `true` | `true` |
| `algorithm` | `uuid` | не задан. Ещё `nanoid`, `range_id`, `ksuid`, `uuidv7` |
| `range_id.length` | `16` | не задан |
| `range_id.char_set` | латиница и цифры | не задан |

Тот же идентификатор уходит в Kafka как `request_id` и может стать trace id: metadata OpenTelemetry стоит `trace_id_source: x-request-id`.

### proxy-rewrite

[proxy-rewrite](https://apisix.apache.org/docs/apisix/plugins/proxy-rewrite/). Priority `1008`, фаза rewrite, после аутентификации. Снимает только клиентские креды ClickHouse.

| Поле | У нас |
| --- | --- |
| `uri` | не задан |
| `method` | не задан |
| `regex_uri` | не задан |
| `host` | не задан |
| `headers.remove` | `X-ClickHouse-User`, `X-ClickHouse-Key` |
| `headers.set`, `headers.add` | не заданы |
| `use_real_request_uri_unsafe` | не задан, по умолчанию `false` |

### uri-blocker

[uri-blocker](https://apisix.apache.org/docs/apisix/plugins/uri-blocker/). Priority `2900`. UI ClickHouse (`/play`, `/dashboard`) через шлюз не отдаётся.

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `block_rules` | обязателен | четыре регулярных выражения на `/play` и `/dashboard` |
| `rejected_code` | `403` | `403` |
| `rejected_msg` | нет | не задан |
| `case_insensitive` | `false` | не задан |

### mocking

[mocking](https://apisix.apache.org/docs/apisix/plugins/mocking/) на `/health`. Ответ собирается в шлюзе, upstream `127.0.0.1:9` схемой маршрута требуется и не вызывается.

Используемые поля: `delay: 0`, `response_status: 200`, `content_type: text/plain`, `response_example: ok`. Остальные поля плагина (`response_schema`, `with_mock_header` и вложенный пример JSON) не заданы: для пробы достаточно строки.

### cors

Выключен. Блок закомментирован в `plugin_config` `clickhouse-query-log`, строка `- cors` закомментирована в allowlist [conf/config.yaml](conf/config.yaml). Включать нужно оба места.

Плагин вешается на маршрут, не на Consumer. Priority `4000`, фаза rewrite: preflight `OPTIONS` браузер шлёт без `X-App-Key`, а Consumer появляется только после `key-auth`. На Consumer этот preflight плагин не увидит.

[cors](https://apisix.apache.org/docs/apisix/plugins/cors/), поля схемы 3.21:

| Поле | По умолчанию | В закомментированном примере |
| --- | --- | --- |
| `allow_origins` | `*` | `https://app.example.com`. `**` разрешает всё даже с credentials и описан в схеме как риск |
| `allow_methods` | `*` | `GET,POST,HEAD,OPTIONS` |
| `allow_headers` | `*` | `X-App-Key,Authorization,Content-Type,X-Request-Id` |
| `expose_headers` | нет | `X-Request-Id` |
| `max_age` | `5` | `600` |
| `allow_credential` | `false` | `false`. При `true` нельзя оставлять `*` в остальных полях |
| `allow_origins_by_regex` | нет | не задан |
| `allow_origins_by_metadata` | нет | не задан, берёт origin из metadata плагина |
| `timing_allow_origins` | нет | не задан |
| `timing_allow_origins_by_regex` | нет | не задан |

## OpenTelemetry

Плагин уже был включён. Маршрутная часть переехала в `plugin_config`, чтобы её не копировать. Коллектор один: SigNoz по OTLP/HTTP, к адресу дописывается `/v1/traces`.

[opentelemetry](https://apisix.apache.org/docs/apisix/plugins/opentelemetry/). Priority `12009`.

Поля на маршруте / в plugin_config:

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `sampler.name` | `always_off` | `parent_base` |
| `sampler.options.fraction` | `0` | не задан на внешнем sampler |
| `sampler.options.root.name` | `always_off` | `trace_id_ratio` |
| `sampler.options.root.options.fraction` | `0` | `${{OTEL_SAMPLE_RATIO:=1}}` |
| `additional_attributes` | нет | `consumer_name`, `http_x_consumer_sub`, `http_x_consumer_username`, `http_x_request_id` |
| `additional_header_prefix_attributes` | нет | не задан |

`parent_base` уважает входящий traceparent. Если родителя нет, решение принимает root sampler. Доля `1` пишет все трейсы; на проде её уменьшают через `OTEL_SAMPLE_RATIO`.

Имена sampler: `always_on`, `always_off`, `trace_id_ratio`, `parent_base`. У root внутри `parent_base` нет вложенного `parent_base`.

Metadata (`plugin_metadata`, тот же набор полей описан и как `plugin_attr.opentelemetry`):

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `trace_id_source` | `random` | `x-request-id`, чтобы trace совпадал с `X-Request-Id` |
| `set_ngx_var` | `false` | `true`: в Kafka есть `$opentelemetry_trace_id` и `$opentelemetry_span_id` |
| `resource` | нет | `service.name: apisix-clickhouse-gateway`. Сюда можно добавить другие строки ресурса |
| `collector.address` | `127.0.0.1:4318` | `${{SIGNOZ_OTLP_ENDPOINT}}` |
| `collector.request_timeout` | `3` | `3` |
| `collector.request_headers` | нет | не задан. Сюда кладётся ключ приёма SigNoz, например `Authorization` |
| `batch_span_processor.drop_on_queue_full` | поведение библиотеки, в примере конфига `false` | `false`: при полной очереди партия всё равно уходит |
| `batch_span_processor.max_queue_size` | в примере `1024` | `2048` |
| `batch_span_processor.batch_timeout` | в примере `2` | `5` |
| `batch_span_processor.inactive_timeout` | в примере `1` | `2` |
| `batch_span_processor.max_export_batch_size` | в примере `16` | `256` |

## Prometheus и Grafana

[prometheus](https://apisix.apache.org/docs/apisix/plugins/prometheus/). Priority `500`. Включён global rule, поэтому метрики есть у всех маршрутов, а не только у тех, где плагин указан ещё раз.

На маршруте у плагина одно поле:

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `prefer_name` | `false` | `true`: в label `route` попадает имя маршрута (`clickhouse-query`), не числовой id |

Metadata плагина: `disabled_labels` — какие label можно убрать у конкретной метрики. Структурные label (`code` у статуса, `type` у latency и bandwidth) схема убрать не даёт. Мы metadata не задаём.

`plugin_attr.prometheus` в `conf/config.yaml`:

| Поле | По умолчанию в примере 3.21 | У нас |
| --- | --- | --- |
| `export_uri` | `/apisix/prometheus/metrics` | то же |
| `metric_prefix` | `apisix_` | то же. Дашборд ждёт этот префикс |
| `enable_export_server` | `true` | `true` |
| `export_addr.ip` | `127.0.0.1` | `0.0.0.0`, иначе коллектор из другого пода не достучится |
| `export_addr.port` | `9091` | `9091` |
| `refresh_interval` | `15` | не задан |
| `remove_expired_keys_interval` | `3600` | не задан |
| `metrics.*.expire` и `extra_labels` | нет | не заданы |
| `default_buckets` | бакеты гистограммы latency | не заданы |
| `llm_*_buckets` | бакеты AI-метрик | не заданы, AI-плагинов нет |

Порт слушает внутри сети пода. На хост его публикует только локальный compose, и только на `127.0.0.1`.

Дашборд: [observability/grafana/apisix-grafana-dashboard.json](observability/grafana/apisix-grafana-dashboard.json). Это файл `docs/assets/other/json/apisix-grafana-dashboard.json` из ветки `release/3.21`, не карточка Grafana.com `11719` (она помечена как APISIX 2.10). В JSON: title `Apache APISIX`, uid `bLlNuRLWz`, version `13`.

Сверка с экспортёром `apisix/plugins/prometheus/exporter.lua` той же ветки. Все серии, которые запрашивают панели, плагин регистрирует:

| Метрика в панелях | В экспортёре 3.21 |
| --- | --- |
| `apisix_http_status` | counter, label `code`, `route`, `service`, `consumer`, `node` |
| `apisix_http_latency_bucket` | histogram `http_latency` |
| `apisix_bandwidth` | counter |
| `apisix_http_requests_total` | gauge, общее число запросов Nginx с момента старта, не разрез по маршруту |
| `apisix_nginx_http_current_connections` | gauge по `state` |
| `apisix_nginx_metric_errors_total` | счётчик ошибок сбора |
| `apisix_shared_dict_capacity_bytes` | gauge |
| `apisix_shared_dict_free_space_bytes` | gauge |
| `apisix_etcd_modify_indexes` | gauge, пишется только если конфиг-провайдер etcd |
| `apisix_etcd_reachable` | gauge, то же условие |

`prefer_name: true` панелям не мешает: переменные дашборда делают `label_values(apisix_http_status, route)`. Имя label то же, значение становится именем маршрута.

Панели `Etcd modify indexes` и `Etcd reachable` в standalone пустые. Экспортёр выставляет эти gauge только при `config.type == "etcd"`. У нас провайдер `yaml`, серии не появляются. Это не поломка шлюза. Остальные панели к etcd не привязаны.

Фрагмент scrape для уже стоящего SigNoz: [observability/signoz-scrape.yaml](observability/signoz-scrape.yaml).

## Kafka

[kafka-logger](https://apisix.apache.org/docs/apisix/plugins/kafka-logger/). Priority `403`. Один блок в `plugin_config` маршрута запросов. `/health` и `/ping` туда не пишут.

`include_resp_body: false`. Тело ответа в топик не попадает. `include_req_body` тоже `false`: SQL из query string уже есть в поле `query`. Строка `include_req_body: true` рядом закомментирована. Пока она выключена, большое тело POST в Kafka не едет. Секрет `X-App-Key` в `log_format` не подставлен.

`log_format` — произвольный объект nginx-переменных. Сейчас там время, request id, trace и span, имя Consumer, claims JWT, адрес клиента, метод, URI, аргументы (`database`, `query`, `query_id`), user-agent, статусы, адрес upstream, заголовки ответа ClickHouse (`X-ClickHouse-Exception-Code`, `X-ClickHouse-Summary`, `X-ClickHouse-Query-Id`), тайминги и байты. Пустая переменная уходит пустой строкой.

Поля плагина в схеме 3.21:

| Поле | По умолчанию | У нас |
| --- | --- | --- |
| `brokers` | обязателен вместе с топиком (либо устаревший `broker_list`) | один брокер из `KAFKA_HOST` и `KAFKA_PORT` |
| `brokers[].host`, `port` | обязательны | `${{KAFKA_HOST}}`, `${{KAFKA_PORT:=9092}}` |
| `brokers[].sasl_config.mechanism` | `PLAIN` | закомментирован. Ещё `SCRAM-SHA-256`, `SCRAM-SHA-512` |
| `brokers[].sasl_config.user`, `password` | обязательны, если блок есть | `${{KAFKA_SASL_USERNAME}}`, `${{KAFKA_SASL_PASSWORD}}`, блок выключен: локальный Kafka без SASL |
| `tls.verify` | `false` | не задан |
| `kafka_topic` | обязателен | `${{KAFKA_TOPIC}}` |
| `producer_type` | `async` | `async`. Ещё `sync` |
| `required_acks` | `1` | `1`. Второе допустимое значение: `-1` (все реплики) |
| `key` | нет | не задан. Это ключ сообщения Kafka, не `X-App-Key` |
| `timeout` | `3` | не задан |
| `include_req_body` | `false` | `false` |
| `include_req_body_expr` | нет | не задан. Условие, при котором тело запроса всё же пишется |
| `include_resp_body` | `false` | `false` |
| `include_resp_body_expr` | нет | не задан |
| `max_req_body_bytes` | `524288` | не задан |
| `max_resp_body_bytes` | `524288` | не задан |
| `cluster_name` | `1` | не задан. В lua-resty-kafka это число |
| `producer_batch_num` | `200` | `1`. Поля `batch_max_size` в схеме 3.21 больше нет |
| `producer_batch_size` | `1048576` | не задан |
| `producer_max_buffering` | `50000` | не задан |
| `producer_time_linger` | `1` мс | `1` |
| `meta_refresh_interval` | `30` | не задан |
| `api_version` | `1` | `2`: только эта версия Produce API несёт timestamp |
| `meta_format` | `default` | не задан. `origin` пишет сырой формат логгера вместо JSON по `log_format` |
| `log_format` | нет | объект полей выше |
| `log_format_extra` | нет | не задан |

Metadata плагина может задать общий `log_format` и `log_format_extra` на все маршруты. Мы задаём формат в самом плагине.

## Сеть

Клиентам нужен только `9080`.

| Порт | Кто это | Что сделано |
| --- | --- | --- |
| `9080` | HTTP шлюза | публикуется |
| `9443` | HTTPS по умолчанию | не слушаем, в `node_listen` его нет |
| `9091` | метрики Prometheus | внутри контейнера `0.0.0.0`, чтобы scrape шёл из другой сети. В базовом compose на хост не проброшен. Локальный стенд пробрасывает `127.0.0.1:9091` |
| `9180` | Admin API | не слушается: роль `data_plane`. Не публиковать |
| `9090` | Control API | в 3.21 по умолчанию включён и слушает `127.0.0.1:9090` (`apisix/cli/ops.lua` на `release/3.21`). В `config.yaml` стоит `enable_control: false`. Если включать снова — только `127.0.0.1` |
| `9092` | Kafka на стенде и часто путают с control API | у шлюза этот порт не слушается. В локальном compose Kafka опубликован только для стенда |

`enable_server_tokens: false` убирает версию из заголовка `Server`. IPv6 выключен.

В k3s то же делает NetworkPolicy: на под шлюза снаружи открыт только `9080`. Порт `9091` принимает трафик лишь из namespace с меткой `apisix.apache.org/metrics-scrape=true`. Исходящий трафик политика не режет, иначе отвалятся ClickHouse, Keycloak, Kafka и коллектор.

### Как перевыпустить ключ Admin API

Сейчас выпускать нечего: Admin API не запущен, ключа в конфиге нет. Ключ не хранится в etcd. Он лежит в `deployment.admin.admin_key` файла `config.yaml` на каждом узле, и процесс читает его при старте.

Если режим когда-нибудь станет `traditional` или `control_plane`:

1. `openssl rand -hex 16` — новая строка ключа.
2. Вписать её в `deployment.admin.admin_key[].key`. Рядом `name` и `role` (`admin` пишет, `viewer` только читает). `admin_key_required` оставить `true`.
3. `allow_admin` сузить до своей сети. В примере 3.21 это `127.0.0.0/24`. Пустой список в старых версиях означал «любой адрес».
4. `admin_listen` не ставить на публичный адрес. Порт по умолчанию `9180`.
5. Перезапустить все узлы APISIX. Старый ключ перестаёт работать сразу после рестарта. Отдельной команды ротации нет.

Поля Admin API из примера 3.21, которые имеют смысл только в том режиме: `enable_admin_cors`, `enable_admin_ui`, `admin_api_version` (`v3`), `https_admin`, `admin_api_mtls`.

## k3s

Манифест [deploy/k3s/apisix.yaml](deploy/k3s/apisix.yaml) описывает поды шлюза. Три реплики ClickHouse туда не входят: их адреса — закомментированные строки `nodes` у upstream.

Что в манифесте и зачем:

- Deployment, `replicas: 3`, `imagePullPolicy: IfNotPresent`. Образ тот же, что в compose. Required `podAntiAffinity` по `kubernetes.io/hostname`: три пода на три разные ноды. Если готовых нод меньше трёх, лишний под останется Pending.
- Service `NodePort` только на `9080`, `nodePort: 30080`, `externalTrafficPolicy: Local`. Local сохраняет IP клиента, он попадает в `client_ip` записи Kafka. Нода без Ready-пода на этот NodePort пакеты выбрасывает. После падения пода эта нода молчит, пока kubelet не поднимет контейнер; остальные ноды отвечают. Клиентам нужен не один адрес ноды, либо балансировщик, который проверяет порт.
- Отдельный ClusterIP `apisix-metrics` на `9091`. Наружу NodePort его нет.
- PDB `minAvailable: 2`. Добровольный drain не заберёт поды так, чтобы живых осталось меньше двух. На трёх нодах drain может встать, это и есть «не ронять все сразу».
- PriorityClass `apisix-gateway` выше обычных подов. При нехватке памяти kubelet сначала смотрит на поды с меньшим приоритетом.
- `requests` равны `limits`: 1 CPU и 1Gi, QoS Guaranteed. Такой под не первый кандидат на выселение, когда на ноде кончается память. Лимит при этом сам является линией OOMKill. 1Gi — стартовое значение, его поднимают, если RSS упирается. `restartPolicy: Always` поднимает контейнер после убийства.
- Пробы `startup`, `readiness` и `liveness` бьют в `GET /health` порта 9080, не в ClickHouse.
- Secret `apisix-env` для ключа приложения и секретов Keycloak/Kafka. Остальные адреса — env в Deployment, их надо заменить на свои. ConfigMap `apisix-conf` манифест не дублирует: его собирают из `conf/config.yaml` и `conf/apisix.yaml`, команда в шапке файла. `subPath` не подхватывает смену ConfigMap, пока под не пересоздан.

Два соседних варианта, отдельные манифесты под них не заведены.

DaemonSet ставит под на каждую ноду сам, включая новые. Required anti-affinity при фиксированных трёх репликах делает то же руками и не занимает ноды, которые для шлюза не предназначены.

`externalTrafficPolicy: Cluster` имеет смысл, если спереди балансировщик без проверки нод и чёрная дыра Local хуже потери клиентского IP. Тогда `remote_addr` в логе станет адресом узла, а не клиента, и лимит по IP (если его когда-нибудь включат) будет врать. Квота по приложению и `sub` от этого не зависит.

## Как добавить приложение

1. Скопировать Consumer `app-default` в `conf/apisix.yaml`, сменить `username` и переменную ключа.
2. Положить секрет в env процесса (compose, Secret в k3s). Пустым ключ не оставлять.
3. Маршрут не менять. Квота новой пары «это имя + sub» появляется сама, с теми же 60 и 8, пока на Consumer не раскомментирован свой лимит.
4. Перезапуск нужен, если менялось окружение `${{...}}`. Правка самого YAML подхватывается без рестарта.

Локальный стенд использует ключ `local-app-key`. Проверка: [scripts/smoke.sh](scripts/smoke.sh). Без ключа, с ключом без JWT и с JWT без ключа ответ `401`. Пара ключ и JWT доходит до mock ClickHouse.
