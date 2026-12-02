import Foundation

@main
struct SmokeTest {
    static func main() async throws {
        print("=== 1. Testing OpusCodec + OggOpus roundtrip ===")
        let codec = try OpusCodec()
        var pcm = [Int16](repeating: 0, count: OpusCodec.frameSamples)
        var frames: [Data] = []
        for f in 0..<10 { // 10 frames = 200 ms
            for i in 0..<OpusCodec.frameSamples {
                let sampleIdx = f * OpusCodec.frameSamples + i
                pcm[i] = Int16(sin(Double(sampleIdx) * 2.0 * .pi * 440.0 / 48_000.0) * 12_000.0)
            }
            guard let pkt = codec.encodeFrame(pcm) else {
                fatalError("Failed to encode frame \(f)")
            }
            frames.append(pkt)
        }

        let ogg = OggOpus.mux(frames: frames, preSkip: codec.encoderPreSkip)
        assert(ogg.starts(with: Data("OggS".utf8)), "Expected OggS magic")
        let estMs = OggOpus.estimateDurationMs(ogg)
        print("Muxed Ogg/Opus bytes: \(ogg.count), estimated duration: \(estMs) ms")
        assert(estMs == 200, "Expected 200 ms, got \(estMs)")

        guard let demuxed = OggOpus.demux(ogg) else {
            fatalError("Failed to demux Ogg/Opus")
        }
        assert(demuxed.packets.count == 10, "Expected 10 packets, got \(demuxed.packets.count)")

        print("=== 2. Starting SignalRServer on 127.0.0.1:5000 ===")
        let recorder = try AudioRecorderService()
        let server = SignalRServer(recorder: recorder, host: "127.0.0.1", port: 5000)
        try server.start()
        defer { server.stop() }

        // Test GET /
        let rootURL = URL(string: "http://127.0.0.1:5000/")!
        let (rootData, rootResp) = try await URLSession.shared.data(from: rootURL)
        let httpRoot = rootResp as! HTTPURLResponse
        assert(httpRoot.statusCode == 200, "GET / status \(httpRoot.statusCode)")
        let rootJSON = try JSONSerialization.jsonObject(with: rootData) as! [String: Any]
        assert((rootJSON["status"] as? String) == "running")
        print("GET / passed:", rootJSON)

        // Test CORS OPTIONS
        var optReq = URLRequest(url: URL(string: "http://127.0.0.1:5000/michub/negotiate?negotiateVersion=1")!)
        optReq.httpMethod = "OPTIONS"
        optReq.setValue("https://app.dictateit.com", forHTTPHeaderField: "Origin")
        optReq.setValue("true", forHTTPHeaderField: "Access-Control-Request-Private-Network")
        let (_, optResp) = try await URLSession.shared.data(for: optReq)
        let httpOpt = optResp as! HTTPURLResponse
        assert(httpOpt.statusCode == 204)
        assert(httpOpt.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "https://app.dictateit.com")
        assert(httpOpt.value(forHTTPHeaderField: "Access-Control-Allow-Private-Network") == "true")
        print("OPTIONS CORS + Private-Network passed")

        // Test POST /michub/negotiate
        var negReq = URLRequest(url: URL(string: "http://127.0.0.1:5000/michub/negotiate?negotiateVersion=1")!)
        negReq.httpMethod = "POST"
        negReq.setValue("https://app.dictateit.com", forHTTPHeaderField: "Origin")
        let (negData, negResp) = try await URLSession.shared.data(for: negReq)
        let httpNeg = negResp as! HTTPURLResponse
        assert(httpNeg.statusCode == 200)
        let negJSON = try JSONSerialization.jsonObject(with: negData) as! [String: Any]
        let connToken = negJSON["connectionToken"] as! String
        print("Negotiate passed, token:", connToken)

        // Test WebSocket + SignalR JSON protocol on /michub
        let wsURL = URL(string: "ws://127.0.0.1:5000/michub?id=\(connToken)")!
        let wsTask = URLSession.shared.webSocketTask(with: wsURL)
        wsTask.resume()

        func sendSignalR(_ obj: [String: Any]) async throws {
            let d = try JSONSerialization.data(withJSONObject: obj)
            var s = String(data: d, encoding: .utf8)!
            s.append("\u{1e}")
            try await wsTask.send(.string(s))
        }

        func receiveSignalR() async throws -> [String: Any] {
            while true {
                let msg = try await wsTask.receive()
                let text: String
                switch msg {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                @unknown default: continue
                }
                let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{1e}"))
                if trimmed.isEmpty { continue }
                let json = try JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as! [String: Any]
                if (json["type"] as? Int) == 6 { continue } // ignore ping
                return json
            }
        }

        // Handshake
        try await sendSignalR(["protocol": "json", "version": 1])
        let hs = try await receiveSignalR()
        assert(hs.isEmpty, "Expected empty handshake response, got \(hs)")
        print("SignalR handshake passed")

        // Invoke GetMicConnectionId
        try await sendSignalR(["type": 1, "invocationId": "1", "target": "GetMicConnectionId", "arguments": []])
        let connIdResp = try await receiveSignalR()
        assert((connIdResp["result"] as? String) == connToken)

        // Invoke SetAudio with Ogg/Opus
        let audioObj: [String: Any] = ["length": 200, "data": ogg.base64EncodedString()]
        try await sendSignalR(["type": 1, "invocationId": "2", "target": "SetAudio", "arguments": [audioObj]])
        let setResp = try await receiveSignalR()
        assert(setResp["error"] == nil)

        // Invoke GetLength
        try await sendSignalR(["type": 1, "invocationId": "3", "target": "GetLength", "arguments": []])
        let lenResp = try await receiveSignalR()
        let lenMs = lenResp["result"] as! Int
        print("After SetAudio, GetLength =", lenMs, "ms")
        assert(lenMs >= 160 && lenMs <= 200, "Unexpected length \(lenMs)")

        // Invoke GetSha1
        try await sendSignalR(["type": 1, "invocationId": "4", "target": "GetSha1", "arguments": []])
        let shaResp = try await receiveSignalR()
        let sha1 = shaResp["result"] as! String
        assert(sha1.count == 40)
        print("GetSha1 =", sha1)

        // Invoke GetNextChunk
        try await sendSignalR(["type": 1, "invocationId": "5", "target": "GetNextChunk", "arguments": []])
        let chunkResp = try await receiveSignalR()
        let chunk = chunkResp["result"] as! [String: Any]
        let chunkFrames = chunk["frames"] as! [String]
        assert(!chunkFrames.isEmpty)
        print("GetNextChunk frames count =", chunkFrames.count)

        // Invoke SetAudioCache + GetLocalAudioLength + GetRamAudioLength + DeleteStoredAudio
        try await sendSignalR(["type": 1, "invocationId": "6", "target": "SetAudioCache", "arguments": ["smoke_test_key"]])
        _ = try await receiveSignalR()

        try await sendSignalR(["type": 1, "invocationId": "7", "target": "GetLocalAudioLength", "arguments": ["smoke_test_key"]])
        let localLen = (try await receiveSignalR())["result"] as! Int
        assert(localLen > 0)
        print("GetLocalAudioLength =", localLen)

        try await sendSignalR(["type": 1, "invocationId": "8", "target": "GetRamAudioLength", "arguments": ["smoke_test_key"]])
        let ramLen = (try await receiveSignalR())["result"] as! Int
        assert(ramLen > 0)
        print("GetRamAudioLength =", ramLen)

        try await sendSignalR(["type": 1, "invocationId": "9", "target": "DeleteStoredAudio", "arguments": ["smoke_test_key"]])
        _ = try await receiveSignalR()

        try await sendSignalR(["type": 1, "invocationId": "10", "target": "ClearCache", "arguments": []])
        _ = try await receiveSignalR()

        wsTask.cancel(with: .normalClosure, reason: nil)

        // Test StubHub /dvrhub
        let dvrURL = URL(string: "ws://127.0.0.1:5000/dvrhub")!
        let dvrWS = URLSession.shared.webSocketTask(with: dvrURL)
        dvrWS.resume()
        let dvrHs = Data("{\"protocol\":\"json\",\"version\":1}\u{1e}".utf8)
        try await dvrWS.send(.string(String(data: dvrHs, encoding: .utf8)!))
        _ = try await dvrWS.receive()
        let dvrInv = Data("{\"type\":1,\"invocationId\":\"d1\",\"target\":\"GetConnectedDevices\",\"arguments\":[]}\u{1e}".utf8)
        try await dvrWS.send(.string(String(data: dvrInv, encoding: .utf8)!))
        let dvrMsg = try await dvrWS.receive()
        if case .string(let s) = dvrMsg {
            assert(s.contains("\"result\":[]"))
            print("StubHub /dvrhub passed:", s.trimmingCharacters(in: CharacterSet(charactersIn: "\u{1e}")))
        }
        dvrWS.cancel(with: .normalClosure, reason: nil)

        print("=== ALL SMOKE TESTS PASSED ===")
    }
}
