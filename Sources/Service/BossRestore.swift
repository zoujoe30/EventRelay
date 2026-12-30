import AppKit

@MainActor
final class BossRestore {
    private let began = Date()
    private var finished = false, launching = false, attempts = 0, navAttempts = 0
    private var earliest = Date.distantPast
    private var candidate: pid_t?
    var client = "pending"
    func ready() {
        finished = true
        client = "ready"
    }
    func prepare() {
        guard !finished, !launching, Date() >= earliest else { return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: AppID.boss)
        if apps.isEmpty {
            guard attempts < 4 else {
                client = "launchFailed"
                return
            }
            let url = URL(fileURLWithPath: "/Applications/BossZP.app")
            guard
                Bundle(url: url)?.bundleIdentifier == AppID.boss
                    || Bundle(url: url.appendingPathComponent("WrappedBundle"))?.bundleIdentifier == AppID.boss
            else {
                client = "missing"
                earliest = Date().addingTimeInterval(60)
                return
            }
            launching = true
            attempts += 1
            client = "opening"
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.addsToRecentItems = false
            cfg.createsNewApplicationInstance = false
            Task {
                defer { launching = false }
                do {
                    let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                    guard app.bundleIdentifier == AppID.boss else {
                        client = "unexpected"
                        finished = true
                        return
                    }
                    candidate = app.processIdentifier
                    earliest = Date().addingTimeInterval(4)
                    client = "opened"
                } catch {
                    client = "retry"
                    earliest = Date().addingTimeInterval(Double(attempts) * 12)
                }
            }
            return
        }
        guard apps.count == 1, let app = apps.first else { return }
        // Also cover macOS restoring BOSS ahead of this login item. Never navigate an existing conversation.
        let simultaneous = (app.launchDate ?? .distantPast) >= began.addingTimeInterval(-75)
        guard app.processIdentifier == candidate || simultaneous else {
            client = "existing"
            finished = true
            return
        }
        guard Date().timeIntervalSince(began) < 180, navAttempts < 4 else {
            client = "unchanged"
            finished = true
            return
        }
        guard !app.isActive else {
            client = "inUse"
            return
        }
        client = "starting"
        if BossReader.chooseInbox(pid: app.processIdentifier) {
            navAttempts += 1
            client = "selecting"
        }
    }
}
