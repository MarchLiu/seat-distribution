#!/bin/bash
# 用法: SEATS=27000 exercise/openresty/start.sh [stop]
cd "$(dirname "$0")" && mkdir -p logs
if [ "$1" = "stop" ]; then openresty -p "$PWD" -c conf/nginx.conf -s stop; exit; fi
SEATS="${SEATS:-300}" openresty -p "$PWD" -c conf/nginx.conf
