import Foundation
import AppKit
import CoreBluetooth
import SQLite3

// Apple Watch advertises Apple "Nearby Info" (mfg 0x004C, type 0x10).
// Payload byte 1 (data flags) tracks wrist state. Verified empirically on a Series 6:
//   0x18 = off wrist (charging or lying on desk, indistinguishable)
//   0x38 = on wrist, still locked (transient right after putting it on)
//   0x98 = on wrist and unlocked (normal wearing state)
// Wrist presence is bits 0x20|0x80, NOT 0x20 alone.
// Protocol reference: https://github.com/furiousMAC/continuity/blob/master/messages/nearby_info.md
let WRIST_MASK: UInt8 = 0xA0
let FRESH_WINDOW: TimeInterval = 30
let SCAN_WINDOW: TimeInterval = 8

let runtimeDir = NSString(string: "~/.watch-reminder").expandingTildeInPath
try? FileManager.default.createDirectory(atPath: runtimeDir, withIntermediateDirectories: true)
let logPath = runtimeDir + "/daemon.log"

/// User-specific settings live in ~/.watch-reminder/config.json (never committed).
struct Config {
    var watchNameHint = "watch"
    var watchIdentifier = ""
    var barkURL = ""
    var lowBattery = 40
    static func load() -> Config {
        var c = Config()
        guard let data = FileManager.default.contents(atPath: runtimeDir + "/config.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return c }
        if let v = obj["watch_name_hint"] as? String, !v.isEmpty { c.watchNameHint = v.lowercased() }
        if let v = obj["watch_identifier"] as? String { c.watchIdentifier = v }
        if let v = obj["bark_url"] as? String { c.barkURL = v }
        if let v = obj["low_battery"] as? Int, v > 0, v < 100 { c.lowBattery = v }
        return c
    }
}
let config = Config.load()
func log(_ s: String) {
    let ts = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
    let line = "[\(ts)] \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let fh = FileHandle(forWritingAtPath: logPath) {
        fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8)!)
    }
}

enum WristState { case unknown, offWrist, onWrist, unavailable }

func rotateLog() {
    let attrs = try? FileManager.default.attributesOfItem(atPath: logPath)
    if let size = attrs?[.size] as? Int, size > 1_000_000 {
        let old = logPath + ".1"
        try? FileManager.default.removeItem(atPath: old)
        try? FileManager.default.moveItem(atPath: logPath, toPath: old)
    }
}

/// Single source of truth for the UI and the reminder logic.
final class Hub {
    static let shared = Hub()
    var percent: Int?
    var charging = false
    var wrist: WristState = .unknown
    var wristByte: UInt8 = 0
    var lastWristSeen = Date.distantPast
    var lastBatteryUpdate = Date.distantPast
    var batteryOK = false
    var onChange: (() -> Void)?

    private var signature = ""
    func publish() {
        let sig = "\(percent ?? -1)|\(charging)|\(wrist)|\(wristByte)|\(batteryOK)"
        if sig != signature {
            signature = sig
            onChange?()
        }
    }
    var wristFresh: Bool { Date().timeIntervalSince(lastWristSeen) < FRESH_WINDOW }
    func forcePublish() {
        signature = ""
        publish()
    }
}

final class WatchMonitor: NSObject, CBCentralManagerDelegate {
    var central: CBCentralManager!
    var ready = false
    var pendingDecision = false
    var decisionDeadline = Date.distantPast
    var onDecision: ((WristState, UInt8, Bool) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("bluetooth state=\(c.state.rawValue)")
        if c.state == .poweredOn {
            ready = true
            central.scanForPeripherals(withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            log("continuous BLE scan started")
        } else if pendingDecision {
            pendingDecision = false
            onDecision?(.unavailable, 0, false)
        }
    }

    func isWatch(_ p: CBPeripheral, _ adv: [String: Any]) -> Bool {
        if !config.watchIdentifier.isEmpty && p.identifier.uuidString == config.watchIdentifier { return true }
        let n = ((adv[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "").lowercased()
        if n.contains(config.watchNameHint) { return true }
        return false
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData adv: [String: Any], rssi RSSI: NSNumber) {
        guard isWatch(p, adv) else { return }
        guard let d = adv[CBAdvertisementDataManufacturerDataKey] as? Data, d.count >= 6 else { return }
        let byte = d[5]
        let h = Hub.shared
        let changed = (byte != h.wristByte)
        h.wristByte = byte
        h.lastWristSeen = Date()
        h.wrist = (byte & WRIST_MASK) != 0 ? .onWrist : .offWrist
        if changed {
            log("watch state=0x\(String(format: "%02x", byte)) wrist=\(h.wrist) rssi=\(RSSI)")
            h.publish()
        }
    }

    /// Ask for a verdict. Uses live state if fresh, otherwise waits for a packet.
    func requestDecision() {
        let h = Hub.shared
        if h.wristFresh {
            onDecision?(h.wrist, h.wristByte, true)
            return
        }
        pendingDecision = true
        decisionDeadline = Date().addingTimeInterval(SCAN_WINDOW)
        log("state stale, waiting up to \(Int(SCAN_WINDOW))s for a watch packet")
    }

    func tick() {
        guard pendingDecision else { return }
        let h = Hub.shared
        if h.wristFresh || Date() > decisionDeadline {
            pendingDecision = false
            let fresh = h.wristFresh
            log("scan done -> \(h.wrist) byte=0x\(String(format: "%02x", h.wristByte)) fresh=\(fresh)")
            onDecision?(fresh ? h.wrist : .unknown, h.wristByte, fresh)
        }
    }
}

/// Append-only history at ~/.watch-reminder/battery.db for later discharge-rate
/// analysis. Same (pct, charging, wrist) readings are thinned to one row per
/// 5 minutes; any change is stored immediately.
final class BatteryStore {
    var db: OpaquePointer?
    var lastTs: Int64 = 0
    var lastSig = ""
    let dedupeSeconds: Int64 = 300

    init() {
        let path = runtimeDir + "/battery.db"
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            log("battery.db open failed")
            db = nil
            return
        }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        exec("""
        CREATE TABLE IF NOT EXISTS samples (
            ts INTEGER PRIMARY KEY,
            pct INTEGER NOT NULL,
            charging INTEGER NOT NULL,
            wrist INTEGER
        )
        """)
        loadLast()
        log("battery.db ready: \(path) (\(rowCount()) samples)")
    }

    func exec(_ sql: String) {
        guard let db else { return }
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            log("battery.db exec failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    func rowCount() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM samples", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func loadLast() {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db,
            "SELECT ts, pct, charging, wrist FROM samples ORDER BY ts DESC LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return }
        lastTs = sqlite3_column_int64(stmt, 0)
        let w: Int? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
            ? nil : Int(sqlite3_column_int(stmt, 3))
        lastSig = "\(sqlite3_column_int(stmt, 1))|\(sqlite3_column_int(stmt, 2))|\(w ?? -1)"
    }

    func record(pct: Int, charging: Bool, wrist: WristState) {
        guard let db else { return }
        let w: Int? = wrist == .onWrist ? 1 : (wrist == .offWrist ? 0 : nil)
        let now = Int64(Date().timeIntervalSince1970)
        let sig = "\(pct)|\(charging ? 1 : 0)|\(w ?? -1)"
        if sig == lastSig && now - lastTs < dedupeSeconds { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO samples(ts, pct, charging, wrist) VALUES(?,?,?,?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, now)
        sqlite3_bind_int(stmt, 2, Int32(pct))
        sqlite3_bind_int(stmt, 3, charging ? 1 : 0)
        if let w { sqlite3_bind_int(stmt, 4, Int32(w)) } else { sqlite3_bind_null(stmt, 4) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            log("battery.db insert failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        lastSig = sig
        lastTs = now
    }
}

final class BatteryPoller {
    var busy = false
    var notifiedFull = false
    var notifiedLow = false
    var failStreak = 0
    let script = runtimeDir + "/watchbattery.py"
    let statePath = runtimeDir + "/state.json"
    let store = BatteryStore()

    init() { loadState() }

    /// Survive restarts: keep last reading (shown as stale) and alert latches,
    /// so a relaunch neither shows "—" nor re-fires an already-sent alert.
    func loadState() {
        guard let d = FileManager.default.contents(atPath: statePath),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        let h = Hub.shared
        if let p = o["percent"] as? Int { h.percent = p }
        h.charging = (o["charging"] as? Bool) ?? false
        if let t = o["lastBatteryUpdate"] as? Double { h.lastBatteryUpdate = Date(timeIntervalSince1970: t) }
        notifiedFull = (o["notifiedFull"] as? Bool) ?? false
        notifiedLow = (o["notifiedLow"] as? Bool) ?? false
    }

    func saveState() {
        let h = Hub.shared
        let o: [String: Any] = [
            "percent": h.percent ?? -1,
            "charging": h.charging,
            "lastBatteryUpdate": h.lastBatteryUpdate.timeIntervalSince1970,
            "notifiedFull": notifiedFull,
            "notifiedLow": notifiedLow,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            try? d.write(to: URL(fileURLWithPath: statePath))
        }
    }

    func poll() {
        guard !busy else { return }
        busy = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script, "--brief"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch {
            log("battery poll spawn failed: \(error.localizedDescription)")
            busy = false
            return
        }
        DispatchQueue.global().async {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            DispatchQueue.main.async {
                self.busy = false
                if !errData.isEmpty {
                    log("battery poll stderr: \(String(data: errData, encoding: .utf8) ?? "?")")
                }
                self.consume(data)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) {
            if p.isRunning {
                log("battery poll timed out, terminating")
                p.terminate()
            }
        }
    }

    func consume(_ data: Data) {
        let h = Hub.shared
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = arr.first,
              let pct = first["percent"] as? Int else {
            failStreak += 1
            log("battery poll empty/unparseable (\(data.count) bytes) streak=\(failStreak)")
            if failStreak < 3 {
                // advertisement flaps (screen off / Bonjour TTL): retry quickly
                // before declaring the phone unreachable
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.poll() }
                return
            }
            if h.batteryOK {
                h.batteryOK = false
                log("battery: iPhone unreachable (asleep or off WiFi) — menu bar will show stale")
                h.publish()
            }
            // probe faster during an outage so a Wi-Fi reconnect is caught quickly
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.poll() }
            return
        }
        failStreak = 0
        if !h.batteryOK {
            h.batteryOK = true
            log("battery: iPhone reachable again")
        }
        h.percent = pct
        h.charging = (first["charging"] as? Bool) ?? false
        h.lastBatteryUpdate = Date()
        log("battery \(pct)% charging=\(h.charging)")
        h.publish()
        store.record(pct: pct, charging: h.charging,
                     wrist: h.wristFresh ? h.wrist : .unknown)
        if pct >= 100 {
            if !notifiedFull {
                notifiedFull = true
                log("DECISION: watch fully charged")
                notify(title: "手表充满电了 🔋", body: "Apple Watch 已充到 100%，可以拔了戴上。", sound: true)
                sendPhonePush(title: "手表充满电了", body: "Apple Watch 已充到 100%，可以拔了戴上")
                NSSound(contentsOf: URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff"), byReference: true)?.play()
            }
        } else {
            notifiedFull = false
        }
        if pct < config.lowBattery && !h.charging {
            if !notifiedLow {
                notifiedLow = true
                log("DECISION: watch battery low (\(pct)%)")
                notify(title: "手表电量低 🪫", body: "Apple Watch 只剩 \(pct)%，记得充电。", sound: true)
                sendPhonePush(title: "手表电量低", body: "Apple Watch 只剩 \(pct)%，记得充电")
            }
        } else if pct >= config.lowBattery + 5 || h.charging {
            // hysteresis: don't re-arm right at the threshold and flap
            notifiedLow = false
        }
        saveState()
    }
}

/// Optional phone push via Bark. Reads ~/.watch-reminder/config.json per call,
/// so changing bark_url takes effect without a rebuild or restart.
func sendPhonePush(title: String, body: String) {
    let path = runtimeDir + "/config.json"
    guard let data = FileManager.default.contents(atPath: path),
          let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let urlStr = cfg["bark_url"] as? String,
          let url = URL(string: urlStr) else {
        log("phone push skipped: no usable bark_url in config.json")
        return
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: [
        "title": title, "body": body, "group": "watchreminder", "sound": "alarm",
    ])
    URLSession.shared.dataTask(with: req) { _, resp, err in
        if let err { log("phone push failed: \(err.localizedDescription)") }
        else { log("phone push sent: \(title) http=\((resp as? HTTPURLResponse)?.statusCode ?? -1)") }
    }.resume()
}

func notify(title: String, body: String, sound: Bool) {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }
    var script = "display notification \"\(esc(body))\" with title \"\(esc(title))\""
    if sound { script += " sound name \"Sosumi\"" }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    do {
        try p.run()
        log("notification posted via osascript: \(title)")
    } catch {
        log("osascript notify failed: \(error.localizedDescription)")
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let monitor = WatchMonitor()
    let battery = BatteryPoller()
    var pendingReminder = false
    var infoItem: NSMenuItem!
    var staleItem: NSMenuItem!
    var wristItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        rebuildMenu()
        log("UI diag: screens=\(NSScreen.screens.count) statusButton=\(statusItem.button != nil) policy=\(NSApp.activationPolicy().rawValue)")

        Hub.shared.onChange = { [weak self] in
            self?.updateStatusTitle()
        }
        monitor.onDecision = { [weak self] state, byte, fresh in
            self?.handleVerdict(state, byte, fresh)
        }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            log("=== SCREEN LOCKED ===")
            self?.monitor.requestDecision()
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            log("=== SCREEN UNLOCKED ===")
            guard let self, self.pendingReminder else { return }
            notify(title: "刚才没戴表 ⌚️", body: "锁屏时手表不在手腕上，现在戴上了吗？", sound: false)
            self.pendingReminder = false
        }

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.monitor.tick() }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.battery.poll() }
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.showWristPhase.toggle()
            self?.updateStatusTitle()
        }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.updateStatusTitle()
        }
        battery.poll()
        updateStatusTitle()
        log("daemon started: menu bar + lock reminder + battery + phone push")
    }

    func handleVerdict(_ state: WristState, _ byte: UInt8, _ fresh: Bool) {
        if state == .unavailable {
            log("DECISION: bluetooth unavailable — staying silent")
            return
        }
        if state == .onWrist && fresh {
            log("DECISION: on wrist (0x\(String(format: "%02x", byte))) — silent")
            pendingReminder = false
            return
        }
        let reason = state == .offWrist ? "表不在手腕上，可能在充电" : "附近没检测到手表"
        log("DECISION: REMIND — \(reason)")
        pendingReminder = true
        notify(title: "记得戴表 ⌚️", body: reason + "，出门前戴上 Apple Watch。", sound: true)
        sendPhonePush(title: "记得戴表", body: reason + "，出门前戴上 Apple Watch")
        NSSound(contentsOf: URL(fileURLWithPath: "/System/Library/Sounds/Sosumi.aiff"), byReference: true)?.play()
    }

    var showWristPhase = false

    /// Single line, alternating every 10s between battery and wrist state.
    /// Width is pinned to the wider of the two texts so the bar never jiggles.
    func updateStatusTitle() {
        let h = Hub.shared
        let wristText: String
        if !h.wristFresh { wristText = "无信号" }
        else if h.wrist == .onWrist { wristText = "戴着" }
        else if h.wrist == .offWrist { wristText = "没戴" }
        else { wristText = "未知" }
        let batteryText: String
        if let p = h.percent {
            batteryText = (h.charging ? "⚡" : "") + "\(p)%" + (h.batteryOK ? "" : "·旧")
        } else {
            batteryText = "⌚︎—"
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let w1 = (batteryText as NSString).size(withAttributes: attrs).width
        let w2 = (wristText as NSString).size(withAttributes: attrs).width
        statusItem.length = ceil(max(w1, w2)) + 10
        statusItem.button?.title = showWristPhase ? wristText : batteryText
        statusItem.button?.toolTip = h.batteryOK ? "Apple Watch 电量与佩戴状态" : "iPhone 不可达，显示的是上次读到的电量"
    }

    func rebuildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        infoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        infoItem.isEnabled = false
        menu.addItem(infoItem)
        staleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        staleItem.isEnabled = false
        staleItem.isHidden = true
        menu.addItem(staleItem)
        wristItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        wristItem.isEnabled = false
        menu.addItem(wristItem)
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "立即刷新状态", action: #selector(refreshNow), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let repair = NSMenuItem(title: "修复 iPhone 连接（重扫）", action: #selector(repairConnection), keyEquivalent: "")
        repair.target = self
        menu.addItem(repair)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 WatchReminder", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refreshMenuContent()
    }

    /// Menu titles must be recomputed every time the menu opens, otherwise they
    /// freeze at launch-time values and contradict the live menu-bar title.
    func refreshMenuContent() {
        let h = Hub.shared
        let pct = h.percent.map { "\($0)%" } ?? "未知"
        infoItem.title = "电量 \(pct) · \(h.charging ? "充电中" : "未充电")"
        if h.batteryOK {
            staleItem.isHidden = true
        } else {
            staleItem.isHidden = false
            if h.lastBatteryUpdate != Date.distantPast {
                let t = DateFormatter.localizedString(from: h.lastBatteryUpdate, dateStyle: .none, timeStyle: .short)
                staleItem.title = "iPhone 不可达 · 上次 \(t)"
            } else {
                staleItem.title = "iPhone 不可达"
            }
        }
        let wristText: String
        switch h.wrist {
        case .onWrist: wristText = "戴着"
        case .offWrist: wristText = "没戴"
        case .unavailable: wristText = "蓝牙不可用"
        case .unknown: wristText = h.wristFresh ? "未知" : "不在附近"
        }
        wristItem.title = "佩戴 \(wristText)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuContent()
    }

    @objc func refreshNow() {
        battery.poll()
        Hub.shared.forcePublish()
        updateStatusTitle()
        refreshMenuContent()
    }
    /// After a Wi-Fi flap the iPhone re-advertises but usbmuxd's discovery list can
    /// lag tens of seconds. Restarting usbmuxd forces an immediate re-browse.
    /// Runs with administrator privileges so macOS prompts the user each time.
    @objc func repairConnection() {
        log("repair: restarting usbmuxd (user-approved)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"launchctl kickstart -k system/com.apple.usbmuxd\" with administrator privileges"]
        do {
            try p.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.battery.poll()
            }
        } catch {
            log("repair failed: \(error.localizedDescription)")
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
}

// MARK: - entry

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "--daemon"
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

if mode == "--probe" {
    let m = WatchMonitor()
    m.onDecision = { state, byte, fresh in
        print("RESULT state=\(state) byte=0x\(String(format: "%02x", byte)) fresh=\(fresh)")
        exit(0)
    }
    Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in m.tick() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { m.requestDecision() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 14) { print("RESULT timeout"); exit(1) }
    app.run()
} else if mode == "--test-full" {
    // Self-test the full-charge alert path (Mac notification + sound + phone push).
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        notify(title: "手表充满电了 🔋", body: "Apple Watch 已充到 100%，可以拔了戴上。", sound: true)
        sendPhonePush(title: "手表充满电了", body: "Apple Watch 已充到 100%，可以拔了戴上")
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
    }
    app.run()
} else if mode == "--test-low" {
    // Self-test the low-battery alert path (Mac notification + sound + phone push).
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        notify(title: "手表电量低 🪫", body: "Apple Watch 只剩 35%，记得充电。", sound: true)
        sendPhonePush(title: "手表电量低", body: "Apple Watch 只剩 35%，记得充电")
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
    }
    app.run()
} else {
    rotateLog()
    let delegate = AppDelegate()
    app.delegate = delegate
    signal(SIGUSR1, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    sig.setEventHandler {
        log("=== MANUAL PROBE (SIGUSR1) ===")
        delegate.monitor.requestDecision()
    }
    sig.resume()
    signal(SIGUSR2, SIG_IGN)
    let sig2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    sig2.setEventHandler {
        log("=== MANUAL BATTERY POLL (SIGUSR2) ===")
        delegate.battery.poll()
    }
    sig2.resume()
    withExtendedLifetime((sig, sig2)) { app.run() }
}