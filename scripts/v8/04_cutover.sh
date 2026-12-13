#!/usr/bin/env bash
# 04_cutover.sh - ROLLOUT_V8.md phase F: move the Pis from v7 to v8, and every
# later v8/v9 redeploy. Nodes come from deploy/inventory.tsv (status=active);
# ONLY="rpi4 rpi5" limits a run to those nodes (e.g. onboarding). A node with
# no v7 history (added after 2026-11-10) is built from its :<name>-base image,
# which scripts/onboard_node.sh loads; it has nothing to roll back to.
#
# Run from Git Bash on the laptop (it holds the node SSH key). The two steps
# that need the publisher key (create_cluster, config generation) are run
# inside WSL automatically.
#
#   04_cutover.sh prepare    no downtime: upload bundle, back up v7 config,
#                            snapshot each live container as :rpiN-v7-final
#                            (the rollback point), build the :rpiN-v8 image
#   04_cutover.sh cluster    create the v8 failover cluster (bootstrap step 14).
#                            Its 20 min lease starts now, so run it right
#                            before 'config' and 'switch'
#   04_cutover.sh config     generate per-node config from deployment.env
#                            and upload it
#   04_cutover.sh switch     DOWNTIME: recreate brokers and CSE containers on
#                            v8 with durable mounts and log rotation, install
#                            v8 host provisioning, re-provision DAS + DAC
#   04_cutover.sh verify     read-only health and v8 behaviour checks
#   04_cutover.sh mesh       regenerate the broker mesh on every active node and
#                            restart only the brokers (after a node is added or
#                            removed); the CSE containers are not touched
#   04_cutover.sh redeploy   v8 -> v8 update (new bundle, config or mesh):
#                            run 'prepare' (and 'config' if changed) first.
#                            Recreates both containers from the same
#                            definitions 'switch' uses; durable state is kept
#   04_cutover.sh rollback   back to v7 (the stopped v7 containers, or after
#                            cleanup a recreation from :rpiN-v7-final), config, scripts
#   04_cutover.sh rollback-mcc  undo the Mcc-registration rollout (2026-12):
#                            restore the :rpiN-v8-premcc image and the config
#                            saved by the first 'prepare' that built per-node
#                            CSE-IDs, and redeploy; the old resource DB
#                            (~/sui-runtime-config/om2m-db) was never touched
#   04_cutover.sh cleanup    after verify passes: remove the v7 containers and
#                            their unrotated logs (~8 GB per node, run 2026-11-10).
#                            'rollback' then recreates v7 from :rpiN-v7-final
#                            (that path is written but has NOT been exercised).
#
# What "durable" means here. Every v7 container read its config through host
# /tmp, which only survived reboots because Raspberry Pi OS currently keeps
# /tmp on disk (Debian trixie makes it tmpfs). v8 binds straight from
# ~/sui-runtime-config. Logs are rotated (json-file max-size/max-file).
set -euo pipefail

CMD="${1:-}"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
KEY="$HOME/.ssh/id_ed25519_suiom2m"
# shellcheck source=../lib/inventory.sh
. "$REPO/scripts/lib/inventory.sh"
inv_load
declare -A IP=()
for _n in "${INV_ALL[@]}"; do IP[$_n]=${INV_IP[$_n]}; done
mapfile -t ACTIVE < <(inv_nodes active)
if [ -n "${ONLY:-}" ]; then
  read -r -a NODES <<<"$ONLY"
  for _n in "${NODES[@]}"; do
    inv_require "$_n"
    [ "${INV_STATUS[$_n]}" = active ] || { echo "FATAL: $_n is ${INV_STATUS[$_n]}, not active (finish scripts/onboard_node.sh first)"; exit 1; }
  done
else
  NODES=("${ACTIVE[@]}")
fi
DAS=$(inv_das)
IMG=mouazkass/om2m-sui-in
RT=/home/user/sui-runtime-config
STAMP=20261110
PRODUCT=/root/git/org.eclipse.om2m/org.eclipse.om2m.site.mn-cse/target/products/mn-cse/linux/gtk/aarch64
CONF=$PRODUCT/configuration
JAR_IN=$PRODUCT/plugins/org.eclipse.om2m.sui-0.1.0-SNAPSHOT.jar
JAR_LOCAL="$REPO/plugin/target/org.eclipse.om2m.sui-0.1.0-SNAPSHOT.jar"

ssh_n() { ssh -F "$INV_SSH_CONFIG" -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 "user@${IP[$1]}" "${@:2}"; }
scp_n() { scp -q -F "$INV_SSH_CONFIG" -i "$KEY" -o BatchMode=yes "$2" "user@${IP[$1]}:$3"; }
wsl_run() { printf '%s\n' "$1" | wsl.exe -d Ubuntu -- bash -s 2>&1 | tr -d '\r'; }
say() { echo; echo "=== $* ==="; }

# Remote environment shared by all node-side snippets.
# v11: the generated config says whether this node runs a warm-standby /in-cse
# (STANDBY_IN in deploy/v9/plugin-target.env). Then the node's own CSE is an
# MN-CSE (rpi1: mn-cse-0) and a second container om2m-in serves /in-cse on 8283.
standby_in() { grep -q '^sui.mcc.register.when.parent=true' "$REPO/deploy/v8/nodes/$1/sui.properties" 2>/dev/null && echo true || echo false; }

remote_env() {
  local ct=mn-cse id name sb; sb=$(standby_in "$1")
  if [ "$sb" = true ]; then id=$(inv_mn_cse_id "$1"); name=$(inv_mn_cse_name "$1")
  else id=${INV_CSEID[$1]}; name=$(inv_cse_name "$1"); [ "$(inv_cst "$1")" = 1 ] && ct=in-cse; fi
  cat <<EOF
set -euo pipefail
NAME=$1; IMG=$IMG; RT=$RT; STAMP=$STAMP
PRODUCT=$PRODUCT; CONF=$CONF; JAR_IN=$JAR_IN
CSE_ID=$id; CSE_NAME=$name; CSE_TYPE=$ct; NODE_IP=${IP[$1]}; STANDBY_IN=$sb
EOF
}

# Generate this node's loop-free mesh config (one out-only bridge per other
# ACTIVE node) and upload it to the given remote path.
upload_mesh() {  # name remote-path
  local n=$1 dst=$2 peers=() m mesh
  for m in "${ACTIVE[@]}"; do [ "$m" = "$n" ] || peers+=("${IP[$m]}"); done
  [ -n "${INV_ADDR[$n]}" ] || { echo "FATAL: $n has no sui_address in $INVENTORY"; exit 1; }
  mesh=$(mktemp)
  bash "$REPO/deploy/mosquitto/gen-mesh-conf.sh" "${IP[$n]}" "${INV_ADDR[$n]}" "${peers[@]}" > "$mesh"
  scp_n "$n" "$mesh" "$dst"; rm -f "$mesh"
}

mesh() {
  # Always every active node: a bridge list is only correct if all nodes agree.
  [ -z "${ONLY:-}" ] || { echo "FATAL: 'mesh' always runs on every active node (unset ONLY)"; exit 1; }
  for n in "${ACTIVE[@]}"; do
    say "mesh $n (${#ACTIVE[@]} nodes)"
    ssh_n "$n" "mkdir -p $RT/v8 $RT/mosquitto/data"
    upload_mesh "$n" "$RT/v8/mosquitto-mesh.conf"
    ssh_n "$n" "grep -c '^connection' $RT/v8/mosquitto-mesh.conf | sed 's/^/bridges: /'
      cp $RT/v8/mosquitto-mesh.conf $RT/mosquitto/mosquitto-mesh.conf
      if docker inspect mosquitto >/dev/null 2>&1; then docker restart mosquitto >/dev/null && echo 'broker restarted'; else echo 'no broker yet (deploy will start it)'; fi"
  done
}

prepare() {
  [ -f "$JAR_LOCAL" ] || { echo "FATAL: no bundle at $JAR_LOCAL - run scripts/build_bundle.sh in WSL"; exit 1; }
  local sha; sha=$(sha256sum "$JAR_LOCAL" | cut -d' ' -f1)
  echo "bundle sha256: $sha"
  for n in "${NODES[@]}"; do
    say "prepare $n (${IP[$n]})"
    ssh_n "$n" "mkdir -p $RT/v8 $RT/state $RT/mosquitto/data"
    scp_n "$n" "$JAR_LOCAL" "$RT/v8/sui.jar"
    scp_n "$n" "$REPO/deploy/v8/host/provision-das.sh" "$RT/v8/provision-das.sh"
    scp_n "$n" "$REPO/deploy/v8/host/das-watchdog.sh" "$RT/v8/das-watchdog.sh"
    # Loop-free mesh config (per-origin out-only bridges; see gen-mesh-conf.sh).
    upload_mesh "$n" "$RT/v8/mosquitto-mesh.conf"
    { remote_env "$n"; cat <<'EOF'
got=$(sha256sum "$RT/v8/sui.jar" | cut -d' ' -f1)
[ "$got" = "$WANT" ] || { echo "FATAL: uploaded bundle sha256 $got != $WANT"; exit 1; }
echo "bundle upload verified"

# Nodes added after v7 (scripts/onboard_node.sh) have no v7 state and no
# v7-final snapshot; their v8 image is built from :$NAME-base instead.
V7_NODE=yes
if ! docker image inspect "$IMG:$NAME-v7-final" >/dev/null 2>&1 && docker image inspect "$IMG:$NAME-base" >/dev/null 2>&1; then
  V7_NODE=no
fi

# v7 config backup (once)
if [ "$V7_NODE" = yes ] && [ ! -d "$RT/v7-backup-$STAMP" ]; then
  mkdir -p "$RT/v7-backup-$STAMP"
  cp "$RT/sui.properties" "$RT/sui.mappings.properties" "$RT/v7-backup-$STAMP/"
  sudo cp /usr/local/bin/provision-das.sh "$RT/v7-backup-$STAMP/provision-das.sh"
  sudo cp /usr/local/bin/das-watchdog.sh  "$RT/v7-backup-$STAMP/das-watchdog.sh"
  echo "v7 config + host scripts backed up to $RT/v7-backup-$STAMP"
fi

# FM4: cseType must already be in-cse in the live container (the fix lives
# only in its writable layer, which is why the snapshot is taken from it).
# Read it from the v7 snapshot when it exists: that is what the v8 image is
# built from, and it works even when the node's container is stopped.
if [ "$V7_NODE" = no ]; then
  ct=$(docker run --rm --entrypoint sh "$IMG:$NAME-base" -c "grep -E '^org.eclipse.om2m.cseType=' $CONF/config.ini" || true)
elif docker image inspect "$IMG:$NAME-v7-final" >/dev/null 2>&1; then
  ct=$(docker run --rm --entrypoint sh "$IMG:$NAME-v7-final" -c "grep -E '^org.eclipse.om2m.cseType=' $CONF/config.ini" || true)
else
  ct=$(docker exec om2m-active sh -c "grep -E '^org.eclipse.om2m.cseType=' $CONF/config.ini" || true)
fi
[ "$ct" = "org.eclipse.om2m.cseType=in-cse" ] || { echo "FATAL: config.ini has '$ct' (FM4)"; exit 1; }

# Rollback point for the Mcc-registration rollout (2026-12): the image and
# config that ran before per-node CSE-IDs, kept once ('rollback-mcc').
if docker image inspect "$IMG:$NAME-v8" >/dev/null 2>&1 && ! docker image inspect "$IMG:$NAME-v8-premcc" >/dev/null 2>&1; then
  if [ "$(docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "grep -E '^org.eclipse.om2m.cseAuthentication=' $CONF/config.ini" || true)" != "org.eclipse.om2m.cseAuthentication=false" ]; then
    docker tag "$IMG:$NAME-v8" "$IMG:$NAME-v8-premcc"
    mkdir -p "$RT/premcc-backup"
    cp "$RT/sui.properties" "$RT/sui.mappings.properties" "$RT/premcc-backup/"
    sudo cp /usr/local/bin/provision-das.sh /usr/local/bin/das-watchdog.sh "$RT/premcc-backup/"
    echo "Mcc rollback point: $IMG:$NAME-v8-premcc + $RT/premcc-backup/"
  fi
fi

# Rollback point: snapshot of the live v7 container (once). Never on a
# post-v7 node: its om2m-active is a v8 container.
if [ "$V7_NODE" = yes ]; then
  if ! docker image inspect "$IMG:$NAME-v7-final" >/dev/null 2>&1; then
    docker commit om2m-active "$IMG:$NAME-v7-final" >/dev/null
    echo "snapshot: $IMG:$NAME-v7-final"
  fi
  BASE="$IMG:$NAME-v7-final"
else
  BASE="$IMG:$NAME-base"
fi

# v8 image = v7 snapshot (or :$NAME-base) + new bundle + cleared Equinox cache. Built in a
# throwaway container; the running one is never touched.
# Durable resource DB (2026-11-16): OM2M keeps its resources in an H2 file DB
# (./database/mndb), but dbReset=true wiped it at every start and it lived in
# the container layer, so stored readings were lost on every restart/recreate.
# The image now keeps it (dbReset=false) and writes every commit through
# (WRITE_DELAY=0; H2's default 500 ms delay would lose acknowledged writes on a
# kill). The directory itself is a host volume ($RT/om2m-db, see deploy_node).
docker rm -f om2m-v8-prep >/dev/null 2>&1 || true
cat > "$RT/v8/durable-db.sh" <<'DBEOF'
set -e
CONF="$1"; CSE_ID="$2"; CSE_NAME="$3"; CSE_TYPE="$4"; NODE_IP="$5"
rm -rf "$CONF/org.eclipse.osgi"
# Per-node CSE identity (Mcc registration, 2026-12). Every node used to run the
# same in-cse/in-name; registration needs a unique CSE-ID per node. OM2M's own
# upward registration stays off (cseAuthentication=false): it only runs on an
# empty DB and cannot follow the moving parent, so the plugin's MccRegistrar
# registers at the current on-chain parent instead. cseType is in-cse for the
# IN-CSE node and mn-cse for the others; with OM2M's registration off this does
# not bring back the FM4 5103 loop. cseBaseAddress was rpi1's on every node.
sed -i -E "s/^org\.eclipse\.om2m\.cseBaseId=.*/org.eclipse.om2m.cseBaseId=$CSE_ID/; s/^org\.eclipse\.om2m\.cseBaseName=.*/org.eclipse.om2m.cseBaseName=$CSE_NAME/; s/^org\.eclipse\.om2m\.cseType=.*/org.eclipse.om2m.cseType=$CSE_TYPE/; s/^org\.eclipse\.om2m\.cseAuthentication=.*/org.eclipse.om2m.cseAuthentication=false/; s/^org\.eclipse\.om2m\.cseBaseAddress=.*/org.eclipse.om2m.cseBaseAddress=$NODE_IP/" "$CONF/config.ini"
sed -i -E 's/^org\.eclipse\.om2m\.dbReset=.*/org.eclipse.om2m.dbReset=false/' "$CONF/config.ini"
sed -i -E 's#^org\.eclipse\.om2m\.dbUrl=.*#org.eclipse.om2m.dbUrl=jdbc\\:h2\\:./database/mndb;MULTI_THREADED\\=1;WRITE_DELAY\\=0#' "$CONF/config.ini"
DBEOF
docker create --name om2m-v8-prep --entrypoint sh "$BASE" /durable-db.sh "$CONF" "$CSE_ID" "$CSE_NAME" "$CSE_TYPE" "$NODE_IP" >/dev/null
docker cp "$RT/v8/durable-db.sh" om2m-v8-prep:/durable-db.sh
docker start -a om2m-v8-prep
docker cp "$RT/v8/sui.jar" "om2m-v8-prep:$JAR_IN"
docker commit \
  --change 'ENTRYPOINT ["/root/start_scripts/start_arm64.sh"]' \
  --change "CMD [\"8282\",\"$CSE_TYPE\",\"9090\"]" \
  om2m-v8-prep "$IMG:$NAME-v8" >/dev/null
docker rm om2m-v8-prep >/dev/null
inimg=$(docker run --rm --entrypoint sha256sum "$IMG:$NAME-v8" "$JAR_IN" | cut -d' ' -f1)
[ "$inimg" = "$WANT" ] || { echo "FATAL: bundle in image $inimg != $WANT"; exit 1; }
docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "[ ! -d $CONF/org.eclipse.osgi ]" \
  || { echo "FATAL: Equinox cache still present in v8 image"; exit 1; }
docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "grep -qx 'org.eclipse.om2m.dbReset=false' $CONF/config.ini && grep -q 'WRITE_DELAY' $CONF/config.ini" \
  || { echo "FATAL: durable DB settings missing from config.ini"; exit 1; }
want_ids="org.eclipse.om2m.cseAuthentication=false org.eclipse.om2m.cseBaseAddress=$NODE_IP org.eclipse.om2m.cseBaseId=$CSE_ID org.eclipse.om2m.cseBaseName=$CSE_NAME org.eclipse.om2m.cseType=$CSE_TYPE"
got_ids=$(docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "grep -E '^org.eclipse.om2m.(cseBaseId|cseBaseName|cseType|cseAuthentication|cseBaseAddress)=' $CONF/config.ini" | sort | tr '\n' ' ' | sed 's/ $//')
[ "$got_ids" = "$want_ids" ] || { echo "FATAL: CSE identity in image is '$got_ids', want '$want_ids'"; exit 1; }
echo "CSE identity: /$CSE_ID ($CSE_NAME, $CSE_TYPE, $NODE_IP), OM2M self-registration off"
echo "durable OM2M DB: $(docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "grep -E '^org.eclipse.om2m.db(Reset|Url)=' $CONF/config.ini" | tr '\n' ' ')"
echo "image $IMG:$NAME-v8 built: bundle verified, Equinox cache cleared"

# v11: the warm-standby /in-cse image: same bundle, identity in-cse/in-name/in-cse.
if [ "$STANDBY_IN" = true ]; then
  docker rm -f om2m-v8-prep >/dev/null 2>&1 || true
  docker create --name om2m-v8-prep --entrypoint sh "$BASE" /durable-db.sh "$CONF" in-cse in-name in-cse "$NODE_IP" >/dev/null
  docker cp "$RT/v8/durable-db.sh" om2m-v8-prep:/durable-db.sh
  docker start -a om2m-v8-prep
  docker cp "$RT/v8/sui.jar" "om2m-v8-prep:$JAR_IN"
  docker commit \
    --change 'ENTRYPOINT ["/root/start_scripts/start_arm64.sh"]' \
    --change 'CMD ["8282","in-cse","9090"]' \
    om2m-v8-prep "$IMG:$NAME-v8-in" >/dev/null
  docker rm om2m-v8-prep >/dev/null
  inimg=$(docker run --rm --entrypoint sha256sum "$IMG:$NAME-v8-in" "$JAR_IN" | cut -d' ' -f1)
  [ "$inimg" = "$WANT" ] || { echo "FATAL: bundle in standby image $inimg != $WANT"; exit 1; }
  got_ids=$(docker run --rm --entrypoint sh "$IMG:$NAME-v8-in" -c "grep -E '^org.eclipse.om2m.(cseBaseId|cseType|cseAuthentication)=' $CONF/config.ini" | sort | tr '\n' ' ' | sed 's/ $//')
  [ "$got_ids" = "org.eclipse.om2m.cseAuthentication=false org.eclipse.om2m.cseBaseId=in-cse org.eclipse.om2m.cseType=in-cse" ] \
    || { echo "FATAL: standby identity is '$got_ids'"; exit 1; }
  echo "image $IMG:$NAME-v8-in built: warm-standby /in-cse"
fi

# Durable broker config is the generated loop-free mesh; keep the old one once.
if [ "$V7_NODE" = yes ]; then
  [ -f "$RT/v7-backup-$STAMP/mosquitto-mesh.conf" ] || cp /tmp/mosquitto-mesh.conf "$RT/v7-backup-$STAMP/mosquitto-mesh.conf"
fi
grep -q " out 0" "$RT/v8/mosquitto-mesh.conf" || { echo "FATAL: generated mesh config looks wrong"; exit 1; }
sudo chown 1883:1883 "$RT/mosquitto/data"
echo "prepare done"
EOF
    } | sed "1a WANT=$sha" | ssh_n "$n" bash -s
  done
}

cluster() {
  say "create the v8 failover cluster (bootstrap step 14; lease starts now)"
  wsl_run "cd /mnt/c/Users/Mouaz/Desktop/files/sui-om2m && bash scripts/v8/02_bootstrap.sh --execute" \
    | grep -E "^\[14\]|OK:|FATAL|FAIL|SKIP" | head
  grep -q '^export CLUSTER=' "$REPO/deploy/v8/deployment.env" || { echo "FATAL: CLUSTER not recorded"; exit 1; }
}

config() {
  say "generate per-node config from deployment.env"
  wsl_run "cd /mnt/c/Users/Mouaz/Desktop/files/sui-om2m && bash scripts/v8/03_gen_config.sh" | tail -8
  for n in "${NODES[@]}"; do
    local d="$REPO/deploy/v8/nodes/$n"
    [ -f "$d/sui.properties" ] || { echo "FATAL: $d/sui.properties missing"; exit 1; }
    scp_n "$n" "$d/sui.properties" "$RT/v8/sui.properties"
    scp_n "$n" "$d/sui.mappings.properties" "$RT/v8/sui.mappings.properties"
    echo "$n: config uploaded"
  done
}

deploy_node() {
  { remote_env "$1"; echo "MODE=$2"; cat <<'EOF'
for f in sui.jar sui.properties sui.mappings.properties provision-das.sh das-watchdog.sh mosquitto-mesh.conf; do
  [ -f "$RT/v8/$f" ] || { echo "FATAL: $RT/v8/$f missing (run prepare + config)"; exit 1; }
done
docker image inspect "$IMG:$NAME-v8" >/dev/null || { echo "FATAL: no v8 image"; exit 1; }

# Retire the current containers: switch keeps the v7 ones for rollback,
# redeploy just replaces the v8 ones.
if [ "$MODE" = switch ]; then
  docker rm -f om2m-in >/dev/null 2>&1 || true
  docker stop mosquitto om2m-active >/dev/null
  docker rename mosquitto mosquitto-v7-old && docker update --restart no mosquitto-v7-old >/dev/null
  docker rename om2m-active om2m-v7-old && docker update --restart no om2m-v7-old >/dev/null
else
  # (a freshly onboarded node has neither container yet)
  for c in mosquitto om2m-active om2m-in; do
    if docker inspect "$c" >/dev/null 2>&1; then docker rm -f "$c" >/dev/null; fi
  done
fi

# Durable sources of truth (v7 copies are in v7-backup-*).
cp "$RT/v8/mosquitto-mesh.conf" "$RT/mosquitto/mosquitto-mesh.conf"
cp "$RT/v8/sui.properties" "$RT/sui.properties"
cp "$RT/v8/sui.mappings.properties" "$RT/sui.mappings.properties"
cp "$RT/sui.properties" /tmp/sui.properties
cp "$RT/sui.mappings.properties" /tmp/sui.mappings.properties
# Legacy v7 mount (start_mn_cse.sh); nothing in v8 reads it. It is a DIRECTORY on
# every node: docker created it on rpi1-3, and their images (and the :rpiN-base
# copies of rpi1-v7-final on rpi4/rpi5) carry a directory there, so the host side
# must be one too (an empty file here made rpi4's first deploy fail, 2026-11-10).
[ -f /tmp/current-parent-poa ] && [ ! -s /tmp/current-parent-poa ] && rm -f /tmp/current-parent-poa
mkdir -p /tmp/current-parent-poa
# The resource DB belongs to one CSE-ID: a node's in-cse DB stays in om2m-db
# (also the DB that rollback-mcc returns to); a node with its own CSE-ID gets
# om2m-db-<cse-id>. The id is read from the image, so a rollback image picks its DB.
IMG_CSE=$(docker run --rm --entrypoint sh "$IMG:$NAME-v8" -c "grep -E '^org.eclipse.om2m.cseBaseId=' $CONF/config.ini" | cut -d= -f2)
[ -n "$IMG_CSE" ] || { echo "FATAL: no cseBaseId in $IMG:$NAME-v8"; exit 1; }
if [ "$IMG_CSE" = in-cse ]; then DBDIR="$RT/om2m-db"; else DBDIR="$RT/om2m-db-$IMG_CSE"; fi
mkdir -p "$DBDIR"
# A newer sui CLI than the one baked into the image (council votes, upgrade
# signatures): ~/sui-runtime-config/bin/sui, mounted over /usr/local/bin/sui.
SUI_MOUNT=""; [ -x "$RT/bin/sui" ] && SUI_MOUNT="-v $RT/bin/sui:/usr/local/bin/sui:ro"

# --- THE container definitions (the only place they live) ---
# Broker first, so the mesh is up when the CSE starts gossiping.
docker run -d --name mosquitto --restart unless-stopped --network host \
  --log-driver json-file --log-opt max-size=10m --log-opt max-file=3 \
  -v "$RT/mosquitto/mosquitto-mesh.conf:/mosquitto/config/mosquitto.conf:ro" \
  -v "$RT/mosquitto/data:/mosquitto/data" \
  eclipse-mosquitto:2 /usr/sbin/mosquitto -c /mosquitto/config/mosquitto.conf >/dev/null
echo "broker started (loop-free mesh, durable config, rotated logs)"

docker run -d --name om2m-active --restart unless-stopped \
  --log-driver json-file --log-opt max-size=50m --log-opt max-file=5 \
  -p 8282:8282 -p 8080:8282 \
  -v /home/user/.sui/sui_config:/root/.sui/sui_config:rw \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$RT/sui.properties:$CONF/sui.properties" \
  -v "$RT/sui.mappings.properties:$CONF/sui.mappings.properties" \
  -v /tmp/current-parent-poa:/tmp/current-parent-poa \
  -v "$RT/state:/var/lib/sui-om2m" \
  -v "$DBDIR:$PRODUCT/database" \
  $SUI_MOUNT \
  "$IMG:$NAME-v8" >/dev/null
echo "CSE /$IMG_CSE started on $IMG:$NAME-v8 (resource DB on the host: $DBDIR)"

# v11: the warm-standby /in-cse. Same plugin, run in standby mode: no failover,
# no trust engine, no Mcc; its DAS refuses every consult until the chain names
# this node parent. It pays gas from the address balance so it never contends
# with the MN-CSE for the node's gas coin (both sign as the node).
if [ "$STANDBY_IN" = true ]; then
  docker image inspect "$IMG:$NAME-v8-in" >/dev/null || { echo "FATAL: no standby image (run prepare)"; exit 1; }
  { cat "$RT/sui.properties"
    echo; echo "# --- warm-standby /in-cse overrides (04_cutover.sh) ---"
    echo "sui.standby.mode=true"; echo "sui.mcc.enabled=false"; echo "failover.early.claim.enabled=false"
    echo "sui.cse.id=in-cse"; echo "sui.cse.name=in-name"; echo "sui.cse.type=1"
    echo "sui.gas.source=address"
    echo "sui.das.deny.log.path=/var/lib/sui-om2m/deny-log.jsonl"; } > "$RT/sui-standby.properties"
  mkdir -p "$RT/om2m-db-standby" "$RT/state-standby"
  docker run -d --name om2m-in --restart unless-stopped \
    --log-driver json-file --log-opt max-size=50m --log-opt max-file=5 \
    -e JAVA_TOOL_OPTIONS=-Xmx384m \
    -p 8283:8282 \
    -v /home/user/.sui/sui_config:/root/.sui/sui_config:ro \
    -v "$RT/sui-standby.properties:$CONF/sui.properties" \
    -v "$RT/sui.mappings.properties:$CONF/sui.mappings.properties" \
    -v /tmp/current-parent-poa:/tmp/current-parent-poa \
    -v "$RT/state-standby:/var/lib/sui-om2m" \
    -v "$RT/om2m-db-standby:$PRODUCT/database" \
    $SUI_MOUNT \
    "$IMG:$NAME-v8-in" >/dev/null
  echo "standby /in-cse started on $IMG:$NAME-v8-in, port 8283 (resource DB: $RT/om2m-db-standby)"
elif docker inspect om2m-in >/dev/null 2>&1; then
  docker rm -f om2m-in >/dev/null; echo "standby /in-cse removed (STANDBY_IN=false)"
fi

sudo install -m 755 "$RT/v8/provision-das.sh" /usr/local/bin/provision-das.sh
sudo install -m 755 "$RT/v8/das-watchdog.sh"  /usr/local/bin/das-watchdog.sh
echo "v8 host provisioning installed"
EOF
  } | ssh_n "$1" bash -s
}

provision_node() {
  ssh_n "$1" 'for pair in om2m-active:8282 om2m-in:8283; do C=${pair%%:*}; P=${pair#*:}
    docker inspect "$C" >/dev/null 2>&1 || continue
    CSE=$(docker exec "$C" sh -c "grep -E ^org.eclipse.om2m.cseBaseId= '"$CONF"'/config.ini" | cut -d= -f2)
    for i in $(seq 1 60); do c=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:$P/~/$CSE -H "X-M2M-Origin: admin:admin"); [ "$c" = "200" ] && break; sleep 5; done
    echo "CSE /$CSE ($C): HTTP $c"; OM2M_CONTAINER=$C BASE=http://127.0.0.1:$P /usr/local/bin/provision-das.sh
  done'
}

switch() {
  for n in "${NODES[@]}"; do say "switch $n"; deploy_node "$n" switch; done
  for n in "${NODES[@]}"; do say "provision $n"; provision_node "$n"; done
}

redeploy() {
  for n in "${NODES[@]}"; do say "redeploy $n"; deploy_node "$n" redeploy; done
  for n in "${NODES[@]}"; do say "provision $n"; provision_node "$n"; done
}

verify() {
  for n in "${NODES[@]}"; do
    say "verify $n (/${INV_CSEID[$n]})"
    ssh_n "$n" "C=${INV_CSEID[$n]}; N=$(inv_cse_name "$n"); "'docker ps --format "{{.Names}} {{.Image}} {{.Status}}" | grep -E "om2m-active|mosquitto" | grep -v old
      echo "CSE /$C: $(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8282/~/$C -H "X-M2M-Origin: admin:admin")"
      echo "restart policy: $(docker inspect om2m-active --format "{{.HostConfig.RestartPolicy.Name}}"), log: $(docker inspect om2m-active --format "{{json .HostConfig.LogConfig.Config}}")"
      docker logs --since 15m om2m-active 2>&1 | grep -iE "NativePtbBuilder ready|Lease anchored|PoA published|Lease anchor failed|B6 observer epoch|\[mcc\]|Exception|ERROR" | tail -8
      echo "remoteCSEs: $(curl -s "http://127.0.0.1:8282/~/$C?fu=1&ty=16" -H "X-M2M-Origin: admin:admin" -H "Accept: application/json" | tr -d " 
")"
      for r in sui-das sui-dac-ae; do echo "$r: $(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8282/~/$C/$N/$r -H "X-M2M-Origin: admin:admin")"; done'
  done
  say "gossip wire format on the mesh (expect v2)"
  ssh_n "$DAS" 'timeout 15 docker exec mosquitto mosquitto_sub -h 127.0.0.1 -t "om2m/trust/obs/#" 2>/dev/null | cut -c1-40 | sort | uniq -c | head'
  say "C2: ordinary RETRIEVE on the DAC-protected AE as Csensor-001 (mapped on $DAS)"
  ssh_n "$DAS" "C=${INV_CSEID[$DAS]}; N=$(inv_cse_name "$DAS"); "'curl -s -o /dev/null -w "HTTP %{http_code}
" http://127.0.0.1:8282/~/$C/$N/sui-dac-ae -H "X-M2M-Origin: Csensor-001" -H "Accept: application/json"; sleep 6; docker logs --since 30s om2m-active 2>&1 | grep -iE "Sui (GRANT|DENY)|No Sui mapping|DAC consult" | tail -4'
}

rollback_mcc() {
  for n in "${NODES[@]}"; do
    say "rollback-mcc $n"
    { remote_env "$n"; cat <<'EOF'
docker image inspect "$IMG:$NAME-v8-premcc" >/dev/null 2>&1 || { echo "FATAL: no $IMG:$NAME-v8-premcc - nothing to roll back to"; exit 1; }
[ -f "$RT/premcc-backup/sui.properties" ] || { echo "FATAL: no $RT/premcc-backup/sui.properties"; exit 1; }
docker tag "$IMG:$NAME-v8" "$IMG:$NAME-v8-mcc-rolledback" 2>/dev/null || true
docker tag "$IMG:$NAME-v8-premcc" "$IMG:$NAME-v8"
docker rm -f om2m-in >/dev/null 2>&1 || true
cp "$RT/premcc-backup/sui.properties" "$RT/premcc-backup/sui.mappings.properties" "$RT/v8/"
cp "$RT/premcc-backup/provision-das.sh" "$RT/premcc-backup/das-watchdog.sh" "$RT/v8/"
echo "$NAME: :$NAME-v8 is the pre-Mcc image again; config + host scripts restored to $RT/v8/"
EOF
    } | ssh_n "$n" bash -s
    deploy_node "$n" redeploy
  done
  for n in "${NODES[@]}"; do say "provision $n"; provision_node "$n"; done
}

rollback() {
  for n in "${NODES[@]}"; do
    say "rollback $n"
    { remote_env "$n"; cat <<'EOF'
if [ ! -d "$RT/v7-backup-$STAMP" ] && docker image inspect "$IMG:$NAME-base" >/dev/null 2>&1; then
  echo "$NAME joined after v7 (no v7 history): nothing to roll back to - left on v8"; exit 0
fi
[ -d "$RT/v7-backup-$STAMP" ] || { echo "FATAL: no $RT/v7-backup-$STAMP (v7 config) - cannot roll back"; exit 1; }
if docker inspect om2m-v7-old >/dev/null 2>&1; then
  MODE=containers   # before 'cleanup': the stopped v7 containers still exist
elif docker image inspect "$IMG:$NAME-v7-final" >/dev/null 2>&1; then
  MODE=image        # after 'cleanup': recreate them from the :rpiN-v7-final snapshot
else
  echo "FATAL: neither om2m-v7-old nor $IMG:$NAME-v7-final exists - nothing to roll back to"; exit 1
fi
docker rm -f om2m-active mosquitto >/dev/null 2>&1 || true
cp "$RT/v7-backup-$STAMP/sui.properties" "$RT/v7-backup-$STAMP/sui.mappings.properties" "$RT/"
cp "$RT/sui.properties" /tmp/sui.properties; cp "$RT/sui.mappings.properties" /tmp/sui.mappings.properties
sudo install -m 755 "$RT/v7-backup-$STAMP/provision-das.sh" /usr/local/bin/provision-das.sh
sudo install -m 755 "$RT/v7-backup-$STAMP/das-watchdog.sh"  /usr/local/bin/das-watchdog.sh
if [ "$MODE" = containers ]; then
  docker rename om2m-v7-old om2m-active && docker update --restart unless-stopped om2m-active >/dev/null
  docker rename mosquitto-v7-old mosquitto && docker update --restart unless-stopped mosquitto >/dev/null
  docker start mosquitto om2m-active >/dev/null
else
  # The v7 definitions (RECOVERY.md "Full recovery sequence", step 3). The
  # snapshot keeps the v7 image's entrypoint, Cmd and Env (checked 2026-11-10),
  # so only ports and mounts are restated here. The v7 broker config is the
  # full-mesh one that loops (ROLLOUT_V8.md F) - rolling back brings that back.
  cp "$RT/v7-backup-$STAMP/mosquitto-mesh.conf" /tmp/mosquitto-mesh.conf
  docker run -d --name mosquitto --restart unless-stopped --network host \
    -v /tmp/mosquitto-mesh.conf:/mosquitto/config/mosquitto.conf:ro \
    eclipse-mosquitto:2 /usr/sbin/mosquitto -c /mosquitto/config/mosquitto.conf >/dev/null
  docker run -d --name om2m-active --restart unless-stopped -p 8282:8282 -p 8080:8282 \
    -v /home/user/.sui/sui_config:/root/.sui/sui_config:rw \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v /tmp/sui.properties:$CONF/sui.properties \
    -v /tmp/sui.mappings.properties:$CONF/sui.mappings.properties \
    -v /tmp/current-parent-poa:/tmp/current-parent-poa \
    "$IMG:$NAME-v7-final" >/dev/null
fi
echo "rolled back to v7 ($MODE)"
EOF
    } | ssh_n "$n" bash -s
  done
}

cleanup() {
  for n in "${NODES[@]}"; do
    say "cleanup $n"
    ssh_n "$n" 'docker rm om2m-v7-old mosquitto-v7-old 2>/dev/null; echo "v7 containers removed; rollback images kept:"; docker images --format "{{.Repository}}:{{.Tag}}" | grep -E "v7-final|v8"'
  done
}

case "$CMD" in
  prepare|cluster|config|switch|redeploy|verify|mesh|rollback|cleanup) "$CMD" ;;
  rollback-mcc) rollback_mcc ;;
  *) sed -n '2,38p' "$0"; exit 1 ;;
esac
