public actor ScanSnapButtonConfigurationChangeCoordinator: ScanSnapSetupConfigurationChangeNotifying {
    private weak var lifecycle: ScanSnapButtonLifecycleActor?

    public init() {}

    package var hasQueuedPress: Bool {
        get async { await lifecycle?.hasQueuedPress ?? false }
    }

    public func attach(lifecycle: ScanSnapButtonLifecycleActor) {
        self.lifecycle = lifecycle
    }

    public func detach() {
        lifecycle = nil
    }

    public func scannerConfigurationDidChange() async {
        await lifecycle?.scannerConfigurationDidChange()
    }
}
