import Foundation

struct ScanSnapJPEGBuffer: Sendable {
    private(set) var bytes: [UInt8]
    let maximumBytes: Int
    private var jpegStart: Int?
    private var searchOffset = 0

    init(bytes: [UInt8] = [], maximumBytes: Int = ScanSnapAcquisitionPacketBuilder.maximumImageBytes) {
        self.bytes = bytes
        self.maximumBytes = maximumBytes
    }

    mutating func append(_ additionalBytes: [UInt8]) throws {
        guard additionalBytes.count <= maximumBytes - bytes.count else {
            throw ScanSnapAcquisitionError.imageTooLarge(maximumBytes: maximumBytes)
        }
        bytes.append(contentsOf: additionalBytes)
    }

    mutating func extractJPEG() throws -> Data? {
        // A Wi-Fi read may split either marker. Leave the last byte for the
        // next read instead of rescanning the entire image for each chunk.
        if jpegStart == nil {
            guard let start = marker([0xFF, 0xD8], from: searchOffset) else {
                if bytes.count >= maximumBytes { throw ScanSnapAcquisitionError.invalidJPEG }
                searchOffset = max(0, bytes.count - 1)
                return nil
            }
            jpegStart = start
            searchOffset = start + 2
        }
        guard let start = jpegStart, let end = marker([0xFF, 0xD9], from: searchOffset) else {
            searchOffset = max(searchOffset, bytes.count - 1)
            return nil
        }

        let jpeg = Data(bytes[start..<(end + 2)])
        bytes.removeSubrange(bytes.startIndex..<(end + 2))
        jpegStart = nil
        searchOffset = 0
        return jpeg
    }

    private func marker(_ marker: [UInt8], from start: Int) -> Int? {
        guard marker.count == 2, bytes.count >= start + marker.count else { return nil }
        for index in start...(bytes.count - marker.count) where bytes[index] == marker[0] {
            if bytes[index + 1] == marker[1] { return index }
        }
        return nil
    }
}
