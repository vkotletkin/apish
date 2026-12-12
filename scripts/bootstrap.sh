#!/bin/sh
set -eu
export LUA_PATH="/usr/local/apisix/deps/share/lua/5.1/?.lua;/usr/local/apisix/deps/share/lua/5.1/?/init.lua;/usr/local/openresty/lualib/?.lua;/usr/local/openresty/lualib/?/init.lua;;"
export LUA_CPATH="/usr/local/apisix/deps/lib/lua/5.1/?.so;/usr/local/openresty/lualib/?.so;;"
exec resty /opt/gateway/bootstrap.lua
