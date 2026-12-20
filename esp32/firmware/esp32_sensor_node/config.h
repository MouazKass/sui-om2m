// ============================================================================
//  config.h - per-device settings. Edit this file before flashing each ESP32.
//  Every ESP32 needs its OWN DEVICE_ID (it becomes the AE name in OM2M and the
//  on-chain resource id /in-cse/C<DEVICE_ID>).
//
//  Every #define is guarded with #ifndef so the host build
//  (sim/firmware_hostcheck) can shorten the timings.
// ============================================================================
#pragma once

// ---- Site settings (config_local.h, gitignored) -------------------------------
// Wi-Fi credentials and the cluster address belong to the site, not the repo.
// Copy config_local.h.example to config_local.h and fill it in; anything it
// defines wins over the defaults below. The host test build never reads it.
#if !defined(FW_HOSTCHECK) && defined(__has_include)
#if __has_include("config_local.h")
#include "config_local.h"
#endif
#endif

// ---- Which physical node this build is for (nodes.h) ---------------------------
// NODE_PROFILE 1..4 (from flash_node.ps1 or config_local.h); nodes.h then sets the DEVICE_ID, the
// sensor, its pin and the status LED for that board.
#include "nodes.h"

// ---- WiFi --------------------------------------------------------------------
// The ESP32 must join a 2.4 GHz network that can reach the Raspberry Pis.
// Testbed: ESB1032-2.4 (same router and LAN as ESB1032-5, 192.168.1.0/24).
#ifndef WIFI_SSID
#define WIFI_SSID        "YOUR_WIFI_NAME"
#endif
#ifndef WIFI_PASS
#define WIFI_PASS        "YOUR_WIFI_PASSWORD"
#endif

// ---- The cluster ---------------------------------------------------------------
// The sensor belongs to the CLUSTER, not to one Pi. CLUSTER_SEEDS is only the
// starting list: at run time the sensor also learns members from the retained
// topic om2m/cluster/brokers, so nodes added later are used without a reflash.
// Format: label=host:port, comma-separated, at most 8.
//
// Testbed (config_local.h): ONE seed, the cluster VIP 192.168.1.250 on the
// Wi-Fi. keepalived (deploy/vip/) keeps it on exactly one healthy Pi and moves
// it within seconds if that Pi, its broker or its bridge fails, so the sensor
// only ever needs this one address. With a single seed the selector caps its
// backoff at 2 s (cluster.h singleBackoffMaxMs).
//   #define CLUSTER_SEEDS        "cluster=192.168.1.250:1883"
//   #define HOME_NODE            "cluster"
//   #define CLUSTER_ALLOW_PREFIX "192.168.1.250"   // ignore learned per-Pi addresses
// The per-Pi list below is the fallback for a network that has no VIP.
#ifndef CLUSTER_SEEDS
#define CLUSTER_SEEDS "rpi1=10.25.96.200:1883,rpi2=10.25.96.201:1883,rpi3=10.25.96.203:1883," \
                      "rpi4=10.25.96.204:1883,rpi5=10.25.96.205:1883"
#endif
// Preferred broker. Used whenever it is healthy; the sensor returns to it
// after an outage once it has been reachable for HOME_STABLE_MS.
#ifndef HOME_NODE
#define HOME_NODE "rpi2"
#endif
// A broker learned at run time is accepted only if its host starts with this
// (the testbed subnet). The brokers are anonymous, so this bounds where a
// forged membership message could send the sensor. "" disables the check.
#ifndef CLUSTER_ALLOW_PREFIX
#define CLUSTER_ALLOW_PREFIX "10.25.96."
#endif

// Leave both empty ("") if the brokers allow anonymous clients.
#ifndef MQTT_USER
#define MQTT_USER        ""
#endif
#ifndef MQTT_PASS
#define MQTT_PASS        ""
#endif

// ---- Identity ----------------------------------------------------------------
// Lowercase letters, digits and '-' only. Must be unique across the testbed.
#ifndef DEVICE_ID
#define DEVICE_ID        "esp32-dht-01"
#endif
#define FW_VERSION       "2.5.1"   // 2.3: durable flash buffer; 2.4: signed OTA; 2.4.1: buffer on raw flash slots (no LittleFS), SIMULATE_SENSORS option; 2.5: real sensors per node (nodes.h: MQ-7, LDR, DHT11, PIR); 2.5.1: values in the serial log

// ---- Signed acknowledgements (v2.2) -------------------------------------------
// A reading leaves the resend buffer only on an ack signed by one of the
// bridges' own ack keys (each generated on its Pi, never copied). Their PUBLIC
// keys are pinned here: ack_keys.h is generated from deploy/v9/ack_keys/ by
// firmware/gen_ack_keys.sh. Unsigned or foreign acks are ignored, so nobody on
// the broker can make the board drop an unstored reading or mask a dead bridge.
#if !defined(ACK_TRUSTED_KEYS) && defined(__has_include)
#if __has_include("ack_keys.h")
#include "ack_keys.h"
#endif
#endif
#ifndef ACK_TRUSTED_KEYS
#define ACK_TRUSTED_KEYS ""            // "hex64,hex64,..." (at most 16)
#endif
#ifndef REQUIRE_SIGNED_ACKS
#define REQUIRE_SIGNED_ACKS 1          // 0 only for bridges older than v2.2
#endif

// ---- Sensors (set to 0 to disable one) ----------------------------------------
// The four testbed nodes set these through NODE_PROFILE (nodes.h). The defaults
// below (DHT11 on GPIO4 + LDR on GPIO34) are the fw 2.4 single-board layout.
//
// SIMULATE_SENSORS 1: no sensor is read; the board sends plausible simulated
// temperature/humidity/light, flagged "sim":true in every signed reading.
// For a board with no (working) sensor attached; set it in config_local.h.
#ifndef SIMULATE_SENSORS
#define SIMULATE_SENSORS 0
#endif

// DHT11 temperature + humidity -> "temperature" (degC), "humidity" (%)
#ifndef ENABLE_DHT
#define ENABLE_DHT       1
#endif
#ifndef DHT_PIN
#define DHT_PIN          4        // DHT11 data pin (bare 4-pin sensor: 10k DATA -> 3V3)
#endif
#define DHT_TYPE         DHT11
// A DHT read outside these limits is skipped (logged on serial, never sent).
// DHT11 datasheet range: 0..50 degC, 20..90 %RH.
#ifndef DHT_T_MIN
#define DHT_T_MIN        0.0f
#endif
#ifndef DHT_T_MAX
#define DHT_T_MAX        50.0f
#endif
#ifndef DHT_H_MIN
#define DHT_H_MIN        20.0f
#endif
#ifndef DHT_H_MAX
#define DHT_H_MAX        90.0f
#endif

// LDR photocell (3V3 -> LDR -> pin -> 10k -> GND: brighter = higher)
//   -> "light_raw" (0..4095), "light_pct" (0..100)
#ifndef ENABLE_LDR
#define ENABLE_LDR       1
#endif
#ifndef LDR_PIN
#define LDR_PIN          34       // ADC1 only (GPIO32-39): ADC2 does not work with Wi-Fi on
#endif

// MQ-7 carbon-monoxide module, analog output AO through a divider (the module
// runs on 5 V, the pin takes at most 3.3 V)
//   -> "gas_raw" (0..4095 at the pin), "gas_mv" (AO voltage in mV, divider undone),
//      "gas_warmup":true while the heater is still settling.
// The module heats at a constant 5 V (no 1.4 V / 5 V cycle), so the value is a
// relative CO/gas level, not calibrated ppm.
#ifndef ENABLE_MQ7
#define ENABLE_MQ7       0
#endif
#ifndef MQ7_PIN
#define MQ7_PIN          34       // ADC1
#endif
#ifndef MQ7_DIVIDER_X100
#define MQ7_DIVIDER_X100 200      // (R1+R2)/R2 x 100: 10k/10k -> 2.00
#endif
#ifndef MQ7_WARMUP_MS
#define MQ7_WARMUP_MS    180000UL // readings in the first 3 min carry "gas_warmup":true
#endif

// PIR motion sensor (HC-SR501 style, 3.3 V logic output)
//   -> "motion" (1 if motion was seen since the last reading, else 0),
//      "motion_events" (rising edges since the last reading),
//      "pir_warmup":true for the first minute (the PIR calibrates itself).
// Edges are counted by an interrupt, so a short trigger between two readings
// is never missed.
#ifndef ENABLE_PIR
#define ENABLE_PIR       0
#endif
#ifndef PIR_PIN
#define PIR_PIN          27
#endif
#ifndef PIR_WARMUP_MS
#define PIR_WARMUP_MS    60000UL
#endif

// Analog sensors are averaged over this many samples per reading.
#ifndef ADC_SAMPLES
#define ADC_SAMPLES      16
#endif

#ifndef STATUS_LED_PIN
#define STATUS_LED_PIN   2        // on-board LED on most ESP32 DevKit boards
#endif
#ifndef STATUS_LED_ON
#define STATUS_LED_ON    HIGH     // set LOW in config_local.h for a board whose LED lights on LOW
#endif
#define STATUS_LED_OFF   (STATUS_LED_ON == HIGH ? LOW : HIGH)

// ---- Timing --------------------------------------------------------------------
#ifndef PUBLISH_INTERVAL_MS
#define PUBLISH_INTERVAL_MS   5000UL   // DHT11 needs >= 1 s between reads
#endif
#ifndef WIFI_RESTART_AFTER_MS
#define WIFI_RESTART_AFTER_MS 60000UL  // reboot if WiFi stays down this long
#endif
// Failure detection: PubSubClient drops a silent broker after 1-2 keep-alives,
// so 4 s gives detection in 4-8 s; each dead candidate then costs at most
// CONNECT_TIMEOUT_MS. Together: re-attached within ~10 s of a broker dying.
#ifndef MQTT_KEEPALIVE_S
#define MQTT_KEEPALIVE_S      4
#endif
#ifndef CONNECT_TIMEOUT_MS
#define CONNECT_TIMEOUT_MS    1500
#endif
#ifndef BACKOFF_BASE_MS
#define BACKOFF_BASE_MS       1000UL   // per-broker backoff after a failure ...
#endif
#ifndef BACKOFF_MAX_MS
#define BACKOFF_MAX_MS        60000UL  // ... doubling, capped here
#endif
#ifndef HOME_PROBE_MS
#define HOME_PROBE_MS         30000UL  // while away, probe home this often
#endif
#ifndef HOME_STABLE_MS
#define HOME_STABLE_MS        120000UL // home must answer every probe this long
#endif
// Readings not yet acknowledged by a bridge are kept and re-sent after a
// failover (the bridges drop duplicates). 64 x 5 s = 5 min of readings.
#ifndef RESEND_SLOTS
#define RESEND_SLOTS          64
#endif
#ifndef ACK_WAIT_MS
#define ACK_WAIT_MS           1500UL   // after connecting, wait this long for an ack
#endif
// A broker that is up but whose bridge is not (nothing is acknowledged) would
// swallow readings. If readings were published but none acknowledged for this
// long, the broker is treated as failed and the sensor fails over.
#ifndef NO_ACK_FAILOVER_MS
#define NO_ACK_FAILOVER_MS    20000UL
#endif

// ---- Time (optional) -----------------------------------------------------------
// If the network has no internet, NTP fails and the ESP32 sends ts=0;
// the Pi bridge then stamps the reading with its own receive time.
#ifndef NTP_SERVER
#define NTP_SERVER       "pool.ntp.org"
#endif
