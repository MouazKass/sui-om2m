# Attacker node (ESP8266) — evaluation harness

A deliberately malicious MQTT client used in the paper's evaluation to show that
the zero-trust pipeline **rejects** untrusted traffic. It is **not** a sensor and
holds **no** registered on-chain identity. It never changes on-chain state.

Each scenario below is an attack the testbed is supposed to defeat. The expected
outcome of every one is a rejection — in the bridge log for A–D, or on the
victim board's serial for E.

## Scenarios

| Key | Attack | What it sends | Expected result | Defence shown |
|-----|--------|---------------|-----------------|---------------|
| **A** | Unregistered device | A valid Ed25519-signed v2 reading under the attacker's own key | bridge `auth:device_not_registered` — signature fine, key not in the on-chain registry | on-chain identity gate |
| **B** | Forged identity | A real device's `pk` + `id` (captured off the broker), re-signed with the attacker's key | bridge `auth:bad_signature` — you can copy the public identity but not forge the signature | Ed25519 signature gate |
| **C** | Replay | A captured genuine reading, re-published byte-for-byte | bridge `auth:stale_epoch`/`auth:stale_seq`, or CSE `409` on the duplicate `e<epoch>-s<seq>` | durable replay floor + resource-name dedup |
| **D** | Flood / DoS | High-rate **unsigned** junk on a telemetry topic | bridge `auth:unsigned`, rejected before any chain read; real nodes unaffected; source's trust score drops | fail-fast + trust engine |
| **E** | Forged ack *(run later)* | A fake ack on `sensors/<id>/ack`, signed with the attacker's (non-pinned) key | the **victim board** ignores it: `[ack] REJECTED reason=untrusted_key … reading still held` | signed acks (bridge→sensor channel) |

**B, C, E** need a genuine reading captured from the broker — the board subscribes
to `sensors/+/telemetry` and grabs the first real signed message it sees. If no
real node is publishing yet, those scenarios wait and say so on serial.

**E** also needs a live, registered victim board running the real-sensor firmware
(`esp32-hw-01`/`02`). Run A–D as soon as this is flashed; run E once a victim is up.

## Prerequisites (Arduino IDE 2)

1. **ESP8266 board core.** Board Manager URL
   `http://arduino.esp8266.com/stable/package_esp8266com_index.json`, then install
   **esp8266** by ESP8266 Community. (Already installed on the lab laptop via
   `arduino-cli core install esp8266:esp8266`.)
2. **Libraries** (Library Manager): **Crypto** by Rhys Weatherley (Ed25519,
   BLAKE2b) and **PubSubClient** by Nick O'Leary.
3. **Board:** *NodeMCU 1.0 (ESP-12E Module)* — or whatever your 8266 is.

## Site config

Copy `attacker_node/config_local.h.example` to `attacker_node/config_local.h`
(gitignored) and set the Wi-Fi password. Use the **same** Wi-Fi and broker VIP
as the real sensors' `config_local.h` so this board reaches the same broker.

## Flashing

- Open `attacker_node/attacker_node.ino` in Arduino IDE 2.
- Pick the board and its COM port, then Upload.
- Open Serial Monitor at **115200**.

Or from the CLI (NodeMCU on, say, COM5):

```powershell
& "$env:LOCALAPPDATA\Programs\Arduino IDE\resources\app\lib\backend\resources\arduino-cli.exe" compile --fqbn esp8266:esp8266:nodemcuv2 "C:\Users\Mouaz\Desktop\files\sui-om2m\esp32\attacker\attacker_node"
```

```powershell
& "$env:LOCALAPPDATA\Programs\Arduino IDE\resources\app\lib\backend\resources\arduino-cli.exe" upload -p COM5 --fqbn esp8266:esp8266:nodemcuv2 "C:\Users\Mouaz\Desktop\files\sui-om2m\esp32\attacker\attacker_node"
```

## Running a scenario

The default scenario is set by `#define SCENARIO` in `config.h` (`'A'`). To switch
**live** without reflashing, type a single letter in Serial Monitor and press Enter:

```
a  unregistered     b  forged-id     c  replay     d  flood     e  forged-ack
```

On boot the board prints its (unregistered) attacker public key and Sui address,
so you can confirm in the bridge log / on chain that this exact address was
rejected.

## Capturing the evidence for the paper

- **A–D:** watch the bridge log on the Pi holding the VIP, e.g.
  `journalctl -u om2m-ipe-bridge -f` (or wherever the bridge logs), and record the
  `Rejected("auth:…")` lines. Confirm on chain that no new `contentInstance`
  `e<epoch>-s<seq>` appeared for the attacker/target device (GraphQL query).
- **D:** also note that legitimate nodes keep flowing and the attacker's
  trust score drops (trust engine / on-chain trust evidence).
- **E:** capture the victim board's serial line
  `[ack] REJECTED reason=untrusted_key … reading still held`.

## Safety

- `MAX_TOTAL_MSGS` in `config.h` caps how many messages the board sends per
  power-up (default 100000) so a forgotten flood cannot run away; reboot to reset.
- The board never registers on chain and never writes on-chain state. Keep the
  flood rate (`D_INTERVAL_MS`) gentle so the shared testbed stays usable.
