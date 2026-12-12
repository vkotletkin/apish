local cjson = require("cjson")

local function env(name, default)
    local value = os.getenv(name)
    if value == nil or value == "" then
        return default
    end
    return value
end

local function bool_env(name, default)
    local value = os.getenv(name)
    if value == nil or value == "" then
        return default
    end
    value = value:lower()
    return value == "1" or value == "true" or value == "yes"
end

local admin_url = env("ADMIN_URL", "http://apisix:9180")
local admin_key = assert(env("ADMIN_KEY", nil), "ADMIN_KEY is required")
local hostport = admin_url:gsub("^https?://", ""):gsub("/$", "")
local admin_host, admin_port = hostport:match("^([^:]+):(%d+)$")
admin_port = tonumber(admin_port)
if not admin_host or not admin_port then
    error("ADMIN_URL must look like http://apisix:9180")
end

local function request(method, path, body)
    local sock = ngx.socket.tcp()
    sock:settimeout(10000)
    local ok, err = sock:connect(admin_host, admin_port)
    if not ok then
        return nil, err
    end
    local payload = body or ""
    local bytes, send_err = sock:send(table.concat({
        method, " ", path, " HTTP/1.1\r\n",
        "Host: ", admin_host, ":", tostring(admin_port), "\r\n",
        "X-API-KEY: ", admin_key, "\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: ", tostring(#payload), "\r\n",
        "Connection: close\r\n\r\n",
        payload,
    }))
    if not bytes then
        sock:close()
        return nil, send_err
    end
    local chunks = {}
    while true do
        local data, recv_err, partial = sock:receive("*a")
        if partial and partial ~= "" then
            chunks[#chunks + 1] = partial
        end
        if data and data ~= "" then
            chunks[#chunks + 1] = data
        end
        if recv_err == "closed" or data then
            break
        end
        if recv_err then
            sock:close()
            return nil, recv_err
        end
    end
    sock:close()
    local raw = table.concat(chunks)
    local status = tonumber(raw:match("^HTTP/%d%.%d (%d%d%d)"))
    local _, header_end = raw:find("\r\n\r\n", 1, true)
    local resp_body = header_end and raw:sub(header_end + 1) or raw
    return status, resp_body
end

local function call(method, path, body)
    local status, resp
    local err
    for _ = 1, 90 do
        status, err = request(method, path, body)
        if status then
            resp = err
            err = nil
            break
        end
        ngx.sleep(1)
    end
    if not status then
        error(method .. " " .. path .. " failed: " .. tostring(err))
    end
    return status, resp
end

local marker = "/apisix/admin/routes/clickhouse-query"
local status, body = call("GET", marker)
if status == 200 and env("BOOTSTRAP_FORCE", "") ~= "1" then
    ngx.say("clickhouse-query already exists, leaving etcd unchanged")
    return
end
if status ~= 200 and status ~= 404 then
    error("admin API is up but GET " .. marker .. " returned " .. tostring(status) .. ": " .. tostring(body))
end

if env("BOOTSTRAP_FORCE", "") == "1" then
    for _, path in ipairs({
        "/apisix/admin/routes/gateway-health",
        "/apisix/admin/routes/clickhouse-ping",
        "/apisix/admin/routes/clickhouse-query",
        "/apisix/admin/global_rules/observability",
    }) do
        local delete_status, delete_body = call("DELETE", path)
        ngx.say("DELETE ", path, " -> ", delete_status)
        if delete_status >= 400 and delete_status ~= 404 then
            error(delete_body)
        end
    end
end

local phase_file = assert(io.open("/opt/gateway/request_phase.lua", "r"))
local phase_body = phase_file:read("*a")
phase_file:close()
local phase_function = "return function()\n" .. phase_body .. "\nend\n"

local upstream_node = env("CLICKHOUSE_UPSTREAM", "clickhouse:8123")
local scheme = env("CLICKHOUSE_SCHEME", "http")
local read_timeout = tonumber(env("UPSTREAM_READ_TIMEOUT", "300"))
local send_timeout = tonumber(env("UPSTREAM_SEND_TIMEOUT", "60"))
local sample_ratio = tonumber(env("OTEL_SAMPLE_RATIO", "1"))
local ssl_verify = bool_env("KEYCLOAK_SSL_VERIFY", false)
local kafka_port = tonumber(env("KAFKA_PORT", "9092"))

local function upstream(with_checks)
    local value = {
        type = "roundrobin",
        scheme = scheme,
        pass_host = "node",
        retries = 0,
        timeout = {
            connect = 2,
            send = send_timeout,
            read = read_timeout,
        },
        nodes = {
            [upstream_node] = 1,
        },
    }
    if with_checks then
        value.checks = {
            active = {
                type = "http",
                http_path = "/ping",
                timeout = 2,
                healthy = {
                    interval = 5,
                    http_statuses = { 200 },
                    successes = 1,
                },
                unhealthy = {
                    interval = 5,
                    http_statuses = { 502, 503, 504 },
                    http_failures = 3,
                    tcp_failures = 2,
                    timeouts = 3,
                },
            },
        }
    end
    return value
end

local broker = {
    host = "$ENV://KAFKA_HOST",
    port = kafka_port,
}
if env("KAFKA_SASL_USERNAME", "") ~= "" then
    broker.sasl_config = {
        mechanism = env("KAFKA_SASL_MECHANISM", "PLAIN"),
        user = "$ENV://KAFKA_SASL_USERNAME",
        password = "$ENV://KAFKA_SASL_PASSWORD",
    }
end

local kafka_logger = {
    brokers = { broker },
    kafka_topic = "$ENV://KAFKA_TOPIC",
    producer_type = "async",
    required_acks = 1,
    api_version = 2,
    batch_max_size = 1,
    include_req_body = false,
    include_resp_body = false,
    log_format = {
        log_schema_version = "1",
        time = "$time_iso8601",
        request_id = "$http_x_request_id",
        trace_id = "$opentelemetry_trace_id",
        sub = "$consumer_sub",
        username = "$consumer_username",
        email = "$consumer_email",
        groups = "$consumer_groups",
        client_id = "$consumer_client_id",
        client_ip = "$remote_addr",
        method = "$request_method",
        database = "$ch_database",
        query = "$ch_query",
        query_id = "$ch_query_id",
        status = "$status",
        upstream_status = "$upstream_status",
        exception_code = "$upstream_http_x_clickhouse_exception_code",
        summary = "$upstream_http_x_clickhouse_summary",
        request_time = "$request_time",
        upstream_response_time = "$upstream_response_time",
        bytes_received = "$request_length",
        bytes_sent = "$bytes_sent",
    },
}
if bool_env("KAFKA_TLS", false) then
    kafka_logger.tls = { verify = bool_env("KAFKA_TLS_VERIFY", true) }
end

local query_route = {
    id = "clickhouse-query",
    name = "clickhouse-query",
    uri = "/*",
    priority = 0,
    methods = { "GET", "POST", "HEAD" },
    plugins = {
        ["request-id"] = {
            header_name = "X-Request-Id",
            include_in_response = true,
        },
        ["openid-connect"] = {
            client_id = "$ENV://KEYCLOAK_CLIENT_ID",
            client_secret = "$ENV://KEYCLOAK_CLIENT_SECRET",
            discovery = "$ENV://KEYCLOAK_DISCOVERY",
            realm = "$ENV://KEYCLOAK_REALM",
            bearer_only = true,
            use_jwks = true,
            ssl_verify = ssl_verify,
            set_access_token_header = false,
            set_id_token_header = false,
            set_userinfo_header = false,
            access_token_in_authorization_header = true,
            claim_validator = {
                audience = {
                    claim = "aud",
                    required = true,
                    match_with_client_id = true,
                },
            },
            upstream_headers = {
                { header = "X-Consumer-Sub", path = { "sub" } },
                { header = "X-Consumer-Username", path = { "preferred_username" } },
                { header = "X-Consumer-Email", path = { "email" } },
                { header = "X-Consumer-Groups", path = { "groups" } },
                { header = "X-Consumer-Client-Id", path = { "azp" } },
            },
        },
        ["serverless-pre-function"] = {
            _meta = { priority = 2000 },
            phase = "rewrite",
            functions = { phase_function },
        },
        ["limit-count"] = {
            count = "$rate_limit_count",
            time_window = 60,
            key_type = "var",
            key = "consumer_sub",
            policy = "local",
            rejected_code = 429,
            rejected_msg = "rate limit exceeded",
            show_limit_quota_header = true,
            allow_degradation = false,
        },
        ["limit-conn"] = {
            conn = "$rate_limit_conn",
            burst = 0,
            default_conn_delay = 0.1,
            only_use_default_delay = true,
            key_type = "var",
            key = "consumer_sub",
            policy = "local",
            rejected_code = 429,
            rejected_msg = "too many concurrent queries",
            allow_degradation = false,
        },
        ["api-breaker"] = {
            break_response_code = 502,
            break_response_body = "upstream circuit open",
            max_breaker_sec = 30,
            unhealthy = {
                http_statuses = { 502, 503, 504 },
                failures = 5,
            },
            healthy = {
                http_statuses = { 200 },
                successes = 2,
            },
        },
        ["uri-blocker"] = {
            block_rules = { "^/play$", "^/play/.*", "^/dashboard$", "^/dashboard/.*" },
            rejected_code = 403,
        },
        ["opentelemetry"] = {
            sampler = {
                name = "parent_base",
                options = {
                    root = {
                        name = "trace_id_ratio",
                        options = { fraction = sample_ratio },
                    },
                },
            },
            additional_attributes = { "consumer_sub", "consumer_username", "ch_query_id" },
        },
        ["kafka-logger"] = kafka_logger,
    },
    upstream = upstream(true),
}

local routes = {
    {
        id = "gateway-health",
        name = "gateway-health",
        uri = "/health",
        priority = 20,
        methods = { "GET" },
        plugins = {
            mocking = {
                delay = 0,
                response_status = 200,
                content_type = "text/plain",
                response_example = "ok\n",
            },
        },
        upstream = upstream(false),
    },
    {
        id = "clickhouse-ping",
        name = "clickhouse-ping",
        uri = "/ping",
        priority = 10,
        methods = { "GET" },
        plugins = {
            ["limit-count"] = {
                count = 60,
                time_window = 60,
                key_type = "var",
                key = "remote_addr",
                policy = "local",
                rejected_code = 429,
                show_limit_quota_header = true,
            },
        },
        upstream = upstream(false),
    },
    query_route,
}

local function put(path, object)
    local encoded = cjson.encode(object)
    local put_status, put_body = call("PUT", path, encoded)
    ngx.say("PUT ", path, " -> ", put_status)
    if put_status < 200 or put_status >= 300 then
        error(put_body)
    end
end

for _, route in ipairs(routes) do
    put("/apisix/admin/routes/" .. route.id, route)
end

put("/apisix/admin/global_rules/observability", {
    id = "observability",
    plugins = {
        prometheus = {
            prefer_name = true,
        },
    },
})

local collector = {
    address = env("SIGNOZ_OTLP_ENDPOINT", "127.0.0.1:4318"),
    request_timeout = 3,
}
local ingestion_key = env("SIGNOZ_INGESTION_KEY", "")
if ingestion_key ~= "" then
    collector.request_headers = {
        ["signoz-ingestion-key"] = ingestion_key,
    }
end

put("/apisix/admin/plugin_metadata/opentelemetry", {
    trace_id_source = "x-request-id",
    set_ngx_var = true,
    resource = {
        ["service.name"] = "apisix-clickhouse-gateway",
    },
    collector = collector,
    batch_span_processor = {
        drop_on_queue_full = false,
        max_queue_size = 2048,
        batch_timeout = 5,
        inactive_timeout = 2,
        max_export_batch_size = 256,
    },
})

ngx.say("bootstrap complete")
