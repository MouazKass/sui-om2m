// ============================================================================
//  config.h - attacker node (ESP8266) for the Sui-OM2M evaluation.
//
//  This board is NOT a sensor. It is a deliberately malicious MQTT client used
//  to show that the zero-trust pipeline REJECTS it. Everything it does is an
//  attack the testbed is supposed to defeat; it never holds a valid on-chain
//  identity and never changes on-chain state.
//
//  Wire format it imitates (from ../../firmware/esp32_sensor_node):
//    topic    sensors/<id>/telemetry
//    reading  {"v":2,"id":"..","pk":"<64hex>","epoch":E,"boot":"..","seq":S,
//             <sensor fields>,"sig":"<128hex>"}   sig is the LAST field
//    sig      Ed25519(sk, "om2m-esp32-sig-v1\0" || <message without the sig field>)
//    address  blake2b-256(0x00 || pk)   (Sui Ed25519 scheme flag)
// ============================================================================
#pragma once

// ---- Site settings (config_local.h, gitignored) ----------------------------
// Copy config_local.h.example to config_local.h and fill in the Wi-Fi password.
// Use the SAME values as the real sensors' config_local.h so this board joins
// the same LAN and reaches the same broker/VIP.
#if defined(__has_include)
#if __has_include("config_local.h")
#include "config_local.h"
#endif
#endif

// ---- WiFi (2.4 GHz, must reach the Pis) ------------------------------------
#ifndef WIFI_SSID
#define WIFI_SSID        "ESB1032-2.4"
#endif
#ifndef WIFI_PASS
#define WIFI_PASS        "YOUR_WIFI_PASSWORD"
#endif

// ---- Broker ----------------------------------------------------------------
// The cluster VIP (keepalived), the same single address the real sensors use.
#ifndef BROKER_HOST
#define BROKER_HOST      "192.168.1.250"
#endif
#ifndef BROKER_PORT
#define BROKER_PORT      1883
#endif
// The brokers allow anonymous clients, so these are normally empty.
#ifndef MQTT_USER
#define MQTT_USER        ""
#endif
#ifndef MQTT_PASS
#define MQTT_PASS        ""
#endif

// ---- Identity the attacker CLAIMS ------------------------------------------
// The MQTT client id and the "id" field it publishes under in scenarios that
// do not need a captured identity (A). Make it obvious in the broker logs.
#ifndef ATTACKER_ID
#define ATTACKER_ID      "esp8266-attacker"
#endif
// A registered device the attacker tries to impersonate. Only used as a label;
// in B the real id is taken from a captured genuine reading when available.
#ifndef TARGET_DEVICE_ID
#define TARGET_DEVICE_ID "esp32-hw-01"
#endif

// ---- Shared topic namespace (matches the bridge's topic_prefix "sensors") --
#ifndef TOPIC_PREFIX
#define TOPIC_PREFIX     "sensors"
#endif
// Topic the attacker subscribes to, to capture genuine readings for B and C.
// "+" is every device; the broker delivers them to any anonymous subscriber.
#define SNIFF_TOPIC      TOPIC_PREFIX "/+/telemetry"

// ---- Scenario --------------------------------------------------------------
// Default scenario at boot. Override live over the serial monitor by sending a
// single letter (a/b/c/d/e) then Enter. 115200 baud.
//   'A' Unregistered device   : valid signature, key not in the registry
//   'B' Forged identity       : captured device's pk + id, signature re-forged
//   'C' Replay                : a captured genuine reading, re-published verbatim
//   'D' Flood / DoS           : high-rate unsigned junk on a telemetry topic
//   'E' Forged ack (follow-up): fake ack to try to silence a real board
#ifndef SCENARIO
#define SCENARIO         'A'
#endif

// Rates / counts (kept gentle so the testbed stays usable).
#ifndef A_INTERVAL_MS
#define A_INTERVAL_MS    5000UL    // one bogus "reading" every 5 s
#endif
#ifndef B_INTERVAL_MS
#define B_INTERVAL_MS    5000UL
#endif
#ifndef C_INTERVAL_MS
#define C_INTERVAL_MS    5000UL
#endif
#ifndef D_INTERVAL_MS
#define D_INTERVAL_MS    50UL      // flood: 20 msg/s (raise with care)
#endif
#ifndef E_INTERVAL_MS
#define E_INTERVAL_MS    2000UL
#endif

// ---- Safety rails ----------------------------------------------------------
// Hard cap on total messages the board will ever send in one power-up, so a
// forgotten flood cannot run away. Reset by a reboot. 0 = no cap.
#ifndef MAX_TOTAL_MSGS
#define MAX_TOTAL_MSGS   100000UL
#endif

#define FW_VERSION       "attacker-0.1"
