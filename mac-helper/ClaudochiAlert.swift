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
//   claudochi-alert look "<thread title>" [--id <thread id>]
//   claudochi-alert clear <thread id | *>
//   claudochi-alert watch <folder> [<folder> ...]
//
// watch: every few seconds, reads *.json in each folder. Each file is one
// thread:  {"id":"cmsg_...","title":"Fix Safari export button","needs":true}
// A file whose "needs" turns true raises an alert; false (or the file going
// away) clears it. Everything still needing you is re-sent whenever the
// Flipper reconnects, since Claudochi keeps alerts in memory only.

import CoreBluetooth
import Foundation

let nusService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
let alertService = CBUUID(string: "C1A0D0C1-0001-4C0D-9A1E-7E57A1E7C0C1")
let alertChar = CBUUID(string: "C1A0D0C1-0002-4C0D-9A1E-7E57A1E7C0C1")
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

func lookPayload(title: String, id: String) -> Data? {
    var idv = id
    if idv.utf8.count > 40 { idv = String(idv.suffix(40)) }
    return payload(["look": asciiTitle(title), "id": idv])
}

final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?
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
        writing = false
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == alertService }) else {
            log("no Claudochi Alert Service: update the Flipper app to v0.7.0+")
            central.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([alertChar], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let c = s.characteristics?.first(where: { $0.uuid == alertChar }) else { return }
        characteristic = c
        log("ready")
        onReady?()
        pump()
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
    struct Thread: Equatable { let title: String; let needs: Bool }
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
                out[id] = Thread(title: title, needs: needs)
            }
        }
        return out
    }

    private func scan() {
        let now = read()
        for (id, t) in now where t != known[id] {
            if t.needs {
                log("look: \(t.title)")
                if let d = lookPayload(title: t.title, id: id) { link.send(d) }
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
            if let d = lookPayload(title: t.title, id: id) { link.send(d) }
        }
    }
}

// MARK: main

func usage() -> Never {
    print("""
    usage:
      claudochi-alert look "<thread title>" [--id <thread id>]
      claudochi-alert clear <thread id | *>
      claudochi-alert watch <folder> [<folder> ...]
    """)
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
args.removeFirst()

let link = Link()
var watcher: Watcher?

switch cmd {
case "look":
    guard let title = args.first else { usage() }
    var id = title
    if let i = args.firstIndex(of: "--id"), i + 1 < args.count { id = args[i + 1] }
    guard let d = lookPayload(title: title, id: id) else { usage() }
    link.send(d)
    link.onDrained = { exit(0) }
case "clear":
    guard let id = args.first, let d = payload(["clear": id]) else { usage() }
    link.send(d)
    link.onDrained = { exit(0) }
case "watch":
    guard !args.isEmpty else { usage() }
    let folders = args.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    watcher = Watcher(folders: folders, link: link)
    log("watching \(folders.map { $0.path }.joined(separator: ", "))")
default:
    usage()
}

if cmd != "watch" {
    // One-shot: give up if the Flipper can't be reached.
    Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
        log("Claudochi not reachable (is the Flipper app running?)")
        exit(1)
    }
}
RunLoop.main.run()
