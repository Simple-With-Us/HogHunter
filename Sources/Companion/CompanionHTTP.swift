import Foundation

/// Turns one HTTP/1.1 request into one response.  No sockets live here, so the
/// pairing rules can be tested without opening a port.
enum CompanionHTTP {
    static func response(
        request: Data,
        body: Data,
        detailBody: Data? = nil,
        token: String,
        cleanHandler: ((CompanionCleanRequest?) -> (status: Int, body: Data))? = nil,
        cleanRunHandler: ((CompanionCleanRequest) -> (status: Int, body: Data))? = nil,
        cleanScanHandler: ((CompanionCleanScanRequest) -> (status: Int, body: Data))? = nil,
        cleanReportHandler: (() -> (status: Int, body: Data))? = nil,
        quitHandler: ((_ request: CompanionProcessRequest, _ force: Bool) -> (status: Int, body: Data))? = nil,
        tameHandler: ((_ request: CompanionProcessRequest, _ action: String) -> (status: Int, body: Data))? = nil,
        exclusionsHandler: ((CompanionExclusionsUpdateRequest) -> (status: Int, body: Data))? = nil,
        viewHandler: ((CompanionViewUpdateRequest) -> (status: Int, body: Data))? = nil,
        settingsHandler: ((CompanionSettingsUpdateRequest) -> (status: Int, body: Data))? = nil,
        sampleHandler: ((CompanionProcessRequest) -> (status: Int, body: Data))? = nil,
        maintainHandler: ((_ kind: String) -> (status: Int, body: Data))? = nil,
        maintainSettingsHandler: ((CompanionMaintainSettingsRequest) -> (status: Int, body: Data))? = nil,
        cleanSettingsHandler: ((CompanionCleanSettingsRequest) -> (status: Int, body: Data))? = nil,
        serverControlGate: (() -> (status: Int, body: Data)?)? = nil,
        serverActionHandler: ((CompanionServerActionRequest) -> (status: Int, body: Data))? = nil,
        serverRefreshHandler: (() -> (status: Int, body: Data, retryAfter: Int?))? = nil,
        peerTrusted: Bool = true,
        deviceAuthenticator: ((String) -> Bool)? = nil
    ) -> Data {
        let text = String(data: request, encoding: .isoLatin1) ?? ""
        let head = text.components(separatedBy: "\r\n\r\n").first ?? text
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return message(status: 400, reason: "Bad Request", body: Data("Bad Request".utf8))
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return message(status: 400, reason: "Bad Request", body: Data("Bad Request".utf8))
        }
        let method = String(parts[0])
        let fullPath = String(parts[1])
        let path = fullPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        guard path == CompanionService.path
            || path == CompanionService.cleanPath
            || path == CompanionService.cleanRunPath
            || path == CompanionService.cleanScanPath
            || path == CompanionService.cleanReportPath
            || path == CompanionService.quitPath
            || path == CompanionService.tamePath
            || path == CompanionService.exclusionsPath
            || path == CompanionService.viewPath
            || path == CompanionService.settingsPath
            || path == CompanionService.samplePath
            || path == CompanionService.maintainRunPath
            || path == CompanionService.maintainSettingsPath
            || path == CompanionService.cleanSettingsPath
            || path == CompanionService.serverRefreshPath
            || CompanionHTTP.isServerControlPath(path) else {
            return message(status: 404, reason: "Not Found", body: Data("Not Found".utf8))
        }

        // A phone presents either its own token (issued at pairing) or, if it
        // paired before tokens existed, the shared pairing code.
        let presented = bearerToken(in: lines)
        let isDeviceToken = deviceAuthenticator?(presented) ?? false
        guard isDeviceToken || CompanionToken.matches(presented, token) else {
            return message(status: 401, reason: "Unauthorized", body: Data("Unauthorized".utf8))
        }

        if path != CompanionService.path {
            // Reading the snapshot is allowed from anywhere with a valid
            // credential.  Everything that changes the Mac is not: the link is
            // unencrypted, so it is accepted only from the local network or
            // Tailscale.
            if !peerTrusted {
                return untrustedNetworkReply()
            }
            // And only with a phone's own token.  The shared code reads, and
            // is traded for a token (the enroll route) before the phone acts.
            if !isDeviceToken {
                return sharedCodeCannotControlReply()
            }
        }

        if path == CompanionService.path {
            guard method == "GET" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            // The fuller snapshot goes only to a phone's own token from the
            // local network or Tailscale; the shared code and an outside address
            // read the plain one.
            let served = (isDeviceToken && peerTrusted ? detailBody : nil) ?? body
            return message(status: 200, reason: "OK", body: served, type: "application/json; charset=utf-8")
        } else if path == CompanionService.cleanPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            if let cleanHandler {
                // Always the Standard clean with the Mac's default selection,
                // whatever a body says: choosing items is `/v1/clean/run`.
                let (code, resBody) = cleanHandler(nil)
                return message(status: code, reason: code == 200 ? "OK" : "Error", body: resBody, type: "application/json; charset=utf-8")
            } else {
                return message(status: 501, reason: "Not Implemented", body: Data("Clean Not Configured".utf8))
            }
        } else if path == CompanionService.cleanRunPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let cleanRunHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Clean Not Configured".utf8))
            }
            // A body that is missing or unreadable is refused, never guessed at.
            guard let runRequest = try? JSONDecoder().decode(CompanionCleanRequest.self, from: bodyData(of: request)) else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"The clean request could not be read."}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = cleanRunHandler(runRequest)
            return message(status: code, reason: code == 200 ? "OK" : "Error", body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.cleanScanPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let cleanScanHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Scan Not Configured".utf8))
            }
            var scanRequest = CompanionCleanScanRequest(tier: "standard")
            if fullPath.contains("?") {
                let query = queryString(of: fullPath)
                var sawDepth = false
                for param in query.split(separator: "&") {
                    let kv = param.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard kv.count == 2 else { continue }
                    let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    if kv[0] == "depth" {
                        guard !sawDepth, ["quick", "deeper"].contains(value) else {
                            return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"Unknown or repeated scan depth."}"#.utf8), type: "application/json; charset=utf-8")
                        }
                        sawDepth = true
                        scanRequest.depth = value
                    }
                    if kv[0] == "tier" { scanRequest.tier = value.lowercased() }
                    if kv[0] == "ack" { scanRequest.acknowledgedExtreme = (value == "1" || value.lowercased() == "true") }
                }
            }
            let (code, resBody) = cleanScanHandler(scanRequest)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.cleanReportPath {
            guard method == "GET" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let cleanReportHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Report Not Configured".utf8))
            }
            let (code, resBody) = cleanReportHandler()
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.quitPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let quitHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Quit Not Configured".utf8))
            }
            var isForce = false
            let processRequest = parseProcessRequest(fullPath: fullPath, request: request) { key, value in
                if key == "force" { isForce = (value.lowercased() == "true" || value == "1") }
            } bodyField: { json in
                if let f = json["force"] as? Bool { isForce = f }
            }
            guard processRequest.isAddressed else {
                return message(status: 400, reason: "Bad Request", body: Data("{\"error\": \"Missing row or pid parameter\"}".utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = quitHandler(processRequest, isForce)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.tamePath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let tameHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Tame Not Configured".utf8))
            }
            var action = "tame"
            let processRequest = parseProcessRequest(fullPath: fullPath, request: request) { key, value in
                if key == "action" { action = value }
            } bodyField: { json in
                if let a = json["action"] as? String { action = a }
            }
            guard processRequest.isAddressed else {
                return message(status: 400, reason: "Bad Request", body: Data("{\"error\": \"Missing row or pid parameter\"}".utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = tameHandler(processRequest, action)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.exclusionsPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let exclusionsHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Exclusions Not Configured".utf8))
            }
            var updateReq = CompanionExclusionsUpdateRequest()
            if fullPath.contains("?") {
                let query = queryString(of: fullPath)
                for param in query.split(separator: "&") {
                    let kv = param.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        let k = String(kv[0])
                        let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                        if k == "toggleCategory" { updateReq.toggleCategory = v }
                        if k == "addPath" { updateReq.addPath = v }
                        if k == "removePath" { updateReq.removePath = v }
                    }
                }
            }
            if let range = request.range(of: Data("\r\n\r\n".utf8)) {
                let bodyData = request.subdata(in: range.upperBound..<request.endIndex)
                if let decoded = try? JSONDecoder().decode(CompanionExclusionsUpdateRequest.self, from: bodyData) {
                    if decoded.toggleCategory != nil { updateReq.toggleCategory = decoded.toggleCategory }
                    if decoded.addPath != nil { updateReq.addPath = decoded.addPath }
                    if decoded.removePath != nil { updateReq.removePath = decoded.removePath }
                }
            }
            let (code, resBody) = exclusionsHandler(updateReq)
            return message(status: code, reason: code == 200 ? "OK" : "Error", body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.viewPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let viewHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("View Not Configured".utf8))
            }
            var updateReq = CompanionViewUpdateRequest()
            if fullPath.contains("?") {
                let query = queryString(of: fullPath)
                for param in query.split(separator: "&") {
                    let kv = param.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        let k = String(kv[0])
                        let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                        if k == "window" { updateReq.window = v }
                        if k == "grouping" { updateReq.grouping = v }
                        if k == "cpuScale" || k == "scale" { updateReq.cpuScale = v }
                        if k == "sort" { updateReq.sort = v }
                        if k == "sortAscending" { updateReq.sortAscending = (v == "true" || v == "1") }
                    }
                }
            }
            if let range = request.range(of: Data("\r\n\r\n".utf8)) {
                let bodyData = request.subdata(in: range.upperBound..<request.endIndex)
                if let decoded = try? JSONDecoder().decode(CompanionViewUpdateRequest.self, from: bodyData) {
                    if decoded.window != nil { updateReq.window = decoded.window }
                    if decoded.grouping != nil { updateReq.grouping = decoded.grouping }
                    if decoded.cpuScale != nil { updateReq.cpuScale = decoded.cpuScale }
                    if decoded.sort != nil { updateReq.sort = decoded.sort }
                    if decoded.sortAscending != nil { updateReq.sortAscending = decoded.sortAscending }
                }
            }
            let (code, resBody) = viewHandler(updateReq)
            return message(status: code, reason: code == 200 ? "OK" : "Error", body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.settingsPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let settingsHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Settings Not Configured".utf8))
            }
            // The webhook URL is a secret, so it travels in the body and never
            // in a query string that a log or a proxy would keep.
            guard let updateReq = try? JSONDecoder().decode(CompanionSettingsUpdateRequest.self, from: bodyData(of: request)) else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"The settings change could not be read."}"#.utf8), type: "application/json; charset=utf-8")
            }
            guard !updateReq.isEmpty else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"The settings change was empty."}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = settingsHandler(updateReq)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.samplePath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let sampleHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Sample Not Configured".utf8))
            }
            // Addressed by row id like quit and tame.  A bare pid is not
            // accepted: sampling is new, so there is no older phone to serve.
            let processRequest = parseProcessRequest(fullPath: fullPath, request: request) { _, _ in } bodyField: { _ in }
            guard processRequest.rowId != nil else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"error": "Missing row parameter"}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = sampleHandler(CompanionProcessRequest(rowId: processRequest.rowId, pid: nil))
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if isServerControlPath(path) {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            // The opt-in and the Tailscale rule come before the body is read at
            // all, and fail closed if the host never wired them.
            guard let serverControlGate, let serverActionHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Server Controls Not Configured".utf8))
            }
            if let refusal = serverControlGate() {
                return message(status: refusal.status, reason: reason(for: refusal.status), body: refusal.body, type: "application/json; charset=utf-8")
            }
            // Everything the route takes is in the body.  A query is either a
            // mistake or a second copy of a field.
            guard !fullPath.contains("?"), let action = parseServerAction(path: path, body: bodyData(of: request)) else {
                return message(status: 400, reason: "Bad Request", body: serverActionRejectedBody(), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = serverActionHandler(action)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.serverRefreshPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let serverRefreshHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Server Refresh Not Configured".utf8))
            }
            // The route takes nothing: no query and no body, so there is no
            // field through which a request could name a host or a command.
            guard !fullPath.contains("?"), bodyData(of: request).isEmpty else {
                let body = (try? JSONEncoder().encode(CompanionServerRefreshResponse(status: "rejected", error: "A server refresh takes no details, so nothing was done."))) ?? Data()
                return message(status: 400, reason: "Bad Request", body: body, type: "application/json; charset=utf-8")
            }
            let answer = serverRefreshHandler()
            let headers = answer.retryAfter.map { ["Retry-After: \($0)"] } ?? []
            return message(status: answer.status, reason: reason(for: answer.status), body: answer.body, type: "application/json; charset=utf-8", extraHeaders: headers)
        } else if path == CompanionService.maintainSettingsPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let maintainSettingsHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Maintain Settings Not Configured".utf8))
            }
            // Everything the route takes is in the body.  A query is either a
            // mistake or a second copy of a field.
            guard !fullPath.contains("?"),
                  let updateReq = try? JSONDecoder().decode(CompanionMaintainSettingsRequest.self, from: bodyData(of: request)),
                  !updateReq.isEmpty else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"The maintenance settings change could not be read, or was empty."}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = maintainSettingsHandler(updateReq)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.cleanSettingsPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let cleanSettingsHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Clean Settings Not Configured".utf8))
            }
            guard !fullPath.contains("?"),
                  let updateReq = try? JSONDecoder().decode(CompanionCleanSettingsRequest.self, from: bodyData(of: request)),
                  !updateReq.isEmpty else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"The cleaner settings change could not be read, or was empty."}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = cleanSettingsHandler(updateReq)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        } else if path == CompanionService.maintainRunPath {
            guard method == "POST" else {
                return message(status: 405, reason: "Method Not Allowed", body: Data("Method Not Allowed".utf8))
            }
            guard let maintainHandler else {
                return message(status: 501, reason: "Not Implemented", body: Data("Maintain Not Configured".utf8))
            }
            // Only the full run is on offer.  An absent kind means full, and
            // anything else is refused before the handler or the opt-in is
            // consulted, so a hand-built request cannot reach the script's
            // other cadences.
            guard let kind = maintainRunKind(fullPath: fullPath) else {
                return message(status: 400, reason: "Bad Request", body: Data(#"{"status":"rejected","error":"That kind of run is not available from iPhone.\u00a0 Only the full run is."}"#.utf8), type: "application/json; charset=utf-8")
            }
            let (code, resBody) = maintainHandler(kind)
            return message(status: code, reason: reason(for: code), body: resBody, type: "application/json; charset=utf-8")
        }
        return message(status: 404, reason: "Not Found", body: Data("Not Found".utf8))
    }

    /// The run kind a maintain request asks for: "full" when the query names
    /// none, nil when it names anything the phone may not start.  Every
    /// `kind` in the query must be "full", so a repeated key cannot smuggle one in.
    static func maintainRunKind(fullPath: String) -> String? {
        var kinds: [String] = []
        if fullPath.contains("?") {
            let query = queryString(of: fullPath)
            for param in query.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = param.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.first.map(String.init) == "kind" else { continue }
                let raw = kv.count == 2 ? String(kv[1]) : ""
                kinds.append(raw.removingPercentEncoding ?? raw)
            }
        }
        if kinds.isEmpty { return "full" }
        return kinds.allSatisfy { CompanionService.maintainRunKinds.contains($0) } ? kinds[0] : nil
    }

    /// Everything after the first `?`, or empty.  `split(separator: "?")` on a
    /// path that ends in the mark yields one piece, so indexing its second
    /// element traps; a request line like `POST /v1/view? HTTP/1.1` from any
    /// paired phone would have ended the Mac app.
    static func queryString(of fullPath: String) -> String {
        guard let mark = fullPath.firstIndex(of: "?") else { return "" }
        return String(fullPath[fullPath.index(after: mark)...])
    }

    // MARK: - Reading a whole request

    /// The most a request body may carry.  The largest legitimate one is a
    /// settings change with a webhook URL, a few kilobytes at most.
    static let maxBodyBytes = 16_384
    /// The most a request line plus headers may carry.
    static let maxHeadBytes = 8_192

    enum RequestCompleteness: Equatable {
        /// More bytes are needed before the request can be answered.
        case needsMore
        case complete
        /// The head or the declared body is larger than the Mac reads.
        case tooLarge
    }

    private static let headerBreak = Data("\r\n\r\n".utf8)

    /// Whether `buffer` holds a whole request.  A request with a body is not
    /// whole until `Content-Length` bytes of it have arrived: TCP may deliver
    /// the headers and the body in separate reads, and answering on the
    /// headers alone drops the body.
    static func completeness(of buffer: Data) -> RequestCompleteness {
        guard let end = buffer.range(of: headerBreak) else {
            return buffer.count >= maxHeadBytes ? .tooLarge : .needsMore
        }
        guard end.lowerBound <= maxHeadBytes else { return .tooLarge }
        let head = String(data: buffer.subdata(in: buffer.startIndex..<end.lowerBound), encoding: .isoLatin1) ?? ""
        guard let declared = contentLength(inHead: head), declared > 0 else { return .complete }
        guard declared <= maxBodyBytes else { return .tooLarge }
        return buffer.count - end.upperBound >= declared ? .complete : .needsMore
    }

    /// The body of a request: the bytes after the header break, cut to
    /// `Content-Length` when the request declares one.
    static func bodyData(of request: Data) -> Data {
        guard let end = request.range(of: headerBreak) else { return Data() }
        let head = String(data: request.subdata(in: request.startIndex..<end.lowerBound), encoding: .isoLatin1) ?? ""
        let rest = request.subdata(in: end.upperBound..<request.endIndex)
        if let declared = contentLength(inHead: head), declared >= 0, declared < rest.count {
            return rest.prefix(declared)
        }
        return rest
    }

    private static func contentLength(inHead head: String) -> Int? {
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let halves = line.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard halves.count == 2, halves[0].caseInsensitiveCompare("Content-Length") == .orderedSame else { continue }
            return Int(halves[1])
        }
        return nil
    }

    /// The answer to a request whose head or body is larger than the Mac reads.
    static func payloadTooLargeReply() -> Data {
        jsonReply(status: 413, body: Data(#"{"status":"rejected","error":"That request was too large for the Mac to read."}"#.utf8))
    }

    /// The answer to a control request from an address outside the local
    /// network and Tailscale.
    static func isServerControlPath(_ path: String) -> Bool {
        path == CompanionService.serverProcessPath
            || path == CompanionService.serverWorkloadPath
            || path == CompanionService.serverMaintainPath
    }

    static func serverActionRejectedBody() -> Data {
        let response = CompanionServerActionResponse(status: "rejected", error: "That server action could not be read, so nothing was done.")
        return (try? JSONEncoder().encode(response)) ?? Data()
    }

    /// Reads one server action, whole or not at all.  An unknown field, a
    /// repeated field, a missing field, a wrong type or an unknown action is
    /// nil, so a request that tried to name a host, a pid or a command fails
    /// here instead of having the extra field quietly dropped.
    static func parseServerAction(path: String, body: Data) -> CompanionServerActionRequest? {
        switch path {
        case CompanionService.serverProcessPath, CompanionService.serverWorkloadPath:
            guard let fields = strictJSONObject(body, allowed: ["rowId", "action"]),
                  fields.count == 2,
                  let rowId = fields["rowId"] as? String, CompanionServerControl.isRowID(rowId),
                  let action = fields["action"] as? String else { return nil }
            if path == CompanionService.serverProcessPath {
                return CompanionServerControl.processActions.contains(action) ? .process(rowId: rowId, action: action) : nil
            }
            return CompanionServerControl.workloadActions.contains(action) ? .workload(rowId: rowId, action: action) : nil
        case CompanionService.serverMaintainPath:
            guard let fields = strictJSONObject(body, allowed: ["mode", "strategies", "acknowledgeImageRemoval", "targetID"]),
                  let mode = fields["mode"] as? String, CompanionServerControl.maintainModes.contains(mode),
                  let strategies = fields["strategies"] as? [String], !strategies.isEmpty,
                  Set(strategies).count == strategies.count,
                  strategies.allSatisfy(CompanionServerControl.strategies.contains) else { return nil }
            let removesImages = mode == "run" && strategies.contains(CompanionServerControl.imageStrategy)
            // A literal `true`, on the one request that needs it: never a 1, and
            // never a field that means nothing on the request it came with.
            if removesImages {
                guard isJSONTrue(fields["acknowledgeImageRemoval"]) else { return nil }
            } else if fields["acknowledgeImageRemoval"] != nil {
                return nil
            }
            let targetID: UUID?
            if let field = fields["targetID"] {
                guard let raw = field as? String, raw.utf8.count == 36,
                      let id = UUID(uuidString: raw) else { return nil }
                targetID = id
            } else {
                targetID = nil
            }
            return .maintain(mode: mode, strategies: strategies,
                             imageRemovalAcknowledged: removesImages, targetID: targetID)
        default:
            return nil
        }
    }

    /// `as? Bool` also accepts the number 1, which is not an acknowledgement.
    private static func isJSONTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    /// A JSON object with only `allowed` keys, each appearing once.
    /// `JSONSerialization` keeps one copy of a repeated key without saying so,
    /// so the keys are counted from the bytes first.
    static func strictJSONObject(_ data: Data, allowed: Set<String>) -> [String: Any]? {
        guard let keys = topLevelKeys(in: data), Set(keys).count == keys.count,
              keys.allSatisfy(allowed.contains),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == keys.count else { return nil }
        return object
    }

    /// The keys of a top-level JSON object, in order, with escapes decoded so
    /// `"a"` and `"\u0061"` count as the same key.  Nil if it is not an object.
    private static func topLevelKeys(in data: Data) -> [String]? {
        let bytes = [UInt8](data)
        var keys: [String] = []
        var index = 0
        var depth = 0
        var expectingKey = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < bytes.count else { return nil }
                if depth == 1, expectingKey {
                    let raw = Data(bytes[start...index])
                    guard let key = try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed]) as? String else { return nil }
                    keys.append(key)
                    expectingKey = false
                }
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                if depth == 0 && byte != UInt8(ascii: "{") { return nil }
                depth += 1
                if depth == 1 { expectingKey = true }
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth -= 1
                expectingKey = false
            } else if byte == UInt8(ascii: ","), depth == 1 {
                expectingKey = true
            }
            index += 1
        }
        return depth == 0 ? keys : nil
    }

    static func untrustedNetworkReply() -> Data {
        let body = Data(#"{"status":"forbidden","reason":"untrusted-network","error":"Hog Hunter accepts phone controls only from your local network or Tailscale.\u00a0 This connection came from somewhere else."}"#.utf8)
        return jsonReply(status: 403, body: body)
    }

    /// The answer to a control request that carries only the shared pairing
    /// code.  A current phone trades the code for its own token on launch;
    /// this is what an older build sees.
    static func sharedCodeCannotControlReply() -> Data {
        let body = Data(#"{"status":"forbidden","error":"This iPhone is still paired with the shared code, which can only read.\u00a0 Open Hog Hunter on the iPhone to update it, or pair it again."}"#.utf8)
        return jsonReply(status: 403, body: body)
    }

    /// The `Host` value for a host and port (RFC 7230 §5.4, RFC 3986 §3.2.2).
    /// An IPv6 literal is bracketed and loses its zone id, so
    /// `fd7a:115c:a1e0::1` on 24240 is `[fd7a:115c:a1e0::1]:24240`, never
    /// `fd7a:115c:a1e0::1:24240`.  Ports 80 and 443 are left off.
    static func hostHeaderValue(host: String, port: UInt16) -> String {
        var name = host
        if name.contains(":") {
            if name.hasPrefix("[") && name.hasSuffix("]") {
                name = String(name.dropFirst().dropLast())
            }
            if let zone = name.firstIndex(of: "%") { name = String(name[..<zone]) }
            name = "[\(name)]"
        }
        return port == 80 || port == 443 ? name : "\(name):\(port)"
    }

    static func hostHeaderLine(_ host: String?) -> String {
        let trimmed = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "Host: \(trimmed.isEmpty ? "hoghunter" : trimmed)"
    }

    /// Reads the client address a tunnel daemon on this Mac forwarded:
    /// `CF-Connecting-IP` (Cloudflare Tunnel, which overwrites any value the
    /// client sent), otherwise the rightmost `X-Forwarded-For` entry.  Proxies
    /// append to `X-Forwarded-For`, so only the last entry was written by the
    /// hop that connected here; anything to its left came from the client and
    /// could name a trusted address.  Callers honour this only for a loopback
    /// peer (`CompanionPeer.resolvingForwardedClient(in:)`).
    static func forwardedClientIP(in request: Data) -> String? {
        let text = String(data: request.prefix(maxHeadBytes), encoding: .isoLatin1) ?? ""
        let head = text.components(separatedBy: "\r\n\r\n").first ?? text
        let lines = head.components(separatedBy: "\r\n")
        for line in lines where line.lowercased().hasPrefix("cf-connecting-ip:") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let ip = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !ip.isEmpty { return ip }
            }
        }
        // A proxy may add its own X-Forwarded-For line rather than extend the
        // client's, so the last line's last entry is the nearest hop's.
        var nearest: String?
        for line in lines where line.lowercased().hasPrefix("x-forwarded-for:") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let last = parts[1].split(separator: ",").last.map(String.init) ?? ""
            let ip = last.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ip.isEmpty { nearest = ip }
        }
        return nearest
    }

    /// Whether the request carries the marks of a Cloudflare Tunnel or an HTTPS
    /// proxy.  A loopback request with these marks but no readable client
    /// address is not trusted (`CompanionPeer.resolvingForwardedClient(in:)`).
    static func isForwardedTunnel(in request: Data) -> Bool {
        let text = String(data: request.prefix(maxHeadBytes), encoding: .isoLatin1) ?? ""
        let head = text.components(separatedBy: "\r\n\r\n").first ?? text
        for line in head.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("cf-ray:") || lower.hasPrefix("cf-connecting-ip:") || lower.hasPrefix("cf-visitor:") {
                return true
            }
            if lower.hasPrefix("x-forwarded-proto:") && lower.contains("https") {
                return true
            }
        }
        return false
    }

    // MARK: - Trading the code for a token

    static func enrollRequest(code: String, deviceName: String, host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.enrollPath)?code=\(queryAllowedValue(code))&device=\(queryAllowedValue(sanitizedDeviceName(deviceName))) HTTP/1.1",
            hostHeaderLine(host),
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// The code and device name when `request` is a POST to the enroll route,
    /// otherwise nil.  No bearer token: the code is the proof.
    static func enrollParams(in request: Data) -> (code: String, deviceName: String)? {
        let text = String(data: request.prefix(2_048), encoding: .isoLatin1) ?? ""
        guard let requestLine = text.components(separatedBy: "\r\n").first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "POST" else { return nil }
        let pieces = parts[1].split(separator: "?", maxSplits: 1)
        guard pieces.first.map(String.init) == CompanionService.enrollPath else { return nil }
        var code = ""
        var name = ""
        if pieces.count == 2 {
            for pair in pieces[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let value = String(kv[1]).removingPercentEncoding ?? ""
                if kv[0] == "code" { code = value }
                if kv[0] == "device" { name = value }
            }
        }
        let clean = sanitizedDeviceName(name)
        return (code, clean.isEmpty ? "An iPhone" : clean)
    }

    static func enrollResponse(token: String, deviceId: String) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["token": token, "deviceId": deviceId])) ?? Data()
        return jsonReply(status: 200, body: body)
    }

    static func enrollRejectedReply() -> Data {
        jsonReply(status: 401, body: Data(#"{"status":"unauthorized","error":"That code does not match this Mac."}"#.utf8))
    }

    /// The answer to a client that has been guessing.  `Retry-After` is in seconds.
    static func throttledReply(retryAfter: Int) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: [
            "status": "throttled",
            "error": "Too many wrong tries.\u{00A0} Wait \(retryAfter) seconds, then try again.",
            "retryAfter": retryAfter,
        ] as [String: Any])) ?? Data()
        return message(status: 429, reason: "Too Many Requests", body: body, type: "application/json; charset=utf-8", extraHeaders: ["Retry-After: \(retryAfter)"])
    }

    /// The status code of a complete reply, without parsing its body.
    static func statusCode(of response: Data) -> Int? {
        guard let line = String(data: response.prefix(32), encoding: .isoLatin1)?.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    /// A JSON reply built outside the router, for answers that come later
    /// (a finished clean) rather than inline.
    static func jsonReply(status: Int, body: Data) -> Data {
        message(status: status, reason: reason(for: status), body: body, type: "application/json; charset=utf-8")
    }

    static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 501: return "Not Implemented"
        case 504: return "Gateway Timeout"
        default: return status >= 500 ? "Server Error" : "Error"
        }
    }

    /// True for `GET /v1/snapshot`, whatever its auth outcome.
    /// The path a request names, without its query.
    static func requestPath(_ request: Data) -> String? {
        let text = String(data: request.prefix(512), encoding: .isoLatin1) ?? ""
        guard let line = text.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        return parts[1].split(separator: "?", maxSplits: 1).first.map(String.init)
    }

    static func isSnapshotRequest(_ request: Data) -> Bool {
        let text = String(data: request.prefix(512), encoding: .isoLatin1) ?? ""
        guard let line = text.components(separatedBy: "\r\n").first else { return false }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return false }
        return parts[1].split(separator: "?", maxSplits: 1).first.map(String.init) == CompanionService.path
    }

    static func request(token: String, host: String? = nil) -> Data {
        let lines = [
            "GET \(CompanionService.path) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    // MARK: - Approve-on-Mac pairing
    //
    // A phone that has no code asks the Mac to approve it.  This is the only
    // route without a bearer token, so it carries nothing but a display name
    // and it never touches the snapshot.  The server answers it on its own
    // path (see CompanionServer) because the answer waits on a person.

    /// Longest device name the Mac will show in the approval alert.
    static let maxDeviceNameLength = 40

    static func pairRequest(deviceName: String, host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.pairPath)?device=\(queryAllowedValue(sanitizedDeviceName(deviceName))) HTTP/1.1",
            hostHeaderLine(host),
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// The device name when `request` is a pairing request, otherwise nil.
    /// Only POST counts; anything else falls through to the normal router.
    static func pairDeviceName(in request: Data) -> String? {
        let text = String(data: request, encoding: .isoLatin1) ?? ""
        guard let requestLine = text.components(separatedBy: "\r\n").first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "POST" else { return nil }
        let pieces = parts[1].split(separator: "?", maxSplits: 1)
        guard pieces.first.map(String.init) == CompanionService.pairPath else { return nil }
        var name = ""
        if pieces.count == 2 {
            for pair in pieces[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0] == "device" {
                    name = String(kv[1]).removingPercentEncoding ?? ""
                }
            }
        }
        let clean = sanitizedDeviceName(name)
        return clean.isEmpty ? "An iPhone" : clean
    }

    /// Strips control characters and caps the length, so a hostile name
    /// cannot stretch or spoof the Mac's alert.
    static func sanitizedDeviceName(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(maxDeviceNameLength))
    }

    /// JSON reply for a pairing request.
    static func pairResponse(approvedToken: String?) -> Data {
        if let approvedToken {
            let body = (try? JSONSerialization.data(withJSONObject: ["token": approvedToken])) ?? Data()
            return message(status: 200, reason: "OK", body: body, type: "application/json; charset=utf-8")
        }
        let body = Data(#"{"error":"Pairing was not approved on the Mac."}"#.utf8)
        return message(status: 403, reason: "Forbidden", body: body, type: "application/json; charset=utf-8")
    }

    /// Reply when another approval alert is already open on the Mac.
    static func pairBusyResponse() -> Data {
        let body = Data(#"{"error":"The Mac is already showing a pairing request."}"#.utf8)
        return message(status: 429, reason: "Too Many Requests", body: body, type: "application/json; charset=utf-8")
    }

    static func cleanRequest(token: String, host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.cleanPath) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// A clean from a scan the Mac is holding: the scan's id, the tier, the
    /// references to clean, and the Extreme acknowledgement.
    static func cleanRequest(token: String, request: CompanionCleanRequest, host: String? = nil) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(request)) ?? Data("{}".utf8)
        return jsonPostRequest(path: CompanionService.cleanRunPath, token: token, body: body, host: host)
    }

    static func cleanScanRequest(token: String, tier: String, acknowledgedExtreme: Bool, host: String? = nil, depth: String? = nil) -> Data {
        let ack = acknowledgedExtreme ? "&ack=1" : ""
        let depthQuery = depth.map { "&depth=" + queryAllowedValue($0) } ?? ""
        let lines = [
            "POST \(CompanionService.cleanScanPath)?tier=\(queryAllowedValue(tier))\(ack)\(depthQuery) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    static func cleanReportRequest(token: String, host: String? = nil) -> Data {
        let lines = [
            "GET \(CompanionService.cleanReportPath) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// Reads which process or app a quit or tame request addresses, from the
    /// query string first and the JSON body second.  `extraQuery` and
    /// `bodyField` let each route pick up its own parameters in the same pass.
    private static func parseProcessRequest(
        fullPath: String,
        request: Data,
        extraQuery: (_ key: String, _ value: String) -> Void,
        bodyField: (_ json: [String: Any]) -> Void
    ) -> CompanionProcessRequest {
        var result = CompanionProcessRequest()
        if fullPath.contains("?") {
            let query = queryString(of: fullPath)
            for param in query.split(separator: "&") {
                let kv = param.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let k = String(kv[0])
                let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                if k == "pid", let p = Int32(v) { result.pid = p }
                if k == "row" { result.rowId = v }
                extraQuery(k, v)
            }
        }
        if !result.isAddressed, let range = request.range(of: Data("\r\n\r\n".utf8)) {
            let bodyData = request.subdata(in: range.upperBound..<request.endIndex)
            if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                if let p = json["pid"] as? Int { result.pid = Int32(truncatingIfNeeded: p) }
                if let r = json["row"] as? String { result.rowId = r }
                bodyField(json)
            }
        }
        if result.rowId?.isEmpty == true { result.rowId = nil }
        return result
    }

    static func quitRequest(token: String, pid: Int32, rowId: String? = nil, force: Bool = false, host: String? = nil) -> Data {
        let rowParam = rowId.map { "&row=\(queryAllowedValue($0))" } ?? ""
        let lines = [
            "POST \(CompanionService.quitPath)?pid=\(pid)\(rowParam)&force=\(force) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    static func tameRequest(token: String, pid: Int32, rowId: String? = nil, action: String = "tame", host: String? = nil) -> Data {
        let rowParam = rowId.map { "&row=\(queryAllowedValue($0))" } ?? ""
        let lines = [
            "POST \(CompanionService.tamePath)?pid=\(pid)\(rowParam)&action=\(queryAllowedValue(action)) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }


    static func queryAllowedValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func exclusionsRequest(token: String, toggleCategory: String? = nil, addPath: String? = nil, removePath: String? = nil, host: String? = nil) -> Data {
        var queryItems: [String] = []
        if let toggleCategory { queryItems.append("toggleCategory=\(queryAllowedValue(toggleCategory))") }
        if let addPath {
            queryItems.append("addPath=\(queryAllowedValue(addPath))")
        }
        if let removePath {
            queryItems.append("removePath=\(queryAllowedValue(removePath))")
        }
        let queryString = queryItems.isEmpty ? "" : "?" + queryItems.joined(separator: "&")
        let lines = [
            "POST \(CompanionService.exclusionsPath)\(queryString) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// The view request.
    ///
    /// The view fields travel in the request body and in the query string,
    /// with the same value in both, so the phone and the Mac cannot read two
    /// different copies of the request and end up disagreeing about the sort.
    static func viewRequest(
        token: String,
        window: String? = nil,
        grouping: String? = nil,
        cpuScale: String? = nil,
        sort: String? = nil,
        sortAscending: Bool? = nil,
        host: String? = nil
    ) -> Data {
        var queryItems: [String] = []
        var fields: [String: Any] = [:]
        if let window {
            queryItems.append("window=\(queryAllowedValue(window))")
            fields["window"] = window
        }
        if let grouping {
            queryItems.append("grouping=\(queryAllowedValue(grouping))")
            fields["grouping"] = grouping
        }
        if let cpuScale {
            queryItems.append("cpuScale=\(queryAllowedValue(cpuScale))")
            fields["cpuScale"] = cpuScale
        }
        if let sort {
            queryItems.append("sort=\(queryAllowedValue(sort))")
            fields["sort"] = sort
        }
        if let sortAscending {
            queryItems.append("sortAscending=\(sortAscending)")
            fields["sortAscending"] = sortAscending
        }
        let queryString = queryItems.isEmpty ? "" : "?" + queryItems.joined(separator: "&")
        let body = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data("{}".utf8)
        let lines = [
            "POST \(CompanionService.viewPath)\(queryString) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Connection: close",
            "",
            "",
        ]
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        return data
    }

    /// A request with a JSON body.  The body is sent in the same write as the
    /// headers, and the Mac waits for `Content-Length` bytes either way.
    private static func jsonPostRequest(path: String, token: String, body: Data, host: String? = nil) -> Data {
        let lines = [
            "POST \(path) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Connection: close",
            "",
            "",
        ]
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        return data
    }

    static func settingsRequest(token: String, update: CompanionSettingsUpdateRequest, host: String? = nil) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(update)) ?? Data("{}".utf8)
        return jsonPostRequest(path: CompanionService.settingsPath, token: token, body: body, host: host)
    }

    static func maintainSettingsRequest(token: String, update: CompanionMaintainSettingsRequest, host: String? = nil) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(update)) ?? Data("{}".utf8)
        return jsonPostRequest(path: CompanionService.maintainSettingsPath, token: token, body: body, host: host)
    }

    static func cleanSettingsRequest(token: String, update: CompanionCleanSettingsRequest, host: String? = nil) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(update)) ?? Data("{}".utf8)
        return jsonPostRequest(path: CompanionService.cleanSettingsPath, token: token, body: body, host: host)
    }

    static func sampleRequest(token: String, rowId: String, host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.samplePath)?row=\(queryAllowedValue(rowId)) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    static func serverActionRequest(token: String, action: CompanionServerActionRequest, host: String? = nil) -> Data {
        jsonPostRequest(path: action.path, token: token, body: action.body, host: host)
    }

    /// A server refresh: a bare POST, because the route takes nothing.
    static func serverRefreshRequest(token: String, host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.serverRefreshPath) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Content-Length: 0",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    static func maintainRunRequest(token: String, kind: String = "full", host: String? = nil) -> Data {
        let lines = [
            "POST \(CompanionService.maintainRunPath)?kind=\(queryAllowedValue(kind)) HTTP/1.1",
            hostHeaderLine(host),
            "Authorization: Bearer \(token)",
            "Accept: application/json",
            "Connection: close",
            "",
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// Status code and body from a complete HTTP/1.1 response.  Nil when the
    /// bytes are not a response yet.  A buffer that contains the header break
    /// but fewer body bytes than `Content-Length` is still incomplete: the
    /// first TCP segment of a snapshot often ends there, and treating it as
    /// the whole reply makes the phone fail pairing.
    static func parseResponse(_ data: Data) -> (status: Int, body: Data)? {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = data.subdata(in: data.startIndex..<range.lowerBound)
        let rawBody = data.subdata(in: range.upperBound..<data.endIndex)
        guard let text = String(data: head, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first ?? ""
        let pieces = statusLine.split(separator: " ")
        guard pieces.count >= 2, let status = Int(pieces[1]) else { return nil }
        var declaredLength: Int?
        for line in lines.dropFirst() {
            let halves = line.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard halves.count == 2, halves[0].caseInsensitiveCompare("Content-Length") == .orderedSame else { continue }
            declaredLength = Int(halves[1])
            break
        }
        let body: Data
        if let declaredLength {
            guard declaredLength >= 0, rawBody.count >= declaredLength else { return nil }
            body = rawBody.prefix(declaredLength)
        } else {
            body = rawBody
        }
        return (status, body)
    }

    private static func bearerToken(in lines: [String]) -> String {
        for line in lines.dropFirst() {
            let halves = line.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard halves.count == 2, halves[0].caseInsensitiveCompare("Authorization") == .orderedSame else { continue }
            let value = halves[1]
            let prefix = "Bearer "
            guard value.count > prefix.count, value.lowercased().hasPrefix(prefix.lowercased()) else { return "" }
            return String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return ""
    }

    private static func message(status: Int, reason: String, body: Data, type: String = "text/plain; charset=utf-8", extraHeaders: [String] = []) -> Data {
        let header = (
            [
                "HTTP/1.1 \(status) \(reason)",
                "Content-Type: \(type)",
                "Content-Length: \(body.count)",
                "Connection: close",
                "Cache-Control: no-store",
            ] + extraHeaders + [""]
        ).joined(separator: "\r\n") + "\r\n"
        var data = Data(header.utf8)
        data.append(body)
        return data
    }
}
