#!/usr/bin/env bash
# live_fast_failover.sh - v11 live test, run from the laptop (Git Bash).
# Kills the parent node's middleware (both CSEs and its broker; the host stays
# up), then times: the quorum early claim on chain, and the new parent's
# /in-cse serving with every live MN-CSE registered. Afterwards restarts the old
# parent and checks it follows the chain and registers as an MN-CSE (FM4).
#   scripts/v11/live_fast_failover.sh [hold_s]
set -uo pipefail
HOLD=${1:-90}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
. "$REPO/scripts/lib/inventory.sh"; inv_load
CLUSTER=$(grep -h '^export CLUSTER=' "$REPO/deploy/v8/deployment.env" | tail -1 | cut -d= -f2)
S() { ssh -F "$INV_SSH_CONFIG" -o BatchMode=yes "user@${INV_IP[$1]}" "${@:2}"; }
chain() { curl -s --max-time 5 https://graphql.testnet.sui.io/graphql -H 'Content-Type: application/json' \
  -d "{\"query\":\"{ object(address: \\\"$CLUSTER\\\") { asMoveObject { contents { json } } } }\"}" \
  | python3 -c 'import sys,json; j=json.load(sys.stdin)["data"]["object"]["asMoveObject"]["contents"]["json"]; print(j["current_parent"], j["epoch"])' 2>/dev/null; }
label() { for n in "${INV_ALL[@]}"; do [ "${INV_ADDR[$n]}" = "$1" ] && echo "$n"; done; }
ms() { date +%s%3N; }

read -r P E < <(chain); OLD=$(label "$P")
LIVE=(); for n in "${INV_ALL[@]}"; do [ "${INV_STATUS[$n]}" = active ] && [ "$n" != "$OLD" ] && S "$n" true 2>/dev/null && LIVE+=("$n"); done
echo "$(date +%T) parent $OLD (epoch $E); live followers: ${LIVE[*]}"
T0=$(ms)
S "$OLD" 'docker stop -t 2 om2m-active om2m-in mosquitto >/dev/null' && echo "$(date +%T) t=0 STOPPED $OLD's CSEs and broker"
trap 'S "$OLD" "docker start mosquitto om2m-active om2m-in >/dev/null" || true' EXIT

while :; do
  read -r P2 E2 < <(chain)
  if [ -n "${P2:-}" ] && [ "$P2" != "$P" ]; then T1=$(ms); NEW=$(label "$P2"); break; fi
  (( $(ms) - T0 > 300000 )) && { echo "no takeover within 300 s"; exit 1; }
  sleep 0.3
done
echo "$(date +%T) t=$(( (T1 - T0) ))ms CLAIM on chain: $NEW is parent (epoch $E2)"
want=$(( ${#LIVE[@]} ))
while :; do
  n=$(S "$NEW" 'curl -s "http://127.0.0.1:8283/~/in-cse?fu=1&ty=16" -H "X-M2M-Origin: admin:admin" -H "Accept: application/json"' \
      | python3 -c 'import sys,json; print(len(json.load(sys.stdin).get("m2m:uril",[])))' 2>/dev/null || echo 0)
  if [ "${n:-0}" -ge "$want" ]; then T2=$(ms); break; fi
  (( $(ms) - T1 > 120000 )) && { echo "registrations incomplete after 120 s ($n/$want)"; T2=$(ms); break; }
  sleep 0.3
done
echo "$(date +%T) t=$(( (T2 - T0) ))ms /in-cse on $NEW serving with $want MN-CSE(s) registered"
echo "--- how it happened"
for n in "${LIVE[@]}"; do echo "  $n: $(S "$n" "docker logs --since $(( (T2 - T0) / 1000 + 20 ))s om2m-active 2>&1 | grep -E 'early-claim\\] (parent .* confirmed|quorum|attested)|EARLY CLAIM ACCEPTED|New-parent nudge|\\[mcc\\] registered' | cut -c1-150 | tr '\n' '|'")"; done
echo "$(date +%T) holding ${HOLD}s with $OLD down"
sleep "$HOLD"
echo "$(date +%T) FM4: restarting $OLD"
S "$OLD" 'docker start mosquitto om2m-active om2m-in >/dev/null'; trap - EXIT
sleep 75
read -r P3 E3 < <(chain)
echo "$(date +%T) chain parent $(label "$P3") epoch $E3 (expect $NEW, $E2)"
echo "  $OLD: $(S "$OLD" "docker logs --since 80s om2m-active 2>&1 | grep -E 'Failover manager started|\\[mcc\\] registered|early-claim' | tail -3 | cut -c1-150 | tr '\n' '|'")"
echo "  $OLD standby: $(S "$OLD" "docker logs --since 80s om2m-in 2>&1 | grep '\\[standby\\]' | tail -1 | cut -c1-120")"
echo "  /in-cse on $NEW: $(S "$NEW" 'curl -s "http://127.0.0.1:8283/~/in-cse?fu=1&ty=16" -H "X-M2M-Origin: admin:admin" -H "Accept: application/json"' | tr -d ' \n')"
