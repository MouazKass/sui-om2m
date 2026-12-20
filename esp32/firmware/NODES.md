# The four real sensor nodes (firmware 2.5)

One firmware runs on all four boards. Each board carries one real sensor. Which
board a build is for is the **node number** 1 to 4; `esp32_sensor_node/nodes.h`
turns it into the board's `DEVICE_ID` (its on-chain identity), its sensor and
its pin. Everything else is the same path as before: Ed25519-signed readings,
the cluster VIP `192.168.1.250:1883`, the flash buffer, signed acks and signed
OTA.

| Node | Board | DEVICE_ID | Sensor | Pin | Fields sent |
|---|---|---|---|---|---|
| 1 | NodeMCU-32S | `esp32-hw-01` (registered, proposal 17) | LDR photocell | GPIO35 (`P35`) | `light_raw` (0..4095), `light_pct` (0..100) |
| 2 | NodeMCU-32S | `esp32-hw-02` (registered, proposal 18) | DHT11, bare 4-pin | GPIO4 (`P4`) | `temperature`, `humidity` |
| 3 | ESP32 DevKit V1 (new #1) | `esp32-hw-03` (to register) | MQ-7 gas module | GPIO34 (`D34`) | `gas_raw` (0..4095), `gas_mv` (AO mV), `gas_warmup` |
| 4 | ESP32 DevKit V1 (new #2) | `esp32-hw-04` (to register) | PIR motion (HC-SR501) | GPIO27 (`D27`) | `motion` (0/1), `motion_events`, `pir_warmup` |

The third new board is a spare: it can replace any node (flash it with that
node's number; a replacement for hw-01 or hw-02 needs a new registration,
because the key lives on the board).

The analog sensors are on ADC1 pins (GPIO32-39), because ADC2 cannot be read
while Wi-Fi is on. GPIO4 and GPIO27 have no boot role, so a sensor on them never
stops a board from starting. Each node is powered by its own USB supply only.

The MQ-7 sits on a DevKit V1 board: its heater draws about 150 mA from the
board's 5V continuously, which the DevKit V1's 5V path supplies alongside Wi-Fi
transmit peaks.

![Wiring of the four nodes](nodes_wiring.svg)

## Wiring, pin by pin

Wire with the USB **unplugged**. Use a female jumper on each board pin, one
wire per pin; on a breadboard, every connection in its own 5-hole row and the
board straddling the centre gap.

**Node 1, NodeMCU-32S (hw-01) + LDR**

| Part | From | To |
|---|---|---|
| LDR (either way round) | NodeMCU **3V3** | NodeMCU **P35** |
| 10k resistor | NodeMCU **P35** | NodeMCU **GND** |

More light gives a higher reading. Use 3V3 here, never 5V. P35 is the 6th pin
from the 3V3 end (3V3, EN, SVP, SVN, P34, P35).

**Node 2, NodeMCU-32S (hw-02) + DHT11 (bare, 4 pins)**

Pins counted from the left with the grille facing you: 1 VCC, 2 DATA, 3 not
connected, 4 GND.

| DHT11 pin | Goes to |
|---|---|
| 1 VCC | NodeMCU **3V3** |
| 2 DATA | NodeMCU **P4** |
| 3 | nothing |
| 4 GND | NodeMCU **GND** |
| 10k resistor | between DHT11 **DATA** and **3V3** (pull-up) |

A DHT11 on a small 3-pin board already has the pull-up: then skip the resistor.

**Node 3, ESP32 DevKit V1 (hw-03) + MQ-7 gas module**

| MQ-7 pin | Goes to |
|---|---|
| VCC | DevKit **VIN** (5 V from USB) |
| GND | DevKit **GND** |
| AO | a breadboard row A |
| DO | nothing |

| Part | From | To |
|---|---|---|
| 10k resistor | row A | DevKit **D34** |
| 10k resistor | DevKit **D34** | DevKit **GND** |

The two 10k resistors halve the module's 0-5 V output to 0-2.5 V, which the
ESP32 pin can take. Never wire AO straight to the pin. D34 is the 4th pin from
the EN end (EN, VP, VN, D34). A steady `gas_raw` of 0 means AO is not reaching
D34. Unplug the MQ-7's VCC while flashing the board.

**Node 4, ESP32 DevKit V1 (hw-04) + PIR (HC-SR501)**

| PIR pin | Goes to |
|---|---|
| VCC | DevKit **VIN** (5 V from USB) |
| OUT | DevKit **D27** |
| GND | DevKit **GND** |

The PIR's output is 3.3 V, safe for the pin. Its two knobs set sensitivity and
how long OUT stays high; the firmware counts every trigger either way. It needs
about a minute after power-up to settle (readings carry `pir_warmup` meanwhile).

**Check before plugging in, every board:** no two wires in the same breadboard
row unless they belong together, nothing on 5V that should be on 3V3, and no
bare metal touching a neighbouring pin. If a board gets warm within 10 seconds
of plugging in, unplug it at once.

## Flashing

All four boards have USB, so no bridge is needed. From PowerShell in
`esp32\firmware`:

```powershell
.\flash_node.ps1 -Node 3 -CheckOnly    # which board is this? reads its MAC, writes nothing
.\flash_node.ps1 -Node 3               # build node 3 and flash it (asks first)
.\flash_node.ps1 -Node 3 -MonitorOnly  # show the board's log
```

The script finds the board's port (plug in one board at a time), builds the
firmware for that node with the Wi-Fi settings from the gitignored
`config_local.h`, and flashes it. Its safety checks:

- It reads the board's MAC first. A registered board is only flashed with its
  **own** node number: hw-01 refuses nodes 2-4, and nodes 1 and 2 refuse any
  board that is not hw-01 or hw-02.
- It writes only the bootloader, partition table, boot selector and app. It
  never writes the NVS region (the board's device key) or the flash buffer, so
  hw-01 and hw-02 keep their registered keys and any undelivered readings.
- After flashing it shows the board's first log lines (only well-formed
  `[tag] ...` lines; serial noise is skipped) and the `[id] register:` line.

If it hangs at `Connecting...`, hold the board's **BOOT** button until the
upload starts.

The same build also works from the Arduino IDE: board **ESP32 Dev Module**,
set `#define NODE_PROFILE N` in `config_local.h`, and keep **Tools → Erase
All Flash Before Sketch Upload: Disabled**.

Check the first boot lines: `[boot] esp32-hw-0N fw=2.5.0`,
`[sensor] profile N: ...`, `[id] device key pk=... sui_address=0x...`,
`5 pinned bridge ack key(s)`. For hw-01 and hw-02, `sui_address` must still be
the registered one (hw-01 `0xcc7cee03…d4d0`, hw-02 `0x40839afc…fa5e`).

## What each reading means

- **MQ-7.** The module heats at a constant 5 V, not the datasheet's 1.4 V / 5 V
  cycle, so the value is a relative CO/gas level, not ppm. `gas_mv` is the
  module's AO voltage with the divider undone. Readings in the first 3 minutes
  carry `"gas_warmup":true`.
- **LDR.** Brighter light means a higher value.
- **DHT11.** A failed read is retried once. A read that still fails, or that is
  outside 0..50 °C or 20..90 % (the DHT11's own range), is not sent; the board
  prints `[sensor] skipped DHT read ...` instead.
- **PIR.** An interrupt counts rising edges, so a short trigger between two
  readings is never missed. `motion` is 1 if there was an edge since the last
  reading or the output is still high.
- Analog values are the mean of 16 samples. A value outside the ADC range is
  never sent (`[sensor] skipped ADC read ...`).

## Serial log lines for the experiments

Every rejected ack prints one line (verification itself is unchanged):

```
[ack] REJECTED reason=<untrusted_key|unsigned|bad_signature|wrong_epoch|wrong_device> seq=<S> — reading still held (buffer=<N>)
```

`seq` is taken from the raw message, so for a forged ack it is the seq the
attacker claimed. `buffer` is the number of readings still waiting for a real
ack. Anything that reads the board's serial output should keep only lines that
start with a known `[tag]` (as `flash_node.ps1` does): a USB link glitch can
print garbage characters, which never reach the MQTT readings, since those are
built and signed on the board.

## Bridge side

The bridges reject a reading that holds no known measurement. `gas_raw`,
`gas_mv` and `motion` were added in `pi/om2m_ipe_bridge.py` (fw 2.5) and are
installed on the Pis (`./deploy_to_pis.sh install <node>`).

## Registering the two new boards

A new board generates its key at its first boot, so it can only be registered
after flashing. Take the `[id] register:` line the board prints (flash_node.ps1
shows it), then run the council vote (3 of 5; this sends real transactions):

```bash
scripts/v9/council.sh propose  rpi1 id-register <sui_address> esp32-hw-03 3
scripts/v9/council.sh approve  rpi3 <proposal-id>
scripts/v9/council.sh approve  rpi5 <proposal-id>
scripts/v9/council.sh execute  rpi1 <proposal-id>
# the same for the second board as esp32-hw-04
```

Until it is registered, the bridges refuse its readings (identity mode
`require`) and send no ack, so the board keeps re-sending them from its flash
buffer (at least 1,440 readings, 2 hours at 5 s); register soon after the first
boot so none are dropped. Then add the board's MAC to `$KnownMacs` in
`flash_node.ps1`, so the script protects its key from then on.
