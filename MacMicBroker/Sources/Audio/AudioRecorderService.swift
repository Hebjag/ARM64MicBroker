import AVFoundation
import AudioToolbox
import CoreAudio
import CryptoKit
import Foundation

/// Thread-safe bounded drop-oldest subscriber stream for VolumeDto updates.
final class VolumeSubscription {
    private let lock = NSLock()
    private var buffer: [VolumeDto] = []
    private var completed = false
    private let capacity: Int
    private var onItem: ((VolumeDto) -> Void)?
    private var onComplete: (() -> Void)?

    init(capacity: Int = 64) {
        self.capacity = capacity
    }

    func start(onItem: @escaping (VolumeDto) -> Void, onComplete: @escaping () -> Void) {
        var pending: [VolumeDto] = []
        var alreadyCompleted = false
        lock.lock()
        self.onItem = onItem
        self.onComplete = onComplete
        pending = buffer
        buffer.removeAll()
        alreadyCompleted = completed
        lock.unlock()

        for item in pending {
            onItem(item)
        }
        if alreadyCompleted {
            onComplete()
        }
    }

    func push(_ dto: VolumeDto) {
        var handler: ((VolumeDto) -> Void)?
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        if let onItem {
            handler = onItem
        } else {
            if buffer.count >= capacity {
                buffer.removeFirst()
            }
            buffer.append(dto)
        }
        lock.unlock()

        handler?(dto)
    }

    func finish() {
        var completeHandler: (() -> Void)?
        lock.lock()
        if !completed {
            completed = true
            completeHandler = onComplete
            onItem = nil
            onComplete = nil
        }
        lock.unlock()
        completeHandler?()
    }
}

final class AudioRecorderService {
    static let sampleRate = 48_000
    static let channels = 1
    static let frameSizeMs = 20
    static let frameSamples = sampleRate * frameSizeMs / 1000 // 960

    private struct CoreAudioInputDevice {
        let deviceID: AudioDeviceID
        let name: String
        let uid: String
        let guid: String
        let channels: Int
        let isDefault: Bool
    }

    private let lock = NSLock()
    private var frames: [Data] = []
    private var ramStorage: [String: AudioFile] = [:]
    private let localStorageDir: URL
    private let codec: OpusCodec

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat
    private var pcmCarryover: [Int16] = []

    private var positionFrames = 0
    private var lastChunkFrame = 0
    private var _isRecording = false
    private var _isOverwrite = false
    private var currentDeviceId: Int?
    private var _audioKey: String?

    private var activeSubscriptions: [VolumeSubscription] = []
    var onRecordingStateChanged: ((Bool) -> Void)?

    init() throws {
        self.codec = try OpusCodec()
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(Self.sampleRate),
            channels: AVAudioChannelCount(Self.channels),
            interleaved: true
        ) else {
            throw NSError(domain: "AudioRecorderService", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create 48kHz mono Int16 AVAudioFormat"
            ])
        }
        self.targetFormat = fmt

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.localStorageDir = appSupport
            .appendingPathComponent("Dictate IT Device", isDirectory: true)
            .appendingPathComponent("MacAudioCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: localStorageDir, withIntermediateDirectories: true)
    }

    deinit {
        stopRecording()
    }

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRecording
    }

    var isOverwrite: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isOverwrite
        }
        set {
            lock.lock()
            _isOverwrite = newValue
            lock.unlock()
        }
    }

    var audioKey: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _audioKey
        }
        set {
            lock.lock()
            _audioKey = newValue
            lock.unlock()
        }
    }

    func getRecordingDevices() -> [RecordingDevice] {
        enumerateInputDevices().enumerated().map { idx, dev in
            RecordingDevice(id: idx, name: dev.name, guid: dev.guid, channels: dev.channels)
        }
    }

    func setRecordingDevice(_ deviceId: Int) {
        lock.lock()
        let shouldStop = _isRecording && currentDeviceId != deviceId
        if shouldStop {
            stopRecordingLocked()
        }
        currentDeviceId = deviceId
        lock.unlock()

        if shouldStop {
            notifyStateChanged(false)
        }
    }

    func beginRecording(deviceId: Int, isOverwrite: Bool) throws -> VolumeSubscription {
        ensureMicrophonePermission()

        let devices = enumerateInputDevices()
        guard !devices.isEmpty else {
            throw NSError(domain: "AudioRecorderService", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "No audio recording devices found."
            ])
        }

        let safeIndex = (deviceId >= 0 && deviceId < devices.count) ? deviceId : 0
        let selectedDevice = devices[safeIndex]

        lock.lock()
        if _isRecording {
            stopRecordingLocked()
        }
        currentDeviceId = safeIndex
        _isOverwrite = isOverwrite
        pcmCarryover.removeAll(keepingCapacity: true)
        codec.resetEncoder()

        let subscription = VolumeSubscription(capacity: 64)
        activeSubscriptions = [subscription]

        do {
            let newEngine = AVAudioEngine()
            let inputNode = newEngine.inputNode
            if let audioUnit = inputNode.audioUnit {
                var devID = selectedDevice.deviceID
                let status = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if status != noErr {
                    NSLog("SwiftMacMicBroker: AudioUnitSetProperty CurrentDevice failed (%d), continuing with default", status)
                }
            }

            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw NSError(domain: "AudioRecorderService", code: -3, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid input audio format on device '\(selectedDevice.name)'."
                ])
            }

            guard let conv = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw NSError(domain: "AudioRecorderService", code: -4, userInfo: [
                    NSLocalizedDescriptionKey: "Could not initialize audio converter from \(inputFormat) to 48kHz mono Int16."
                ])
            }

            converter = conv
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                self?.handleInputBuffer(buffer)
            }

            newEngine.prepare()
            try newEngine.start()

            engine = newEngine
            _isRecording = true
            lock.unlock()

            notifyStateChanged(true)
            return subscription
        } catch {
            activeSubscriptions.forEach { $0.finish() }
            activeSubscriptions.removeAll()
            engine = nil
            converter = nil
            _isRecording = false
            lock.unlock()
            throw error
        }
    }

    func getChannel() -> VolumeSubscription {
        lock.lock()
        defer { lock.unlock() }
        let sub = VolumeSubscription(capacity: 64)
        if _isRecording {
            activeSubscriptions.append(sub)
        } else {
            sub.finish()
        }
        return sub
    }

    func stopRecording() {
        lock.lock()
        let wasRecording = _isRecording
        stopRecordingLocked()
        lock.unlock()

        if wasRecording {
            notifyStateChanged(false)
        }
    }

    func getLength() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return frames.count * Self.frameSizeMs
    }

    func getPosition() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return positionFrames * Self.frameSizeMs
    }

    func setPosition(_ positionMs: Int) {
        lock.lock()
        defer { lock.unlock() }
        if _isRecording {
            return
        }
        let frame = max(0, positionMs / Self.frameSizeMs)
        positionFrames = min(frame, frames.count)
    }

    func getNextChunk() -> AudioChunk {
        lock.lock()
        defer { lock.unlock() }
        let start = lastChunkFrame
        let end = frames.count
        let chunkFrames = start < end ? Array(frames[start..<end]) : []
        lastChunkFrame = end
        return AudioChunk(
            startPosition: start * Self.frameSizeMs,
            endPosition: end * Self.frameSizeMs,
            frames: chunkFrames
        )
    }

    func getFullRecord() -> AudioFile {
        lock.lock()
        let snapshot = frames
        let preSkip = codec.encoderPreSkip
        lock.unlock()

        let oggData = OggOpus.mux(frames: snapshot, preSkip: preSkip)
        return AudioFile(length: snapshot.count * Self.frameSizeMs, data: oggData)
    }

    func setAudio(_ audio: AudioFile?) {
        guard let audio, !audio.data.isEmpty else {
            clearCache()
            return
        }

        guard let demuxed = OggOpus.demux(audio.data) else {
            clearCache()
            return
        }

        let newFrames: [Data]
        if demuxed.channels == 1 && demuxed.packets.allSatisfy({ OggOpus.packetSampleCount($0) == Self.frameSamples }) {
            newFrames = demuxed.packets
        } else {
            guard let tempCodec = try? OpusCodec() else {
                return
            }

            var pcmBuffer = tempCodec.decodeStream(demuxed.packets, channels: demuxed.channels)
            let trim = max(0, min(demuxed.preSkip, pcmBuffer.count))
            if trim > 0 {
                pcmBuffer.removeFirst(trim)
            }

            var reencoded: [Data] = []
            var offset = 0
            while offset + Self.frameSamples <= pcmBuffer.count {
                let slice = Array(pcmBuffer[offset..<(offset + Self.frameSamples)])
                offset += Self.frameSamples
                if let encoded = tempCodec.encodeFrame(slice) {
                    reencoded.append(encoded)
                }
            }
            newFrames = reencoded
        }

        lock.lock()
        frames = newFrames
        positionFrames = frames.count
        lastChunkFrame = 0
        lock.unlock()
    }

    func getSha1() -> String {
        lock.lock()
        let snapshot = frames
        lock.unlock()

        var hasher = Insecure.SHA1()
        for frame in snapshot {
            hasher.update(data: frame)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func clearCache() {
        lock.lock()
        frames.removeAll()
        pcmCarryover.removeAll()
        positionFrames = 0
        lastChunkFrame = 0
        lock.unlock()
    }

    func saveRamAudio(_ audioName: String, audio: AudioFile? = nil) {
        let file = audio ?? getFullRecord()
        lock.lock()
        ramStorage[audioName] = file
        lock.unlock()
    }

    func getRamAudioLength(_ audioName: String) -> Int {
        lock.lock()
        let len = ramStorage[audioName]?.length ?? 0
        lock.unlock()
        return len
    }

    func getRamAudio(_ audioName: String) -> AudioFile? {
        lock.lock()
        let file = ramStorage[audioName]
        lock.unlock()
        return file
    }

    func saveLocalAudio(_ audioName: String) {
        let file = getFullRecord()
        let path = safeAudioPath(audioName)
        try? file.data.write(to: path, options: .atomic)
    }

    func getLocalAudioLength(_ audioName: String) -> Int {
        let path = safeAudioPath(audioName)
        guard let data = try? Data(contentsOf: path) else { return 0 }
        return OggOpus.estimateDurationMs(data)
    }

    func getStoredAudio(_ audioName: String) -> AudioFile? {
        let path = safeAudioPath(audioName)
        guard let data = try? Data(contentsOf: path) else { return nil }
        return AudioFile(length: OggOpus.estimateDurationMs(data), data: data)
    }

    func deleteStoredAudio(_ audioName: String) {
        let path = safeAudioPath(audioName)
        try? FileManager.default.removeItem(at: path)
        lock.lock()
        ramStorage.removeValue(forKey: audioName)
        lock.unlock()
    }

    // MARK: - Private Audio Pipeline

    private func stopRecordingLocked() {
        let currentEngine = engine
        let subs = activeSubscriptions
        _isRecording = false
        engine = nil
        converter = nil
        activeSubscriptions.removeAll()

        if let currentEngine {
            currentEngine.inputNode.removeTap(onBus: 0)
            currentEngine.stop()
        }
        for sub in subs {
            sub.finish()
        }
    }

    private func handleInputBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        lock.lock()
        guard _isRecording, let conv = converter else {
            lock.unlock()
            return
        }

        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outFrameCap = max(AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 64, 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrameCap) else {
            lock.unlock()
            return
        }

        var error: NSError?
        var providedInput = false
        let status = conv.convert(to: outBuffer, error: &error) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, outBuffer.frameLength > 0,
              let channelData = outBuffer.int16ChannelData else {
            lock.unlock()
            return
        }

        let count = Int(outBuffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))

        var maxAbs: Int32 = 0
        for s in samples {
            let a = abs(Int32(s))
            if a > maxAbs { maxAbs = a }
        }
        let volume = Int((Double(maxAbs) / 32768.0 * 100.0).rounded())

        pcmCarryover.append(contentsOf: samples)
        while pcmCarryover.count >= Self.frameSamples {
            let framePcm = Array(pcmCarryover.prefix(Self.frameSamples))
            pcmCarryover.removeFirst(Self.frameSamples)

            if let encoded = codec.encodeFrame(framePcm) {
                if _isOverwrite && positionFrames < frames.count {
                    frames[positionFrames] = encoded
                } else if positionFrames < frames.count {
                    frames.insert(encoded, at: positionFrames)
                } else {
                    frames.append(encoded)
                }
                positionFrames += 1
            }
        }

        let dto = VolumeDto(
            volume: volume,
            length: frames.count * Self.frameSizeMs,
            position: positionFrames * Self.frameSizeMs,
            isRecording: true,
            isSpeechmike: false
        )
        let subs = activeSubscriptions
        lock.unlock()

        for sub in subs {
            sub.push(dto)
        }
    }

    private func notifyStateChanged(_ recording: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onRecordingStateChanged?(recording)
        }
    }

    private func safeAudioPath(_ audioName: String) -> URL {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = audioName.components(separatedBy: invalid).joined()
        let safeName = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "audio" : cleaned
        return localStorageDir.appendingPathComponent(safeName + ".opus")
    }

    private func ensureMicrophonePermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 15)
        }
    }

    // MARK: - CoreAudio Enumeration

    private func enumerateInputDevices() -> [CoreAudioInputDevice] {
        var defaultDeviceID: AudioDeviceID = 0
        var defaultProp = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultProp,
            0,
            nil,
            &defaultSize,
            &defaultDeviceID
        )

        var devicesProp = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesProp,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let getStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesProp,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard getStatus == noErr else { return [] }

        var results: [CoreAudioInputDevice] = []
        for id in deviceIDs {
            let inputChannels = getInputChannelCount(deviceID: id)
            guard inputChannels > 0 else { continue }

            let name = getDeviceStringProperty(deviceID: id, selector: kAudioObjectPropertyName) ?? "Microphone \(id)"
            let uid = getDeviceStringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) ?? "\(id)"
            let guid = deterministicUUID(from: uid)
            results.append(CoreAudioInputDevice(
                deviceID: id,
                name: name,
                uid: uid,
                guid: guid,
                channels: inputChannels,
                isDefault: id == defaultDeviceID
            ))
        }

        // Put macOS default input device first at index 0 so deviceId=0 maps to the system default mic
        results.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return results
    }

    private func getInputChannelCount(deviceID: AudioDeviceID) -> Int {
        var prop = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &prop, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &prop, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }

        let bufferListPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func getDeviceStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var prop = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &prop, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else {
            return nil
        }
        return str as String
    }

    private func deterministicUUID(from input: String) -> String {
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }
}
