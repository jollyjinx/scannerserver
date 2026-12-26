public struct OCRWorkerCapacity: Equatable, Sendable {
    public let cpuCount: Int
    public let maximumConcurrentJobs: Int
    public let cpuLimitPerJob: Int

    public init(
        cpuCount: Int, maximumConcurrentJobs: Int? = nil,
        engine: OCRRecognitionEngine = .tesseract
    ) {
        let cpuCount = max(1, cpuCount)
        self.cpuCount = cpuCount
        let requested = min(max(1, maximumConcurrentJobs ?? cpuCount), cpuCount)
        self.maximumConcurrentJobs = engine.pageLimit(cpuLimit: requested)
        cpuLimitPerJob = 1
    }
}
