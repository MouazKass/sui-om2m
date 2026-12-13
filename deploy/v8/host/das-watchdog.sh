#!/usr/bin/env bash
# das-watchdog.sh - re-provision DAS resources if any has gone missing.
# Installed at /usr/local/bin/das-watchdog.sh; run by das-watchdog.timer.
#
# v8: also watches the C2 resource sui-dac-ae. OM2M's DB is in-memory, so a
# container restart drops everything. Without this check, C2 would silently
# stop working after any restart while the legacy DAS AE still looked healthy.
BASE=${BASE:-http://127.0.0.1:8282}
H='X-M2M-Origin: admin:admin'
# This node's own CSE-ID and CSEBase name (each node has its own since the Mcc
# registration rollout, 2026-12: rpi1 /in-cse (in-name), rpi3 /mn-cse-2 (mn-name-2)),
# read from the running container's config.ini.
OM2M_CONF=/root/git/org.eclipse.om2m/org.eclipse.om2m.site.mn-cse/target/products/mn-cse/linux/gtk/aarch64/configuration/config.ini
# OM2M_CONTAINER/BASE select the node's warm-standby /in-cse (om2m-in, :8283, v11).
OM2M_CONTAINER=${OM2M_CONTAINER:-om2m-active}
cse_conf() { docker exec "$OM2M_CONTAINER" sh -c "grep -E '^org.eclipse.om2m.$1=' $OM2M_CONF" 2>/dev/null | cut -d= -f2; }
CSE_ID=${CSE_ID:-$(cse_conf cseBaseId)}; CSE_ID=${CSE_ID:-in-cse}
CSE_NAME=${CSE_NAME:-$(cse_conf cseBaseName)}; CSE_NAME=${CSE_NAME:-in-name}
st() { curl -s -o /dev/null -w '%{http_code}' "$BASE/~/$CSE_ID/$CSE_NAME/$1" -H "$H" 2>/dev/null || echo 000; }
cse=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/~/$CSE_ID" -H "$H" 2>/dev/null || echo 000)
# Act only if the CSE is up but a resource is gone (404).
if [ "$cse" = "200" ] && { [ "$(st sui-das)" = "404" ] || [ "$(st sui-dac-ae)" = "404" ]; }; then
  /usr/local/bin/provision-das.sh
fi
# v11: the same check for the node's warm-standby /in-cse, if it runs one.
if [ -z "${WATCHDOG_INNER:-}" ] && docker inspect om2m-in >/dev/null 2>&1; then
  WATCHDOG_INNER=1 OM2M_CONTAINER=om2m-in BASE=http://127.0.0.1:8283 CSE_ID= CSE_NAME= exec "$0"
fi
