// ============================================================================
//  nodes.h - the four physical sensor nodes of the testbed (fw 2.5).
//
//  One firmware for all boards. Each board carries ONE sensor; which board a
//  build is for is chosen by NODE_PROFILE 1..4, either on the command line
//  (firmware/flash_node.ps1 passes -DNODE_PROFILE=N) or by one line in the
//  gitignored config_local.h:
//
//      #define NODE_PROFILE 1
//
//  The profile sets the board's DEVICE_ID (its on-chain identity, role 3), its
//  sensor and its pin. Anything config_local.h defines itself still wins (every
//  pin and id here is #ifndef-guarded). Without NODE_PROFILE the defaults in
//  config.h apply (DHT11 on GPIO4 + LDR on GPIO34, as in fw 2.4).
//
//  | # | Board                    | DEVICE_ID   | Sensor        | Pin    | Wiring                              |
//  |---|--------------------------|-------------|---------------|--------|-------------------------------------|
//  | 1 | NodeMCU-32S (hw-01)      | esp32-hw-01 | LDR photocell | GPIO35 | 3V3 -> LDR -> GPIO35 -> 10k -> GND   |
//  | 2 | NodeMCU-32S (hw-02)      | esp32-hw-02 | DHT11 (bare)  | GPIO4  | DATA -> GPIO4, 10k DATA -> 3V3       |
//  | 3 | ESP32 DevKit V1 (new #1) | esp32-hw-03 | MQ-7 gas (CO) | GPIO34 | AO -> 10k -> GPIO34 -> 10k -> GND, VCC -> VIN |
//  | 4 | ESP32 DevKit V1 (new #2) | esp32-hw-04 | PIR motion    | GPIO27 | OUT -> GPIO27, VCC -> VIN (5V)       |
//
//  The pins are the ones all four sensors were tested on together (2026-12-18
//  breadboard test). The analog sensors use ADC1 pins (GPIO32-39), because ADC2
//  cannot be read while Wi-Fi is on. GPIO34/35 are input-only, which is all a
//  sensor needs. GPIO4 and GPIO27 are ordinary I/O pins with no boot-strapping
//  role, so a sensor on them never stops the board from starting.
//
//  The MQ-7 (heater ~150 mA from the board's 5V) sits on a DevKit V1 board, whose
//  5V path supplies it alongside Wi-Fi transmit peaks.
//
//  All four build as "ESP32 Dev Module": one partition table, so the flash
//  buffer and signed OTA work the same on every node. Every board's on-board
//  LED is GPIO2 (active high).
// ============================================================================
#pragma once

#define NODE_PROFILE_NONE 0

#if defined(NODE_PROFILE) && NODE_PROFILE == 1          // ---- hw-01: light
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-01"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   1
#define ENABLE_MQ7   0
#define ENABLE_PIR   0
#ifndef LDR_PIN
#define LDR_PIN      35
#endif

#elif defined(NODE_PROFILE) && NODE_PROFILE == 2        // ---- hw-02: DHT11
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-02"
#endif
#define ENABLE_DHT   1
#define ENABLE_LDR   0
#define ENABLE_MQ7   0
#define ENABLE_PIR   0
#ifndef DHT_PIN
#define DHT_PIN      4
#endif

#elif defined(NODE_PROFILE) && NODE_PROFILE == 3        // ---- hw-03: MQ-7 gas
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-03"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   0
#define ENABLE_MQ7   1
#define ENABLE_PIR   0
#ifndef MQ7_PIN
#define MQ7_PIN      34
#endif
#elif defined(NODE_PROFILE) && NODE_PROFILE == 4        // ---- hw-04: PIR motion
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-04"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   0
#define ENABLE_MQ7   0
#define ENABLE_PIR   1
#ifndef PIR_PIN
#define PIR_PIN      27
#endif

#elif defined(NODE_PROFILE) && NODE_PROFILE != NODE_PROFILE_NONE
#error "NODE_PROFILE must be 1, 2, 3 or 4 (see nodes.h)"
#endif
