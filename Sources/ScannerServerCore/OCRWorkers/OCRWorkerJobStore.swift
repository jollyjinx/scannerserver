import Foundation

public actor OCRWorkerJobStore {
    public typealias LeaseTokenProvider = @Sendable () -> String

    private struct StoredLease: Codable, Sendable {
        let workerID: String
        let token: String
        let leasedAt: Date
        var expiresAt: Date
    }

    private struct StoredJob: Codable, Sendable {
        let manifest: OCRWorkerJobManifest
        var status: OCRWorkerJobStatus
        var attemptCount: Int
        var lease: StoredLease?
        var result: OCRWorkerJobResult?
        var failure: String?
        var completedWorkerID: String?
        var startedAt: Date?
        var updatedAt: Date
    }

    private struct StoredJobs: Codable, Sendable {
        let formatVersion: Int
        var jobs: [StoredJob]
        var history: [OCRWorkerJobHistoryEntry]?
        var statistics: OCRWorkerJobStatistics?
    }

    private struct State {
        var jobs: [String: StoredJob] = [:]
        var report = OCRWorkerJobReport()
        var resultOwners: Set<String> = []
        var results: [String: OCRWorkerJobSnapshot] = [:]

        mutating func finish(_ snapshot: OCRWorkerJobSnapshot) {
            let jobID = snapshot.manifest.jobID
            jobs.removeValue(forKey: jobID)
            if resultOwners.contains(jobID) { results[jobID] = snapshot }
            report.record(snapshot)
        }

        func terminalStatus(_ jobID: String) -> OCRWorkerJobStatus? {
            results[jobID]?.status ?? report.history.first { $0.jobID == jobID }?.status
        }
    }

    public let fileURL: URL?
    public let leaseDurationSeconds: TimeInterval

    private let leaseTokenProvider: LeaseTokenProvider
    nonisolated let dispatchUpdates = WebUpdateNotifier()
    private var state: State
    private var needsMigration: Bool

    public init(
        fileURL: URL? = nil,
        leaseDurationSeconds: TimeInterval = 60,
        leaseTokenProvider: @escaping LeaseTokenProvider = {
            UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
    ) {
        self.fileURL = fileURL
        self.leaseDurationSeconds = max(1, leaseDurationSeconds)
        self.leaseTokenProvider = leaseTokenProvider

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loaded = State()
        var migrate = false
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let stored = try? decoder.decode(StoredJobs.self, from: data),
           stored.formatVersion == 1 || stored.formatVersion == 2 {
            migrate = stored.formatVersion == 1
            loaded.report.history = Array((stored.history ?? []).suffix(OCRWorkerJobReport.historyLimit))
            loaded.report.statistics = stored.statistics ?? OCRWorkerJobStatistics()
            let ordered = stored.jobs.sorted { $0.updatedAt < $1.updatedAt }
            for job in ordered {
                if job.status == .queued || job.status == .leased {
                    loaded.jobs[job.manifest.jobID] = job
                } else {
                    loaded.finish(Self.snapshot(job))
                }
            }
        }
        state = loaded
        needsMigration = migrate
    }

    public static func defaultFileURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment["SCAN_OCR_WORKER_JOBS_PATH"] {
            return URL(fileURLWithPath: path)
        }
        let outputDirectory = environment["SCAN_OUTPUT_DIR"] ?? "/scans"
        return URL(fileURLWithPath: outputDirectory)
            .appendingPathComponent(".scannerserver-ocr-jobs.json")
    }

    @discardableResult
    public func enqueue(
        _ manifest: OCRWorkerJobManifest,
        retainResult: Bool = false
    ) async throws -> OCRWorkerJobSnapshot {
        try validate(manifest)
        guard state.jobs[manifest.jobID] == nil, state.terminalStatus(manifest.jobID) == nil else {
            throw OCRWorkerJobStoreError.duplicateJob(manifest.jobID)
        }
        let job = StoredJob(
            manifest: manifest,
            status: .queued,
            attemptCount: 0,
            lease: nil,
            result: nil,
            failure: nil,
            completedWorkerID: nil,
            startedAt: nil,
            updatedAt: manifest.createdAt
        )
        var next = state
        next.jobs[manifest.jobID] = job
        if retainResult { next.resultOwners.insert(manifest.jobID) }
        try commit(next)
        await dispatchUpdates.notify()
        return Self.snapshot(job)
    }

    public func leaseNext(
        workerID: String,
        ocrLanguages: [String],
        capabilities: [String] = [],
        maximumActiveLeases: Int? = nil,
        now: Date = Date()
    ) async throws -> OCRWorkerJobLease? {
        guard !workerID.isEmpty else { throw OCRWorkerJobStoreError.invalidLease }
        try Task.checkCancellation()
        var next = state
        let reclaimed = Self.requeueLeases(in: &next, now: now) { $0.expiresAt <= now }
        if let maximumActiveLeases,
           next.jobs.values.count(where: { $0.lease?.workerID == workerID }) >= max(1, maximumActiveLeases) {
            try await commitReclaimed(next, count: reclaimed)
            return nil
        }
        let supportedLanguages = Set(ocrLanguages)
        let supportedCapabilities = Set(capabilities)
        guard var job = next.jobs.values.lazy.filter({ job in
            job.status == .queued
                && job.manifest.ocrLanguages.allSatisfy(supportedLanguages.contains)
                && (!job.manifest.cropPages
                    || supportedCapabilities.contains(OCRWorkerCapability.cropPDFPages))
                && (!job.manifest.removeBlankPages
                    || supportedCapabilities.contains(OCRWorkerCapability.removeBlankPDFPages))
        }).min(by: Self.jobOrder) else {
            try await commitReclaimed(next, count: reclaimed)
            return nil
        }

        let lease = StoredLease(
            workerID: workerID,
            token: leaseTokenProvider(),
            leasedAt: now,
            expiresAt: now.addingTimeInterval(leaseDurationSeconds)
        )
        job.status = .leased
        job.attemptCount += 1
        job.lease = lease
        job.failure = nil
        job.completedWorkerID = nil
        job.startedAt = now
        job.updatedAt = now
        next.jobs[job.manifest.jobID] = job
        try commit(next)
        await dispatchUpdates.notify()
        return assignment(job: job, lease: lease)
    }

    var nextLeaseExpiry: Date? {
        state.jobs.values.compactMap { $0.lease?.expiresAt }.min()
    }

    private func commitReclaimed(_ next: State, count: Int) async throws {
        if count > 0 {
            try commit(next)
            await dispatchUpdates.notify()
        }
    }

    @discardableResult
    public func renew(
        jobID: String,
        workerID: String,
        leaseToken: String,
        now: Date = Date()
    ) throws -> OCRWorkerJobLease {
        var (job, lease) = try authenticatedLease(
            jobID: jobID,
            workerID: workerID,
            leaseToken: leaseToken,
            now: now
        )
        lease.expiresAt = now.addingTimeInterval(leaseDurationSeconds)
        job.lease = lease
        job.updatedAt = now
        var next = state
        next.jobs[jobID] = job
        try commit(next)
        return assignment(job: job, lease: lease)
    }

    @discardableResult
    public func succeed(
        jobID: String,
        workerID: String,
        leaseToken: String,
        result: OCRWorkerJobResult,
        now: Date = Date()
    ) async throws -> OCRWorkerJobSnapshot {
        guard result.outputByteCount > 0, Self.isSHA256(result.outputSHA256) else {
            throw OCRWorkerJobStoreError.invalidResult
        }
        var (job, _) = try authenticatedLease(
            jobID: jobID,
            workerID: workerID,
            leaseToken: leaseToken,
            now: now
        )
        job.status = .succeeded
        job.lease = nil
        job.result = result
        job.failure = nil
        job.completedWorkerID = workerID
        job.updatedAt = now
        return try await finish(job)
    }

    @discardableResult
    public func fail(
        jobID: String,
        workerID: String,
        leaseToken: String,
        failure: String,
        now: Date = Date()
    ) async throws -> OCRWorkerJobSnapshot {
        var (job, _) = try authenticatedLease(
            jobID: jobID,
            workerID: workerID,
            leaseToken: leaseToken,
            now: now
        )
        job.status = .failed
        job.lease = nil
        job.failure = String(failure.prefix(4_096))
        job.completedWorkerID = workerID
        job.updatedAt = now
        return try await finish(job)
    }

    @discardableResult
    public func cancel(jobID: String, now: Date = Date()) async throws -> OCRWorkerJobSnapshot {
        guard var job = state.jobs[jobID] else {
            throw transitionError(jobID: jobID, to: .cancelled)
        }
        job.status = .cancelled
        job.lease = nil
        job.updatedAt = now
        return try await finish(job)
    }

    private func finish(_ job: StoredJob) async throws -> OCRWorkerJobSnapshot {
        let snapshot = Self.snapshot(job)
        var next = state
        next.finish(snapshot)
        try commit(next)
        await dispatchUpdates.notify()
        return snapshot
    }

    @discardableResult
    public func cancelJobs(referencing path: String, now: Date = Date()) async throws -> Int {
        try await cancelJobs(now: now) { job in
            self.job(job, references: path)
        }
    }

    @discardableResult
    public func cancelNonterminalJobs(now: Date = Date()) async throws -> Int {
        try await cancelJobs(now: now) { _ in true }
    }

    @discardableResult
    public func requeueExpiredLeases(now: Date = Date()) async throws -> Int {
        var next = state
        let count = Self.requeueLeases(in: &next, now: now) { $0.expiresAt <= now }
        try await commitReclaimed(next, count: count)
        return count
    }

    @discardableResult
    public func requeueLeases(workerID: String, now: Date = Date()) async throws -> Int {
        var next = state
        let count = Self.requeueLeases(in: &next, now: now) { $0.workerID == workerID }
        try await commitReclaimed(next, count: count)
        return count
    }

    func report() -> OCRWorkerJobReport {
        var report = state.report
        report.activeJobs = state.jobs.values.sorted(by: Self.jobOrder).map(Self.snapshot)
        return report
    }

    private func cancelJobs(
        now: Date,
        matching predicate: (StoredJob) -> Bool
    ) async throws -> Int {
        var next = state
        var count = 0
        for var job in state.jobs.values where predicate(job) {
            job.status = .cancelled
            job.lease = nil
            job.updatedAt = now
            next.finish(Self.snapshot(job))
            count += 1
        }
        if count > 0 || needsMigration { try commit(next) }
        if count > 0 { await dispatchUpdates.notify() }
        return count
    }

    private func job(_ job: StoredJob, references path: String) -> Bool {
        let candidate = standardizedPath(path)
        if standardizedPath(job.manifest.sourcePath) == candidate
            || standardizedPath(job.manifest.outputPath) == candidate {
            return true
        }

        guard let documentName = job.manifest.metadata?.documentName else { return false }
        let candidateName = URL(fileURLWithPath: candidate).lastPathComponent
        if documentName == candidateName { return true }
        guard candidateName.lowercased().hasSuffix(".ocr.pdf") else { return false }
        return documentName == String(candidateName.dropLast(".ocr.pdf".count)) + ".pdf"
    }

    private func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: false)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    public func snapshot(jobID: String) throws -> OCRWorkerJobSnapshot {
        if let job = state.jobs[jobID] { return Self.snapshot(job) }
        if let result = state.results[jobID] { return result }
        throw OCRWorkerJobStoreError.unknownJob(jobID)
    }

    func releaseResult(jobID: String) {
        state.resultOwners.remove(jobID)
        state.results.removeValue(forKey: jobID)
    }

    private func transitionError(jobID: String, to status: OCRWorkerJobStatus) -> OCRWorkerJobStoreError {
        if let previous = state.terminalStatus(jobID) {
            return .invalidTransition(from: previous, to: status)
        }
        return .unknownJob(jobID)
    }

    public func authorizeLease(
        jobID: String,
        workerID: String,
        leaseToken: String,
        now: Date = Date()
    ) throws -> OCRWorkerJobManifest {
        try authenticatedLease(
            jobID: jobID,
            workerID: workerID,
            leaseToken: leaseToken,
            now: now
        ).0.manifest
    }

    private func authenticatedLease(
        jobID: String,
        workerID: String,
        leaseToken: String,
        now: Date
    ) throws -> (StoredJob, StoredLease) {
        guard let job = state.jobs[jobID] else {
            throw transitionError(jobID: jobID, to: .leased)
        }
        guard job.status == .leased, let lease = job.lease else {
            throw OCRWorkerJobStoreError.invalidTransition(from: job.status, to: .leased)
        }
        guard lease.workerID == workerID, lease.token == leaseToken else {
            throw OCRWorkerJobStoreError.invalidLease
        }
        guard now < lease.expiresAt else {
            throw OCRWorkerJobStoreError.leaseExpired
        }
        return (job, lease)
    }

    private static func requeueLeases(
        in state: inout State,
        now: Date,
        matching predicate: (StoredLease) -> Bool
    ) -> Int {
        var count = 0
        for var job in state.jobs.values {
            guard let lease = job.lease, predicate(lease) else { continue }
            job.status = .queued
            job.lease = nil
            job.failure = nil
            job.updatedAt = now
            state.jobs[job.manifest.jobID] = job
            count += 1
        }
        return count
    }

    private func validate(_ manifest: OCRWorkerJobManifest) throws {
        let allowedID = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard !manifest.jobID.isEmpty,
              manifest.jobID.count <= 128,
              manifest.jobID.unicodeScalars.allSatisfy(allowedID.contains),
              !manifest.sourcePath.isEmpty,
              !manifest.outputPath.isEmpty,
              manifest.sourceByteCount > 0,
              Self.isSHA256(manifest.sourceSHA256),
              !manifest.ocrLanguages.contains(where: { $0.isEmpty }) else {
            throw OCRWorkerJobStoreError.invalidManifest
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0)
        }
    }

    private func assignment(job: StoredJob, lease: StoredLease) -> OCRWorkerJobLease {
        OCRWorkerJobLease(
            manifest: job.manifest,
            workerID: lease.workerID,
            leaseToken: lease.token,
            leasedAt: lease.leasedAt,
            expiresAt: lease.expiresAt,
            attempt: job.attemptCount
        )
    }

    private static func snapshot(_ job: StoredJob) -> OCRWorkerJobSnapshot {
        OCRWorkerJobSnapshot(
            manifest: job.manifest,
            status: job.status,
            attemptCount: job.attemptCount,
            leasedWorkerID: job.lease?.workerID,
            completedWorkerID: job.completedWorkerID,
            leasedAt: job.lease?.leasedAt ?? job.startedAt,
            leaseExpiresAt: job.lease?.expiresAt,
            result: job.result,
            failure: job.failure,
            updatedAt: job.updatedAt
        )
    }

    private static func jobOrder(_ lhs: StoredJob, _ rhs: StoredJob) -> Bool {
        if lhs.manifest.createdAt == rhs.manifest.createdAt {
            return lhs.manifest.jobID < rhs.manifest.jobID
        }
        return lhs.manifest.createdAt < rhs.manifest.createdAt
    }

    private func commit(_ next: State) throws {
        try persist(next)
        state = next
        needsMigration = false
    }

    private func persist(_ next: State) throws {
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stored = StoredJobs(
            formatVersion: 2,
            jobs: next.jobs.values.sorted(by: Self.jobOrder),
            history: next.report.history,
            statistics: next.report.statistics
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(stored)
        data.append(0x0A)
        try data.write(to: fileURL, options: .atomic)
    }
}
