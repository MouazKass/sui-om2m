#!/bin/bash
# standby_sandbox_test.sh - run ON a Pi (bash -s <image> <node-ip> < this file).
# Throwaway check of the v11 warm-standby /in-cse, beside the live containers
# (never touches om2m-active, om2m-in, mosquitto or any host data directory):
#   1. a standby /in-cse (new bundle, standby mode, the node's real config +
#      keystore read-only) on host port 18283 = container port 8282
#   2. a plain MN-CSE on 18284 that registers at the standby through the
#      mapped port, then requests are retargeted both ways
#   3. the standby's plugin stays passive (this node is not parent) and its
#      DAS refuses; memory of the standby JVM
# Expects the new bundle at $3 (default /tmp/sui-v11-test.jar).
set -uo pipefail
IMG=$1; IP=$2; NEWJAR=${3:-/tmp/sui-v11-test.jar}
RT=$HOME/sui-runtime-config
P=/root/git/org.eclipse.om2m/org.eclipse.om2m.site.mn-cse/target/products/mn-cse/linux/gtk/aarch64
JAR=$P/plugins/org.eclipse.om2m.sui-0.1.0-SNAPSHOT.jar
W=$(mktemp -d)
cleanup() { docker rm -f sbx-in sbx-mn >/dev/null 2>&1; rm -rf "$W"; }
trap cleanup EXIT
cleanup; W=$(mktemp -d)

{ cat "$RT/sui.properties"; echo; echo "sui.standby.mode=true"; echo "sui.mcc.enabled=false"
  echo "failover.early.claim.enabled=false"; echo "sui.cse.id=in-cse"; echo "sui.cse.name=in-name"
  echo "sui.gas.source=address"; echo "sui.das.deny.log.path=/tmp/deny.jsonl"; } > "$W/sui-standby.properties"

mk() { # name hostport cseId cseName cseType withPlugin
  local plug="rm -f $JAR"
  [ "$6" = yes ] && plug="cp /new.jar $JAR"
  docker create --name "$1" -p "$2":8282 --memory 640m -e SKIP_ARM64_REGISTRATION=true -e SKIP_MN_SYNC=true \
    $( [ "$6" = yes ] && echo "-v $W/sui-standby.properties:$P/configuration/sui.properties:ro -v $RT/sui.mappings.properties:$P/configuration/sui.mappings.properties:ro -v /home/user/.sui/sui_config:/root/.sui/sui_config:ro" ) \
    --entrypoint sh "$IMG" -c "$plug; rm -rf $P/configuration/org.eclipse.osgi $P/database/*;
      C=$P/configuration/config.ini;
      sed -i -E 's/^org.eclipse.om2m.cseBaseId=.*/org.eclipse.om2m.cseBaseId=$3/; s/^org.eclipse.om2m.cseBaseName=.*/org.eclipse.om2m.cseBaseName=$4/; s/^org.eclipse.om2m.cseType=.*/org.eclipse.om2m.cseType=$5/; s/^org.eclipse.om2m.cseAuthentication=.*/org.eclipse.om2m.cseAuthentication=false/; s/^org.eclipse.om2m.cseBaseAddress=.*/org.eclipse.om2m.cseBaseAddress=$IP/' \$C;
      exec /root/start_scripts/start_arm64.sh 8282 $5 9090" >/dev/null
  docker cp "$NEWJAR" "$1":/new.jar
  docker start "$1" >/dev/null
}
mk sbx-in 18283 in-cse in-name in-cse yes
mk sbx-mn 18284 mn-cse-9 mn-name-9 mn-cse no
for pc in 18283:in-cse 18284:mn-cse-9; do port=${pc%%:*}; id=${pc#*:}
  for i in $(seq 1 90); do c=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$port/~/$id -H 'X-M2M-Origin: admin:admin'); [ "$c" = 200 ] && break; sleep 2; done
  echo "port $port /$id: $c"; done
H=(-H 'X-M2M-Origin: admin:admin' -H 'Accept: application/json')
echo "--- 1 MN registers at the standby /in-cse through the mapped port"
curl -s -o /dev/null -w '[%{http_code}]\n' "${H[@]}" -H 'Content-Type: application/json;ty=16' -X POST http://127.0.0.1:18283/~/in-cse \
  -d "{\"m2m:csr\":{\"rn\":\"mn-name-9\",\"cst\":2,\"csi\":\"/mn-cse-9\",\"cb\":\"//om2m.org/mn-cse-9\",\"rr\":true,\"poa\":[\"http://$IP:18284/\"]}}"
curl -s -o /dev/null -w '[%{http_code}]\n' "${H[@]}" -H 'Content-Type: application/json;ty=16' -X POST http://127.0.0.1:18284/~/mn-cse-9 \
  -d "{\"m2m:csr\":{\"rn\":\"in-name\",\"cst\":1,\"csi\":\"/in-cse\",\"cb\":\"//om2m.org/in-cse\",\"rr\":true,\"poa\":[\"http://$IP:18283/\"]}}"
echo "--- 2 retarget IN -> MN, MN -> IN"
curl -s -o /dev/null -w '[%{http_code}]\n' "${H[@]}" http://127.0.0.1:18283/~/mn-cse-9
curl -s -o /dev/null -w '[%{http_code}]\n' "${H[@]}" http://127.0.0.1:18284/~/in-cse
echo "--- 3 standby plugin state"
sleep 10
docker logs sbx-in 2>&1 | grep -E "\[standby\]|STANDBY mode|Sui DENY|Exception|ERROR" | grep -v "Name already present" | tail -6
echo "--- 4 a DAS consult on the passive standby is refused"
curl -s -o /dev/null -w '[%{http_code}]\n' -H 'X-M2M-Origin: Cprobe' -H 'Accept: application/json' http://127.0.0.1:18283/~/in-cse/in-name/sui-das
docker logs sbx-in 2>&1 | grep -E "standby /in-cse, this node is not parent" | tail -2
echo "--- 5 memory"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}}' sbx-in sbx-mn om2m-active
docker exec sbx-in sh -c 'ps -o args= -C java | tr " " "\n" | grep -E "^-Xm" | tr "\n" " "'; echo
free -m | sed -n 2p
