#!/usr/bin/env bash
# Prints the CSE id / name / HTTP port of the OM2M running on this Pi,
# which is what bridge.conf [om2m] needs. On the testbed this should print
# Each node has its own CSE-ID since 2026-12 (rpi1 in-cse/in-name, rpi2 mn-cse-1/mn-name-1, ...). Usage: ./find_cse_ids.sh [container-name]
C=${1:-om2m-active}
echo "== config.ini inside container '$C'"
docker exec "$C" sh -c 'find / -name config.ini -path "*configuration*" 2>/dev/null | head -1 | xargs grep -E "cseBaseId|cseBaseName|cseType|jetty.http.port"' \
  || echo "container '$C' not found; try: docker ps --format '{{.Names}}'"
