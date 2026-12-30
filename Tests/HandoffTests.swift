import Foundation

extension Smoke {
    @MainActor static func handoff(_ base: URL) throws {
        let dir = base.appendingPathComponent("mobile")
        let f = FileManager.default
        let paths = FridayPaths(support: dir)
        for folder in [paths.root, paths.original, paths.approvals] {
            try f.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try paths.validate()
        let t = Date().timeIntervalSince1970 - 120
        let key = String(repeating: "a", count: 64)
        func receipt(live: Double = 10, queued: Double = 30, approved: Double = 42, proof: String? = nil)
            -> FridayReceipt
        {
            FridayReceipt(
                began: t, deliveryProof: key, decisionProof: proof ?? key, queued: t + queued,
                observed: t + 15, live: t + live, approved: t + approved, checked: t + 110, format: 1)
        }
        try check(!paths.hasReceipt(), "no migration receipt by default")
        try check(!receipt(live: -1).valid, "historic live message rejected")
        try check(!receipt(queued: -1).valid, "historic phone request rejected")
        try check(!receipt(approved: 23).valid, "approval must follow queue entry")
        try check(!receipt(proof: "").valid, "missing decision evidence")
        try check(!receipt(live: 108).valid, "stale observation ignored")
        func alternate(
            _ authorized: Bool, ready: Double = 104, proof: String = String(repeating: "c", count: 64)
        ) -> FridayReceipt {
            FridayReceipt(
                began: t, deliveryProof: proof, decisionProof: key, queued: t + 30,
                observed: nil, live: nil, approved: t + 42, checked: t + 110, format: 2,
                rehearsal: .init(
                    firstMessageAfterCutover: authorized, completed: t + 81, readyAt: t + ready,
                    requested: t + 83, listChecks: 5))
        }
        try check(alternate(true).valid, "explicit transfer after a verified rehearsal")
        try check(!alternate(false).valid, "rehearsal alone does not authorize transfer")
        try check(!alternate(true, ready: 30).valid, "rehearsal requires a recently readable inbox")
        try check(!alternate(true, proof: "").valid, "rehearsal needs delivery evidence")
        var mixed = receipt()
        mixed.rehearsal = alternate(true).rehearsal
        try check(!mixed.valid, "rehearsal and natural delivery are distinct records")
        let slot = paths.root.appendingPathComponent("cutover.json")
        try JSONEncoder().encode(receipt()).write(to: slot)
        try f.setAttributes([.posixPermissions: 0o600], ofItemAtPath: slot.path)
        try check(paths.hasReceipt(), "operator verified receipt accepted")
        try JSONEncoder().encode(alternate(true)).write(to: slot)
        try check(paths.hasReceipt(), "separate rehearsal receipt survives restart")
        try f.setAttributes([.posixPermissions: 0o644], ofItemAtPath: slot.path)
        try check(!paths.hasReceipt(), "public receipt rejected")
        let runtime = FridayRuntime(support: dir)
        runtime.start(.compare)
        runtime.pulse(incumbent: false, phone: true)
        try check(!runtime.owns, "incumbent disappearance does not activate observer")
        runtime.stop()
        try paths.spool(key, now: Date(timeIntervalSince1970: t))
        try paths.spool(key)
        let file = paths.root.appendingPathComponent("outbox/" + key + ".event")
        try check(
            try String(contentsOf: file, encoding: .utf8) == String(t), "duplicate spool keeps original time")
        var rejected = false
        do { try paths.spool("../unexpected") } catch { rejected = true }
        try check(rejected, "spool rejects invalid names")
        let local = FridayCredentials(
            key: "stub", organization_id: "stub", tunnel_id: "stub", storageKey: Data(repeating: 3, count: 32))
        let leases = FridayLeases(paths: paths, account: local)
        try leases.save(["subscription": ["sample", "sample", "fixture"]], relay: false)
        try leases.save(["subscription": ["test", "sample", "fixture"]], relay: true)
        try check(
            (try leases.read(true)?["subscription"] as? [String])?.first == "test",
            "approval checkpoint restored")
        try check(
            (try leases.read(false)?["subscription"] as? [String])?.first == "sample",
            "BOSS checkpoint restored independently")
        let payload = try JSONSerialization.jsonObject(with: leases.startData(probe: true)) as? [String: Any]
        try check(
            payload?.count == 2 && payload?["key"] == nil && payload?["tunnel_id"] == nil,
            "probe never receives tunnel credentials")
        try leases.save(NSNull(), relay: true)
        try check(
            try leases.read(true) == nil && leases.read(false) != nil,
            "independent deletion of subscription checkpoint")
    }
}
