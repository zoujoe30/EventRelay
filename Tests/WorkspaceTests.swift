import AppKit
import Foundation

// Opt-in smoke test. The ephemeral app is a copy of this test binary running without windows.
extension Smoke {
    static let fixtureID = "app.maceventhub.tests.lifecycle"
    @MainActor static func runFixture() {
        let app = NSApplication.shared
        app.setActivationPolicy(Bundle.main.bundleIdentifier == fixtureID ? .accessory : .regular)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { app.terminate(nil) }
        app.run()
    }
    @MainActor static func workspaceEvents(_ root: URL) async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        for accessory in [true, false] {
            try await workspaceScenario(root, accessory: accessory)
        }
    }
    @MainActor private static func workspaceScenario(_ root: URL, accessory: Bool) async throws {
        let fixtureID = Self.fixtureID + (accessory ? "" : ".regular")
        let url = root.appendingPathComponent(
            accessory ? "LifecycleFixture.app" : "LifecycleFixtureRegular.app")
        let folder = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Bundle.main.executableURL!, to: folder.appendingPathComponent("Fixture"))
        let info: [String: Any] = [
            "CFBundleIdentifier": fixtureID, "CFBundlePackageType": "APPL",
            "CFBundleName": "LifecycleFixture", "CFBundleExecutable": "Fixture", "LSUIElement": accessory,
            "CFBundleVersion": "1",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        let app = SourceApp.discover(in: [root, root]).filter { $0.id == fixtureID }
        try check(
            app.count == 1 && app[0].matches("LIFECYCLE"), "picker discovers fixture once, names are searchable"
        )
        let inputs = Inputs()
        defer { inputs.stop() }
        var seen: [Signal] = []
        inputs.emit = { event in seen.append(event) }
        for (launch, quit, paused) in [
            (true, true, false), (true, false, false), (false, true, false), (true, true, true),
        ] {
            var s = Settings()
            s.setMoment(.launch, for: fixtureID, enabled: launch)
            s.setMoment(.quit, for: fixtureID, enabled: quit)
            s.setPaused(paused, for: fixtureID)
            inputs.configure(s.activeInputs, legacyActive: false)
            seen.removeAll()
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.createsNewApplicationInstance = true
            config.arguments = ["--lifecycle-fixture"]
            let proc = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            for _ in 0..<100 where !proc.isTerminated { try await Task.sleep(nanoseconds: 50_000_000) }
            try await Task.sleep(nanoseconds: 350_000_000)
            guard proc.isTerminated else {
                proc.terminate()
                throw Issue.message("Fixture failed to terminate")
            }
            let expected = AppMoment.allCases.filter { !paused && s.captures($0, for: fixtureID) }
            let actual = seen.filter { $0.kind == .app && $0.detail == fixtureID }.map(\.title)
            try check(
                actual.count == expected.count && zip(actual, expected).allSatisfy { $0.hasPrefix($1.prefix) },
                "NSWorkspace \(accessory ? "accessory" : "regular") launch=\(launch), quit=\(quit), paused=\(paused), observed=\(actual.count)"
            )
        }
    }
}
