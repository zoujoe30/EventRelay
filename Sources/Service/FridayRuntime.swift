import AppKit
import Foundation
import ServiceManagement

// A handover is explicit. Absence, death, or loss of connectivity of the
// incumbent is never permission to promote a trial.
struct FridayReceipt: Codable {
    let began: Double
    let deliveryProof: String
    let decisionProof: String
    let queued: Double
    let observed: Double?
    let live: Double?
    let approved: Double
    let checked: Double
    let format: Int
    // A separately authorized rehearsal can move the first natural message
    // to post-cutover verification. It must never populate the live fields.
    struct Rehearsal: Codable {
        let firstMessageAfterCutover: Bool
        let completed: Double
        let readyAt: Double
        let requested: Double
        let listChecks: Int
    }
    var rehearsal: Rehearsal? = nil
    var valid: Bool {
        guard began > 0, queued >= began, approved >= queued - 1, approved <= queued + 301,
            deliveryProof.matches("^[a-f0-9]{64}$"), decisionProof.matches("^[a-f0-9]{64}$"),
            checked >= approved, checked <= Date().timeIntervalSince1970 + 2
        else { return false }
        switch format {
        case 1:
            guard let observed, let live, rehearsal == nil else { return false }
            return observed >= began && live >= began && abs(observed - live) <= 90
                && checked >= max(observed, live)
        case 2:
            guard let plan = rehearsal, live == nil, observed == nil, plan.firstMessageAfterCutover,
                plan.requested >= approved, plan.requested <= checked, plan.listChecks > 0
            else { return false }
            return plan.completed >= began && plan.completed <= checked
                && plan.readyAt >= began && (0...60).contains(checked - plan.readyAt)
        default: return false
        }
    }
}

struct FridayHealth: Equatable, Codable {
    var role = "off"
    var login = "unchanged"
    var connection = "off"
    var gate = "off"
    var subscriptions = false
    var broker = false
    var phone = false
    var primary = "unknown"
    var queued = 0
    var pendingBackup = 0
    var renewal = 0
    var lastPost = 0.0
    var transportReady: Bool { role == "owner" && connection == "online" && subscriptions }
}

extension FridayPaths {
    func hasReceipt() -> Bool {
        let url = root.appendingPathComponent("cutover.json")
        guard url.resolvingSymlinksInPath().path == url.path,
            let meta = try? FileManager.default.attributesOfItem(atPath: url.path),
            (meta[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            meta[.type] as? FileAttributeType == .typeRegular,
            let bits = meta[.posixPermissions] as? NSNumber, bits.intValue & 0o077 == 0,
            let size = meta[.size] as? NSNumber, size.intValue < 2048,
            let bytes = try? Data(contentsOf: url), bytes.count < 2048,
            let receipt = try? JSONDecoder().decode(FridayReceipt.self, from: bytes)
        else { return false }
        return receipt.valid
    }

    func spool(_ key: String, now: Date = Date()) throws {
        guard key.matches("^[a-f0-9]{64}$") else { throw Issue.message("来信标识无效") }
        let directory = root.appendingPathComponent("outbox", isDirectory: true)
        guard root.resolvingSymlinksInPath().path == root.path,
            directory.resolvingSymlinksInPath().path == directory.path
        else { throw Issue.message("来信队列位置异常") }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let slot = directory.appendingPathComponent(key + ".event")
        if FileManager.default.fileExists(atPath: slot.path) { return }
        try Data(String(now.timeIntervalSince1970).utf8).write(to: slot, options: .atomic)
    }
}

@MainActor final class FridayRuntime {
    let paths: FridayPaths
    private let service = FridayChild()
    private let receiver = FridayChild()
    private let preflight = FridayChild()
    private var session: FridayLeases?
    private var lock: Int32 = -1
    private var loading = false
    private var generation = 0
    private var failures = 0
    private var retry = Date.distantPast
    private var retryLocal = Date.distantPast
    private var lastWrite = Date.distantPast
    private var phoneEnabled: Bool?
    private var previous: FridayHealth?
    private var current = FridayHealth()
    private(set) var mode: FridayMode = .off
    private(set) var lastBossState = "idle"
    var didChange: ((FridayHealth) -> Void)?
    var owns: Bool { lock >= 0 }
    private var wantOwner: Bool { mode == .primary && paths.hasReceipt() }
    private var leasesOK = false
    private var nextProbe = Date.distantPast
    init(support: URL) { paths = FridayPaths(support: support) }

    func start(_ mode: FridayMode) {
        guard mode != .off, self.mode == .off else { return }
        self.mode = mode
        current.role = "observer"
        service.receive = { [weak self] data in self?.message(data) }
        service.ended = { [weak self] status in
            guard let self, self.owns else { return }
            self.current.subscriptions = false
            self.current.phone = false
            self.current.connection = status == 77 ? "denied" : "disconnected"
            self.backoff()
        }
        receiver.receive = { [weak self] data in
            guard let self, self.owns, let primary = data["primary"] as? String,
                ["dot", "codex"].contains(primary)
            else { return }
            self.current.broker = true
            self.current.primary = primary
            self.current.pendingBackup = data["pending"] as? Int ?? 0
            self.current.queued = data["outbox"] as? Int ?? 0
        }
        receiver.ended = { [weak self] _ in
            self?.current.broker = false
            self?.retryLocal = Date().addingTimeInterval(4)
        }
        preflight.receive = { [weak self] data in
            guard let self, data["stage"] as? String == "checked" else { return }
            self.leasesOK = data["boss"] as? Bool == true && data["approvals"] as? Bool == true
        }
        preflight.ended = { [weak self] rc in
            guard let self else { return }
            self.current.gate = rc == 0 && self.leasesOK ? "ready" : "lease-error"
            self.nextProbe = Date().addingTimeInterval(900)
            if self.current.gate != "ready" { self.backoff() }
        }
    }

    private func load(now: Date) {
        guard !loading, session == nil, now >= retry else { return }
        let epoch = generation
        let location = paths
        loading = true
        current.gate = "checking"
        Task { [self] in
            do {
                let item = try await Task.detached(priority: .utility) {
                    try FridayLeases.load(location, interactive: false)
                }.value
                guard epoch == generation else { return }
                loading = false
                session = item
                current.gate = "loaded"
                retry = .distantPast
            } catch {
                guard epoch == generation else { return }
                loading = false
                current.gate = error is FridayVault.Failure ? "keychain" : "unavailable"
                retry = Date().addingTimeInterval(90)
            }
        }
    }
    private func backoff() {
        failures = min(failures + 1, 7)
        retry = Date().addingTimeInterval(TimeInterval(1 << failures))
    }

    // A single explicit migration request transfers the existing login setting.
    // A subsequent opt-out must not be undone by restarting this app.
    private func transferLoginIfRequested() {
        guard current.login == "unchanged", wantOwner else { return }
        let url = paths.root.appendingPathComponent("transfer-login")
        guard url.resolvingSymlinksInPath() == url, let data = try? Data(contentsOf: url),
            data == Data("enabled\n".utf8)
        else { return }
        do {
            try FileManager.default.removeItem(at: url)
            let login = SMAppService.mainApp
            if login.status == .notRegistered || login.status == .notFound { try login.register() }
            current.login = login.status == .enabled ? "enabled" : "review"
        } catch { current.login = "error" }
    }
    func pulse(incumbent: Bool, phone: Bool, now: Date = Date()) {
        guard mode != .off else { return }
        defer { saveHealth(now) }
        if mode.comparing, FridayMode.read(in: paths.root) == .primary && paths.hasReceipt() {
            mode = .primary
        }
        guard mode != .compare else { return }
        load(now: now)
        guard let session else { return }
        if mode == .primary && !owns {
            transferLoginIfRequested()
            if current.login == "review" && SMAppService.mainApp.status == .enabled {
                current.login = "enabled"
            }
        }
        if !owns {
            if !wantOwner || incumbent {
                current.role = incumbent ? "standby" : "observer"
                if !preflight.running && (current.gate != "ready" || now >= nextProbe) && now >= retry {
                    do {
                        leasesOK = false
                        try preflight.start(.check, initial: session.startData(probe: true))
                    } catch {
                        current.gate = "invalid"
                        backoff()
                    }
                }
                return
            }
            guard !preflight.running else { return }
            let fd = open(
                paths.original.appendingPathComponent("app.lock").path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                current.gate = "lock-error"
                return
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                current.role = "standby"
                return
            }
            lock = fd
            current.role = "owner"
            current.gate = "active"
            retry = .distantPast
        }
        do {
            if phoneEnabled != phone {
                let value = Data((phone ? "enabled\n" : "paused\n").utf8)
                try value.write(to: paths.root.appendingPathComponent("phone-mode"), options: .atomic)
                phoneEnabled = phone
            }
            if !receiver.running && now >= retryLocal {
                retryLocal = now.addingTimeInterval(6)
                try receiver.start(.receiver)
            }
            if !service.running && now >= retry {
                // Read checkpoints after winning the lock, not from an earlier probe.
                current.connection = "connecting"
                try service.start(.gateway, initial: session.startData(probe: false))
            }
        } catch {
            current.connection = "startup-error"
            backoff()
        }
    }
    // Keep only the fingerprint in the few seconds between relinquishing and
    // acquiring the lease. An incumbent delivery is idempotent in the shared ledger.
    func retainDuringHandoff(_ signal: Signal) throws {
        guard !owns, wantOwner, signal.kind == .boss else { return }
        try paths.spool(signal.key)
    }
    func submit(_ signal: Signal) throws {
        guard owns, signal.kind == .boss else { throw Issue.message("来信服务尚未接管") }
        try paths.spool(signal.key)
        try? receiver.write("flush")
    }
    func setOwner(_ primary: String) throws {
        guard owns, current.broker, ["codex", "dot"].contains(primary) else { throw Issue.message("收件服务未就绪") }
        try receiver.write(primary)
    }
    func listStatus(_ ready: Bool, trusted: Bool) {
        lastBossState = !trusted ? "blocked" : ready ? "ready" : "hidden"
    }
    private func message(_ data: [String: Any]) {
        guard owns, let session else { return }
        let relay = data["saveRelay"] != nil
        if let value = data[relay ? "saveRelay" : "save"] {
            do {
                try session.save(value, relay: relay)
                if !relay {
                    current.subscriptions = !(value is NSNull)
                    current.renewal = (value as? [String: Any])?["renewals"] as? Int ?? 0
                }
                try service.write("ok")
            } catch {
                current.gate = "checkpoint-error"
                service.stop()
                backoff()
            }
            return
        }
        guard let stage = data["stage"] as? String else { return }
        switch stage {
        case "online":
            current.connection = stage
            current.gate = "active"
            failures = 0
            retry = .distantPast
        case "connecting", "retrying", "denied": current.connection = stage
        case "restored", "events/subscribe": current.subscriptions = true
        case "events/unsubscribe", "expired", "delivery_failed": current.subscriptions = false
        case "delivered": current.lastPost = Date().timeIntervalSince1970
        case "phone":
            current.phone = data["available"] as? Bool == true
            current.renewal = data["renewals"] as? Int ?? current.renewal
        default: break
        }
    }
    private func saveHealth(_ now: Date) {
        let changed = previous != current
        guard changed || now.timeIntervalSince(lastWrite) >= 5 else { return }
        if changed { didChange?(current) }
        previous = current
        lastWrite = now
        struct Snapshot: Codable {
            let at: Double
            let summary: FridayHealth
            let list: String
        }
        let report = Snapshot(at: now.timeIntervalSince1970, summary: current, list: lastBossState)
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: paths.root.appendingPathComponent("health.json"), options: .atomic)
        }
    }
    func stop() {
        guard mode != .off else { return }
        generation += 1
        loading = false
        service.stop()
        receiver.stop()
        preflight.stop()
        session = nil
        if lock >= 0 {
            close(lock)
            lock = -1
        }
        current = FridayHealth()
        saveHealth(Date())
        mode = .off
    }
}
