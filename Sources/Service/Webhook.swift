import CryptoKit
import Darwin
import Foundation

struct WebReply {
    let code: Int
    let body: [String: String]
    init(_ code: Int, _ body: [String: String]) {
        self.code = code
        self.body = body
    }
    static func error(_ code: Int, _ why: String) -> WebReply { WebReply(code, ["error": why]) }
    var encoded: Data {
        let raw = (try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys)) ?? Data()
        let status = HTTPURLResponse.localizedString(forStatusCode: code).capitalized
        let head =
            "HTTP/1.1 \(code) \(status)\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(raw.count)\r\n\r\n"
        return Data(head.utf8) + raw
    }
}

enum WebInput {
    case ingest(Signal)
    case receipt(UUID)
    case confirmationStatus(UUID, UUID)
    enum Parse {
        case incomplete
        case reply(WebReply)
        case valid(WebInput)
    }
    static func parse(_ data: Data, port: UInt16, token: String) -> Parse {
        guard data.count <= 16384 else { return .reply(.error(413, "too_large")) }
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 8192 ? .reply(.error(413, "headers_too_large")) : .incomplete
        }
        guard boundary.lowerBound <= 8192,
            let header = String(data: data.prefix(upTo: boundary.lowerBound), encoding: .ascii)
        else { return .reply(.error(400, "invalid_headers")) }
        let lines = header.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1" else {
            return .reply(.error(400, "invalid_request"))
        }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), !line.hasHiddenControl else {
                return .reply(.error(400, "header"))
            }
            let k = String(line[..<colon]).lowercased()
            guard k.matches("^[a-z0-9-]{1,64}$"), fields[k] == nil else { return .reply(.error(400, "header")) }
            fields[k] = String(line[line.index(after: colon)...]).clean
        }
        guard fields["host"] == "127.0.0.1:\(port)", fields["transfer-encoding"] == nil,
            fields["content-encoding"] == nil,
            fields["origin"] == nil, fields["expect"] == nil
        else { return .reply(.error(403, "local_clients_only")) }
        let supplied = Array((fields["authorization"] ?? "").utf8)
        let expected = Array(("Bearer " + token).utf8)
        guard supplied.count == expected.count, token.count == 64 else {
            return .reply(.error(401, "unauthorized"))
        }
        var delta: UInt8 = 0
        for i in supplied.indices { delta |= supplied[i] ^ expected[i] }
        guard delta == 0 else { return .reply(.error(401, "unauthorized")) }
        let path = String(request[1])
        let body = data.suffix(from: boundary.upperBound)
        if request[0] == "GET", body.isEmpty, (fields["content-length"] ?? "0") == "0" {
            if path == "/v1/health" {
                return .reply(WebReply(200, ["service": "MacEventHub", "version": "1"]))
            }
            let confirmations = "/v1/confirmations/"
            if path.hasPrefix(confirmations),
                let id = UUID(uuidString: String(path.dropFirst(confirmations.count))),
                let nonce = UUID(uuidString: fields["x-request-id"] ?? "")
            {
                return .valid(.confirmationStatus(id, nonce))
            }
            let prefix = "/v1/events/"
            if path.hasPrefix(prefix), let id = UUID(uuidString: String(path.dropFirst(prefix.count))) {
                return .valid(.receipt(id))
            }
        }
        let isQuestion = path == "/v1/confirmations"
        guard request[0] == "POST", path == "/v1/events" || isQuestion else {
            return .reply(.error(404, "not_found"))
        }
        guard let nstr = fields["content-length"], nstr.matches("^[0-9]{1,5}$"), let n = Int(nstr), n > 0,
            n <= 8192
        else { return .reply(.error(413, "length")) }
        guard fields["content-type"]?.lowercased().split(separator: ";").first == "application/json" else {
            return .reply(.error(415, "json_required"))
        }
        if body.count < n { return .incomplete }
        guard body.count == n, let v = (try? JSONSerialization.jsonObject(with: body)) as? [String: String],
            Set(v.keys).isSubset(of: ["id", "title", "detail"]), let key = v["id"],
            key.matches("^[A-Za-z0-9._-]{1,96}$"),
            let title = v["title"]?.clean, !title.isEmpty, title.utf8.count <= 400, !title.hasHiddenControl,
            !title.contains("\n")
        else { return .reply(.error(422, "invalid_event")) }
        let detail = v["detail"] ?? ""
        guard detail.utf8.count <= 3000, !detail.hasHiddenControl else {
            return .reply(.error(422, "invalid_detail"))
        }
        if isQuestion {
            guard let id = UUID(uuidString: key), id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2,
                !detail.clean.isEmpty, detail.utf8.count <= 1000, title.utf8.count <= 200
            else {
                return .reply(.error(422, "invalid_confirmation"))
            }
            return .valid(
                .ingest(Signal(kind: .confirmation, key: id.uuidString, title: title, detail: detail)))
        }
        return .valid(.ingest(Signal(kind: .webhook, key: key, title: title, detail: detail)))
    }
    func respond(journal: Journal, settings: Settings, changed: (Entry) -> Void) -> WebReply {
        guard !settings.paused else { return .error(503, "paused") }
        do {
            switch self {
            case .confirmationStatus(let id, let nonce):
                let signal = Signal(kind: .confirmation, key: nonce.uuidString, title: "", detail: "")
                guard settings.acceptsConfirmations, let e = try journal.lookup(signal),
                    e.kind == .confirmation, e.id == id, e.receiptScope == settings.incomingGeneration.sha256
                else { return .error(404, "not_found") }
                let status = (e.expires ?? .distantPast) <= Date() ? Stage.expired : e.stage
                return WebReply(200, ["id": id.uuidString, "status": status.rawValue, "kind": "confirmation"])
            case .receipt(let id):
                guard let e = try journal.entry(id), e.kind == .webhook else { return .error(404, "not_found") }
                return WebReply(200, ["id": id.uuidString, "status": e.stage.rawValue])
            case .ingest(let signal):
                if signal.kind == .confirmation {
                    guard settings.acceptsConfirmations else { return .error(403, "confirmations_disabled") }
                    guard let e = try journal.ingest(signal, settings: settings, ttl: 180) else {
                        return .error(409, "request_id_used")
                    }
                    changed(e)
                    return WebReply(202, ["id": e.id.uuidString, "status": "waiting", "kind": "confirmation"])
                }
                guard signal.kind == .webhook else { return .error(422, "invalid_source") }
                if let e = try journal.ingest(signal, settings: settings) {
                    changed(e)
                    return WebReply(202, ["id": e.id.uuidString, "status": e.stage.rawValue])
                }
                guard let e = try journal.lookup(signal) else { return .error(409, "id_retired") }
                guard e.title == signal.title && e.detail == signal.detail else {
                    return .error(409, "id_conflict")
                }
                return WebReply(200, ["id": e.id.uuidString, "status": e.stage.rawValue])
            }
        } catch { return .error(503, "queue_unavailable") }
    }
}

// One bounded request per connection on the loopback interface. The only write is
// enqueueing an untrusted event. No route can approve a request or select an agent.
final class WebReceiver {
    private var src: DispatchSourceRead?
    private var generation = UUID()
    private var recent = [Date]()
    var running: Bool { src != nil }
    var onEvent: ((WebInput) -> WebReply)?
    private(set) var boundPort: UInt16 = 0
    func stop() {
        generation = UUID()
        src?.cancel()
        src = nil
        boundPort = 0
    }
    deinit { stop() }
    func start(port: UInt16, token: String) throws {
        stop()
        guard token.matches("^[0-9a-f]{64}$") else { throw Issue.message("请重新生成 Webhook 令牌。") }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Issue.message("无法启动本机 Webhook。") }
        LocalIPC.protect(fd)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && listen(fd, 8) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            throw Issue.message("本机端口 \(port) 不可用，请更换端口。")
        }
        boundPort = UInt16(bigEndian: addr.sin_port)
        let actual = boundPort
        let event = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        let slots = DispatchSemaphore(value: 8)
        let gen = UUID()
        generation = gen
        event.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            let peer = Darwin.accept(fd, nil, nil)
            guard peer >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else {
                close(peer)
                return
            }
            LocalIPC.protect(peer)
            _ = fcntl(peer, F_SETFL, 0)
            DispatchQueue.global(qos: .utility).async {
                defer {
                    close(peer)
                    slots.signal()
                }
                let answer = Self.read(peer, port: actual, token: token) { input in
                    DispatchQueue.main.sync {
                        guard self.generation == gen, let handle = self.onEvent else {
                            return .error(503, "disabled")
                        }
                        let now = Date()
                        self.recent.removeAll { now.timeIntervalSince($0) > 60 }
                        guard self.recent.count < 120 else { return .error(429, "rate_limit") }
                        self.recent.append(now)
                        return handle(input)
                    }
                }.encoded
                _ = answer.withUnsafeBytes { Darwin.send(peer, $0.baseAddress, answer.count, 0) }
            }
        }
        event.setCancelHandler { close(fd) }
        src = event
        event.resume()
    }
    private static func read(_ peer: Int32, port: UInt16, token: String, handle: (WebInput) -> WebReply)
        -> WebReply
    {
        var data = Data()
        let limit = ProcessInfo.processInfo.systemUptime + 4
        while true {
            var p = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            let remain = limit - ProcessInfo.processInfo.systemUptime
            guard remain > 0, poll(&p, 1, Int32(remain * 1000)) > 0 else { return .error(408, "timeout") }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let n = recv(peer, &bytes, 4096, 0)
            guard n > 0 else { return .error(400, "incomplete") }
            data.append(contentsOf: bytes.prefix(n))
            switch WebInput.parse(data, port: port, token: token) {
            case .incomplete: continue
            case .reply(let value): return value
            case .valid(let input): return handle(input)
            }
        }
    }
}
