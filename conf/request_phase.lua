local function header(name)
    local value = ngx.req.get_headers()[name]
    if type(value) == "table" then
        return value[1] or ""
    end
    return value or ""
end

local function normalize_group(name)
    return (name:gsub("^/+", ""))
end

ngx.req.clear_header("X-ClickHouse-User")
ngx.req.clear_header("X-ClickHouse-Key")
ngx.req.clear_header("X-Rate-Limit-Count")

local args = ngx.req.get_uri_args()
if args.user ~= nil or args.password ~= nil then
    args.user = nil
    args.password = nil
    ngx.req.set_uri_args(args)
end

local sub = header("x-consumer-sub")
if sub == "" then
    sub = ngx.var.remote_addr or "unknown"
end

local groups = {}
local groups_raw = header("x-consumer-groups")
if groups_raw ~= "" then
    local decoded = ngx.decode_base64(groups_raw)
    local payload = groups_raw
    if decoded and decoded ~= "" and decoded:find("^[%[%{]") then
        payload = decoded
    end
    local cjson = require("cjson.safe")
    local parsed = cjson.decode(payload)
    if type(parsed) == "table" then
        for _, group_name in ipairs(parsed) do
            if type(group_name) == "string" then
                groups[#groups + 1] = normalize_group(group_name)
            end
        end
    else
        for group_name in string.gmatch(groups_raw, "[^,]+") do
            groups[#groups + 1] = normalize_group(group_name)
        end
    end
end

local chosen = tonumber(os.getenv("RATE_LIMIT_DEFAULT")) or 60
local matched = false
local rules = os.getenv("RATE_LIMIT_RULES") or ""
for item in string.gmatch(rules, "[^,]+") do
    if not matched then
        local name, count = item:match("^%s*([^:]+)%s*:%s*(%d+)%s*$")
        if name and count then
            for _, group_name in ipairs(groups) do
                if group_name == name then
                    chosen = tonumber(count)
                    matched = true
                    break
                end
            end
        end
    end
end

ngx.var.consumer_sub = sub
ngx.var.consumer_username = header("x-consumer-username")
ngx.var.consumer_email = header("x-consumer-email")
ngx.var.consumer_groups = table.concat(groups, ",")
ngx.var.consumer_client_id = header("x-consumer-client-id")
ngx.var.rate_limit_count = tostring(chosen)
ngx.var.rate_limit_conn = tostring(tonumber(os.getenv("RATE_LIMIT_CONN")) or 8)

local query_id = header("x-clickhouse-query-id")
if query_id == "" then
    query_id = header("x-request-id")
    if query_id == "" then
        query_id = ngx.var.request_id or ""
    end
    if query_id ~= "" then
        ngx.req.set_header("X-ClickHouse-Query-Id", query_id)
    end
end
ngx.var.ch_query_id = query_id

local database = args.database or header("x-clickhouse-database")
if type(database) == "table" then
    database = database[1] or ""
end
ngx.var.ch_database = database or ""

local query = args.query or ""
if type(query) == "table" then
    query = query[1] or ""
end
if query == "" then
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if not body then
        local path = ngx.req.get_body_file()
        if path then
            local file = io.open(path, "r")
            if file then
                body = file:read(65536)
                file:close()
            end
        end
    end
    query = body or ""
end
if #query > 65536 then
    query = query:sub(1, 65536)
end
ngx.var.ch_query = query

ngx.req.clear_header("X-Consumer-Sub")
ngx.req.clear_header("X-Consumer-Username")
ngx.req.clear_header("X-Consumer-Email")
ngx.req.clear_header("X-Consumer-Groups")
ngx.req.clear_header("X-Consumer-Client-Id")
ngx.req.clear_header("X-Rate-Limit-Count")
