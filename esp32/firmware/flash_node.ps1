<#
flash_node.ps1 - build and flash one testbed sensor node (fw 2.5), safely.

  .\flash_node.ps1 -Node 3 -CheckOnly        # which board is plugged in? (reads its MAC, writes nothing)
  .\flash_node.ps1 -Node 3                   # build profile 3 and flash it (asks before writing)
  .\flash_node.ps1 -Node 1 -Port COM3 -Yes   # no prompt
  .\flash_node.ps1 -Node 2 -MonitorOnly      # just show the board's log lines

Nodes (esp32_sensor_node/nodes.h, wiring in NODES.md):
  1 = esp32-hw-01  NodeMCU-32S      light     on GPIO35
  2 = esp32-hw-02  NodeMCU-32S      DHT11     on GPIO4
  3 = esp32-hw-03  ESP32 DevKit V1  MQ-7 gas  on GPIO34
  4 = esp32-hw-04  ESP32 DevKit V1  motion    on GPIO27

Safety:
  * Reads the board's MAC first. A registered board is only ever flashed with
    its OWN profile (hw-01's MAC refuses profile 2, 3 or 4, and so on).
  * Writes only the bootloader, partition table, boot selector and app. It never
    writes the NVS region (0x9000-0xDFFF, where the board's device key lives) or
    the flash buffer, so a registered board keeps its on-chain identity and any
    readings it has not yet delivered.
  * Builds with the Wi-Fi settings from the gitignored config_local.h; the
    profile is passed on the command line, so config_local.h is not edited.

Needs: Arduino IDE 2 with esp32 core + PubSubClient, DHT sensor library,
Adafruit Unified Sensor (already installed on this laptop).
#>
param(
  [Parameter(Mandatory = $true)][ValidateRange(1, 4)][int]$Node,
  [string]$Port = "",
  [switch]$CheckOnly,
  [switch]$MonitorOnly,
  [switch]$Yes,
  [int]$MonitorSeconds = 40,
  [int]$Baud = 460800          # use 115200 for a board whose USB link drops (hw-02)
)
# "Continue": esptool and arduino-cli write progress to stderr, which Windows
# PowerShell 5.1 would otherwise turn into a terminating error. Failures are
# caught explicitly below (exit codes and output checks), and `throw` still stops.
$ErrorActionPreference = "Continue"

$Ids = @{ 1 = "esp32-hw-01"; 2 = "esp32-hw-02"; 3 = "esp32-hw-03"; 4 = "esp32-hw-04" }
# MAC of every board that already has an identity. Add a new board's MAC here
# after its first flash (the script prints it).
$KnownMacs = @{
  "20:50:0d:1b:95:6c" = 1   # esp32-hw-01, registered (council proposal 17)
  "30:76:f5:30:1b:04" = 2   # esp32-hw-02, registered (council proposal 18)
  "70:4b:ca:17:27:84" = 3   # esp32-hw-03, first flashed 2026-12-19, not yet registered
  "70:4b:ca:17:25:8c" = 4   # esp32-hw-04, first flashed 2026-12-20, not yet registered
}

$Here   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Sketch = Join-Path $Here "esp32_sensor_node"
$Out    = Join-Path $Here ("build\node" + $Node)
$Fqbn   = "esp32:esp32:esp32"

function Find-Tool($root, $name) {
  $f = Get-ChildItem $root -Recurse -Filter $name -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
  if (-not $f) { throw "cannot find $name under $root" }
  return $f.FullName
}
$Cli     = Find-Tool "$env:LOCALAPPDATA\Programs\Arduino IDE" "arduino-cli.exe"
$CliCfg  = "$env:USERPROFILE\.arduinoIDE\arduino-cli.yaml"
$Esptool = Find-Tool "$env:LOCALAPPDATA\Arduino15\packages\esp32\tools\esptool_py" "esptool.exe"
$BootApp = Find-Tool "$env:LOCALAPPDATA\Arduino15\packages\esp32\hardware\esp32" "boot_app0.bin"

# ---- serial port -------------------------------------------------------------
if (-not $Port) {
  $ports = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.Name -match '\((COM\d+)\)' } |
             ForEach-Object { [regex]::Match($_.Name, 'COM\d+').Value })
  if ($ports.Count -ne 1) { throw "found $($ports.Count) serial ports ($($ports -join ', ')): plug in only the board, or pass -Port COMx" }
  $Port = $ports[0]
}
Write-Host "== node $Node ($($Ids[$Node])) on $Port"

function Show-Log([int]$seconds) {
  # Prints only well-formed log lines ("[tag] ..."); a USB glitch or boot noise is skipped.
  $sp = New-Object System.IO.Ports.SerialPort $Port, 115200
  $sp.ReadTimeout = 500
  $sp.Encoding = [Text.Encoding]::UTF8
  $sp.Open()
  $end = (Get-Date).AddSeconds($seconds); $reg = $null; $buf = ""
  try {
    while ((Get-Date) -lt $end) {
      $buf += $sp.ReadExisting()
      while ($buf.Contains("`n")) {
        $i = $buf.IndexOf("`n"); $line = $buf.Substring(0, $i).TrimEnd("`r"); $buf = $buf.Substring($i + 1)
        if ($line -match '^\[[a-z]+\] [\x20-\x7E\u2014]*$') {
          Write-Host "   $line"
          if ($line -match '^\[id\] register: (.+)$') { $reg = $Matches[1] }
        }
      }
      Start-Sleep -Milliseconds 100
    }
  } finally { $sp.Close() }
  return $reg
}

if ($MonitorOnly) { $null = Show-Log $MonitorSeconds; exit 0 }

# ---- which board is this? (read-only) ----------------------------------------
$o = & $Esptool --port $Port --baud 115200 --before default-reset --after hard-reset chip-id 2>&1 | ForEach-Object { "$_" }
$m = [regex]::Match(($o -join "`n"), 'MAC:\s+([0-9a-f:]{17})')
if (-not $m.Success) {
  $o | Select-Object -Last 4 | ForEach-Object { Write-Host "   $_" }
  throw "no ESP32 answered on $Port (hold the BOOT button while it says Connecting..., then retry)"
}
$mac = $m.Groups[1].Value
Write-Host "   chip MAC $mac"
if ($KnownMacs.ContainsKey($mac)) {
  $owner = $KnownMacs[$mac]
  Write-Host "   this board is $($Ids[$owner]) (known board; its key stays)"
  if ($owner -ne $Node) { throw "REFUSED: this is $($Ids[$owner]); flashing it as node $Node would give it the wrong identity. Nothing written." }
} else {
  if ($Node -le 2) { throw "REFUSED: node $Node is a registered board ($($Ids[$Node])) but this MAC is unknown: wrong board plugged in? Nothing written." }
  Write-Host "   new board: after flashing it will generate its own key and become $($Ids[$Node])"
}
if ($CheckOnly) { exit 0 }

# ---- build -------------------------------------------------------------------
$local = Join-Path $Sketch "config_local.h"
if (-not (Test-Path $local)) { throw "config_local.h missing: copy config_local.h.example and set the Wi-Fi password" }
if ((Get-Content $local -Raw) -match 'YOUR_WIFI_PASSWORD') { throw "config_local.h still has the placeholder Wi-Fi password" }
Write-Host "== building profile $Node"
$flags = "-DNODE_PROFILE=$Node"
$b = & $Cli --config-file $CliCfg compile --fqbn $Fqbn --warnings default `
      --build-property "compiler.cpp.extra_flags=$flags" --build-property "compiler.c.extra_flags=$flags" `
      --output-dir $Out $Sketch 2>&1 | ForEach-Object { "$_" }
if ($LASTEXITCODE -ne 0) { $b | Select-Object -Last 25 | ForEach-Object { Write-Host $_ }; throw "build failed" }
$b | Where-Object { $_ -match 'Sketch uses' } | ForEach-Object { Write-Host "   $_" }

# ---- flash -------------------------------------------------------------------
if (-not $Yes) {
  $ans = Read-Host "Flash $($Ids[$Node]) firmware onto the board with MAC $mac? (y/N)"
  if ($ans -notmatch '^[yY]') { Write-Host "not flashed"; exit 1 }
}
Write-Host "== flashing (bootloader, partitions, boot selector, app; NVS and flash buffer untouched)"
& $Esptool --port $Port --baud $Baud --before default-reset --after hard-reset write-flash `
    0x1000  (Join-Path $Out "esp32_sensor_node.ino.bootloader.bin") `
    0x8000  (Join-Path $Out "esp32_sensor_node.ino.partitions.bin") `
    0xe000  $BootApp `
    0x10000 (Join-Path $Out "esp32_sensor_node.ino.bin") 2>&1 | ForEach-Object { "$_" } | Select-Object -Last 6 | ForEach-Object { Write-Host "   $_" }
if ($LASTEXITCODE -ne 0) { throw "flash failed (try again holding BOOT, or add -Port and a shorter USB cable)" }

# ---- first boot ----------------------------------------------------------------
Write-Host "== board log for $MonitorSeconds s (only [tag] lines)"
$reg = Show-Log $MonitorSeconds
if ($reg) {
  Write-Host ""
  Write-Host "Device key line from the board:"
  Write-Host "   $reg"
  if (-not $KnownMacs.ContainsKey($mac)) {
    Write-Host "New board: add  `"$mac`" = $Node  to `$KnownMacs in this script, and register it on chain"
    Write-Host "(council proposal, see NODES.md) before its readings are accepted."
  }
}
