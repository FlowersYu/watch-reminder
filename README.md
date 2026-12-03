# WatchReminder

Know whether your Apple Watch is on your wrist — and get reminded when you lock your Mac without it.
知道你的 Apple Watch 戴没戴在手上——锁屏时没戴，就提醒你。

A tiny macOS menu-bar daemon. No Apple developer account, no WidgetKit, no pairing with the watch.
一个极小的 macOS 菜单栏常驻程序。不需要苹果开发者账号、不用 WidgetKit、不用和手表配对。

---

## Features / 功能

- **Lock-screen reminder / 锁屏提醒** — when you lock the Mac and the watch is *not* on your wrist, play a sound and post a notification; a follow-up appears on unlock.
  锁屏时若表不在腕上，响提示音并发通知；解锁后再补一条。
- **Menu-bar glance / 菜单栏速览** — one item alternates every 10 s between battery (`⚡84%`) and wrist state (`戴着 / 没戴 / 无信号`). Fixed width, so the bar never jiggles.
  单个菜单栏项每 10 秒在电量与佩戴状态间切换，宽度固定不推拉邻居。
- **Battery + charging / 电量与充电** — read from the paired iPhone over `com.apple.companion_proxy`; works over USB or Wi-Fi sync.
  经配对 iPhone 的 `com.apple.companion_proxy` 读取，USB 或 Wi-Fi 同步均可。
- **Full-charge alert / 充满提醒** — at 100 %: Mac notification + sound, and optionally a push to your iPhone.
  到 100% 发 Mac 通知 + 提示音，可选推送到 iPhone。
- **Low-battery reminder / 低电提醒** — below 40 % (configurable) while not charging: notification + sound + optional phone push.
  未充电且低于 40%（可配置）时提醒充电，同样可推送到 iPhone。
- **Phone push (optional) / 手机推送（可选）** — via [Bark](https://github.com/Finb/bark-server). No domain or certificate needed on your side.
  走 Bark，你这边不需要域名和证书。

## How it works / 原理

**Wrist state — passive BLE, no pairing.** The watch continuously broadcasts an Apple *Nearby Info*
message (manufacturer `0x004C`, type `0x10`). Byte 1 of the payload is a data-flag bitmask; empirically
on a Series 6 (watchOS 26):

腕部状态——被动扫广播，无需配对。表持续广播 Apple *Nearby Info*（厂商 `0x004C`、类型 `0x10`），
payload 第 1 字节是状态位掩码，Series 6 实测：

| payload byte 1 | meaning / 含义 |
|---|---|
| `0x18` | off wrist (charging or on a desk — indistinguishable) / 离腕（充电或放桌上，无法区分） |
| `0x38` | on wrist, still locked (transient) / 在腕上但未解锁（过渡态） |
| `0x98` | on wrist and unlocked / 在腕上且已解锁 |

Wrist presence = bits `0x20 | 0x80` (`0xA0`). **Not** `0x20` alone — that misreads the normal wearing
state. Protocol reference: [furiousMAC/continuity · nearby_info.md](https://github.com/furiousMAC/continuity/blob/master/messages/nearby_info.md).
腕位判定 = `0x20 | 0x80`，**不能**只看 `0x20`。这些位是逆向所得、非苹果承诺的公开协议，新版 watchOS 可能变化。

**Battery — the iPhone already knows.** macOS/iOS silently sync watch battery to the paired iPhone.
`watchbattery.py` opens the iPhone's `com.apple.companion_proxy` lockdown service (via
[libimobiledevice](https://libimobiledevice.org)) and reads `BatteryCurrentCapacity`,
`BatteryIsCharging`, `ProductType`. Each request uses a fresh client: the service closes the
connection after every reply.

电量——iPhone 本来就知道。macOS/iOS 会把手表电量静默同步给配对 iPhone；脚本经 libimobiledevice 打开
`com.apple.companion_proxy` 读三个键。每次请求新建 client，因为服务端每答完一次就关连接。

## Requirements / 环境要求

- macOS 13+, Apple Silicon (build target arm64; edit `build.sh` for Intel)
- Xcode Command Line Tools (`swiftc`)
- Bluetooth enabled; the watch within radio range (~10 m)
- For battery: `brew install libimobiledevice`, and an iPhone **paired & trusted** with this Mac
  (USB once; then Wi-Fi sync if "Show this iPhone when on Wi-Fi" is enabled in Finder)
- 电量功能需 `brew install libimobiledevice`，且 iPhone 已与本机配对信任（插线一次；之后可用 Wi-Fi 同步）

## Install / 安装

```sh
git clone https://github.com/<you>/watch-reminder.git
cd watch-reminder
./install.sh
```

`install.sh` builds the app, copies runtime files to `~/.watch-reminder/`, installs to
`/Applications`, and registers a login LaunchAgent. **Grant the Bluetooth permission prompt on first
run.** The app is launched via LaunchServices (`open`), not as a bare binary — a launchd-spawned
process cannot create menu-bar items.

`install.sh` 编译、把运行时文件放到 `~/.watch-reminder/`、装到 /Applications、注册登录启动项。
**首次运行请允许蓝牙权限。** 必须经 LaunchServices 启动，launchd 直接拉起的进程建不出菜单栏项。

## Configuration / 配置

`~/.watch-reminder/config.json` (created from `config.example.json`; **never committed**):

| key | default | meaning / 含义 |
|---|---|---|
| `watch_name_hint` | `"watch"` | substring of the watch's advertised Bluetooth name / 表广播名的子串 |
| `watch_identifier` | `""` | optional CoreBluetooth peripheral UUID, overrides name matching / 可选外设 UUID |
| `bark_url` | `""` | e.g. `https://api.day.app/<your-key>`; empty disables phone push / 空则关闭手机推送 |
| `low_battery` | `40` | percent threshold for the charge reminder / 充电提醒的电量阈值 |

Renamed your watch to something without "watch"? Set `watch_name_hint` to a substring of that name.
给表改过名？把 `watch_name_hint` 设成名字里的子串。`bark_url` 现读现用，改完不用重启。

**Bark setup / 配置 Bark:** install Bark from the App Store, copy its push URL, put it in `bark_url`.
Note the default relay is a third party; only the alert text passes through it. Self-host Bark and
point `bark_url` at your own server to keep everything private.
默认中继是第三方，仅通知文字经过它；介意可自建 Bark 后改 `bark_url`。

## Usage / 使用

- Menu bar: alternates battery / wrist every 10 s; `·旧` suffix means the last battery reading is stale.
  菜单栏每 10 秒切换；`·旧` 表示电量是旧值。
- Click it: battery + charging, wrist state, staleness line, **Refresh now (⌘R)**, Quit (⌘Q).
  点开看电量/充电/佩戴/不可达提示，⌘R 立即刷新全部状态，⌘Q 退出。
- Lock the Mac without the watch → sound + notification; unlock → follow-up.
  没戴表锁屏 → 提示音 + 通知；解锁 → 补一条。
- Watch hits 100 % while charging → notification + sound (+ phone push if configured).
  充电到 100% → 通知 + 提示音（配置了则加手机推送）。
- Below 40 % and not charging → charge reminder, once per discharge cycle.
  未充电且低于 40% → 提醒充电，每个放电周期只提醒一次。

Self-tests / 自检：

```sh
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --probe      # one wrist-state verdict
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --test-full  # fire the full-charge alert path
kill -USR1 $(pgrep -f 'WatchReminder --daemon')                          # live verdict into the log
```

Logs: `~/.watch-reminder/daemon.log`. 日志同目录。

## Limitations / 已知限制

- **iPhone asleep → battery stops updating.** iOS drops the Wi-Fi-sync Bonjour advertisement in deep
  sleep; the lockdownd port stays open but discovery fails. The menu bar shows `·旧` and recovers
  within ~30 s of the phone waking. USB always works. This is OS behaviour, not a bug.
  **iPhone 深度休眠会停 Wi-Fi 同步广播**，电量停更并标 `·旧`，亮屏约 30 秒内恢复；插线永远可读。系统行为。
- Wrist detection needs the watch in Bluetooth range; "off wrist" cannot distinguish charging from
  simply lying on a desk. 腕位检测需表在蓝牙范围内；"离腕"分不清充电还是放桌上。
- The wrist bits are reverse-engineered; a watchOS update may change them. Verify with `--probe`.
  腕位系逆向所得，watchOS 更新可能改变，用 `--probe` 复核。
- Passive BLE scanning only; nothing is paired, connected to, or written to the watch.
  只被动扫广播，不配对、不连接、不写表。

## Privacy & security / 隐私与安全

- No telemetry. The only outbound traffic is the optional Bark push you configure.
  无遥测；唯一出站流量是你自己配置的 Bark 推送。
- `config.json` (which holds your Bark key), logs and build artifacts are git-ignored. No credentials,
  device identifiers or machine-specific paths are committed.
  含 Bark key 的 config.json、日志、产物均被 gitignore；仓库不含凭据、设备标识或本机路径。
- Not affiliated with Apple. "Apple Watch" is a trademark of Apple Inc.
  与苹果无关联。

## Troubleshooting / 排错

| symptom / 现象 | fix / 处理 |
|---|---|
| menu bar item missing / 菜单栏没有项 | app must be launched via `open`/LaunchAgent, not a bare binary; re-run `install.sh` / 必须经 LaunchServices 启动 |
| Bluetooth prompt never appears / 不弹蓝牙授权 | app must be a signed `.app` bundle with the usage description; re-run `build.sh` / 必须是带用途声明的签名 bundle |
| battery `未知` / unknown | iPhone not paired/trusted, or asleep; plug USB or wake the phone / 未配对信任或休眠 |
| `idevice_id -n` empty but port 62078 open | iPhone asleep — advertisement stopped; wake it / 休眠停广播，亮屏 |
| wrist always `没戴` while wearing / 戴着却判没戴 | watchOS changed the bits; run `--probe` and inspect byte 1 / 位定义变了，复核 |

## Development / 开发

```
main.swift        daemon: BLE monitor, battery poller, menu bar, alerts
watchbattery.py   companion_proxy reader (ctypes, no extra deps)
build.sh          swiftc + Info.plist + ad-hoc sign
install.sh        runtime files + /Applications + LaunchAgent
config.example.json
```

## License

MIT — see [LICENSE](LICENSE).