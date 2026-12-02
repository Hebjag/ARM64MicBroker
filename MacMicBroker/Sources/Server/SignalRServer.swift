import Darwin
import Foundation

final class SignalRServer {
    private static let recordSeparator: UInt8 = 0x1E

    private final class ClientSession {
        let connectionId: String
        let hubPath: String
        let hub: SignalRHub
        let sendPacket: (Data) -> Void
        let closeTransport: () -> Void

        var handshakeCompleted = false
        var receiveBuffer = Data()
        private let lock = NSLock()
        private var activeStreams: [String: VolumeSubscription] = [:]
        private var keepaliveTimer: DispatchSourceTimer?
        private var closed = false

        init(
            connectionId: String,
            hubPath: String,
            hub: SignalRHub,
            sendPacket: @escaping (Data) -> Void,
            closeTransport: @escaping () -> Void
        ) {
            self.connectionId = connectionId
            self.hubPath = hubPath
            self.hub = hub
            self.sendPacket = sendPacket
            self.closeTransport = closeTransport
        }

        func startKeepalive(on queue: DispatchQueue) {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 15, repeating: 15)
            timer.setEventHandler { [weak self] in
                guard let self, !self.closed, self.handshakeCompleted else { return }
                self.sendSignalRJSON(Data("{\"type\":6}".utf8))
            }
            timer.resume()
            keepaliveTimer = timer
        }

        func handleIncomingData(_ data: Data) {
            receiveBuffer.append(data)
            while let sepIdx = receiveBuffer.firstIndex(of: SignalRServer.recordSeparator) {
                let frameData = Data(receiveBuffer[..<sepIdx])
                receiveBuffer = Data(receiveBuffer[receiveBuffer.index(after: sepIdx)...])
                if frameData.isEmpty { continue }
                handleMessage(frameData)
            }
        }

        func dispose() {
            lock.lock()
            let alreadyClosed = closed
            closed = true
            let streams = activeStreams.values
            activeStreams.removeAll()
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
            lock.unlock()

            if !alreadyClosed {
                for sub in streams {
                    sub.finish()
                }
                hub.onDisconnected(connectionId: connectionId)
            }
        }

        private func handleMessage(_ data: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                return
            }

            if !handshakeCompleted {
                let proto = (json["protocol"] as? String)?.lowercased()
                if proto == "json" {
                    handshakeCompleted = true
                    sendSignalRJSON(Data("{}".utf8))
                    hub.onConnected(connectionId: connectionId)
                } else {
                    sendSignalRJSON(Data("{\"error\":\"Unsupported protocol.\"}".utf8))
                    closeTransport()
                }
                return
            }

            let msgType = (json["type"] as? Int) ?? (json["type"] as? NSNumber)?.intValue ?? 0
            switch msgType {
            case 1: // Invocation
                let invocationId = json["invocationId"] as? String
                let target = (json["target"] as? String) ?? ""
                let args = (json["arguments"] as? [Any]) ?? []
                handleInvocation(invocationId: invocationId, target: target, arguments: args)

            case 5: // CancelInvocation
                if let invocationId = json["invocationId"] as? String {
                    lock.lock()
                    let sub = activeStreams.removeValue(forKey: invocationId)
                    lock.unlock()
                    sub?.finish()
                }

            case 6: // Ping
                break

            case 7: // Close
                dispose()
                closeTransport()

            default:
                break
            }
        }

        private func handleInvocation(invocationId: String?, target: String, arguments: [Any]) {
            let outcome = hub.invoke(target: target, arguments: arguments, connectionId: connectionId)

            switch outcome {
            case .void:
                if let invocationId {
                    sendCompletion(invocationId: invocationId, resultJSON: nil, error: nil)
                }

            case .json(let resultJSON):
                if let invocationId {
                    sendCompletion(invocationId: invocationId, resultJSON: resultJSON, error: nil)
                }

            case .error(let msg):
                if let invocationId {
                    sendCompletion(invocationId: invocationId, resultJSON: nil, error: msg)
                }

            case .stream(let subscription):
                guard let invocationId else {
                    subscription.finish()
                    return
                }
                lock.lock()
                let isClosed = closed
                if !isClosed {
                    activeStreams[invocationId] = subscription
                }
                lock.unlock()

                if isClosed {
                    subscription.finish()
                    return
                }

                subscription.start(
                    onItem: { [weak self] dto in
                        guard let self else { return }
                        let itemData = HubJSON.encode(dto)
                        self.sendStreamItem(invocationId: invocationId, itemJSON: itemData)
                    },
                    onComplete: { [weak self] in
                        guard let self else { return }
                        self.lock.lock()
                        self.activeStreams.removeValue(forKey: invocationId)
                        let isClosedNow = self.closed
                        self.lock.unlock()
                        if !isClosedNow {
                            self.sendCompletion(invocationId: invocationId, resultJSON: nil, error: nil)
                        }
                    }
                )

            case .asyncTask(let taskRunner):
                taskRunner { [weak self] result in
                    guard let self, let invocationId else { return }
                    switch result {
                    case .success(let data):
                        self.sendCompletion(invocationId: invocationId, resultJSON: data, error: nil)
                    case .failure(let error):
                        self.sendCompletion(invocationId: invocationId, resultJSON: nil, error: error.localizedDescription)
                    }
                }
            }
        }

        private func sendStreamItem(invocationId: String, itemJSON: Data) {
            let idJSON = String(data: HubJSON.string(invocationId), encoding: .utf8) ?? "\"\""
            let itemStr = String(data: itemJSON, encoding: .utf8) ?? "null"
            let payload = "{\"type\":2,\"invocationId\":\(idJSON),\"item\":\(itemStr)}"
            sendSignalRJSON(Data(payload.utf8))
        }

        private func sendCompletion(invocationId: String, resultJSON: Data?, error: String?) {
            let idJSON = String(data: HubJSON.string(invocationId), encoding: .utf8) ?? "\"\""
            let payload: String
            if let error {
                let errJSON = String(data: HubJSON.string(error), encoding: .utf8) ?? "\"Error\""
                payload = "{\"type\":3,\"invocationId\":\(idJSON),\"error\":\(errJSON)}"
            } else if let resultJSON {
                let resStr = String(data: resultJSON, encoding: .utf8) ?? "null"
                payload = "{\"type\":3,\"invocationId\":\(idJSON),\"result\":\(resStr)}"
            } else {
                payload = "{\"type\":3,\"invocationId\":\(idJSON)}"
            }
            sendSignalRJSON(Data(payload.utf8))
        }

        private func sendSignalRJSON(_ jsonData: Data) {
            var framed = jsonData
            framed.append(SignalRServer.recordSeparator)
            sendPacket(framed)
        }
    }

    private let host: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.dictateit.macmicbroker.server")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    private let micHub: MicHub
    private let spmHub = SpmHub()
    private let pedalHub = PedalHub()
    private let dvrHub = DvrHub()

    private let sessionLock = NSLock()
    private var activeConnections: [ObjectIdentifier: HTTPConnectionHandler] = [:]
    private var wsSessions: [String: ClientSession] = [:]

    init(recorder: AudioRecorderService, host: String = "127.0.0.1", port: UInt16 = 5000) {
        self.micHub = MicHub(recorder: recorder)
        self.host = host
        self.port = port
    }

    func start() throws {
        // Bind specifically to 127.0.0.1 via POSIX socket so macOS AirPlay Receiver (*:5000) does not block startup.
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "socket() failed: \(String(cString: strerror(errno)))"
            ])
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) != 1 {
            Darwin.close(fd)
            throw NSError(domain: "SignalRServer", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid IPv4 host \(host)"
            ])
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let errCode = Int(errno)
            let errMsg = String(cString: strerror(errno))
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: errCode, userInfo: [
                NSLocalizedDescriptionKey: "bind(\(host):\(port)) failed: \(errMsg)"
            ])
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let errCode = Int(errno)
            let errMsg = String(cString: strerror(errno))
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: errCode, userInfo: [
                NSLocalizedDescriptionKey: "listen(\(host):\(port)) failed: \(errMsg)"
            ])
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = source
        source.resume()
        NSLog("SwiftMacMicBroker listening on http://%@:%d", host, port)
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1

        sessionLock.lock()
        let ws = Array(wsSessions.values)
        wsSessions.removeAll()
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        sessionLock.unlock()

        for s in ws {
            s.dispose()
            s.closeTransport()
        }
        for c in conns {
            c.close()
        }
    }

    // MARK: - Connection Routing

    private func acceptPendingConnections() {
        guard listenFD >= 0 else { return }
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                return
            }

            let handler = HTTPConnectionHandler(
                fileDescriptor: clientFD,
                queue: queue,
                onHTTPRequest: { [weak self] req, conn in
                    self?.handleHTTPRequest(req, on: conn)
                },
                onTransportClosed: { [weak self] conn in
                    guard let self else { return }
                    self.sessionLock.lock()
                    self.activeConnections.removeValue(forKey: ObjectIdentifier(conn))
                    self.sessionLock.unlock()
                }
            )
            sessionLock.lock()
            activeConnections[ObjectIdentifier(handler)] = handler
            sessionLock.unlock()
            handler.start()
        }
    }

    private func handleHTTPRequest(_ req: HTTPRequest, on conn: HTTPConnectionHandler) {
        var headers = Self.corsHeaders(for: req)

        if req.method == "OPTIONS" {
            conn.sendHTTPResponse(status: 204, statusText: "No Content", headers: headers, body: Data(), close: req.wantsClose)
            return
        }

        if req.path == "/" && req.method == "GET" {
            let status = ServerStatus(name: "SwiftMacMicBroker", architecture: "Arm64", status: "running")
            let body = HubJSON.encode(status)
            headers["Content-Type"] = "application/json; charset=utf-8"
            conn.sendHTTPResponse(status: 200, statusText: "OK", headers: headers, body: body, close: req.wantsClose)
            return
        }

        // Check negotiate endpoint: /<hub>/negotiate
        if req.path.hasSuffix("/negotiate") && req.method == "POST" {
            let hubPath = String(req.path.dropLast("/negotiate".count))
            guard hub(for: hubPath) != nil else {
                conn.sendHTTPResponse(status: 404, statusText: "Not Found", headers: headers, body: Data(), close: req.wantsClose)
                return
            }

            let connId = Self.generateToken()
            let negotiateVersion = Int(req.queryItems["negotiateVersion"] ?? "0") ?? 0
            let transports: [[String: Any]] = [
                ["transport": "WebSockets", "transferFormats": ["Text", "Binary"]]
            ]
            var payloadObj: [String: Any] = [
                "connectionId": connId,
                "availableTransports": transports
            ]
            if negotiateVersion >= 1 {
                payloadObj["negotiateVersion"] = 1
                payloadObj["connectionToken"] = connId
            }

            let body = (try? JSONSerialization.data(withJSONObject: payloadObj, options: [])) ?? Data("{}".utf8)
            headers["Content-Type"] = "application/json; charset=utf-8"
            conn.sendHTTPResponse(status: 200, statusText: "OK", headers: headers, body: body, close: req.wantsClose)
            return
        }

        // Check Hub endpoint: /michub, /spmhub, /pedalhub, /dvrhub
        if let targetHub = hub(for: req.path) {
            if req.isWebSocketUpgrade {
                let connId = req.queryItems["id"] ?? Self.generateToken()
                let session = ClientSession(
                    connectionId: connId,
                    hubPath: req.path,
                    hub: targetHub,
                    sendPacket: { [weak conn] data in
                        conn?.sendWebSocketText(data)
                    },
                    closeTransport: { [weak conn] in
                        conn?.close()
                    }
                )

                sessionLock.lock()
                wsSessions[connId] = session
                sessionLock.unlock()

                session.startKeepalive(on: queue)

                conn.upgradeToWebSocket(
                    request: req,
                    onMessage: { data in
                        session.handleIncomingData(data)
                    },
                    onClose: { [weak self] in
                        self?.sessionLock.lock()
                        self?.wsSessions.removeValue(forKey: connId)
                        self?.sessionLock.unlock()
                        session.dispose()
                    }
                )
                return
            }

            // Plain HTTP GET to hub without WebSocket upgrade
            headers["Content-Type"] = "text/plain"
            conn.sendHTTPResponse(
                status: 400,
                statusText: "Bad Request",
                headers: headers,
                body: Data("WebSocket connection required.".utf8),
                close: req.wantsClose
            )
            return
        }

        conn.sendHTTPResponse(status: 404, statusText: "Not Found", headers: headers, body: Data(), close: req.wantsClose)
    }

    private func hub(for path: String) -> SignalRHub? {
        switch path.lowercased() {
        case "/michub": return micHub
        case "/spmhub": return spmHub
        case "/pedalhub": return pedalHub
        case "/dvrhub": return dvrHub
        default: return nil
        }
    }

    static func corsHeaders(for req: HTTPRequest) -> [String: String] {
        let origin = req.headers["origin"] ?? "*"
        let reqHeaders = req.headers["access-control-request-headers"]
            ?? "Content-Type, x-requested-with, x-signalr-user-agent, Authorization"
        var h: [String: String] = [
            "Access-Control-Allow-Origin": origin,
            "Access-Control-Allow-Credentials": "true",
            "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
            "Access-Control-Allow-Headers": reqHeaders,
            "Vary": "Origin"
        ]
        if req.headers["access-control-request-private-network"] != nil {
            h["Access-Control-Allow-Private-Network"] = "true"
        }
        return h
    }

    private static func generateToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
