public enum ScanSnapAcquisitionSessionMode: Sendable, Hashable {
    case registerFresh
    case reuseArmed
}

/// Transfers ownership of an already-armed ScanSnap session to the next Wi-Fi
/// acquisition. The transfer is one-shot so a later scan cannot accidentally
/// reuse stale protocol state.
public actor ScanSnapAcquisitionSessionCoordinator {
    private var nextMode: ScanSnapAcquisitionSessionMode = .registerFresh
    private var onFeederEmpty: (@Sendable () async -> Void)?

    public init() {}

    public func prepareForAcquisition(
        reusingArmedSession: Bool,
        onFeederEmpty: (@Sendable () async -> Void)? = nil
    ) {
        nextMode = reusingArmedSession ? .reuseArmed : .registerFresh
        self.onFeederEmpty = onFeederEmpty
    }

    package func feederDidEmpty() async {
        let notify = onFeederEmpty
        onFeederEmpty = nil
        await notify?()
    }

    public func consumeForAcquisition() -> ScanSnapAcquisitionSessionMode {
        let mode = nextMode
        nextMode = .registerFresh
        return mode
    }
}
