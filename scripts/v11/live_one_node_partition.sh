#!/usr/bin/env bash
# live_one_node_partition.sh - v11 false-alarm test, from the laptop (Git Bash).
# One follower loses the parent (a temporary firewall rule on that follower
# drops everything from the parent's IP, removed after HOLD seconds in the same
# command), while every other node still hears the parent. Expected: the cut-off
# node confirms the silence and asks for attestations, nobody else signs, and
# the chain parent and epoch do not change.
#   scripts/v11/live_one_node_partition.sh <follower> [hold_s]
set -uo pipefail
NODE=${1:?follower}; HOLD=${2:-25}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
. "$REPO/scripts/lib/inventory.sh"; inv_load
CLUSTER=$(grep -h '^export CLUSTER=' "$REPO/deploy/v8/deployment.env" | tail -1 | cut -d= -f2)
S() { ssh -F "$INV_SSH_CONFIG" -o BatchMode=yes "user@${INV_IP[$1]}" "${@:2}"; }
chain() { curl -s --max-time 5 https://graphql.testnet.sui.io/graphql -H 'Content-Type: application/json' \
  -d "{\"query\":\"{ object(address: \\\"$CLUSTER\\\") { asMoveObject { contents { json } } } }\"}" \
  | python3 -c 'import sys,json; j=json.load(sys.stdin)["data"]["object"]["asMoveObject"]["contents"]["json"]; print(j["current_parent"], j["epoch"], j["lease_expires_ms"])'; }
label() { for n in "${INV_ALL[@]}"; do [ "${INV_ADDR[$n]}" = "$1" ] && echo "$n"; done; }
read -r P E L < <(chain); PARENT=$(label "$P")
[ "$PARENT" != "$NODE" ] || { echo "$NODE is the parent; pick a follower"; exit 1; }
echo "$(date +%T) parent $PARENT epoch $E lease $L; cutting $NODE off from $PARENT (${INV_IP[$PARENT]}) for ${HOLD}s"
# INPUT covers the host-network broker (heartbeats); DOCKER-USER covers the
# CSE container's own probes (their replies are forwarded, not input).
IP=${INV_IP[$PARENT]}
S "$NODE" "sudo iptables -I INPUT -s $IP -j DROP && sudo iptables -I DOCKER-USER -s $IP -j DROP && sleep $HOLD; sudo iptables -D INPUT -s $IP -j DROP; sudo iptables -D DOCKER-USER -s $IP -j DROP; { sudo iptables -C INPUT -s $IP -j DROP || sudo iptables -C DOCKER-USER -s $IP -j DROP; } 2>/dev/null && echo 'RULE STILL PRESENT' || echo 'rules removed'"
sleep 10
read -r P2 E2 L2 < <(chain)
echo "$(date +%T) after: parent $(label "$P2") epoch $E2 lease $L2"
[ "$P2" = "$P" ] && [ "$E2" = "$E" ] && echo "RESULT: no failover" || echo "RESULT: PARENT CHANGED"
for n in "${INV_ALL[@]}"; do
  [ "${INV_STATUS[$n]}" = active ] || continue
  out=$(S "$n" "docker logs --since $((HOLD + 15))s om2m-active 2>&1 | grep -E 'early-claim|EARLY CLAIM|Lease anchored' | sed -E 's/0x[0-9a-f]{64}/<addr>/g' | cut -c1-110 | sort | uniq -c | tr '\n' '|'" 2>/dev/null) || continue
  echo "  $n: $out"
done
