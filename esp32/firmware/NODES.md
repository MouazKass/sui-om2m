# The four real sensor nodes (firmware 2.5)

One firmware runs on all four boards. Each board carries one real sensor. Which
board a build is for is set by one line in the gitignored `config_local.h`:

```c
#define NODE_PROFILE 1   // 1..4
```

`esp32_sensor_node/nodes.h` turns that number into the board's `DEVICE_ID` (its
on-chain identity), its sensor, its pin and its status LED. Everything else is
the same path as before: Ed25519-signed readings, the cluster VIP
`192.168.1.250:1883`, the flash buffer, signed acks and signed OTA.

| # | Board | DEVICE_ID | Sensor | Pin | Wiring | Fields sent |
|---|---|---|---|---|---|---|
| 1 | NodeMCU ESP32 1 | `esp32-hw-01` (registered, proposal 17) | MQ-7 gas | GPIO34 | VCC 5V, GND, AO → 10k → GPIO34 → 10k → GND | `gas_raw` (0..4095), `gas_mv` (AO mV), `gas_warmup` |
| 2 | NodeMCU ESP32 2 | `esp32-hw-02` (registered, proposal 18) | LDR photocell | GPIO35 | 3V3 → LDR → GPIO35 → 10k → GND | `light_raw` (0..4095), `light_pct` (0..100) |
| 3 | ESP32-CAM 1 | `esp32-hw-03` (not registered yet) | DHT11, bare | GPIO13 | VCC 3V3, GND, DATA → GPIO13, 10k DATA → 3V3 | `temperature`, `humidity` |
| 4 | ESP32-CAM 2 | `esp32-hw-04` (not registered yet) | PIR motion | GPIO13 | VCC 5V, GND, OUT → GPIO13 | `motion` (0/1), `motion_events`, `pir_warmup` |

Why this split: the ESP32-CAM only exposes ADC2 pins, and ADC2 cannot be read
while Wi-Fi is on. So the two analog sensors are on the NodeMCUs (GPIO34/35 are
ADC1) and the two digital sensors are on the CAMs. On the CAM, GPIO4 is the
bright flash LED and is never used; the status LED is the small red one on
GPIO33 (on when LOW).

## What each reading means

- **MQ-7.** The module heats at a constant 5 V, not the datasheet's 1.4 V / 5 V
  cycle, so the value is a relative CO/gas level, not ppm. `gas_mv` is the
  module's AO voltage with the 10k/10k divider undone. Readings in the first
  3 minutes carry `"gas_warmup":true`.
- **LDR.** Brighter light means a higher value.
- **DHT11.** A failed read is retried once. A read that still fails, or that is
  outside 0..50 °C or 20..90 % (the DHT11's own range), is not sent; the board
  prints `[sensor] skipped DHT read ...` on serial instead.
- **PIR.** An interrupt counts rising edges, so a short trigger between two
  readings is never missed. `motion` is 1 if there was an edge since the last
  reading or the output is still high. The first minute carries
  `"pir_warmup":true` while the PIR calibrates itself.
- Analog values are the mean of 16 samples. A value outside the ADC's range is
  never sent (`[sensor] skipped ADC read ...`).

## Serial log lines for the experiments

Every rejected ack prints one line (verification itself is unchanged):

```
[ack] REJECTED reason=<untrusted_key|unsigned|bad_signature|wrong_epoch|wrong_device> seq=<S> — reading still held (buffer=<N>)
```

`seq` is taken from the raw message, so for a forged ack it is the seq the
attacker claimed. `buffer` is the number of readings still waiting for a real
ack. No script in the repo reads the board's serial output; anything that does
should keep only lines that start with a known `[tag]` and skip the rest (a USB
link glitch can print garbage characters; they never reach the MQTT readings,
which are built and signed on the board).

## Flashing

Arduino IDE 2, board **ESP32 Dev Module** (also for the CAMs: same chip, 4 MB
flash, same partition table, so the flash buffer and OTA work the same).
Libraries: PubSubClient 2.8, DHT sensor library, Adafruit Unified Sensor.

1. Set `NODE_PROFILE` in `config_local.h` for the board you are about to flash.
2. Keep **Tools → Erase All Flash Before Sketch Upload: Disabled**. The board's
   device key lives in NVS; erasing it creates a new key that is not
   registered, and the bridges would then refuse every reading.
3. Upload, open Serial Monitor at 115200 and check the boot lines:
   `[boot] esp32-hw-0N fw=2.5.0`, `[sensor] profile N: ...`,
   `[id] device key pk=... sui_address=0x...`, `5 pinned bridge ack key(s)`.
4. For hw-01 and hw-02, `sui_address` must still be the registered one
   (hw-01 `0xcc7cee03…d4d0`, hw-02 `0x40839afc…fa5e`). If it changed, the key
   was lost and the board needs a new registration.

The CAMs have no USB chip. Flash them through a NodeMCU used as a USB-serial
bridge: NodeMCU EN → GND (holds its own ESP32 in reset), NodeMCU TX → CAM U0TXD,
NodeMCU RX → CAM U0RXD, CAM IO0 → GND during upload, 5V and GND shared. Remove
IO0 → GND and press the CAM's reset button to run.

## Bridge side

The bridges reject a reading that holds no known measurement. `gas_raw`,
`gas_mv` and `motion` are new in `pi/om2m_ipe_bridge.py` (fw 2.5), so nodes 1
and 4 need the updated bridge on the Pis (`./deploy_to_pis.sh install rpi2`,
then `install all`). Nodes 2 and 3 send fields the live bridge already knows.

## Registering the two CAMs

The key is generated on the board at first boot, so it exists only after
flashing. From the boot log take `sui_address`, then (council, 3 of 5; this
sends real transactions):

```bash
scripts/v9/council.sh propose  rpi1 id-register <sui_address of CAM 1> esp32-hw-03 3
scripts/v9/council.sh approve  rpi3 <proposal-id>
scripts/v9/council.sh approve  rpi5 <proposal-id>
scripts/v9/council.sh execute  rpi1 <proposal-id>
# the same for CAM 2 as esp32-hw-04
```

The board prints this exact `propose` line at boot. Until it is registered,
the bridges refuse its readings (identity mode `require`) and send no ack, so
the board keeps re-sending them from its flash buffer (at least 1,440 readings,
2 hours at 5 s); register soon after the first boot so none are dropped.
