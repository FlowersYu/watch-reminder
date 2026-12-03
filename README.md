# WatchReminder

[![English](https://img.shields.io/badge/lang-English-blue)](README.md) [![中文](https://img.shields.io/badge/语言-中文-red)](README.zh-CN.md)

Know whether your Apple Watch is on your wrist — and get reminded when you lock your Mac without it.

A tiny macOS menu-bar daemon. No Apple developer account, no WidgetKit, no pairing with the watch.

---

## Features

- **Lock-screen reminder** — when you lock the Mac and the watch is *not* on your wrist, play a sound and post a notification; a follow-up appears on unlock.
- **Menu-bar glance** — one item alternates every 10 s between battery (`⚡84%`) and wrist state (`worn / off / no signal`). Fixed width, so the bar never jiggles.
- **Battery + charging** — read from the paired iPhone over `com.apple.companion_proxy`; works over USB or Wi-Fi sync.
- **Full-charge alert** — at 100 %: Mac notification + sound, and optionally a push to your iPhone.
- **Low-battery reminder** — below 40 % (configurable) while not charging: notification + sound + optional phone push.
- **Phone push (optional)** — via [Bark](https://github.com/Finb/bark-server). No domain or certificate needed on your side.
- **Local history** — every reading is logged to `~/.watch-reminder/battery.db` (SQLite: `ts, pct, charging, wrist`),
  ready for discharge-rate / charge-prediction analysis. Nothing leaves the machine.

## How it works

**Wrist state — passive BLE, no pairing.** The watch continuously broadcasts an Apple *Nearby Info*
message (manufacturer `0x004C`, type `0x10`). Byte 1 of the payload is a data-flag bitmask; empirically
on a Series 6 (watchOS 26):

| payload byte 1 | meaning |
|---|---|
| `0x18` | off wrist (charging or on a desk — indistinguishable) |
| `0x38` | on wrist, still locked (transient) |
| `0x98` | on wrist and unlocked |

Wrist presence = bits `0x20 | 0x80` (`0xA0`). **Not** `0x20` alone — that misreads the normal wearing
state. Protocol reference: [furiousMAC/continuity · nearby_info.md](https://github.com/furiousMAC/continuity/blob/master/messages/nearby_info.md).
These bits are reverse-engineered, not a promised public protocol; a watchOS update may change them.

**Battery — the iPhone already knows.** macOS/iOS silently sync watch battery to the paired iPhone.
`watchbattery.py` opens the iPhone's `com.apple.companion_proxy` lockdown service (via
[libimobiledevice](https://libimobiledevice.org)) and reads `BatteryCurrentCapacity`,
`BatteryIsCharging`, `ProductType`. Each request uses a fresh client: the service closes the
connection after every reply.

## Requirements

- macOS 13+, Apple Silicon (build target arm64; edit `build.sh` for Intel)
- Xcode Command Line Tools (`swiftc`)
- Bluetooth enabled; the watch within radio range (~10 m)
- For battery: `brew install libimobiledevice`, and an iPhone **paired & trusted** with this Mac
  (USB once; then Wi-Fi sync if "Show this iPhone when on Wi-Fi" is enabled in Finder)

## Install

```sh
git clone https://github.com/<you>/watch-reminder.git
cd watch-reminder
./install.sh
```

`install.sh` builds the app, copies runtime files to `~/.watch-reminder/`, installs to
`/Applications`, and registers a login LaunchAgent. **Grant the Bluetooth permission prompt on first
run.** The app is launched via LaunchServices (`open`), not as a bare binary — a launchd-spawned
process cannot create menu-bar items. A second watchdog LaunchAgent relaunches the app within 60 s
if it ever dies; alert latches and the last battery reading persist in `state.json` so a relaunch
neither shows "—" nor re-sends an alert you already got.

## Configuration

`~/.watch-reminder/config.json` (created from `config.example.json`; **never committed**):

| key | default | meaning |
|---|---|---|
| `watch_name_hint` | `"watch"` | substring of the watch's advertised Bluetooth name |
| `watch_identifier` | `""` | optional CoreBluetooth peripheral UUID, overrides name matching |
| `bark_url` | `""` | e.g. `https://api.day.app/<your-key>`; empty disables phone push |
| `low_battery` | `40` | percent threshold for the charge reminder |

Renamed your watch to something without "watch"? Set `watch_name_hint` to a substring of that name.
`bark_url` is read per call, so changes apply without a restart.

**Bark setup:** install Bark from the App Store, copy its push URL, put it in `bark_url`.
Note the default relay is a third party; only the alert text passes through it. Self-host Bark and
point `bark_url` at your own server to keep everything private.

## Usage

- Menu bar: alternates battery / wrist every 10 s; `·stale` suffix means the last battery reading is old.
- Click it: battery + charging, wrist state, staleness line, **Refresh now (⌘R)**, Quit (⌘Q).
- Lock the Mac without the watch → sound + notification; unlock → follow-up.
- Watch hits 100 % while charging → notification + sound (+ phone push if configured).
- Below 40 % and not charging → charge reminder, once per discharge cycle.

Self-tests:

```sh
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --probe      # one wrist-state verdict
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --test-full  # fire the full-charge alert path
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --test-low   # fire the low-battery alert path
kill -USR1 $(pgrep -f 'MacOS/WatchReminder')                              # live wrist verdict into the log
kill -USR2 $(pgrep -f 'MacOS/WatchReminder')                              # manual battery poll
```

Logs: `~/.watch-reminder/daemon.log`.

## Limitations

- **iPhone asleep → battery stops updating.** iOS drops the Wi-Fi-sync Bonjour advertisement in deep
  sleep; the lockdownd port stays open but discovery fails. The menu bar shows the stale marker and
  recovers within ~30 s of the phone waking. USB always works. This is OS behaviour, not a bug.
- Wrist detection needs the watch in Bluetooth range; "off wrist" cannot distinguish charging from
  simply lying on a desk.
- The wrist bits are reverse-engineered; verify with `--probe` after watchOS updates.
- Passive BLE scanning only; nothing is paired, connected to, or written to the watch.

## Privacy & security

- No telemetry. The only outbound traffic is the optional Bark push you configure.
- Battery history stays in a local SQLite file (`~/.watch-reminder/battery.db`).
- `config.json` (which holds your Bark key), logs and build artifacts are git-ignored. No credentials,
  device identifiers or machine-specific paths are committed.
- Not affiliated with Apple. "Apple Watch" is a trademark of Apple Inc.

## Troubleshooting

| symptom | fix |
|---|---|
| menu bar item missing | app must be launched via `open`/LaunchAgent, not a bare binary; re-run `install.sh` |
| Bluetooth prompt never appears | app must be a signed `.app` bundle with the usage description; re-run `build.sh` |
| battery unknown | iPhone not paired/trusted, or asleep; plug USB or wake the phone |
| `idevice_id -n` empty but port 62078 open | iPhone asleep — advertisement stopped; wake it |
| stale for minutes although phone is on Wi-Fi | usbmuxd discovery lag after a Wi-Fi flap; menu → "修复 iPhone 连接（重扫）" (asks for admin password) forces a re-browse |
| wrist always "off" while wearing | watchOS changed the bits; run `--probe` and inspect byte 1 |

## Development

```
main.swift        daemon: BLE monitor, battery poller, menu bar, alerts
watchbattery.py   companion_proxy reader (ctypes, no extra deps)
build.sh          swiftc + Info.plist + ad-hoc sign
install.sh        runtime files + /Applications + LaunchAgent
config.example.json
```

## License

MIT — see [LICENSE](LICENSE).