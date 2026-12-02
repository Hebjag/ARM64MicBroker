import AudioToolbox
import Foundation

/// Native macOS Opus encoder/decoder backed by AudioToolbox (`kAudioFormatOpus`).
final class OpusCodec {
    static let sampleRate: Double = 48_000
    static let channels: UInt32 = 1
    static let frameSamples: Int = 960 // 20 ms at 48 kHz
    static let defaultPreSkip: UInt16 = 312

    private var encoder: AudioConverterRef?
    private var decoder: AudioConverterRef?
    private var decoderChannels: UInt32 = 1
    private var encodeBuffer = [UInt8](repeating: 0, count: 4000)

    var encoderPreSkip: UInt16 {
        guard let encoder else { return Self.defaultPreSkip }
        var primeInfo = AudioConverterPrimeInfo()
        var size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
        let status = AudioConverterGetProperty(encoder, kAudioConverterPrimeInfo, &size, &primeInfo)
        if status == noErr && primeInfo.leadingFrames > 0 {
            return UInt16(clamping: primeInfo.leadingFrames)
        }
        return Self.defaultPreSkip
    }

    init() throws {
        encoder = try Self.makeEncoder()
        decoder = try Self.makeDecoder(channels: 1)
    }

    deinit {
        if let encoder { AudioConverterDispose(encoder) }
        if let decoder { AudioConverterDispose(decoder) }
    }

    func resetEncoder() {
        if let encoder { AudioConverterReset(encoder) }
    }

    func encodeFrame(_ samples: [Int16]) -> Data? {
        guard let encoder, samples.count == Self.frameSamples else { return nil }

        var packetDesc = AudioStreamPacketDescription()
        var outPackets: UInt32 = 1

        let status: OSStatus = samples.withUnsafeBytes { inRaw in
            guard let inBase = inRaw.baseAddress else { return -1 }
            return encodeBuffer.withUnsafeMutableBytes { outRaw in
                guard let outBase = outRaw.baseAddress else { return -1 }
                let outAudioBuf = AudioBuffer(
                    mNumberChannels: Self.channels,
                    mDataByteSize: UInt32(outRaw.count),
                    mData: outBase
                )
                var outBufList = AudioBufferList(mNumberBuffers: 1, mBuffers: outAudioBuf)

                final class EncodeContext {
                    let ptr: UnsafeRawPointer
                    let byteCount: Int
                    var consumed = false
                    init(ptr: UnsafeRawPointer, byteCount: Int) {
                        self.ptr = ptr
                        self.byteCount = byteCount
                    }
                }

                let ctx = EncodeContext(ptr: inBase, byteCount: inRaw.count)
                let unmanaged = Unmanaged.passRetained(ctx)
                defer { unmanaged.release() }

                return AudioConverterFillComplexBuffer(
                    encoder,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        let c = Unmanaged<EncodeContext>.fromOpaque(inUserData).takeUnretainedValue()
                        if c.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        c.consumed = true
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = OpusCodec.channels
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(c.byteCount)
                        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: c.ptr)
                        ioNumberDataPackets.pointee = UInt32(c.byteCount / 2)
                        return noErr
                    },
                    unmanaged.toOpaque(),
                    &outPackets,
                    &outBufList,
                    &packetDesc
                )
            }
        }

        guard status == noErr, outPackets == 1, packetDesc.mDataByteSize > 0 else {
            return nil
        }

        let start = Int(packetDesc.mStartOffset)
        let len = Int(packetDesc.mDataByteSize)
        guard start >= 0, start + len <= encodeBuffer.count else { return nil }
        return Data(encodeBuffer[start..<(start + len)])
    }

    func decodeStream(_ packets: [Data], channels: Int = 1) -> [Int16] {
        let ch = UInt32(max(1, min(channels, 2)))
        if decoder == nil || decoderChannels != ch {
            if let old = decoder { AudioConverterDispose(old) }
            decoder = try? Self.makeDecoder(channels: ch)
            decoderChannels = ch
        }
        guard let decoder, !packets.isEmpty else { return [] }
        AudioConverterReset(decoder)

        final class StreamContext {
            let packets: [Data]
            let channels: UInt32
            var index = 0
            var currentPacketMem: UnsafeMutableRawPointer?
            var currentPacketDesc = AudioStreamPacketDescription()

            init(packets: [Data], channels: UInt32) {
                self.packets = packets
                self.channels = channels
            }

            deinit {
                currentPacketMem?.deallocate()
            }
        }

        let ctx = StreamContext(packets: packets, channels: ch)
        let unmanaged = Unmanaged.passRetained(ctx)
        defer { unmanaged.release() }

        var allPCM: [Int16] = []
        let chunkFrames = 4096
        var pcmOut = [Int16](repeating: 0, count: chunkFrames)

        while true {
            var outPackets = UInt32(chunkFrames)
            let status: OSStatus = pcmOut.withUnsafeMutableBytes { outRaw in
                guard let outBase = outRaw.baseAddress else { return -1 }
                let outAudioBuf = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(outRaw.count),
                    mData: outBase
                )
                var outBufList = AudioBufferList(mNumberBuffers: 1, mBuffers: outAudioBuf)

                return AudioConverterFillComplexBuffer(
                    decoder,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        let c = Unmanaged<StreamContext>.fromOpaque(inUserData).takeUnretainedValue()
                        if c.index >= c.packets.count {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        let pkt = c.packets[c.index]
                        c.index += 1

                        c.currentPacketMem?.deallocate()
                        let mem = UnsafeMutableRawPointer.allocate(byteCount: max(1, pkt.count), alignment: 1)
                        if !pkt.isEmpty {
                            pkt.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: pkt.count)
                        }
                        c.currentPacketMem = mem
                        c.currentPacketDesc = AudioStreamPacketDescription(
                            mStartOffset: 0,
                            mVariableFramesInPacket: 0,
                            mDataByteSize: UInt32(pkt.count)
                        )

                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = c.channels
                        ioData.pointee.mBuffers.mDataByteSize = UInt32(pkt.count)
                        ioData.pointee.mBuffers.mData = mem
                        ioNumberDataPackets.pointee = 1
                        withUnsafeMutablePointer(to: &c.currentPacketDesc) { descPtr in
                            outDataPacketDescription?.pointee = descPtr
                        }
                        return noErr
                    },
                    unmanaged.toOpaque(),
                    &outPackets,
                    &outBufList,
                    nil
                )
            }

            if outPackets > 0 {
                allPCM.append(contentsOf: pcmOut.prefix(Int(outPackets)))
            }
            if status != noErr || outPackets == 0 {
                break
            }
        }

        return allPCM
    }

    private static func makeEncoder() throws -> AudioConverterRef {
        var inDesc = pcmMono48kDescription()
        var outDesc = opusDescription(channels: channels)
        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let conv else {
            throw NSError(domain: "OpusCodec", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Failed to create Opus encoder (OSStatus \(status))"
            ])
        }
        return conv
    }

    private static func makeDecoder(channels: UInt32) throws -> AudioConverterRef {
        var inDesc = opusDescription(channels: channels)
        var outDesc = pcmMono48kDescription()
        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let conv else {
            throw NSError(domain: "OpusCodec", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Failed to create Opus decoder (OSStatus \(status))"
            ])
        }
        return conv
    }

    private static func pcmMono48kDescription() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    private static func opusDescription(channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }
}

/// Pure-Swift RFC 3533 / RFC 7845 Ogg/Opus muxer & demuxer.
enum OggOpus {
    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var r = UInt32(i) << 24
            for _ in 0..<8 {
                if (r & 0x8000_0000) != 0 {
                    r = (r << 1) ^ 0x04C1_1DB7
                } else {
                    r <<= 1
                }
            }
            table[i] = r
        }
        return table
    }()

    static func oggCrc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            let idx = Int((crc >> 24) ^ UInt32(byte)) & 0xFF
            crc = (crc << 8) ^ crcTable[idx]
        }
        return crc
    }

    static func mux(frames: [Data], preSkip: UInt16 = OpusCodec.defaultPreSkip) -> Data {
        var output = Data()
        let serial = UInt32.random(in: 1...UInt32.max)
        var pageSeq: UInt32 = 0

        // Page 0: OpusHead (BOS)
        var head = Data("OpusHead".utf8)
        head.append(1) // version
        head.append(1) // channel count (mono)
        head.appendLE(preSkip)
        head.appendLE(UInt32(48_000))
        head.appendLE(Int16(0)) // output gain
        head.append(0) // channel mapping family
        output.append(makePage(packets: [head], headerType: 0x02, granulePosition: 0, serial: serial, pageSequence: pageSeq))
        pageSeq += 1

        // Page 1: OpusTags
        let vendor = Data("SwiftMacMicBroker".utf8)
        var tags = Data("OpusTags".utf8)
        tags.appendLE(UInt32(vendor.count))
        tags.append(vendor)
        tags.appendLE(UInt32(0)) // user comment list length
        let tagsFlags: UInt8 = frames.isEmpty ? 0x04 : 0x00
        output.append(makePage(packets: [tags], headerType: tagsFlags, granulePosition: 0, serial: serial, pageSequence: pageSeq))
        pageSeq += 1

        if frames.isEmpty {
            return output
        }

        // Audio pages: batch up to 50 packets per page (1 second), respecting max 255 Ogg segments per page
        var idx = 0
        var granule: Int64 = Int64(preSkip)
        while idx < frames.count {
            var batch: [Data] = []
            var segmentCount = 0
            while idx < frames.count && batch.count < 50 {
                let pkt = frames[idx]
                let neededSegments = (pkt.count / 255) + 1
                if segmentCount + neededSegments > 255 && !batch.isEmpty {
                    break
                }
                batch.append(pkt)
                segmentCount += neededSegments
                granule += Int64(OpusCodec.frameSamples)
                idx += 1
            }

            let isLast = idx >= frames.count
            let flags: UInt8 = isLast ? 0x04 : 0x00
            output.append(makePage(
                packets: batch,
                headerType: flags,
                granulePosition: granule,
                serial: serial,
                pageSequence: pageSeq
            ))
            pageSeq += 1
        }

        return output
    }

    struct DemuxedStream {
        let channels: Int
        let preSkip: Int
        let packets: [Data]
        let lastGranulePosition: Int64
    }

    static func demux(_ data: Data) -> DemuxedStream? {
        var offset = 0
        var allPackets: [Data] = []
        var currentPacket = Data()
        var lastGranule: Int64 = 0

        while offset + 27 <= data.count {
            // Check "OggS"
            if data[offset] != 0x4F || data[offset + 1] != 0x67 || data[offset + 2] != 0x67 || data[offset + 3] != 0x53 {
                return nil
            }
            let granule = data.readLEInt64(at: offset + 6)
            if granule >= 0 {
                lastGranule = granule
            }
            let numSegments = Int(data[offset + 26])
            let segTableStart = offset + 27
            let payloadStart = segTableStart + numSegments
            guard payloadStart <= data.count else { break }

            var payloadLen = 0
            for s in 0..<numSegments {
                payloadLen += Int(data[segTableStart + s])
            }
            guard payloadStart + payloadLen <= data.count else { break }

            var cursor = payloadStart
            for s in 0..<numSegments {
                let segLen = Int(data[segTableStart + s])
                if segLen > 0 {
                    currentPacket.append(data[cursor..<(cursor + segLen)])
                    cursor += segLen
                }
                if segLen < 255 {
                    allPackets.append(currentPacket)
                    currentPacket = Data()
                }
            }

            offset = payloadStart + payloadLen
        }

        guard allPackets.count >= 2 else { return nil }

        let head = allPackets[0]
        guard head.count >= 19, String(data: head.prefix(8), encoding: .ascii) == "OpusHead" else {
            return nil
        }

        let channels = max(1, Int(head[9]))
        let preSkip = Int(head.readLEUInt16(at: 10))
        let audioPackets = Array(allPackets.dropFirst(2))

        return DemuxedStream(
            channels: channels,
            preSkip: preSkip,
            packets: audioPackets,
            lastGranulePosition: lastGranule
        )
    }

    static func estimateDurationMs(_ data: Data) -> Int {
        guard let stream = demux(data) else { return 0 }
        if stream.lastGranulePosition > Int64(stream.preSkip) {
            let samples = stream.lastGranulePosition - Int64(stream.preSkip)
            return Int((samples * 1000) / 48_000)
        }
        let totalSamples = stream.packets.reduce(0) { $0 + packetSampleCount($1) }
        return totalSamples * 1000 / 48_000
    }

    static func packetSampleCount(_ packet: Data) -> Int {
        guard let toc = packet.first else { return 0 }
        let config = Int(toc >> 3)
        let frameSamples: Int
        if config < 12 {
            // SILK-only
            let sizes = [480, 960, 1920, 2880] // 10, 20, 40, 60 ms
            frameSamples = sizes[config & 0x03]
        } else if config < 16 {
            // Hybrid
            frameSamples = (config & 0x01) == 0 ? 480 : 960
        } else {
            // CELT-only
            let sizes = [120, 240, 480, 960] // 2.5, 5, 10, 20 ms
            frameSamples = sizes[config & 0x03]
        }

        let code = toc & 0x03
        let count: Int
        switch code {
        case 0: count = 1
        case 1, 2: count = 2
        case 3: count = packet.count >= 2 ? Int(packet[1] & 0x3F) : 1
        default: count = 1
        }
        return frameSamples * count
    }

    private static func makePage(
        packets: [Data],
        headerType: UInt8,
        granulePosition: Int64,
        serial: UInt32,
        pageSequence: UInt32
    ) -> Data {
        var lacing = Data()
        var payload = Data()
        for pkt in packets {
            var remaining = pkt.count
            while remaining >= 255 {
                lacing.append(255)
                remaining -= 255
            }
            lacing.append(UInt8(remaining))
            payload.append(pkt)
        }

        var page = Data("OggS".utf8)
        page.append(0) // stream structure version
        page.append(headerType)
        page.appendLE(granulePosition)
        page.appendLE(serial)
        page.appendLE(pageSequence)
        page.appendLE(UInt32(0)) // CRC placeholder at offset 22..25
        page.append(UInt8(lacing.count))
        page.append(lacing)
        page.append(payload)

        let crc = oggCrc32(page)
        page[22] = UInt8(crc & 0xFF)
        page[23] = UInt8((crc >> 8) & 0xFF)
        page[24] = UInt8((crc >> 16) & 0xFF)
        page[25] = UInt8((crc >> 24) & 0xFF)

        return page
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int64) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readLEUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readLEInt64(at offset: Int) -> Int64 {
        var result: UInt64 = 0
        for i in 0..<8 {
            result |= UInt64(self[offset + i]) << (8 * i)
        }
        return Int64(bitPattern: result)
    }
}
