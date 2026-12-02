import Foundation

struct RecordingDevice: Codable {
    let id: Int
    let name: String
    let guid: String
    let channels: Int
}

struct AudioFile: Codable {
    let length: Int
    let data: Data

    init(length: Int, data: Data) {
        self.length = length
        self.data = data
    }

    static func fromDictionary(_ dict: [String: Any]) -> AudioFile? {
        let length = (dict["length"] as? Int)
            ?? (dict["Length"] as? Int)
            ?? (dict["length"] as? NSNumber)?.intValue
            ?? (dict["Length"] as? NSNumber)?.intValue
            ?? 0

        let rawData = dict["data"] ?? dict["Data"]
        let data: Data
        if let base64 = rawData as? String {
            guard let decoded = Data(base64Encoded: base64) else {
                return nil
            }
            data = decoded
        } else if let byteArray = rawData as? [Int] {
            data = Data(byteArray.map { UInt8(clamping: $0) })
        } else if let nsArray = rawData as? [NSNumber] {
            data = Data(nsArray.map { UInt8(clamping: $0.intValue) })
        } else {
            return nil
        }

        return AudioFile(length: length, data: data)
    }
}

struct AudioChunk: Codable {
    let startPosition: Int
    let endPosition: Int
    let frames: [Data]
}

struct VolumeDto: Codable {
    let volume: Int
    let length: Int
    let position: Int
    let isRecording: Bool
    let isSpeechmike: Bool
}

struct ServerStatus: Codable {
    let name: String
    let architecture: String
    let status: String
}
