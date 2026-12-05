// claudochi-alert — sends "Look at <thread> thread" alerts to Claudochi over
// the Bluetooth link Claude Desktop already holds.
//
// Claude Desktop talks to the Flipper over the Nordic UART Service (NUS).
// Claudochi also exposes its own "Claudochi Alert Service". On macOS,
// CBCentralManager.retrieveConnectedPeripherals(withServices:) returns
// peripherals that OTHER apps have connected, and connecting to one locally
// shares the existing link instead of opening a second one. So this helper
// never disturbs Hardware Buddy and needs no USB cable.
//
// Usage:
//   claudochi-alert look "<thread title>" [--id <thread id>] [--project <name>]
//   claudochi-alert clear <thread id | *>
//   claudochi-alert watch <folder> [<folder> ...]
//   claudochi-alert hook [--ttl <seconds>]
//
// hook: a Claude Code PermissionRequest hook. Reads the hook JSON on stdin,
// shows Claudochi's battle screen ("Wild Bash appeared!"), and prints
// allow/deny when you press ONCE/DENY. Claude's own prompt stays up at the
// same time and whichever answers first wins. Prints nothing (no decision)
// if the Flipper can't be reached or nobody answers before the ttl.
//
// watch: every few seconds, reads *.json in each folder. Each file is one
// thread:  {"id":"cmsg_...","title":"Fix Safari export button","project":"Meidaimae","needs":true}
// A file whose "needs" turns true raises an alert; false (or the file going
// away) clears it. Everything still needing you is re-sent whenever the
// Flipper reconnects, since Claudochi keeps alerts in memory only.

import CoreBluetooth
import Foundation

let nusService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
let alertService = CBUUID(string: "C1A0D0C1-0001-4C0D-9A1E-7E57A1E7C0C1")
let alertChar = CBUUID(string: "C1A0D0C1-0002-4C0D-9A1E-7E57A1E7C0C1")
let replyChar = CBUUID(string: "C1A0D0C1-0003-4C0D-9A1E-7E57A1E7C0C1")
let maxWrite = 244
let titleMax = 60

func log(_ s: String) {
    let f = ISO8601DateFormatter()
    FileHandle.standardError.write("\(f.string(from: Date())) \(s)\n".data(using: .utf8)!)
}

/// Flipper fonts are ASCII-only: fold accents, replace the rest with '?'.
func asciiTitle(_ s: String) -> String {
    let folded = s.applyingTransform(.toLatin, reverse: false)?
        .applyingTransform(.stripDiacritics, reverse: false) ?? s
    var out = String(folded.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 ? Character($0) : "?" })
    out = out.trimmingCharacters(in: .whitespacesAndNewlines)
    if out.count > titleMax { out = String(out.prefix(titleMax - 3)) + "..." }
    return out
}

func payload(_ obj: [String: String]) -> Data? {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
          d.count <= maxWrite else { return nil }
    return d
}

func lookPayload(title: String, id: String, proj: String? = nil) -> Data? {
    var idv = id
    if idv.utf8.count > 40 { idv = String(idv.suffix(40)) }
    var obj = ["look": asciiTitle(title), "id": idv]
    if let p = proj.map(asciiTitle), !p.isEmpty { obj["proj"] = String(p.prefix(23)) }
    return payload(obj)
}

/// Project name for a session: the git repo folder holding `cwd`, else cwd's own name.
func projectName(cwd: String) -> String {
    var dir = URL(fileURLWithPath: cwd, isDirectory: true)
    let start = dir
    while dir.path != "/" {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
            return dir.lastPathComponent
        }
        dir.deleteLastPathComponent()
    }
    return start.lastPathComponent
}

/// The session's title from its transcript, as the session list shows it:
/// a title you set wins over Claude's generated one; the latest of each.
func sessionTitle(transcript: String) -> String? {
    guard let d = FileManager.default.contents(atPath: (transcript as NSString).expandingTildeInPath),
          let text = String(data: d, encoding: .utf8) else { return nil }
    var generated: String?
    for line in text.split(separator: "\n").reversed() where line.contains("itle") || line.contains("summary") {
        guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let type = o["type"] as? String else { continue }
        let value = (o["customTitle"] ?? o["aiTitle"] ?? o["title"] ?? o["summary"]) as? String
        guard let v = value, !v.isEmpty else { continue }
        if type.contains("custom") { return v }
        if generated == nil, type.contains("title") || type == "summary" { generated = v }
    }
    return generated
}

final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?
    private var reply: CBCharacteristic?
    private var replyBuffer = Data()

    /// hook mode: subscribe to the reply characteristic before sending.
    var wantReplies = false
    /// One JSON object per line from the Flipper's reply characteristic.
    var onReply: (([String: Any]) -> Void)?
    private var outbox: [Data] = []
    private var writing = false
    private var scanning = false

    /// Called on every (re)connect once the alert characteristic is ready.
    var onReady: (() -> Void)?
    /// Called when the outbox empties.
    var onDrained: (() -> Void)?

    var isReady: Bool { characteristic != nil }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.ensureConnected() }
    }

    func send(_ d: Data) {
        outbox.append(d)
        pump()
    }

    private func pump() {
        guard !writing, let p = peripheral, let c = characteristic else { return }
        if wantReplies && !(reply?.isNotifying ?? false) { return }
        guard !outbox.isEmpty else { onDrained?(); return }
        writing = true
        p.writeValue(outbox[0], for: c, type: .withResponse)
    }

    func ensureConnected() {
        guard central.state == .poweredOn, peripheral == nil else { return }
        // Desktop already holds the link: share it.
        let connected = central.retrieveConnectedPeripherals(withServices: [nusService, alertService])
        if let p = connected.first(where: { ($0.name ?? "").lowercased().hasPrefix("claude") }) ?? connected.first {
            log("found \(p.name ?? "?") already connected; sharing the link")
            attach(p)
            return
        }
        // Desktop not connected: the Flipper is advertising "Claude <name>".
        if !scanning {
            scanning = true
            central.scanForPeripherals(withServices: nil, options: nil)
            log("scanning for Claudochi")
        }
    }

    private func attach(_ p: CBPeripheral) {
        if scanning { central.stopScan(); scanning = false }
        peripheral = p
        p.delegate = self
        central.connect(p, options: nil)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: ensureConnected()
        case .unauthorized: log("Bluetooth permission denied: System Settings > Privacy & Security > Bluetooth")
        default: log("Bluetooth state \(c.state.rawValue)")
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard name.lowercased().hasPrefix("claude") else { return }
        log("found \(name) advertising")
        attach(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([alertService])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect failed: \(error?.localizedDescription ?? "?")")
        reset()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("disconnected")
        reset()
    }

    private func reset() {
        peripheral = nil
        characteristic = nil
        reply = nil
        writing = false
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == alertService }) else {
            log("no Claudochi Alert Service: update the Flipper app to v0.7.0+")
            central.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([alertChar, replyChar], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let c = s.characteristics?.first(where: { $0.uuid == alertChar }) else { return }
        characteristic = c
        if wantReplies {
            guard let r = s.characteristics?.first(where: { $0.uuid == replyChar }) else {
                log("no reply channel (Flipper app older than v0.8.0): battles off")
                wantReplies = false
                log("ready")
                onReady?()
                pump()
                return
            }
            reply = r
            p.setNotifyValue(true, for: r)
            return // ready once notifications are on
        }
        log("ready")
        onReady?()
        pump()
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == replyChar else { return }
        if let e = error { log("reply subscribe failed: \(e.localizedDescription)"); return }
        log("ready (with replies)")
        onReady?()
        pump()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == replyChar, let v = c.value else { return }
        replyBuffer.append(v)
        while let nl = replyBuffer.firstIndex(of: 0x0A) {
            let line = replyBuffer[replyBuffer.startIndex..<nl]
            replyBuffer.removeSubrange(replyBuffer.startIndex...nl)
            if let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                onReply?(o)
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        writing = false
        if let e = error {
            log("write failed: \(e.localizedDescription)")
        } else if !outbox.isEmpty {
            outbox.removeFirst()
        }
        pump()
    }
}

/// Watches folders of per-thread JSON files.
final class Watcher {
    struct Thread: Equatable { let title: String; let needs: Bool; let proj: String? }
    private let folders: [URL]
    private let link: Link
    private var known: [String: Thread] = [:]

    init(folders: [URL], link: Link) {
        self.folders = folders
        self.link = link
        for f in folders {
            try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            // Keep these files out of git when the folder sits inside a repo.
            let gi = f.appendingPathComponent(".gitignore")
            if !FileManager.default.fileExists(atPath: gi.path) {
                try? "*\n".write(to: gi, atomically: true, encoding: .utf8)
            }
        }
        link.onReady = { [weak self] in self?.resendAll() }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.scan() }
        scan()
    }

    private func read() -> [String: Thread] {
        var out: [String: Thread] = [:]
        for f in folders {
            let files = (try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? []
            for u in files where u.pathExtension == "json" {
                guard let d = try? Data(contentsOf: u),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                let id = (o["id"] as? String) ?? u.deletingPathExtension().lastPathComponent
                let title = (o["title"] as? String) ?? id
                let needs = (o["needs"] as? Bool) ?? true
                out[id] = Thread(title: title, needs: needs, proj: o["project"] as? String)
            }
        }
        return out
    }

    private func scan() {
        let now = read()
        for (id, t) in now where t != known[id] {
            if t.needs {
                log("look: \(t.title)")
                if let d = lookPayload(title: t.title, id: id, proj: t.proj) { link.send(d) }
            } else if known[id]?.needs == true {
                log("clear: \(t.title)")
                if let d = payload(["clear": id]) { link.send(d) }
            }
        }
        for (id, t) in known where now[id] == nil && t.needs {
            log("clear (file gone): \(t.title)")
            if let d = payload(["clear": id]) { link.send(d) }
        }
        known = now
    }

    private func resendAll() {
        for (id, t) in known where t.needs {
            if let d = lookPayload(title: t.title, id: id, proj: t.proj) { link.send(d) }
        }
    }
}

/// Hand-off folder between `hook` processes and the `watch` daemon.
/// A process Claude Code starts can't use Bluetooth: macOS kills it on first
/// touch, because Claude's own bundle has no Bluetooth usage entry. So when
/// the daemon (started by launchd, with its own permission) is alive, the
/// hook only writes files here and the daemon talks to the Flipper:
///   <id>.ask      hook → daemon   the {"ask":...} payload to send
///   <id>.answer   daemon → hook   {"answer":"once"|"deny","id":...}
///   <id>.cancel   hook → daemon   send {"cancel":id}, drop the ask
///   .alive        daemon heartbeat (mtime)
let spoolDir: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("claudochi-alert/hooks", isDirectory: true)
}()

func daemonAlive() -> Bool {
    let alive = spoolDir.appendingPathComponent(".alive")
    guard let a = try? FileManager.default.attributesOfItem(atPath: alive.path),
          let m = a[.modificationDate] as? Date else { return false }
    return Date().timeIntervalSince(m) < 6
}

/// Daemon side of the hand-off (runs inside `watch`).
final class HookSpool {
    private let link: Link
    private var sent: Set<String> = []
    private var lastAlive = Date.distantPast

    init(link: Link) {
        self.link = link
        try? FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
        link.wantReplies = true
        link.onReply = { [weak self] o in self?.reply(o) }
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Called on every (re)connect: a Flipper restart loses open battles.
    func resendPending() { sent.removeAll() }

    private func tick() {
        let fm = FileManager.default
        if Date().timeIntervalSince(lastAlive) > 2 {
            fm.createFile(atPath: spoolDir.appendingPathComponent(".alive").path, contents: nil)
            lastAlive = Date()
        }
        let files = (try? fm.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for u in files {
            let id = u.deletingPathExtension().lastPathComponent
            switch u.pathExtension {
            case "cancel":
                if sent.contains(id), let d = payload(["cancel": id]) { link.send(d) }
                sent.remove(id)
                try? fm.removeItem(at: u)
                try? fm.removeItem(at: spoolDir.appendingPathComponent(id + ".ask"))
            case "ask":
                let age = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    .map { Date().timeIntervalSince($0) } ?? 0
                if age > 900 { try? fm.removeItem(at: u); sent.remove(id); continue }
                guard !sent.contains(id), link.isReady, let d = try? Data(contentsOf: u) else { continue }
                sent.insert(id)
                link.send(d)
            case "answer":
                let age = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    .map { Date().timeIntervalSince($0) } ?? 0
                if age > 120 { try? fm.removeItem(at: u) }
            default: break
            }
        }
    }

    private func reply(_ o: [String: Any]) {
        guard let id = o["id"] as? String, o["answer"] is String, sent.contains(id),
              let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        sent.remove(id)
        try? d.write(to: spoolDir.appendingPathComponent(id + ".answer"), options: .atomic)
        try? FileManager.default.removeItem(at: spoolDir.appendingPathComponent(id + ".ask"))
    }
}

/// Claude Code PermissionRequest hook → Claudochi battle screen.
final class Hook {
    private var link: Link?
    private let id: String
    private var done = false
    private var signals: [DispatchSourceSignal] = []
    private let viaDaemon: Bool

    init(ttl: Int) {
        self.id = "h" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        self.viaDaemon = daemonAlive()

        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let hook = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let toolName = hook["tool_name"] as? String else { exit(0) }
        // These two need updatedInput to be allowed; leave them to Claude.
        if toolName == "AskUserQuestion" || toolName == "ExitPlanMode" { exit(0) }

        let toolInput = hook["tool_input"] as? [String: Any] ?? [:]
        var tool = toolName
        if tool.hasPrefix("mcp__"), let last = tool.components(separatedBy: "__").last { tool = last }
        tool = asciiTitle(tool)
        if tool.count > 31 { tool = String(tool.prefix(31)) }
        var hint = (toolInput["command"] as? String)
            ?? (toolInput["file_path"] as? String).map { ($0 as NSString).lastPathComponent }
            ?? (toolInput["url"] as? String)
            ?? (toolInput["description"] as? String) ?? ""
        hint = asciiTitle(hint)

        var obj: [String: Any] = ["ask": tool, "id": id, "ttl": ttl]
        if let cwd = hook["cwd"] as? String {
            let p = asciiTitle(projectName(cwd: cwd))
            if !p.isEmpty { obj["proj"] = String(p.prefix(23)) }
        }
        if let tp = hook["transcript_path"] as? String, let t = sessionTitle(transcript: tp) {
            let a = asciiTitle(t)
            if !a.isEmpty { obj["thread"] = String(a.prefix(47)) }
        }
        if !hint.isEmpty { obj["hint"] = String(hint.prefix(60)) }
        var d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        for drop in ["hint", "thread"] where (d?.count ?? 0) > maxWrite {
            obj[drop] = nil
            d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        }
        guard let msg = d, msg.count <= maxWrite else { exit(0) }

        if viaDaemon {
            // Never touch Bluetooth here (see spoolDir).
            let answer = spoolDir.appendingPathComponent(id + ".answer")
            guard (try? msg.write(to: spoolDir.appendingPathComponent(id + ".ask"), options: .atomic)) != nil
            else { exit(0) }
            Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let d = try? Data(contentsOf: answer),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
                try? FileManager.default.removeItem(at: answer)
                self?.handle(o)
            }
            log("hook: \(tool) as \(id) via daemon")
        } else {
            // No daemon (e.g. run by hand from Terminal): talk to the Flipper directly.
            let l = Link()
            link = l
            l.wantReplies = true
            l.onReply = { [weak self] o in self?.handle(o) }
            l.send(msg)
            log("hook: \(tool) as \(id)")
            // Flipper unreachable: say nothing, Claude's prompt is already up.
            Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { _ in
                guard !l.isReady else { return }
                log("hook: Claudochi not reachable")
                exit(0)
            }
        }

        // Unanswered: take the screen back and let Claude's prompt decide.
        Timer.scheduledTimer(withTimeInterval: TimeInterval(ttl), repeats: false) { [weak self] _ in
            self?.cancel()
        }
        // Answered in Claude first: Claude Code ends the hook; clear the battle.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.cancel() }
            src.resume()
            signals.append(src)
        }
    }

    private func handle(_ o: [String: Any]) {
        guard !done, o["id"] as? String == id, let answer = o["answer"] as? String else { return }
        done = true
        let decision: [String: Any] = answer == "once"
            ? ["behavior": "allow"]
            : ["behavior": "deny", "message": "Denied on Claudochi."]
        let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        if let d = try? JSONSerialization.data(withJSONObject: out) {
            FileHandle.standardOutput.write(d)
            FileHandle.standardOutput.write("\n".data(using: .utf8)!)
        }
        log("hook: \(answer)")
        exit(0)
    }

    private func cancel() {
        guard !done else { return }
        done = true
        if viaDaemon {
            FileManager.default.createFile(atPath: spoolDir.appendingPathComponent(id + ".cancel").path, contents: nil)
            exit(0)
        }
        guard let l = link, l.isReady, let d = payload(["cancel": id]) else { exit(0) }
        l.onDrained = { exit(0) }
        l.send(d)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { _ in exit(0) }
    }
}

// MARK: main

func usage() -> Never {
    print("""
    usage:
      claudochi-alert look "<thread title>" [--id <thread id>] [--project <name>]
      claudochi-alert clear <thread id | *>
      claudochi-alert watch <folder> [<folder> ...]
      claudochi-alert hook [--ttl <seconds>]     (Claude Code PermissionRequest hook)
    """)
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
args.removeFirst()

var watcher: Watcher?
var spool: HookSpool?
var hook: Hook?

switch cmd {
case "look":
    guard let title = args.first else { usage() }
    var id = title
    if let i = args.firstIndex(of: "--id"), i + 1 < args.count { id = args[i + 1] }
    var proj: String?
    if let i = args.firstIndex(of: "--project"), i + 1 < args.count { proj = args[i + 1] }
    guard let d = lookPayload(title: title, id: id, proj: proj) else { usage() }
    let link = Link()
    link.send(d)
    link.onDrained = { exit(0) }
case "clear":
    guard let id = args.first, let d = payload(["clear": id]) else { usage() }
    let link = Link()
    link.send(d)
    link.onDrained = { exit(0) }
case "watch":
    guard !args.isEmpty else { usage() }
    let folders = args.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    let link = Link()
    watcher = Watcher(folders: folders, link: link)
    spool = HookSpool(link: link)
    let resend = link.onReady
    link.onReady = { resend?(); spool?.resendPending() }
    log("watching \(folders.map { $0.path }.joined(separator: ", "))")
case "hook":
    var ttl = 55
    if let i = args.firstIndex(of: "--ttl"), i + 1 < args.count, let t = Int(args[i + 1]) { ttl = max(5, min(t, 600)) }
    hook = Hook(ttl: ttl)
default:
    usage()
}

if cmd == "look" || cmd == "clear" {
    // One-shot: give up if the Flipper can't be reached.
    Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
        log("Claudochi not reachable (is the Flipper app running?)")
        exit(1)
    }
}
RunLoop.main.run()
