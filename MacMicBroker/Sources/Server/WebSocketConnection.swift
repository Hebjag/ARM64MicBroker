import CryptoKit
import Darwin
import Foundation

struct HTTPRequest {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data

    var isWebSocketUpgrade: Bool {
        (headers["upgrade"]?.lowercased() == "websocket") &&
        (headers["sec-websocket-key"] != nil)
    }

    var wantsClose: Bool {
        headers["connection"]?.lowercased().contains("close") == true
    }
}

final class HTTPConnectionHandler {
    private let fd: Int32
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var activeSourceCount = 0

    private var buffer = Data()
    private var outboundQueue: [(data: Data, offset: Int, completion: (() -> Void)?)] = []
    private var isWebSocket = false
    private var wsFragmentBuffer = Data()

    private let maxMessageSize = 64 * 1024 * 1024 // 64 MB, matching Arm64MicBroker
    private var onHTTPRequest: ((HTTPRequest, HTTPConnectionHandler) -> Void)?
    private var onWebSocketMessage: ((Data) -> Void)?
    private var onWSClosed: (() -> Void)?
    private var onTransportClosed: ((HTTPConnectionHandler) -> Void)?
    private var closed = false

    init(
        fileDescriptor: Int32,
        queue: DispatchQueue,
        onHTTPRequest: @escaping (HTTPRequest, HTTPConnectionHandler) -> Void,
        onTransportClosed: @escaping (HTTPConnectionHandler) -> Void
    ) {
        self.fd = fileDescriptor
        self.queue = queue
        self.onHTTPRequest = onHTTPRequest
        self.onTransportClosed = onTransportClosed

        // Prevent SIGPIPE when client disconnects mid-write
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    deinit {
        if readSource == nil && writeSource == nil && !closed {
            Darwin.close(fd)
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }

            let rSource = DispatchSource.makeReadSource(fileDescriptor: self.fd, queue: self.queue)
            rSource.setEventHandler { [weak self] in
                self?.handleReadable()
            }
            let fdToClose = self.fd
            rSource.setCancelHandler { [weak self] in
                if let self {
                    self.activeSourceCount -= 1
                    if self.activeSourceCount == 0 {
                        Darwin.close(fdToClose)
                    }
                } else {
                    Darwin.close(fdToClose)
                }
            }
            self.activeSourceCount += 1
            self.readSource = rSource
            rSource.resume()
        }
    }

    func upgradeToWebSocket(
        request: HTTPRequest,
        onMessage: @escaping (Data) -> Void,
        onClose: @escaping () -> Void
    ) {
        guard let key = request.headers["sec-websocket-key"] else {
            sendHTTPResponse(status: 400, statusText: "Bad Request", headers: [:], body: Data(), close: true)
            return
        }

        let accept = Self.webSocketAcceptKey(for: key)
        self.isWebSocket = true
        self.onWebSocketMessage = onMessage
        self.onWSClosed = onClose

        var response = "HTTP/1.1 101 Switching Protocols\r\n"
        response += "Upgrade: websocket\r\n"
        response += "Connection: Upgrade\r\n"
        response += "Sec-WebSocket-Accept: \(accept)\r\n"
        response += "\r\n"

        sendRaw(Data(response.utf8)) { [weak self] in
            self?.processWebSocketFrames()
        }
    }

    func sendWebSocketText(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.isWebSocket else { return }
            let frame = Self.makeWebSocketFrame(opcode: 0x1, payload: data)
            self.sendRaw(frame)
        }
    }

    func sendHTTPResponse(
        status: Int,
        statusText: String,
        headers: [String: String],
        body: Data,
        close: Bool = false
    ) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            var raw = "HTTP/1.1 \(status) \(statusText)\r\n"
            var allHeaders = headers
            allHeaders["Content-Length"] = "\(body.count)"
            if close {
                allHeaders["Connection"] = "close"
            }
            for (k, v) in allHeaders {
                raw += "\(k): \(v)\r\n"
            }
            raw += "\r\n"
            var payload = Data(raw.utf8)
            payload.append(body)
            self.sendRaw(payload) {
                if close {
                    self.close()
                }
            }
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            if self.isWebSocket {
                let closeFrame = Self.makeWebSocketFrame(opcode: 0x8, payload: Data())
                self.sendRaw(closeFrame) { [weak self] in
                    self?.notifyClosed()
                }
            } else {
                self.notifyClosed()
            }
        }
    }

    // MARK: - Socket I/O

    private func handleReadable() {
        guard !closed else { return }
        var chunk = [UInt8](repeating: 0, count: 65_536)

        while !closed {
            let n = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if n > 0 {
                buffer.append(chunk, count: n)
                if buffer.count > maxMessageSize + 65_536 {
                    notifyClosed()
                    return
                }
                if isWebSocket {
                    processWebSocketFrames()
                } else {
                    processHTTPRequests()
                }
            } else if n == 0 {
                notifyClosed()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                notifyClosed()
                return
            }
        }
    }

    private func sendRaw(_ data: Data, completion: (() -> Void)? = nil) {
        guard !closed else { return }
        if data.isEmpty {
            completion?()
            return
        }
        outboundQueue.append((data: data, offset: 0, completion: completion))
        flushOutbound()
    }

    private func handleWritable() {
        flushOutbound()
    }

    private func flushOutbound() {
        while !closed, !outboundQueue.isEmpty {
            let head = outboundQueue[0]
            let remaining = head.data.count - head.offset
            if remaining <= 0 {
                outboundQueue.removeFirst()
                head.completion?()
                continue
            }

            let written = head.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: head.offset), remaining)
            }

            if written > 0 {
                if written == remaining {
                    outboundQueue.removeFirst()
                    head.completion?()
                } else {
                    outboundQueue[0].offset += written
                }
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                ensureWriteSource()
                return
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                notifyClosed()
                return
            }
        }

        if outboundQueue.isEmpty, let wSource = writeSource {
            writeSource = nil
            wSource.cancel()
        }
    }

    private func ensureWriteSource() {
        guard writeSource == nil, !closed else { return }
        let wSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        wSource.setEventHandler { [weak self] in
            self?.handleWritable()
        }
        let fdToClose = fd
        wSource.setCancelHandler { [weak self] in
            if let self {
                self.activeSourceCount -= 1
                if self.activeSourceCount == 0 {
                    Darwin.close(fdToClose)
                }
            } else {
                Darwin.close(fdToClose)
            }
        }
        activeSourceCount += 1
        writeSource = wSource
        wSource.resume()
    }

    // MARK: - HTTP & WebSocket Framing

    private func processHTTPRequests() {
        while !isWebSocket && !closed {
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return
            }
            let headerData = buffer[..<headerEnd.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                notifyClosed()
                return
            }

            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                notifyClosed()
                return
            }
            let parts = requestLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2 else {
                notifyClosed()
                return
            }

            let method = String(parts[0]).uppercased()
            let rawTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            let bodyStart = headerEnd.upperBound
            let body: Data
            let totalConsumedEnd: Int

            if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                guard let decoded = parseChunkedBody(startingAt: bodyStart) else {
                    return
                }
                body = decoded.body
                totalConsumedEnd = decoded.endOffset
            } else if let lenStr = headers["content-length"], let contentLength = Int(lenStr), contentLength > 0 {
                let neededEnd = bodyStart + contentLength
                guard buffer.count >= neededEnd else {
                    return
                }
                body = Data(buffer[bodyStart..<neededEnd])
                totalConsumedEnd = neededEnd
            } else {
                body = Data()
                totalConsumedEnd = bodyStart
            }

            buffer = Data(buffer[totalConsumedEnd...])

            let (path, queryItems) = Self.splitPathAndQuery(rawTarget)
            let req = HTTPRequest(
                method: method,
                path: path,
                queryItems: queryItems,
                headers: headers,
                body: body
            )
            onHTTPRequest?(req, self)
        }
    }

    private func parseChunkedBody(startingAt start: Int) -> (body: Data, endOffset: Int)? {
        var cursor = start
        var assembled = Data()
        let crlf = Data("\r\n".utf8)

        while true {
            guard let lineRange = buffer.range(of: crlf, in: cursor..<buffer.count) else {
                return nil
            }
            guard let sizeLine = String(data: buffer[cursor..<lineRange.lowerBound], encoding: .ascii) else {
                return nil
            }
            let hexPart = sizeLine.split(separator: ";").first.map(String.init) ?? sizeLine
            guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16) else {
                return nil
            }
            cursor = lineRange.upperBound
            if chunkSize == 0 {
                guard buffer.count >= cursor + 2 else { return nil }
                return (assembled, cursor + 2)
            }
            guard buffer.count >= cursor + chunkSize + 2 else {
                return nil
            }
            assembled.append(buffer[cursor..<(cursor + chunkSize)])
            cursor += chunkSize + 2
        }
    }

    private func processWebSocketFrames() {
        while !closed {
            guard buffer.count >= 2 else { return }

            let b0 = buffer[0]
            let b1 = buffer[1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            var headerLen = 2

            if payloadLen == 126 {
                guard buffer.count >= 4 else { return }
                payloadLen = (UInt64(buffer[2]) << 8) | UInt64(buffer[3])
                headerLen = 4
            } else if payloadLen == 127 {
                guard buffer.count >= 10 else { return }
                var len: UInt64 = 0
                for i in 0..<8 {
                    len = (len << 8) | UInt64(buffer[2 + i])
                }
                payloadLen = len
                headerLen = 10
            }

            if payloadLen > UInt64(maxMessageSize) {
                notifyClosed()
                return
            }

            let maskLen = masked ? 4 : 0
            let totalFrameLen = headerLen + maskLen + Int(payloadLen)
            guard buffer.count >= totalFrameLen else { return }

            var payload = Data(buffer[(headerLen + maskLen)..<totalFrameLen])
            if masked {
                let mask = [
                    buffer[headerLen],
                    buffer[headerLen + 1],
                    buffer[headerLen + 2],
                    buffer[headerLen + 3]
                ]
                for i in 0..<payload.count {
                    payload[i] ^= mask[i & 3]
                }
            }

            buffer = Data(buffer[totalFrameLen...])

            switch opcode {
            case 0x8: // Close
                let closeFrame = Self.makeWebSocketFrame(opcode: 0x8, payload: Data())
                sendRaw(closeFrame) { [weak self] in
                    self?.notifyClosed()
                }
                return

            case 0x9: // Ping
                let pong = Self.makeWebSocketFrame(opcode: 0xA, payload: payload)
                sendRaw(pong)

            case 0xA: // Pong
                break

            case 0x1, 0x2: // Text or Binary
                if fin {
                    onWebSocketMessage?(payload)
                } else {
                    wsFragmentBuffer = payload
                }

            case 0x0: // Continuation
                wsFragmentBuffer.append(payload)
                if wsFragmentBuffer.count > maxMessageSize {
                    notifyClosed()
                    return
                }
                if fin {
                    let assembled = wsFragmentBuffer
                    wsFragmentBuffer.removeAll()
                    onWebSocketMessage?(assembled)
                }

            default:
                break
            }
        }
    }

    private func notifyClosed() {
        guard !closed else { return }
        closed = true
        outboundQueue.removeAll()

        if let wSource = writeSource {
            writeSource = nil
            wSource.cancel()
        }
        if let rSource = readSource {
            readSource = nil
            rSource.cancel()
        } else if activeSourceCount == 0 {
            Darwin.close(fd)
        }

        let wsCb = onWSClosed
        onWSClosed = nil
        wsCb?()
        let transportCb = onTransportClosed
        onTransportClosed = nil
        transportCb?(self)
    }

    private static func makeWebSocketFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65_535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    private static func webSocketAcceptKey(for key: String) -> String {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        return Data(digest).base64EncodedString()
    }

    private static func splitPathAndQuery(_ rawTarget: String) -> (String, [String: String]) {
        let components = rawTarget.split(separator: "?", maxSplits: 1)
        var path = String(components[0])
        if path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        var query: [String: String] = [:]
        if components.count == 2 {
            for pair in components[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let v = kv.count == 2 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[k] = v
            }
        }
        return (path, query)
    }
}
