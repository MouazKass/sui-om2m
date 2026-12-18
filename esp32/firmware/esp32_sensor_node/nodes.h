// ============================================================================
//  nodes.h - the four physical sensor nodes of the testbed (fw 2.5).
//
//  One firmware for all boards. Each board carries ONE sensor; which board this
//  build is for is chosen by a single line in the gitignored config_local.h:
//
//      #define NODE_PROFILE 1      // 1..4, see the table below
//
//  The profile sets the board's DEVICE_ID (its on-chain identity, role 3), its
//  sensor and pins, and the status LED. Anything config_local.h defines itself
//  still wins (every line here is #ifndef-guarded). Without NODE_PROFILE the
//  defaults in config.h apply (DHT11 on GPIO4 + LDR on GPIO34, as in fw 2.4).
//
//  | # | Board           | DEVICE_ID    | Sensor            | Pin    | Wiring                                  |
//  |---|-----------------|--------------|-------------------|--------|-----------------------------------------|
//  | 1 | NodeMCU ESP32 1 | esp32-hw-01  | MQ-7 gas (CO)     | GPIO34 | AO -> 10k -> GPIO34 -> 10k -> GND        |
//  | 2 | NodeMCU ESP32 2 | esp32-hw-02  | LDR photocell     | GPIO35 | 3V3 -> LDR -> GPIO35 -> 10k -> GND       |
//  | 3 | ESP32-CAM 1     | esp32-hw-03  | DHT11 (bare)      | GPIO13 | DATA -> GPIO13, 10k DATA -> 3V3          |
//  | 4 | ESP32-CAM 2     | esp32-hw-04  | PIR motion        | GPIO13 | OUT -> GPIO13, VCC 5V                    |
//
//  Why this split: the ESP32-CAM exposes only ADC2 pins, and ADC2 cannot be read
//  while Wi-Fi is on, so both analog sensors sit on the NodeMCUs (GPIO34/35 are
//  ADC1, input-only) and both digital sensors on the CAMs. GPIO13 on the CAM is
//  an SD-card line, free because no card is used. GPIO4 on the CAM drives the
//  bright flash LED, so it is never used there.
//
//  All four build with the same board setting, "ESP32 Dev Module" (the CAM's
//  ESP32-D0WD with 4 MB flash runs it unchanged): one partition table, so the
//  flash buffer and signed OTA work the same on every node.
// ============================================================================
#pragma once

#define NODE_PROFILE_NONE 0

#if defined(NODE_PROFILE) && NODE_PROFILE == 1          // ---- NodeMCU 1: MQ-7 gas
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-01"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   0
#define ENABLE_MQ7   1
#define ENABLE_PIR   0
#ifndef MQ7_PIN
#define MQ7_PIN      34
#endif

#elif defined(NODE_PROFILE) && NODE_PROFILE == 2        // ---- NodeMCU 2: light
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-02"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   1
#define ENABLE_MQ7   0
#define ENABLE_PIR   0
#ifndef LDR_PIN
#define LDR_PIN      35
#endif

#elif defined(NODE_PROFILE) && NODE_PROFILE == 3        // ---- ESP32-CAM 1: DHT11
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-03"
#endif
#define ENABLE_DHT   1
#define ENABLE_LDR   0
#define ENABLE_MQ7   0
#define ENABLE_PIR   0
#ifndef DHT_PIN
#define DHT_PIN      13
#endif
#define BOARD_ESP32_CAM 1

#elif defined(NODE_PROFILE) && NODE_PROFILE == 4        // ---- ESP32-CAM 2: PIR motion
#ifndef DEVICE_ID
#define DEVICE_ID    "esp32-hw-04"
#endif
#define ENABLE_DHT   0
#define ENABLE_LDR   0
#define ENABLE_MQ7   0
#define ENABLE_PIR   1
#ifndef PIR_PIN
#define PIR_PIN      13
#endif
#define BOARD_ESP32_CAM 1

#elif defined(NODE_PROFILE) && NODE_PROFILE != NODE_PROFILE_NONE
#error "NODE_PROFILE must be 1, 2, 3 or 4 (see nodes.h)"
#endif

// The AI-Thinker ESP32-CAM has no LED on GPIO2 (that pin is an SD-card line);
// its small red LED is on GPIO33 and lights when the pin is LOW.
#if defined(BOARD_ESP32_CAM) && BOARD_ESP32_CAM
#ifndef STATUS_LED_PIN
#define STATUS_LED_PIN 33
#endif
#ifndef STATUS_LED_ON
#define STATUS_LED_ON  LOW
#endif
#endif
