import AppKit
import Foundation

// The observer never writes to the legacy queue. Only a second digest, never a
// row, conversation name or preview, is kept for a bounded comparison window.
struct BossComparison {
    struct Sample: Codable, Equatable {
        let token: String
        let seen: TimeInterval
    }
    struct Snapshot: Codable {
        let began: TimeInterval
        var checked: TimeInterval
        var ready: Bool
        var trusted: Bool
        var count: Int
        var samples: [Sample]
    }
    let directory: URL
    var snapshot: Snapshot
    private var file: URL { directory.appendingPathComponent("observations.json") }

    init(directory: URL, now: Date = Date()) {
        self.directory = directory
        let time = now.timeIntervalSince1970
        snapshot = Snapshot(began: time, checked: 0, ready: false, trusted: false, count: 0, samples: [])
        if let previous = try? Data(contentsOf: file), previous.count <= 131072,
            let decoded = try? JSONDecoder().decode(Snapshot.self, from: previous),
            decoded.began <= time, time - decoded.began < 7 * 86400
        {
            snapshot = decoded
            snapshot.ready = false
        }
    }

    mutating func check(ready: Bool, trusted: Bool, now: Date = Date()) throws {
        snapshot.checked = now.timeIntervalSince1970
        snapshot.count += 1
        snapshot.ready = ready && trusted
        snapshot.trusted = trusted
        try save(now: now)
    }
    mutating func observe(_ signal: Signal, now: Date = Date()) throws {
        guard snapshot.ready, signal.kind == .boss, signal.key.matches("^[0-9a-f]{64}$"),
            !snapshot.samples.contains(where: { $0.token == signal.digest })
        else { return }
        snapshot.samples.append(Sample(token: signal.digest, seen: now.timeIntervalSince1970))
        try save(now: now)
    }
    private mutating func save(now: Date) throws {
        let start = now.timeIntervalSince1970 - 2 * 86400
        snapshot.samples = Array(snapshot.samples.filter { $0.seen >= start }.suffix(256))
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
    }
}

enum FridayMode: String {
    case off, compare, standby, primary
    var comparing: Bool { self == .compare || self == .standby }

    static func read(in directory: URL) -> Self {
        #if PERSONAL_FRIDAY
            let url = directory.appendingPathComponent("mode")
            guard directory.resolvingSymlinksInPath().path == directory.path,
                url.resolvingSymlinksInPath().path == url.path,
                let attr = try? FileManager.default.attributesOfItem(atPath: url.path),
                (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                attr[.type] as? FileAttributeType == .typeRegular,
                let permissions = attr[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
                let bytes = attr[.size] as? NSNumber, bytes.intValue < 64,
                let raw = try? String(contentsOf: url, encoding: .utf8)
            else { return .off }
            return Self(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .off
        #else
            return .off
        #endif
    }
}
#if PERSONAL_FRIDAY
    // A staging build can compare against the production inbox even while the
    // previous event center has an open editor. No hub, bridge or rules run here.
    @MainActor final class BossComparisonSession: NSObject, NSApplicationDelegate {
        private let inputs = Inputs()
        private var timer: Timer?
        private var lock: Int32 = -1
        private var record: BossComparison?
        private var directory: URL {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support/MacEventHub/Friday", isDirectory: true)
        }
        func applicationDidFinishLaunching(_ notification: Notification) {
            guard FridayMode.read(in: directory).comparing else {
                NSApp.terminate(nil)
                return
            }
            lock = open(
                directory.appendingPathComponent("comparison.lock").path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lock >= 0, flock(lock, LOCK_NB | LOCK_EX) == 0 else {
                NSApp.terminate(nil)
                return
            }
            record = BossComparison(directory: directory)
            inputs.bossSample = { [weak self] ready, trusted in
                try? self?.record?.check(ready: ready, trusted: trusted)
            }
            inputs.emit = { [weak self] signal in try? self?.record?.observe(signal) }
            inputs.configure(Settings(standaloneBoss: true), legacyActive: false)
            if CommandLine.arguments.contains("--request-boss-access"), !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard FridayMode.read(in: self.directory).comparing else {
                        NSApp.terminate(nil)
                        return
                    }
                    self.inputs.pulse()
                }
            }
            inputs.pulse()
        }
        func applicationWillTerminate(_ notification: Notification) {
            self.inputs.stop()
            timer?.invalidate()
            if lock >= 0 { close(lock) }
        }
    }
#endif
