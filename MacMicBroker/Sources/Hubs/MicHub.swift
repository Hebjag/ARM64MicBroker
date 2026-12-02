import Foundation

enum HubInvocationOutcome {
    case void
    case json(Data)
    case stream(VolumeSubscription)
    case asyncTask((@escaping (Result<Data?, Error>) -> Void) -> Void)
    case error(String)
}

protocol SignalRHub {
    func onConnected(connectionId: String)
    func onDisconnected(connectionId: String)
    func invoke(target: String, arguments: [Any], connectionId: String) -> HubInvocationOutcome
}

enum HubJSON {
    private static let encoder = JSONEncoder()

    static func encode<T: Encodable>(_ value: T) -> Data {
        (try? encoder.encode(value)) ?? Data("null".utf8)
    }

    static func bool(_ value: Bool) -> Data {
        Data((value ? "true" : "false").utf8)
    }

    static func int(_ value: Int) -> Data {
        Data("\(value)".utf8)
    }

    static func string(_ value: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: [value], options: []))
            .flatMap { data -> Data? in
                guard var s = String(data: data, encoding: .utf8), s.count >= 2 else { return nil }
                s.removeFirst()
                s.removeLast()
                return Data(s.utf8)
            } ?? Data("\"\"".utf8)
    }

    static func emptyArray() -> Data {
        Data("[]".utf8)
    }

    static func nullData() -> Data {
        Data("null".utf8)
    }

    static func argInt(_ args: [Any], at idx: Int, default defaultVal: Int = 0) -> Int {
        guard idx < args.count else { return defaultVal }
        if let v = args[idx] as? Int { return v }
        if let v = args[idx] as? Double { return Int(v) }
        if let v = args[idx] as? NSNumber { return v.intValue }
        if let s = args[idx] as? String, let v = Int(s) { return v }
        return defaultVal
    }

    static func argBool(_ args: [Any], at idx: Int, default defaultVal: Bool = false) -> Bool {
        guard idx < args.count else { return defaultVal }
        if let v = args[idx] as? Bool { return v }
        if let v = args[idx] as? NSNumber { return v.boolValue }
        if let s = args[idx] as? String { return (s as NSString).boolValue }
        return defaultVal
    }

    static func argString(_ args: [Any], at idx: Int, default defaultVal: String = "") -> String {
        guard idx < args.count else { return defaultVal }
        if let v = args[idx] as? String { return v }
        return defaultVal
    }

    static func argAudioFile(_ args: [Any], at idx: Int) -> AudioFile? {
        guard idx < args.count, let dict = args[idx] as? [String: Any] else { return nil }
        return AudioFile.fromDictionary(dict)
    }
}

final class MicHub: SignalRHub {
    private let recorder: AudioRecorderService
    private let stateLock = NSLock()
    private var lastConnectionId: String?

    init(recorder: AudioRecorderService) {
        self.recorder = recorder
    }

    func onConnected(connectionId: String) {
        stateLock.lock()
        lastConnectionId = connectionId
        stateLock.unlock()
        NSLog("MicHub: client connected (%@)", connectionId)
    }

    func onDisconnected(connectionId: String) {
        NSLog("MicHub: client disconnected (%@)", connectionId)
    }

    func invoke(target: String, arguments: [Any], connectionId: String) -> HubInvocationOutcome {
        switch target.lowercased() {
        case "clearconnections":
            stateLock.lock()
            lastConnectionId = nil
            stateLock.unlock()
            return .void

        case "getmicconnectionid":
            stateLock.lock()
            let id = lastConnectionId ?? connectionId
            stateLock.unlock()
            return .json(HubJSON.string(id))

        case "getrecordingdevices":
            return .json(HubJSON.encode(recorder.getRecordingDevices()))

        case "setrecordingdevice":
            let deviceId = HubJSON.argInt(arguments, at: 0)
            recorder.setRecordingDevice(deviceId)
            return .void

        case "beginrecording":
            let deviceId = HubJSON.argInt(arguments, at: 0)
            let isOverwrite = HubJSON.argBool(arguments, at: 1)
            do {
                let sub = try recorder.beginRecording(deviceId: deviceId, isOverwrite: isOverwrite)
                return .stream(sub)
            } catch {
                return .error(error.localizedDescription)
            }

        case "stoprecording":
            recorder.stopRecording()
            return .void

        case "getchannel":
            return .stream(recorder.getChannel())

        case "isrecording":
            return .json(HubJSON.bool(recorder.isRecording))

        case "setoverwrite":
            let mode = HubJSON.argBool(arguments, at: 0)
            recorder.isOverwrite = mode
            return .void

        case "isoverwrite":
            return .json(HubJSON.bool(recorder.isOverwrite))

        case "getlength":
            return .json(HubJSON.int(recorder.getLength()))

        case "getposition":
            return .json(HubJSON.int(recorder.getPosition()))

        case "setposition":
            let position = HubJSON.argInt(arguments, at: 0)
            recorder.setPosition(position)
            return .void

        case "getnextchunk":
            return .json(HubJSON.encode(recorder.getNextChunk()))

        case "getfullrecord":
            return .json(HubJSON.encode(recorder.getFullRecord()))

        case "setaudio":
            let audio = HubJSON.argAudioFile(arguments, at: 0)
            recorder.setAudio(audio)
            return .void

        case "getsha1":
            return .json(HubJSON.string(recorder.getSha1()))

        case "clearcache":
            recorder.clearCache()
            return .void

        case "setspeechmikerecording":
            // No SpeechMike hardware on Mac laptop replacement; no-op for compatibility.
            return .void

        case "setaudioname":
            recorder.audioKey = HubJSON.argString(arguments, at: 0)
            return .void

        case "setaudiowithname":
            let audio = HubJSON.argAudioFile(arguments, at: 0)
            let name = HubJSON.argString(arguments, at: 1)
            recorder.audioKey = name
            recorder.setAudio(audio)
            recorder.saveRamAudio(name, audio: audio)
            return .void

        case "setaudiocache":
            let name = HubJSON.argString(arguments, at: 0)
            recorder.audioKey = name
            recorder.saveRamAudio(name)
            recorder.saveLocalAudio(name)
            return .void

        case "getlocalaudiolength":
            let name = HubJSON.argString(arguments, at: 0)
            return .json(HubJSON.int(recorder.getLocalAudioLength(name)))

        case "getramaudiolength":
            let name = HubJSON.argString(arguments, at: 0)
            return .json(HubJSON.int(recorder.getRamAudioLength(name)))

        case "getramaudio":
            let name = HubJSON.argString(arguments, at: 0)
            if let file = recorder.getRamAudio(name) {
                return .json(HubJSON.encode(file))
            }
            return .json(HubJSON.nullData())

        case "getstoredaudio":
            let name = HubJSON.argString(arguments, at: 0)
            if let file = recorder.getStoredAudio(name) {
                return .json(HubJSON.encode(file))
            }
            return .json(HubJSON.nullData())

        case "deletestoredaudio":
            let name = HubJSON.argString(arguments, at: 0)
            recorder.deleteStoredAudio(name)
            return .void

        case "emergencystorewithlength":
            let urlStr = HubJSON.argString(arguments, at: 0)
            let authToken = HubJSON.argString(arguments, at: 1)
            let file = recorder.getFullRecord()
            guard !file.data.isEmpty,
                  !urlStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let url = URL(string: urlStr) else {
                return .void
            }
            return .asyncTask { completion in
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
                if !authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                req.httpBody = file.data
                URLSession.shared.dataTask(with: req) { _, _, error in
                    if let error {
                        completion(.failure(error))
                    } else {
                        completion(.success(nil))
                    }
                }.resume()
            }

        default:
            return .error("Method '\(target)' does not exist on MicHub.")
        }
    }
}
