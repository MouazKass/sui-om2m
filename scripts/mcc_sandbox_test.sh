#!/bin/bash
# Throwaway two-CSE sandbox on one Pi: never touches om2m-active, mosquitto or any host dir.
set -euo pipefail
IMG=$1; IP=$2
P=/root/git/org.eclipse.om2m/org.eclipse.om2m.site.mn-cse/target/products/mn-cse/linux/gtk/aarch64
mk() { # name port cseId cseName cseType
  docker rm -f $1 >/dev/null 2>&1 || true
  docker run -d --name $1 -p $2:8282 -e SKIP_ARM64_REGISTRATION=true -e SKIP_MN_SYNC=true \
    --entrypoint sh $IMG -c "rm -f $P/plugins/org.eclipse.om2m.sui-*.jar; rm -rf $P/configuration/org.eclipse.osgi $P/database/*;
      C=$P/configuration/config.ini;
      sed -i -E 's/^org.eclipse.om2m.cseBaseId=.*/org.eclipse.om2m.cseBaseId=$3/; s/^org.eclipse.om2m.cseBaseName=.*/org.eclipse.om2m.cseBaseName=$4/; s/^org.eclipse.om2m.cseType=.*/org.eclipse.om2m.cseType=$5/; s/^org.eclipse.om2m.cseAuthentication=.*/org.eclipse.om2m.cseAuthentication=false/; s/^org.eclipse.om2m.cseBaseAddress=.*/org.eclipse.om2m.cseBaseAddress=$IP/' \$C;
      exec /root/start_scripts/start_arm64.sh 8282 $5 9090" >/dev/null
}
mk mcc-sbx-in 18282 in-cse in-name in-cse
mk mcc-sbx-mn 18283 mn-cse-9 mn-name-9 mn-cse
for pc in 18282:in-cse 18283:mn-cse-9; do port=${pc%%:*}; id=${pc#*:}; for i in $(seq 1 80); do c=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$port/~/$id -H 'X-M2M-Origin: admin:admin' || true); [ "$c" = 200 ] && break; sleep 3; done; echo "port $port /$id ($c)"; done
sleep 5
H=(-H 'X-M2M-Origin: admin:admin' -H 'Accept: application/json')
echo "--- MN CSEBase"; curl -s "${H[@]}" http://127.0.0.1:18283/~/mn-cse-9 | tr -d '\n ' ; echo
echo "--- 1 register MN at IN"
curl -s -w ' [%{http_code}]' "${H[@]}" -H 'X-M2M-RI: t1' -H 'Content-Type: application/json;ty=16' -X POST http://127.0.0.1:18282/~/in-cse \
  -d "{\"m2m:csr\":{\"rn\":\"mn-name-9\",\"cst\":2,\"csi\":\"/mn-cse-9\",\"cb\":\"//om2m.org/mn-cse-9\",\"rr\":true,\"poa\":[\"http://$IP:18283/\"]}}" | tr -d '\n '; echo
echo "--- 2 local record of IN on MN"
curl -s -w ' [%{http_code}]' "${H[@]}" -H 'X-M2M-RI: t2' -H 'Content-Type: application/json;ty=16' -X POST http://127.0.0.1:18283/~/mn-cse-9 \
  -d "{\"m2m:csr\":{\"rn\":\"in-name\",\"cst\":1,\"csi\":\"/in-cse\",\"cb\":\"//om2m.org/in-cse\",\"rr\":true,\"poa\":[\"http://$IP:18282/\"]}}" | tr -d '\n '; echo
echo "--- 3 duplicate -> expect 409"; curl -s -o /dev/null -w '[%{http_code}]' "${H[@]}" -H 'X-M2M-RI: t3' -H 'Content-Type: application/json;ty=16' -X POST http://127.0.0.1:18282/~/in-cse \
  -d "{\"m2m:csr\":{\"rn\":\"mn-name-9\",\"cst\":2,\"csi\":\"/mn-cse-9\",\"cb\":\"//om2m.org/mn-cse-9\",\"rr\":true,\"poa\":[\"http://$IP:18283/\"]}}"; echo
echo "--- 4 GET reg url"; curl -s -o /dev/null -w '[%{http_code}]' "${H[@]}" http://127.0.0.1:18282/~/in-cse/in-name/mn-name-9; echo
echo "--- 5 discovery on IN"; curl -s "${H[@]}" "http://127.0.0.1:18282/~/in-cse?fu=1&ty=16" | tr -d '\n '; echo
echo "--- 6 retarget: GET MN CSEBase THROUGH the IN"; curl -s -w ' [%{http_code}]' "${H[@]}" http://127.0.0.1:18282/~/mn-cse-9 | tr -d '\n '; echo
echo "--- 7 create AE on MN through IN, then read on MN directly"
curl -s -o /dev/null -w '[%{http_code}]' -H 'X-M2M-Origin: Cprobe' -H 'Accept: application/json' -H 'X-M2M-RI: t7' -H 'Content-Type: application/json;ty=2' -X POST http://127.0.0.1:18282/~/mn-cse-9/mn-name-9 -d '{"m2m:ae":{"rn":"probe","api":"Nprobe","rr":false}}'; echo
curl -s -w ' [%{http_code}]' "${H[@]}" http://127.0.0.1:18283/~/mn-cse-9/Cprobe | tr -d '\n ' | head -c 300; echo
echo "--- 8 retarget MN -> IN"; curl -s -o /dev/null -w '[%{http_code}]' "${H[@]}" http://127.0.0.1:18283/~/in-cse; echo
echo "--- 9 delete reg"; curl -s -o /dev/null -w '[%{http_code}]' "${H[@]}" -X DELETE http://127.0.0.1:18282/~/in-cse/in-name/mn-name-9; echo
echo "--- 10 CSEBase cst on restart: restart MN, check no registration logs"; docker restart mcc-sbx-mn >/dev/null; sleep 40; curl -s "${H[@]}" http://127.0.0.1:18283/~/mn-cse-9 | tr -d '\n ' | grep -o '"cst":[0-9]'; docker logs mcc-sbx-mn 2>&1 | grep -ciE "registration to another|Register CSE" || true
