import Foundation

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum Remote {
    static func endpoint(_ value: String, channel: Channel) throws -> URL {
        guard value.utf8.count <= 2048, !value.hasHiddenControl, !value.contains("\n"),
            let parts = URLComponents(string: value), let host = parts.host?.lowercased(), !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.fragment == nil, let url = parts.url,
            parts.scheme == "https"
                || (channel == .webhook && host == "127.0.0.1" && parts.scheme == "http" && parts.port != nil)
        else { throw Issue.message("需要 HTTPS 地址，或显式端口的 http://127.0.0.1 本机地址。") }
        switch channel {
        case .feishu:
            guard host == "open.feishu.cn", parts.path.hasPrefix("/open-apis/bot/v2/hook/"), parts.port == nil
            else { throw Issue.message("请输入飞书自定义机器人完整地址。") }
        case .ding:
            guard host == "oapi.dingtalk.com", parts.path == "/robot/send",
                parts.queryItems?.contains(where: { $0.name == "access_token" && ($0.value?.count ?? 0) > 0 })
                    == true, parts.port == nil
            else { throw Issue.message("请输入钉钉自定义机器人完整地址。") }
        case .webhook: break
        }
        return url
    }
    private static func post(_ url: URL, _ body: [String: Any]) throws -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 65)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }
    static func validKey(_ key: String) -> Bool { key.matches("^[a-zA-Z0-9_.-]{12,256}$") }
    static func agent(_ text: String, key: String, model: String) throws -> URLRequest {
        guard validKey(key), model.matches(#"^[a-zA-Z0-9._-]{1,80}$"#) else {
            throw Issue.message("请检查 DeepSeek API Key 和模型名称。")
        }
        let body: [String: Any] = [
            "model": model, "messages": [["role": "user", "content": text]], "stream": false,
            "max_tokens": 1200, "thinking": ["type": "disabled"],
        ]
        var req = try post(URL(string: "https://api.deepseek.com/chat/completions")!, body)
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return req
    }
    static func notification(_ event: Entry, to value: String, channel: Channel) throws -> URLRequest {
        let url = try endpoint(value, channel: channel)
        let text = "Mac 事件中心 · \(event.kind.title)\n\(event.title)\n\(event.detail)"
        let body: [String: Any]
        switch channel {
        case .feishu: body = ["msg_type": "text", "content": ["text": text]]
        case .ding: body = ["msgtype": "text", "text": ["content": text]]
        case .webhook:
            body = [
                "version": 1, "id": event.id.uuidString, "type": event.kind.rawValue, "title": event.title,
                "detail": event.detail,
            ]
        }
        var r = try post(url, body)
        r.setValue(event.id.uuidString, forHTTPHeaderField: "Idempotency-Key")
        return r
    }
    static func parse(status: Int, data: Data, agent: Bool, channel: Channel) -> RunResult {
        if status == 401 || status == 403 { return .failed("授权被拒绝，请检查连接设置（HTTP \(status)）。") }
        if status == 402 { return .failed("服务余额不足（HTTP 402）。") }
        if status == 429 { return .failed("请求过于频繁，请稍后手动重试。") }
        guard (200..<300).contains(status) else {
            if (300..<400).contains(status) { return .failed("已阻止重定向，请填写最终服务地址。") }
            if (400..<500).contains(status) && status != 408 { return .failed("服务拒绝了请求（HTTP \(status)）。") }
            return .uncertain("未能确定处理结果（HTTP \(status)），请核对服务端记录。")
        }
        let v = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if agent {
            guard let choices = v?["choices"] as? [[String: Any]], let first = choices.first,
                let msg = first["message"] as? [String: Any],
                let content = msg["content"] as? String, !content.clean.isEmpty
            else { return .uncertain("DeepSeek 未返回可显示的内容。") }
            return .done(
                String(content.clean.prefix(16000))
                    + ((first["finish_reason"] as? String) == "length" ? "\n\n（已达到输出上限）" : ""))
        }
        if channel != .webhook {
            let code = channel == .feishu ? ((v?["code"] ?? v?["StatusCode"]) as? Int) : v?["errcode"] as? Int
            guard let code else { return .uncertain("未得到机器人的明确回执，请先核实。") }
            guard code == 0 else { return .failed("机器人拒绝（\(code)）。请核对机器人权限及关键词设置。") }
        }
        return .done("\(channel.name) 已接受请求（HTTP \(status)）。不代表对方已读或完成后续操作。")
    }
    static func send(_ req: URLRequest, agent: Bool, channel: Channel) async -> RunResult {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForResource = 85
        let session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, meta) = try await session.bytes(for: req)
            guard let http = meta as? HTTPURLResponse else { return .uncertain("无法识别远端回执。") }
            var d = Data()
            for try await byte in stream {
                if d.count > 512 * 1024 { return .uncertain("远端返回过长，请到原服务核实。") }
                d.append(byte)
            }
            return parse(status: http.statusCode, data: d, agent: agent, channel: channel)
        } catch let error as URLError
            where [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost].contains(error.code)
        {
            return .failed("无法建立连接，请检查网络或服务地址。")
        } catch { return .uncertain("传输中断，结果未知。请在原服务核实，未自动补发。") }
    }
}
