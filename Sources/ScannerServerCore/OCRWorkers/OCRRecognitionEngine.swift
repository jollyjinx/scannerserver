import Foundation

/// Engine selection and model memory belong to the machine doing the OCR.
public enum OCRRecognitionEngine: String, Sendable {
    case tesseract
    case rapidocr

    public init(environment: [String: String]) {
        let name = environment["SCAN_OCR_ENGINE"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        self = Self(rawValue: name?.lowercased() ?? "") ?? .tesseract
    }

    var arguments: [String] {
        self == .rapidocr ? ["--ocr-engine", rawValue] : []
    }

    /// The measured single-page peak was 1.64 GB. Budget 2 GiB per active page
    /// plus 512 MiB for the service and other tools. Always allow one page.
    func pageLimit(cpuLimit: Int, memoryBytes: UInt64? = nil) -> Int {
        guard self == .rapidocr else { return cpuLimit }
        let memory = memoryBytes ?? Self.memoryLimit()
        let availableMiB = Int(memory >> 20) - 512
        return min(cpuLimit, max(1, availableMiB / 2048))
    }

    private static func memoryLimit() -> UInt64 {
        var limit = ProcessInfo.processInfo.physicalMemory
        #if os(Linux)
        for path in ["/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes"] {
            if let text = try? String(contentsOfFile: path, encoding: .utf8),
               let bytes = UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines)), bytes > 0 {
                limit = min(limit, bytes)
            }
        }
        #endif
        return limit
    }
}
