# MacBluetoothProxy

Turns a Mac into a Bluetooth proxy for Home Assistant. It speaks the ESPHome native API, so Home
Assistant treats it exactly like an ESP32 Bluetooth proxy: no custom integration needed.

- Forwards BLE advertisements (raw format) with real MAC addresses.
- Proxies GATT connections (connect, service discovery, read, write, notify).
- Passive/active scan mode switching from Home Assistant.
- Noise encryption (`Noise_NNpsk0_25519_ChaChaPoly_SHA256`), on by default.
- mDNS announcement, so Home Assistant discovers it by itself.
- Menu bar item with status, the main switches and Quit.

No dependencies beyond the macOS SDK.

> **AI-assisted code.** This project was written with AI assistance (Claude) and tested by a
> human against real hardware. It uses private macOS API and may break with any macOS update.
> Read it before you trust it.

## Install

Download the disk image from the
[latest release](https://github.com/MohammadAG/hass-macos-bluetooth-proxy/releases/latest), open it
and drag the app to Applications. Open the app, allow Bluetooth access when macOS asks, and choose
**Start at Login** from its menu bar item. The release is signed and notarized, and runs on Apple
silicon and Intel Macs with macOS 13 or later.

Or build it from source:

```bash
./install.sh
```

This builds `MacBluetoothProxy.app`, copies it to `~/Applications` and starts it at login through a
LaunchAgent (`local.macbluetoothproxy`). On first launch macOS asks for Bluetooth access; allow it.

Then in Home Assistant: Settings > Devices & services. The proxy shows up as a discovered ESPHome
device (or add ESPHome manually with this Mac's IP and port 6053). Enter the `encryptionKey` from the
config file when asked.

- Log: `~/Library/Logs/MacBluetoothProxy.log`
- Config: `~/Library/Application Support/MacBluetoothProxy/config.json`
- Restart after editing the config file: `launchctl kickstart -k gui/$(id -u)/local.macbluetoothproxy`
- Remove: `./uninstall.sh`

The app must run from its bundle under launchd (or via `open`). Started straight from a terminal,
macOS attributes the Bluetooth request to the terminal app and may kill the process.

## Menu bar

The app has no Dock icon or window, only a menu bar item (an antenna, struck through while no
client is connected). The menu shows:

- which clients are connected, the scan mode and how many devices are in range;
- the devices Home Assistant is connected to through this Mac;
- **Allow Device Connections** and **Allow Active Scanning**, which take effect at once (Home
  Assistant is disconnected and reconnects by itself) and are saved to the config file;
- **Copy Encryption Key**, **Open Config File**, **Open Log**;
- **Start at Login**, when the app was not installed by `install.sh` (which sets up its own
  LaunchAgent);
- **Quit**. After quitting, the proxy stays off until the next login; open the app from
  `~/Applications` to start it sooner. launchd only restarts it after a crash.

`--headless` runs without the menu bar item.

## Tested with

Connections through the proxy have been tested from Home Assistant with:

- Acaia Lunar (scale)
- Edifier M60 (speakers)
- La Marzocco Linea Micra (espresso machine)

Other devices should work but have not been tried. Reports for more devices are welcome.

## Config

Created on first run with a random encryption key.

| Key | Default | Meaning |
| --- | --- | --- |
| `name` | `mac-bluetooth-proxy-<mac>` | ESPHome node name and mDNS service name |
| `friendlyName` | `<computer name> Bluetooth Proxy` | Name shown in Home Assistant |
| `port` | `6053` | API port |
| `encryptionKey` | random | Base64 of 32 bytes. Empty string disables encryption |
| `activeConnections` | `true` | Let Home Assistant connect to devices through this Mac |
| `maxConnections` | `5` | Simultaneous GATT connections |
| `allowActiveScan` | `true` | Let Home Assistant switch to active scanning (sends scan requests) |
| `activeScan` | `false` | Scan actively from the start |
| `verbose` | `false` | Debug logging |

## How it works

`CoreBluetooth` deliberately hides two things Home Assistant needs. Both are recovered through
private API, which is why this cannot ship in the App Store:

- **MAC addresses.** Peripherals are identified by per-Mac UUIDs. The proxy calls
  `-[CBCentralManager retrieveAddressForPeripheral:]` (and reads the private
  `CBAdvertisementDataDeviceAddress` advertisement key when present).
- **Passive scanning.** The private `CBCentralManagerScanOptionActive` scan option selects
  passive or active scanning.

Other differences from an ESP32 proxy:

- Advertisements arrive parsed, so the raw payload is rebuilt from the parsed fields (flags,
  manufacturer data, service data, service UUIDs, TX power, name). Advertisement and scan response
  are merged, as macOS merges them.
- ATT handles are not exposed, so handles are numbered synthetically. Home Assistant remembers a
  device's services and reuses the handles on later connections without asking again, so the
  whole GATT table is discovered on every connection, before the device is reported as connected,
  and numbered in table order so the numbers come out the same each time.
- Home Assistant only pings a proxy that has gone quiet, which a scanning proxy never does, so
  the proxy pings its clients itself to notice dead ones.
- Writes to the Client Characteristic Configuration descriptor are translated to
  `setNotifyValue`, because CoreBluetooth rejects direct CCCD writes.
- Pairing requests are refused; macOS pairs on its own when a characteristic requires encryption.
- Connection parameters cannot be changed.

## Development

`--simulate` skips Bluetooth and serves a made-up advertisement once a second, without mDNS. It runs
from a terminal and is enough to test the API with `aioesphomeapi`:

```bash
.build/release/MacBluetoothProxy --simulate --config /path/to/test-config.json
```

### Releases

`./release.sh` builds a universal app, signs it with a Developer ID certificate and the hardened
runtime, notarizes it and packs it into a signed, notarized disk image,
`build/MacBluetoothProxy-<version>.dmg`. It needs a "Developer ID
Application" certificate in the keychain and notarization credentials saved once with
`xcrun notarytool store-credentials MacBluetoothProxy`.

Source layout (`Sources/MacBluetoothProxy`):

- `main.swift`, `StatusMenu.swift`: startup and the menu bar item
- `APIServer.swift`, `APIClient.swift`: listener, framing (plaintext and Noise), message dispatch
- `BluetoothManager.swift`: scanning, address resolution, connection lifecycle
- `GATTConnection.swift`: one proxied GATT connection
- `Advertisement.swift`: raw advertisement reconstruction
- `Noise.swift`, `Proto.swift`: Noise responder and a minimal protobuf codec

## Contributing

Contributions are welcome, AI-assisted ones included, but only if you have tested them yourself
on real hardware. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
