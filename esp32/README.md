# ESP32 sensing layer (cluster edition)

ESP32 sensors feed the Sui-OM2M testbed. A sensor attaches to **any** Pi of the
cluster and moves to another one when its Pi, its broker or its bridge fails. Its
readings are stored **once**, on the cluster's current parent, as an `<AE>` that an
ordinary oneM2M RETRIEVE can only read after an on-chain decision by the Sui DAS.
Each sensor also has its **own on-chain identity**: an Ed25519 key made on the
device, whose Sui address a council vote registers. Every message is signed, and the
bridges store only messages signed by a registered, unrevoked device (§7).

The design, the failure modes and the verification are in `DESIGN.md`; credits are
in `AUTHORS.md`.

```
esp32/
  firmware/esp32_sensor_node/   esp32_sensor_node.ino, config.h, cluster.h (broker selection),
                                device_key.h (the device's own Ed25519 key, libsodium)
  pi/                           om2m_ipe_bridge.py (runs on every Pi), esp_identity.py
                                (signature format + on-chain registry lookup), bridge.conf.example,
                                members.conf.example, install.sh, systemd/, smoke_test.sh
  das/                          protect_sensor.sh (council votes), protected_read.sh (on the parent)
  sim/                          esp32_sim.py, mock_cse.py, chain_sim.py, mock_sui_gql.py,
                                tcp_proxy.py, run_e2e.py, run_cluster_e2e.py, firmware_hostcheck/
  tests/                        test_selector.py, test_bridge_unit.py, test_identity.py,
                                test_fw_signatures.py (C++ firmware signatures checked in Python)
  simulate.py                   the whole 5-node testbed + dashboard on one laptop
  deploy_to_pis.sh              check | members | install <rpiN|all> | status
  run_all_tests.sh              every offline check
  evidence/                     test runs, mutation checks, live logs
```

## 1. Offline: no hardware, no Pi, no wallet

On Linux or WSL you need `g++`, `mosquitto`, and Python 3 with `paho-mqtt`,
`requests` and `flask` (`sudo apt install mosquitto python3-paho-mqtt
python3-requests python3-flask g++`). Then:

```
./run_all_tests.sh              # selector vectors (C++ + Python), firmware host build,
                                # bridge unit tests, single-node e2e, 5-node cluster e2e,
                                # dashboard self-test  -> "ALL TEST GROUPS PASSED"
python3 simulate.py             # dashboard at http://127.0.0.1:8000
```

Without installing anything on a host, run the same suite in a throwaway
container (default: on rpi1 over ssh; `E2E_HOST=local` for this machine's docker):

```
esp32/sim/run_e2e_in_docker.sh  # debian + g++ + mosquitto + pinned paho/requests/flask,
                                # --network none, sources mounted read-only;
                                # container, image and temp dir removed afterwards
```

The sims bind only 127.0.0.1 ports inside the container, so they cannot touch the
live brokers. Last run: `evidence/e2e_in_docker_2026-11-11.txt`.

From the dashboard you can:
- power a sensor off;
- inject bad payloads, or replay a reading into another node's broker;
- **kill a node's broker** (the sensor fails over) or **make another node the parent**
  (writes follow);
- restart or stop OM2M (tree wipe or outage);
- **protect** a sensor on-chain, then read it through the DAS;
- drop the parent's trust.

## 2. Hardware day: flashing an ESP32

1. In the Arduino IDE, install the `esp32` board package and these libraries:
   **PubSubClient**, **DHT sensor library** and Adafruit Unified Sensor. Choose the
   board "ESP32 Dev Module". Use esp32 core **3.2.0** (tested). Core 3.0.7 does
   not link: its bundled libsodium is missing the AEGIS symbols that
   `sodium_init` needs.

   Without the IDE: `esp32/firmware/build_in_docker.sh` compiles the sketch in a
   throwaway container on rpi1 with pinned versions (arduino-cli 1.1.1, core
   3.2.0, PubSubClient 2.8, DHT sensor library 1.4.6, Adafruit Unified Sensor
   1.1.14). The `.bin` files land in `esp32/firmware/build/` (not committed;
   `SHA256SUMS` and `build.log` are). Create `config_local.h` (step 2) first,
   because the Wi-Fi settings are compiled in. Flash with
   `esptool.py write_flash 0x0 build/esp32_sensor_node.ino.merged.bin`.
   If a board's serial link drops partway through ("The chip stopped
   responding"), use `firmware/flash_chunked.py` instead: it writes the same
   image in hash-verified 64 KB pieces and retries each one (hold BOOT for the
   whole run). It is for a first flash only; a board with a registered key gets
   only the app (`write_flash 0x10000 build/esp32_sensor_node.ino.bin`), which
   keeps the key in NVS. The verified build of 11 Nov 2026 (default `config.h`): 1,062,826 bytes
   (81% of flash), 0 warnings, all five pinned ack keys present. The VIP build
   of 16 Nov 2026 (testbed `config_local.h`): 1,062,762 bytes (81%), the VIP
   compiled in, the password absent from `build.log`.
2. **Testbed (one cluster address):** copy
   `firmware/esp32_sensor_node/config_local.h.example` to `config_local.h`
   (gitignored, never commit it) and put the Wi-Fi password in it. It sets:
   - `WIFI_SSID "ESB1032-2.4"` (the ESP32 is 2.4 GHz only; the Pis use
     `ESB1032-5`, the same router and LAN `192.168.1.0/24`);
   - `CLUSTER_SEEDS "cluster=192.168.1.250:1883"`, `HOME_NODE "cluster"`,
     `CLUSTER_ALLOW_PREFIX "192.168.1.250"`: the board only ever connects to
     the **cluster VIP**. keepalived keeps it on the current on-chain parent,
     and moves it within seconds if that Pi's broker or bridge fails or the
     parent changes (`deploy/vip/README.md`). With one seed the board retries
     every ≤ 2 s.
   - `DEVICE_ID` (uncomment): unique, lowercase, digits and `-` only.

   `config_local.h` overrides `config.h`; the build scripts never copy it into
   logs or evidence (only into the compiled binary). On a network with no VIP,
   leave `config_local.h` out: `config.h` then lists all five Pis by their wired
   addresses with `HOME_NODE` as the preferred one, and later nodes are learned
   at run time.

   **Router:** keep `192.168.1.250` out of the router's DHCP pool.

   The bridges' ack public keys are pinned in `ack_keys.h` (generated, committed).
   If a node was added or reinstalled with a new key, run `firmware/gen_ack_keys.sh`
   first. On boot the board prints `[ack] 5 pinned bridge ack key(s)`; with none it
   accepts no ack and says so.
3. Wiring: the four testbed boards each carry one sensor (MQ-7, LDR, DHT11, PIR),
   chosen by the node number (`NODE_PROFILE`); pins, wiring, fields and the
   one-command flash script (`firmware/flash_node.ps1`) are in
   [firmware/NODES.md](firmware/NODES.md). Without a profile the
   fw 2.4 layout applies: DHT11 VCC→3.3 V, DATA→GPIO4, GND→GND, and the LDR divider
   into GPIO34 (LDR to 3.3 V, 10 kΩ to GND).
4. Upload. Hold BOOT if it hangs on "Connecting…". In the Serial Monitor at 115200
   you should see:
   - `[wifi] connected`;
   - `[mqtt] connected to cluster (192.168.1.250) … session <epoch>.1`;
   - `[id] device key pk=… sui_address=0x…` and the exact `council.sh … id-register`
     command for this board (the key is created on the first boot, kept in NVS, and
     never printed);
   - `[pub] ok seq=…`.

   Until that address is registered on-chain (§7), every bridge rejects the board's
   readings (`auth:device_not_registered` in the bridge log) and the board keeps them
   buffered. libsodium (`sodium.h`) ships with the esp32 Arduino core. For a deployment,
   turn on NVS/flash encryption so the key cannot be read off a stolen board.

   Unplug its home Pi's network and you should see `[mqtt] lost rpi2, failing over`
   and then `connected to rpi3`.

## 3. Deploying the bridge on the Pis

Run this from the laptop, on the VPN. It uses SSH key auth only
(`~/.ssh/id_ed25519_suiom2m`).

```
./deploy_to_pis.sh check        # SSH, OM2M, acp_sui_dac / sui-dac / sui-das, broker, deps,
                                # and the node-to-node :8282 matrix (writes go to the parent)
./deploy_to_pis.sh members      # writes pi/members.conf from deploy/inventory.tsv
./deploy_to_pis.sh install rpi2 # one node first: install + smoke test
./deploy_to_pis.sh install all
./deploy_to_pis.sh status
```

`install` never touches the OM2M container, `sui.properties`, the mappings or the
broker mesh. It reads the cluster id and type-origin package id from the node's own
`~/sui-runtime-config/sui.properties` and fills them into
`/etc/om2m-ipe-bridge/bridge.conf`. If that node has no cluster id yet, the bridge runs
with `target = local`.

Nodes come from `deploy/inventory.tsv`, the testbed's single node list
(`scripts/lib/inventory.sh`). `check`, `install all` and `status` cover the `active`
nodes; `members` lists every node, pending ones included, so sensors can use a node as
soon as it is active.

**Adding a node later:** onboard it (the inventory status becomes `active`), then run
`./deploy_to_pis.sh members` and `install all`. Every bridge re-reads `members.conf`
and republishes it, so sensors learn the new node without a reflash.

## 4. Putting a sensor behind the chain

1. From Git Bash on the laptop (VPN up), repo root:
   ```
   esp32/das/protect_sensor.sh esp32-dht-01 Cesp32-reader-01 rpi2   # token for rpi2 only
   esp32/das/protect_sensor.sh esp32-dht-01 Cesp32-reader-01        # a token for every active node
   ```
   Since v9 the 3-of-5 council holds PolicyAdminCap and IssuerCap, so the script
   does not use any publisher cap. Each write is a council vote through
   `scripts/v9/council.sh`: proposed by the first of `SIGNERS` (default `rpi1 rpi3 rpi4`),
   approved by the other two, then executed. Each step is signed on that Pi with its own key.
   Votes: one `policy-set` (READ on `/in-cse/C<device>`), then one `token-mint` per
   token owner. The DAS signs as its own node, so only a node that holds a token can
   serve a protected read. The two mapping lines per owner are written to
   `deploy/v9/mappings/<node>.properties`, which is committed.
2. `scripts/v8/03_gen_config.sh` appends that file to the node's generated
   `sui.mappings.properties`. Its self-check verifies the `\:\:` escaping and that
   the `addr.` line is the node's own address. Then run
   `ONLY=rpi2 scripts/v8/04_cutover.sh config` and `... redeploy`. Mappings are read
   only at plugin start, and the bridge re-provisions the AE after the wipe.
   Today every active node (rpi1–rpi5) holds its own READ token for `esp32-dht-01`
   (council proposals 6–10), so a protected read keeps working whichever node is
   parent; verified live across an rpi2 → rpi3 → rpi2 handover on 2026-11-11
   (`evidence/protected_read_failover_2026-11-11.txt`). A node added later needs one
   more `token-mint` vote (`SKIP_POLICY=1 … protect_sensor.sh <device> <reader> <node>`).
3. On the parent: `esp32/das/protected_read.sh esp32-dht-01 Cesp32-reader-01`. Expect:
   - RETRIEVE → HTTP 200, the `latest=` reading and a `Sui GRANT` log line;
   - DELETE → 403, with a `Sui DENY` found by simulation and no transaction (F3);
   - the `data` container → 403 with no Sui line (containers are never DAS-checked).

## 5. Topics and payloads

| Topic | Direction | Payload |
|---|---|---|
| `sensors/<id>/telemetry` | sensor → bridge | `{"v":2,"id","pk","epoch","boot","seq","ts","up_ms","rssi","via",<measurements>,"sig"}` |
| `sensors/<id>/status` | sensor → bridge, retained | `{"state":"online","pk","session":"<epoch>.<n>",…,"sig"}`; Last Will `{"state":"offline","pk","session":…,"sig"}` (signed at connect); empty = cleared |
| `sensors/<id>/ack` | bridge → sensor | `{"epoch","seq","node"}`, one per stored reading |
| `om2m/cluster/brokers` | bridge → sensors, retained | `v1;<ts>;rpi1=10.25.96.200:1883:1,…` |
| `om2m/cluster/members` | bridge → tools, retained | JSON: members, liveness, parent |

`sensors/#` and `om2m/cluster/#` are deliberately **not** bridged by the broker mesh.
Each bridge serves the sensors on its own broker and announces membership there. v1
payloads (`"v":1`, boot id, no epoch) and unsigned v2 payloads are accepted only with
`[identity] mode = off`.

`sig` is always the **last** field: Ed25519 over `"om2m-esp32-sig-v1 "` followed by
the exact bytes of the message without `,"sig":"…"`. No JSON canonicalisation is
needed on the board, and the bridge also checks that what it parsed equals what was
signed.

## 6. Notes for the infrastructure owner

- **Never DELETE a DAS-wired AE directly.** OM2M 1.x (EclipseLink) leaves a deleted
  AE in the cached `sui-dac` list. After that, every NEW AE created with that `daci`
  fails with HTTP 500 (`FK_AE_DAC_JOIN_AE_ID`) until `om2m-active` restarts. This was
  seen live on 2026-11-10: the first `install all` probes poisoned the parent, and the
  smoke tests on rpi1/3/4/5 failed. Unlink first, then delete:
  `PUT {"m2m:ae":{"daci":[]}}`, then `DELETE`. The bridge's `--check` now does this
  (`CSE.delete_ae`).
- The bridge needs `provision-das.sh` Part B (`acp_sui_dac`, `sui-dac`) on **every**
  node. It fails closed and buffers without it.
- The bridge writes to the parent's PoA, so every node must reach every other node's
  `:8282`. `deploy_to_pis.sh check` shows the matrix.
- **Optional plugin hook (not required):** a local, read-only HTTP endpoint on each node
  serving the plugin's cached `current_parent` + PoA. Today the bridge reads the same
  two fields from Sui GraphQL itself, so the endpoint would only remove that
  dependency.
- When `sui.package.id` moves to v9, the bridge keeps working, because it uses
  `sui.package.original.id` (the type origin) for `ParentPoaKey`. On v9 it also honours
  `ParentPoaOwnerKey`.

## 7. Per-device on-chain identity

**What it is.** A sensor's identity is the Sui address of its own Ed25519 key,
`blake2b-256(0x00 ‖ public key)`, the same scheme as any Sui account. The council
registers that address in the `om2m_access::identity` registry as an end device
(role 3, `ROLE_AE`) whose `cse_id` is the device id. **No Move change was needed**: the
registry already maps address → (cse_id, role). Every on-chain check that admits
middleware nodes already requires role IN-CSE or MN-CSE: `failover::claim_parent`,
`quorum::assert_eligible` and `evaluator::log_deny_batch`. So a device key can never
become a parent, a council member or a DENY-log writer. The plugin's gossip
membership (B10) only checked `is_registered`; it now also requires an IN/MN role
(`IdentityRegistryMembers`), so a device key can't count as a trust observer either.

**What the bridge does** with `[identity] mode = require`, the default in
`bridge.conf.example` and on every node:

1. Verify the signature with the `pk` in the message, and derive its address.
2. Look the address up in the registry over GraphQL (read-only). It must be role 3
   with `cse_id` = the device id in the topic.
3. Reject replays against the device's **durable replay floor** (v2.2): an epoch
   older than the floor, or in the floor's epoch a seq more than `seq_window` (256)
   below the highest, or a device timestamp older than `replay_window_s` (1 h). The
   floor is kept in `/var/lib/om2m-ipe-bridge/replay.json` (atomic write + fsync), so
   it survives a bridge restart, and it is raised from the newest reading on the
   parent CSE on first contact and every 60 s, so every bridge meets the same floor.
   Exact duplicates are still dropped by (epoch, seq), and the CSE refuses a second
   `e<epoch>-s<seq>`.
4. Store the reading with `pk`, `sig` and `signer`, so anyone can re-verify a stored
   record later. Label the AE `signer/<address>`.

Rejected messages are never acked. Answers are cached for 60 s (`cache_ttl_s`), so a
council revocation takes effect within a minute. An unregistered address is
re-checked after 15 s. If the chain cannot be read, a positive answer up to 5 min
old is reused; with nothing cached, the bridge rejects (fails closed).

**Register a device (3-of-5 council, from the laptop):**

```bash
# the address comes from the board's serial log, or for the simulator:
#   ssh rpi1 'cd ~/esp32-live && sim/live_identity.sh identity esp32-dht-01'
scripts/v9/council.sh propose rpi1 id-register <address> <device-id> 3   # -> proposal id P
scripts/v9/council.sh approve rpi3 P
scripts/v9/council.sh approve rpi4 P
scripts/v9/council.sh execute rpi1 P
```

**Revoke it:** use the same four steps with
`propose rpi1 id-deregister <address>`. A stolen or replaced board is cut off at
once. A new board, or a board whose key was wiped, has a new address and must be
registered again.

**Live run (2026-11-11), evidence in `evidence/device_identity_live_2026-11-11.txt`.**
The simulated `esp32-dht-01` ran on rpi1 with its key generated there.

- **Before registration:** every reading was rejected (`device_not_registered`).
- **Registered:** council proposal 11. Readings were then stored on the parent with
  `signer` = the device's address.
- **Injection:** a forged reading (an attacker's own key claiming the device id), an
  unsigned one and a tampered one (a genuine reading with its seq changed) were all
  rejected, and none was stored.
- **Protected read:** a protected RETRIEVE was GRANTED on-chain.
- **Revoked:** proposal 12. Readings stopped within the cache TTL.
- **Re-registered:** proposal 13. Readings flowed again. The 35 readings taken
  while revoked had been kept unacked by the sensor; they were re-sent and stored.
  In total, 106 were taken and 106 stored, all with one signer.

**Signed acks (v2.2).** Each bridge signs every ack with its own Ed25519 ack key,
generated on its Pi by `install.sh` as the service user `om2m-ipe`
(`/var/lib/om2m-ipe-bridge/ack.key`, 0600) and never copied. The board pins the
bridges' public ack keys (`firmware/gen_ack_keys.sh` builds `ack_keys.h` from
`deploy/v9/ack_keys/*.pub`) and accepts an ack only if it is signed by one of them,
for its own device id and current epoch. A forged ack is ignored: the reading stays
in the resend buffer and the no-ack failover still fires. Adding a node means adding
its ack key to the boards and reflashing; until then, readings sent through that node
are re-sent elsewhere, never lost. Design: `DESIGN.md` §10.

**Live run (2026-11-11), evidence in `evidence/ack_replay_live_2026-11-11.txt`:**
see `ROLLOUT_V9.md`, "Signed acks and the durable replay floor".

**Limits, stated plainly.**
- Anyone on an anonymous broker can still *publish*: a flood is an availability
  problem, not an integrity one. Broker ACLs would bound it.
- A board without NTP sends `ts = 0`, so only the epoch and seq rules protect it.
- The ack keys are pinned at flash time; the board does not learn them at run time,
  on purpose (a key learned from the broker is what an attacker would supply).
- Registration is checked when a reading is **received**, not when it was produced. A
  board's unacked backlog from a revocation window is therefore accepted if the board
  is registered again. If a revocation means "distrust what it said meanwhile", do not
  re-register that key: a new key (wipe NVS) gets a new address.
- The DAS decides reads per **reader** (originator → node token) and, since v10
  (2026-11-11, `V10_DESIGN.md`), also per **device**: `/in-cse/Cesp32-dht-01` is bound to
  the device's address, so a protected read is granted only while the device is
  registered (`policy::E_DEVICE_NOT_REGISTERED` after a council `id-deregister`; live
  record `esp32/evidence/device_binding_live_2026-11-11.txt`). The device still has no
  token or gas of its own. Bind further sensors with the council action
  `policy-bind-device` (`esp32/sim/live_device_binding.sh bind`, with `DEV`/`DEV_ADDR`).

## 8. Durable readings: losing the parent costs zero readings (v2.3)

Design: `DESIGN.md` §11. In short, every reading is on at least 3 of the 5 Pis' disks
before the board is told it is safe, and until then it is in the board's flash.

- **Every Pi holds every reading.** Each bridge writes each authenticated reading to
  all five CSEs (`pi/replicator.py`, `[replication] mode = all` in `bridge.conf`) and
  sends the signed ack only once **3 of 5** hold it. Below that: no ack, the board
  re-sends. A Pi that missed readings (down, or a fresh disk) is filled in by the
  bridges' backlog and by the leader's reconcile (every 5 min, and when a member comes
  back). Reading `/in-cse/in-name/<device>/data` on **any** Pi gives the same data, and
  a protected read on any Pi goes through that Pi's Sui DAS.
- **OM2M keeps its data on disk** (`dbReset=false`, `WRITE_DELAY=0`,
  `/home/user/sui-runtime-config/om2m-db` on the host): a container restart, recreate or
  `04_cutover.sh redeploy` no longer wipes the readings.
- **The board keeps unacked readings in flash** (`firmware/esp32_sensor_node/flash_buffer.h`,
  fw 2.3): 1,440 readings = 2 h at 5 s, survives a reboot, sent oldest first; a new
  power-up's readings wait until the previous one's are acked. Serial log at boot:
  `[fb] flash buffer: 1440 slots, N unacked reading(s) restored`.
- **Check a node:** `ssh rpi1 'cd ~/esp32-live && sim/live_durability.sh verify'` prints
  the readings per Pi, how many Pis hold each acked reading, gaps and duplicates.
  `esp32/sim/live_parent_kill.sh` (from the laptop) stops the parent's CSE mid-stream and
  watches it catch up afterwards.
- **Bridge stats** (`journalctl -u om2m-ipe-bridge | grep stats`): `stored_quorum`,
  `repl_stored`/`repl_duplicate` (per-replica writes), `repl_no_quorum`,
  `repl_backlog` (per Pi), `repl_reconciled`, `acked_stale_stored`, `acked_stale_dropped`.
- What can still lose a reading: the board's flash fails to mount (logged at boot), more
  than 2 h with fewer than 3 CSEs reachable (the oldest unacked slot is reused, logged), or
  three Pis losing their disks at once.

Live record: `ROLLOUT_V9.md` ("Durable readings"), `evidence/durability_live_2026-11-16.txt`.

## 9. Wireless firmware updates (signed OTA, fw 2.4)

Only the **first** flash needs a USB data cable (§2). After that, releases go over
the Wi-Fi to every board, signed, and a bad image rolls itself back.

**Once (publisher machine).** `scripts/ota/keygen.sh` creates the firmware-signing
key in WSL (`~/.sui-om2m-fw/fw_signing.pem`, 0600; never copied) and pins its public
key: `deploy/v9/fw_keys/release-1.pub` → `firmware/esp32_sensor_node/fw_keys.h`
(via `firmware/gen_fw_keys.sh`). Every image flashed after that accepts releases signed
by that key only. On each Pi: `sudo esp32/pi/install_ota.sh` (done on all five,
16 Nov 2026) runs `om2m-ota`, a read-only HTTP server on port 8070 that answers only
the sensor Wi-Fi (192.168.1.0/24) and localhost.

**A release.**
```bash
esp32/firmware/build_in_docker.sh                       # with the board's config_local.h
scripts/ota/publish.sh esp32/firmware/build/esp32_sensor_node.ino.bin <version> <DEVICE_ID>
scripts/ota/publish.sh --withdraw                       # stop offering it (deletes the images)
```
`<version>` is an integer greater than every earlier release (boards refuse anything not
newer). `publish.sh` signs the manifest in WSL, copies image + manifest to every active
node, checks that each node serves exactly what the boards would accept, and publishes
the retained announce `om2m/ota/manifest`. A connected board gets it at once; boards
also poll `http://192.168.1.250:8070/fw/manifest.json` every 6 h.

**Build one image per board** and publish it with that board's `DEVICE_ID` as target:
`DEVICE_ID` and the Wi-Fi settings are compiled in from `config_local.h`. A board that
receives an image built for another ID rejects it on first boot and rolls back (it keeps
the ID it was first flashed with in NVS), so a mistake costs a reboot, not the board's
identity. The images contain the Wi-Fi password, which is why the server only answers the
sensor Wi-Fi and `--withdraw` deletes them.

**What the board checks.** The manifest is signed by a pinned key (domain
`om2m-esp32-fw-v1`, distinct from device and ack signatures), is for this device, is newer
than the installed release and than any release that failed here, and fits one OTA slot
(1.25 MB; the image is 1.12 MB, 85 %). It streams the image into the other slot, checks
size and SHA-256, and only then switches slots. The new image is **on trial**: it is kept
once it has connected and received a signed bridge ack; if it does not get there within 3
boots (crash, no Wi-Fi, no cluster), the board switches back and never retries that
version. Progress: serial log, and signed messages on `sensors/<DEVICE_ID>/ota`.

**Status.** Offline: 40/40 firmware-logic checks (`sim/firmware_hostcheck/ota_test.cpp`),
27/27 Python (`tests/test_ota.py`), suite group 3c. Live on the five Pis via 192.168.1.250
(`evidence/ota_live_2026-11-16.txt`): the genuine release was accepted; forged,
claimed-key, edited, bit-flipped-image, wrong-device and replayed releases were all
refused. The first flash of a physical board is over USB (`esptool`, or
`firmware/flash_chunked.py` for a board whose link drops); every later update can come
over the air.
