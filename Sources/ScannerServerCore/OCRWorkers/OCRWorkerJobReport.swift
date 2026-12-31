import Foundation

struct OCRWorkerJobHistoryEntry: Codable, Sendable {
    let jobID: String
    let title: String
    let operations: String
    let workerID: String?
    let status: OCRWorkerJobStatus
    let attemptCount: Int
    let failure: String?
    let duration: TimeInterval?
    let updatedAt: Date
}

struct OCRWorkerJobStatistics: Codable, Sendable {
    struct PageTiming: Codable, Sendable {
        var count = 0
        var totalDuration: TimeInterval = 0
    }

    var completed = 0
    var failed = 0
    var pageTimings: [String: PageTiming] = [:]
}

struct OCRWorkerJobReport: Sendable {
    static let historyLimit = 30

    var activeJobs: [OCRWorkerJobSnapshot] = []
    var history: [OCRWorkerJobHistoryEntry] = []
    var statistics = OCRWorkerJobStatistics()

    mutating func record(_ job: OCRWorkerJobSnapshot) {
        let duration = job.leasedAt.map { max(0, job.updatedAt.timeIntervalSince($0)) }
        switch job.status {
        case .succeeded:
            statistics.completed += 1
            if let workerID = job.completedWorkerID, let duration, job.manifest.metadata?.pageNumber != nil {
                statistics.pageTimings[workerID, default: .init()].count += 1
                statistics.pageTimings[workerID, default: .init()].totalDuration += duration
            }
        case .failed:
            statistics.failed += 1
        case .cancelled:
            break
        case .queued, .leased:
            return
        }

        history.append(OCRWorkerJobHistoryEntry(
            jobID: job.manifest.jobID,
            title: job.displayTitle,
            operations: job.displayOperations,
            workerID: job.workerID,
            status: job.status,
            attemptCount: job.attemptCount,
            failure: job.failure,
            duration: duration,
            updatedAt: job.updatedAt
        ))
        if history.count > Self.historyLimit {
            history.removeFirst(history.count - Self.historyLimit)
        }
    }
}

extension OCRWorkerJobSnapshot {
    var displayTitle: String {
        let name = manifest.metadata?.documentName ?? URL(fileURLWithPath: manifest.sourcePath).lastPathComponent
        if let page = manifest.metadata?.pageNumber { return "\(name) · page \(page)" }
        return name
    }

    var displayOperations: String {
        if let operations = manifest.metadata?.operations { return operations.joined(separator: " · ") }
        var operations: [String] = []
        if manifest.removeBlankPages { operations.append("remove blank pages") }
        if manifest.cropPages { operations.append("trim/crop") }
        if manifest.ocrEnabled { operations.append("OCR (\(manifest.ocrLanguages.joined(separator: "+")))") }
        return operations.joined(separator: " · ")
    }
}
