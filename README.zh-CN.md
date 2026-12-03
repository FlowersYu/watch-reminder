# WatchReminder

[![English](https://img.shields.io/badge/lang-English-blue)](README.md) [![中文](https://img.shields.io/badge/语言-中文-red)](README.zh-CN.md)

知道你的 Apple Watch 戴没戴在手上——锁屏时没戴，就提醒你。

一个极小的 macOS 菜单栏常驻程序。不需要苹果开发者账号、不用 WidgetKit、不用和手表配对。

---

## 功能

- **锁屏提醒** — 锁屏时若表不在腕上，响提示音并发通知；解锁后再补一条。
- **菜单栏速览** — 单个菜单栏项每 10 秒在电量（`⚡84%`）与佩戴状态（戴着 / 没戴 / 无信号）间切换，宽度固定不推拉邻居。
- **电量与充电** — 经配对 iPhone 的 `com.apple.companion_proxy` 读取，USB 或 Wi-Fi 同步均可。
- **充满提醒** — 到 100% 发 Mac 通知 + 提示音，可选推送到 iPhone。
- **低电提醒** — 未充电且低于 40%（可配置）时提醒充电，同样可推送到 iPhone。
- **手机推送（可选）** — 走 [Bark](https://github.com/Finb/bark-server)，你这边不需要域名和证书。
- **本地历史** — 每次读数都写入 `~/.watch-reminder/battery.db`（SQLite：`ts, pct, charging, wrist`），
  供后续分析耗电速度、预测充电。数据不出本机。

## 原理

**腕部状态——被动扫广播，无需配对。** 表持续广播 Apple *Nearby Info*（厂商 `0x004C`、类型 `0x10`），
payload 第 1 字节是状态位掩码，Series 6（watchOS 26）实测：

| payload 第 1 字节 | 含义 |
|---|---|
| `0x18` | 离腕（充电或放桌上，无法区分） |
| `0x38` | 在腕上但未解锁（过渡态） |
| `0x98` | 在腕上且已解锁 |

腕位判定 = `0x20 | 0x80`（`0xA0`），**不能**只看 `0x20`——那会把正常佩戴态误判成没戴。
协议参考：[furiousMAC/continuity · nearby_info.md](https://github.com/furiousMAC/continuity/blob/master/messages/nearby_info.md)。
这些位是逆向所得、非苹果承诺的公开协议，新版 watchOS 可能变化。

**电量——iPhone 本来就知道。** macOS/iOS 会把手表电量静默同步给配对 iPhone；`watchbattery.py` 经
[libimobiledevice](https://libimobiledevice.org) 打开 iPhone 的 `com.apple.companion_proxy` lockdown
服务，读 `BatteryCurrentCapacity`、`BatteryIsCharging`、`ProductType`。每次请求新建 client，
因为服务端每答完一次就关连接。

## 环境要求

- macOS 13+、Apple Silicon（编译目标 arm64；Intel 改 `build.sh`）
- Xcode Command Line Tools（`swiftc`）
- 蓝牙开启，表在射频范围内（约 10 米）
- 电量功能需 `brew install libimobiledevice`，且 iPhone 已与本机**配对并信任**
  （插线一次；之后在 Finder 勾选"接入 Wi-Fi 时显示此 iPhone"即可无线）

## 安装

```sh
git clone https://github.com/<you>/watch-reminder.git
cd watch-reminder
./install.sh
```

`install.sh` 编译、把运行时文件放到 `~/.watch-reminder/`、装到 `/Applications`、注册登录启动项。
**首次运行请允许蓝牙权限。** 必须经 LaunchServices（`open`）启动——launchd 直接拉起的进程建不出菜单栏项。
另有一个看门狗 LaunchAgent：进程若被杀，60 秒内自动拉起；提醒锁存与上次电量持久化在 `state.json`，
重启后既不会显示"—"，也不会重发你已经收到过的提醒。

## 配置

`~/.watch-reminder/config.json`（由 `config.example.json` 生成；**绝不入库**）：

| 键 | 默认 | 含义 |
|---|---|---|
| `watch_name_hint` | `"watch"` | 表广播蓝牙名的子串 |
| `watch_identifier` | `""` | 可选 CoreBluetooth 外设 UUID，优先于名字匹配 |
| `bark_url` | `""` | 形如 `https://api.day.app/<你的key>`；空则关闭手机推送 |
| `low_battery` | `40` | 充电提醒的电量阈值 |

给表改过不含 "watch" 的名字？把 `watch_name_hint` 设成名字里的子串。`bark_url` 现读现用，改完不用重启。

**配置 Bark：** App Store 装 Bark，复制它的推送 URL 填进 `bark_url`。
注意默认中继是第三方，仅通知文字经过它；介意可自建 Bark 后把 `bark_url` 指向自己的服务器。

## 使用

- 菜单栏每 10 秒切换电量 / 佩戴；`·旧` 后缀表示电量是旧值。
- 点开看电量/充电、佩戴、不可达提示，**⌘R 立即刷新全部状态**，⌘Q 退出。
- 没戴表锁屏 → 提示音 + 通知；解锁 → 补一条。
- 充电到 100% → 通知 + 提示音（配置了则加手机推送）。
- 未充电且低于 40% → 提醒充电，每个放电周期只提醒一次。

自检：

```sh
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --probe      # 单次腕位判定
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --test-full  # 触发充满提醒链路
/Applications/WatchReminder.app/Contents/MacOS/WatchReminder --test-low   # 触发低电提醒链路
kill -USR1 $(pgrep -f 'MacOS/WatchReminder')                              # 实时腕位判定进日志
kill -USR2 $(pgrep -f 'MacOS/WatchReminder')                              # 手动电量轮询
```

日志：`~/.watch-reminder/daemon.log`。

## 已知限制

- **iPhone 深度休眠会停 Wi-Fi 同步广播**：lockdownd 端口仍开但发现失败，电量停更并标 `·旧`，
  亮屏约 30 秒内恢复；插线永远可读。这是系统行为，不是 bug。
- 腕位检测需表在蓝牙范围内；"离腕"分不清充电还是放桌上。
- 腕位系逆向所得，watchOS 更新后请用 `--probe` 复核。
- 只被动扫广播，不配对、不连接、不写表。

## 隐私与安全

- 无遥测；唯一出站流量是你自己配置的 Bark 推送。
- 电量历史只存在本机 SQLite（`~/.watch-reminder/battery.db`）。
- 含 Bark key 的 `config.json`、日志、构建产物均被 gitignore；仓库不含凭据、设备标识或本机路径。
- 与苹果无关联。"Apple Watch" 是 Apple Inc. 的商标。

## 排错

| 现象 | 处理 |
|---|---|
| 菜单栏没有项 | 必须经 `open`/LaunchAgent 启动，不能裸二进制；重跑 `install.sh` |
| 不弹蓝牙授权 | 必须是带用途声明的签名 `.app` bundle；重跑 `build.sh` |
| 电量未知 | iPhone 未配对信任或休眠；插线或亮屏 |
| `idevice_id -n` 空但 62078 端口开 | iPhone 休眠停广播；亮屏 |
| 手机明明在 Wi-Fi 却持续·旧几分钟 | Wi-Fi 抖动后 usbmuxd 发现滞后；菜单→「修复 iPhone 连接（重扫）」（弹管理员授权）强制重扫 |
| 戴着却判没戴 | watchOS 改了位定义；跑 `--probe` 看第 1 字节 |

## 开发

```
main.swift        守护进程：BLE 监测、电量轮询、菜单栏、提醒
watchbattery.py   companion_proxy 读取器（ctypes，无额外依赖）
build.sh          swiftc + Info.plist + ad-hoc 签名
install.sh        运行时文件 + /Applications + LaunchAgent
config.example.json
```

## 许可

MIT — 见 [LICENSE](LICENSE)。