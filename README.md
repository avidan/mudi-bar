# MudiBar

A native macOS menu bar app for the **GL.iNet Mudi 7 (GL-E5800)** 5G travel router. It talks to the router's local JSON-RPC API (`http://192.168.8.1/rpc`). No cloud service, and nothing to install on the router.

Tested against firmware **4.10.4**.

<p align="center">
  <img src="screenshots/overview.png" width="270" alt="Overview tab">
  <img src="screenshots/cellular.png" width="270" alt="Cellular tab">
  <img src="screenshots/devices.png" width="270" alt="Devices tab">
</p>
<p align="center">
  <img src="screenshots/sms.png" width="270" alt="SMS tab">
  <img src="screenshots/settings.png" width="270" alt="Settings tab">
</p>
<p align="center"><sub>Screenshots use the app's built-in sample data.</sub></p>

## Features

**Menu bar:** signal bars, network type (5G SA / LTE …), battery %, optional download speed.

**Overview**
- Carrier, network type, bands with carrier aggregation, bandwidth, RSRP / RSRQ / SINR / RSSI
- Both SIM slots with signal, plus one-click **SIM switching** (confirmation, 60 s cooldown)
- Live throughput chart, battery level / charging / temperature / time remaining
- Wi-Fi networks with on/off switches and a **join QR code**, AdGuard Home, Tailscale and VPN client switches
- Uplinks, CPU temperature, load, memory, firmware, uptime

**Cellular**
- **Signal finder:** 1-second RSRP readout with a beep whose pitch tracks signal quality
- **Signal history:** RSRP / SINR / speed per SIM, kept for 7 days
- **Data usage per SIM** with monthly caps (enforced by the router) and 80% / 100% alerts
- **Speed test** (from the Mac through the Mudi, via Cloudflare's speed test)
- **Auto-failover** switch, with a notification when the Mudi fails over on its own
- **Band lock:** Auto / 5G / 4G modes and per-band selection, with GL's own safety rule built in

**Devices:** live and total data per device, rename, block / unblock internet, new-device alerts.

**SMS:** inbox for both SIMs, copy a verification code with one click, delete, new-message notifications.

**Mac:** ⌥⌘M global hotkey, open at login, notifications.

## Build

Requires macOS 14+ and Xcode / Swift 5.10+.

```bash
./build.sh            # builds build/MudiBar.app
./build.sh --install  # also copies to /Applications and launches it
```

`MudiBar --render out.png` renders each tab to `out-0.png` … `out-4.png` from the sample data (set `MUDI_TALL=1` for full-length tabs). That's how the screenshots above were made.

Open the menu bar icon, go to **Settings**, and enter the Mudi's admin password. It's stored in the macOS Keychain.

## How it works

- Login uses GL.iNet's challenge/response scheme (sha256-crypt + sha256), implemented in `Crypt.swift` and checked against `openssl passwd`.
- Reads are polled every few seconds. Calls the firmware doesn't support are dropped after the first "method not found".
- Every write call matches the payload GL's own admin UI sends. Settings → Diagnostics → **Show dump file** writes a redacted copy of every API response, useful for mapping fields on other firmware.

## Credits

API details were cross-checked against community reverse-engineering work:
[kevinherzig/MudiModem](https://github.com/kevinherzig/MudiModem),
[metril/ha-glinet](https://github.com/metril/ha-glinet),
[decarvalhoe/glinet-e5800-toolkit](https://github.com/decarvalhoe/glinet-e5800-toolkit),
[HarvsG/gli4py](https://github.com/HarvsG/gli4py).

Not affiliated with GL.iNet.

## License

MIT. See [LICENSE](LICENSE).
