import Foundation
import ScannerServerCore
import Testing

@Suite("Button runtime controller")
struct ScanSnapButtonRuntimeControllerTests {
    @Test("Disabled and SANE runtimes do not create or bind a listener")
    func ineligibleRuntimeIsNoOp() async throws {
        for environment in [
            ["SCAN_BACKEND": "wifi", "SCANSNAP_BUTTON_SCAN_ENABLED": "false"],
            ["SCAN_BACKEND": "sane", "SCANSNAP_BUTTON_SCAN_ENABLED": "true"],
        ] {
            let directory = try runtimeButtonTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let scannerStore = ScannerConfigStore(
                fileURL: directory.appendingPathComponent("scanner.json"),
                environment: environment
            )
            let settingsStore = ScanSettingsStore(
                fileURL: directory.appendingPathComponent("settings.json"),
                environment: environment
            )
            let factory = RuntimeButtonFakeUDPFactory()
            let controller = ScanSnapButtonRuntimeFactory.live(
                environment: environment,
                scannerStore: scannerStore,
                settingsStore: settingsStore,
                scanJobs: ScanJobActor(
                    nativeScanner: ProcessBackedTestScanner(RuntimeButtonProcessExecutor())
                ),
                network: RuntimeButtonFakeNetwork(),
                udpTransportFactory: factory,
                reachability: RuntimeButtonUnreachable(),
                armer: RuntimeButtonNoopArmer()
            )

            #expect(!controller.isEligible)
            #expect(!(try await controller.start()))
            #expect(await factory.makeCallCount == 0)
            #expect(!(await controller.state().isRunning))
            await controller.stop()
        }
    }

    @Test("Eligible Wi-Fi runtime starts and cleanly stops its lifecycle")
    func startAndStop() async throws {
        let directory = try runtimeButtonTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = [
            "SCAN_BACKEND": "wifi",
            "SCANSNAP_BUTTON_SCAN_ENABLED": "true",
            "SCANSNAP_BUTTON_PORT": "50001",
        ]
        let transport = RuntimeButtonFakeUDPTransport(boundPort: 50_555)
        let factory = RuntimeButtonFakeUDPFactory(transport: transport)
        let controller = ScanSnapButtonRuntimeFactory.live(
            environment: environment,
            scannerStore: ScannerConfigStore(
                fileURL: directory.appendingPathComponent("scanner.json"),
                environment: environment
            ),
            settingsStore: ScanSettingsStore(
                fileURL: directory.appendingPathComponent("settings.json"),
                environment: environment
            ),
            scanJobs: ScanJobActor(
                nativeScanner: ProcessBackedTestScanner(RuntimeButtonProcessExecutor())
            ),
            network: RuntimeButtonFakeNetwork(),
            udpTransportFactory: factory,
            reachability: RuntimeButtonUnreachable(),
            armer: RuntimeButtonNoopArmer()
        )

        #expect(controller.isEligible)
        #expect(try await controller.start())
        #expect(await factory.makeCallCount == 2)
        #expect(await transport.bindCalls == [
            .anyIPv4(port: 50_001),
            .anyIPv4(port: 53_220),
        ])
        #expect(await controller.state().isRunning)
        #expect(await controller.state().boundPort == 50_555)

        await controller.stop()

        #expect(await transport.isClosed)
        let state = await controller.state()
        #expect(!state.isRunning)
        #expect(state.boundPort == nil)
    }

    @Test("Setup configuration changes arm the attached button lifecycle before returning")
    func setupConfigurationChangeArmsButtonLifecycle() async throws {
        let directory = try runtimeButtonTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = [
            "SCAN_BACKEND": "wifi",
            "SCANSNAP_BUTTON_SCAN_ENABLED": "true",
            "SCANSNAP_CLIENT_IP": "192.168.50.10",
            "SCANSNAP_CLIENT_MAC": "02:11:22:33:44:55",
        ]
        let scannerStore = ScannerConfigStore(
            fileURL: directory.appendingPathComponent("scanner.json"),
            environment: environment
        )
        let coordinator = ScanSnapButtonConfigurationChangeCoordinator()
        let webUpdates = WebUpdateNotifier()
        let scannerReachability = ScanSnapReachabilityState(webUpdates: webUpdates)
        let initialWebRevision = await webUpdates.currentRevision
        let controller = ScanSnapButtonRuntimeFactory.live(
            environment: environment,
            scannerStore: scannerStore,
            settingsStore: ScanSettingsStore(
                fileURL: directory.appendingPathComponent("settings.json"),
                environment: environment
            ),
            scanJobs: ScanJobActor(
                nativeScanner: ProcessBackedTestScanner(RuntimeButtonProcessExecutor())
            ),
            network: RuntimeButtonFakeNetwork(),
            udpTransportFactory: RuntimeButtonFakeUDPFactory(),
            reachability: ButtonFakeReachability([true]),
            armer: RuntimeButtonNoopArmer(),
            reachabilityState: scannerReachability,
            configurationChangeCoordinator: coordinator
        )

        #expect(try await controller.start())
        _ = try await scannerStore.save(ScannerConfig(
            status: .configured,
            scannerIP: "192.168.50.44",
            pairingKey: "pairing-key"
        ))

        await coordinator.scannerConfigurationDidChange()

        #expect(await controller.state().isArmed)
        #expect(await scannerReachability.isReachable)
        let reachableWebRevision = await webUpdates.currentRevision
        #expect(reachableWebRevision > initialWebRevision)
        await controller.stop()
        #expect(!(await scannerReachability.isReachable))
        #expect(await webUpdates.currentRevision > reachableWebRevision)
    }

    @Test("A web scan hands off and resumes the armed button session")
    func webScanReusesButtonSession() async throws {
        let directory = try runtimeButtonTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = [
            "SCAN_BACKEND": "wifi",
            "SCAN_OUTPUT_DIR": directory.path,
            "SCANSNAP_CLIENT_IP": "192.168.50.10",
            "SCANSNAP_CLIENT_MAC": "02:11:22:33:44:55",
        ]
        let scannerStore = ScannerConfigStore(
            fileURL: directory.appendingPathComponent("scanner.json"),
            environment: environment
        )
        _ = try await scannerStore.save(ScannerConfig(
            status: .configured,
            scannerIP: "192.168.50.44",
            pairingKey: "pairing-key"
        ))
        let executor = RuntimeButtonProcessExecutor()
        let scanJobs = ScanJobActor(nativeScanner: ProcessBackedTestScanner(executor))
        let armer = ButtonFakeArmer()
        let controller = ScanSnapButtonRuntimeFactory.live(
            environment: environment,
            scannerStore: scannerStore,
            settingsStore: ScanSettingsStore(
                fileURL: directory.appendingPathComponent("settings.json"),
                environment: environment
            ),
            scanJobs: scanJobs,
            network: RuntimeButtonFakeNetwork(),
            udpTransportFactory: RuntimeButtonFakeUDPFactory(),
            reachability: ButtonFakeReachability([true, true]),
            armer: armer,
            clock: ButtonFakeClock(12_000)
        )

        #expect(try await controller.start())
        #expect(await runtimeButtonEventually { await controller.state().isArmed })

        #expect(await scanJobs.start(configuration: ScanPipelineConfiguration(environment: environment)))
        #expect(await runtimeButtonEventually { !(await controller.state().isArmed) })
        #expect(await runtimeButtonEventually { await executor.requests().count == 1 })

        await executor.complete()
        await scanJobs.waitUntilIdle()

        #expect(await armer.calls.count == 1)
        #expect(await controller.state().isArmed)
        await controller.stop()
    }

    enum Publication: CaseIterable, Sendable {
        case success, failure, cancelled, missingEmptyStatus
    }

    @Test("A queued press hands off the retained session only after successful publication",
          arguments: Publication.allCases)
    func queuedButtonHandoff(publication: Publication) async throws {
        let directory = try runtimeButtonTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ["SCAN_BACKEND": "wifi", "SCAN_OUTPUT_DIR": directory.path]
        let executor = FakeProcessExecutor(stubs: [
            .suspended(ProcessResult(exitStatus: publication == .failure ? 1 : 0)),
            .suspended(ProcessResult(exitStatus: 0)),
        ])
        let jobs = ScanJobActor(nativeScanner: ProcessBackedTestScanner(executor))
        let sessions = ScanSnapAcquisitionSessionCoordinator()
        let clock = ButtonFakeClock(1_000)
        let armer = ButtonFakeArmer()
        let lifecycle = ScanSnapButtonLifecycleActor(
            udpTransportFactory: ButtonFakeUDPFactory(),
            scannerProvider: ButtonFakeScannerProvider(),
            modeProvider: ButtonFakeModeProvider(),
            scanDispatcher: ScanJobButtonScanDispatcher(
                scanJobs: jobs, scannerStore: ScannerConfigStore(environment: environment),
                environment: environment
            ),
            reachability: ButtonFakeReachability([true, true]), armer: armer, clock: clock
        )
        let controller = ScanSnapButtonRuntimeController(
            isEligible: true, lifecycle: lifecycle, scanJobs: jobs, acquisitionSessions: sessions,
            startupAdvertisementListener: ScanSnapStartupAdvertisementListener(udpTransportFactory: ButtonFakeUDPFactory())
        )
        try #require(try await controller.start())
        try #require(await runtimeButtonEventually { await controller.state().isArmed })
        try #require(await lifecycle.processNotice(buttonNotice()) == .scanStarted(modeID: "button-default"))
        try #require(await runtimeButtonEventually { await executor.requests().count == 1 })
        #expect(await sessions.consumeForAcquisition() == .reuseArmed)
        await clock.set(8_000)
        let next = buttonNotice(port: 49_995)
        #expect(await lifecycle.processNotice(next) == .scanQueued)
        #expect(await lifecycle.processNotice(next) == .ignored(.debounce))
        if publication != .missingEmptyStatus {
            await sessions.feederDidEmpty()
        }
        #expect(await executor.requests().count == 1)

        await clock.set(10_000)
        if publication == .cancelled {
            await jobs.cancel()
            #expect(await jobs.state.status == "cancelled")
        } else {
            await executor.resumeNextSuspendedExecution()
        }
        if publication == .success {
            try #require(await runtimeButtonEventually { await executor.requests().count == 2 })
            #expect(await sessions.consumeForAcquisition() == .reuseArmed)
            #expect(await executor.requests().last?.environment?["SCAN_TRIGGER"] == "button")
            #expect(await armer.releaseCalls.count == 2)
            #expect(await lifecycle.processNotice(buttonNotice()) == .ignored(.debounce))
            await executor.resumeNextSuspendedExecution()
        }
        try #require(await runtimeButtonEventually { await controller.state().isArmed })
        #expect(await armer.calls.count == 1)
        #expect(await armer.recoveryCalls.count == (publication == .failure || publication == .cancelled ? 1 : 0))
        #expect(await executor.requests().count == (publication == .success ? 2 : 1))
        await controller.stop()
    }

    @Test("A button notice during failed-scan recovery reuses the scanner-owned session")
    func buttonNoticeCancelsRecoveryAndReusesSession() async throws {
        let directory = try runtimeButtonTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = [
            "SCAN_BACKEND": "wifi",
            "SCAN_OUTPUT_DIR": directory.path,
            "SCANSNAP_CLIENT_IP": "192.168.50.10",
            "SCANSNAP_CLIENT_MAC": "02:11:22:33:44:55",
        ]
        let scannerStore = ScannerConfigStore(
            fileURL: directory.appendingPathComponent("scanner.json"),
            environment: environment
        )
        _ = try await scannerStore.save(ScannerConfig(
            status: .configured,
            scannerIP: "192.168.50.44",
            pairingKey: "pairing-key"
        ))
        let acquisitionSessions = ScanSnapAcquisitionSessionCoordinator()
        let nativeScanner = RuntimeButtonSessionRecordingScanner(
            acquisitionSessions: acquisitionSessions,
            results: [
                ProcessResult(exitStatus: 1, standardError: "first scan failed"),
                ProcessResult(exitStatus: 0),
            ]
        )
        let scanJobs = ScanJobActor(nativeScanner: nativeScanner)
        let armer = RuntimeButtonRecoveryBlockingArmer()
        let controller = ScanSnapButtonRuntimeFactory.live(
            environment: environment,
            scannerStore: scannerStore,
            settingsStore: ScanSettingsStore(
                fileURL: directory.appendingPathComponent("settings.json"),
                environment: environment
            ),
            scanJobs: scanJobs,
            acquisitionSessions: acquisitionSessions,
            network: RuntimeButtonFakeNetwork(),
            udpTransportFactory: RuntimeButtonFakeUDPFactory(),
            reachability: ButtonFakeReachability([true, true]),
            armer: armer,
            clock: ButtonFakeClock(12_000)
        )

        #expect(try await controller.start())
        #expect(await runtimeButtonEventually { await controller.state().isArmed })

        var buttonEnvironment = environment
        buttonEnvironment["SCAN_TRIGGER"] = "button"
        #expect(await scanJobs.start(configuration: ScanPipelineConfiguration(environment: buttonEnvironment)))
        await scanJobs.waitUntilIdle()
        #expect(await runtimeButtonEventually { await armer.recoveryCallCount == 1 })

        #expect(await scanJobs.start(configuration: ScanPipelineConfiguration(environment: buttonEnvironment)))
        await scanJobs.waitUntilIdle()

        #expect(await nativeScanner.modes == [.reuseArmed, .reuseArmed])
        #expect(await armer.recoveryWasCancelled)
        #expect(await controller.state().isArmed)
        await controller.stop()
    }
}

private actor RuntimeButtonSessionRecordingScanner: NativeScanExecuting {
    private let acquisitionSessions: ScanSnapAcquisitionSessionCoordinator
    private var results: [ProcessResult]
    private(set) var modes: [ScanSnapAcquisitionSessionMode] = []

    init(
        acquisitionSessions: ScanSnapAcquisitionSessionCoordinator,
        results: [ProcessResult]
    ) {
        self.acquisitionSessions = acquisitionSessions
        self.results = results
    }

    func scan(configuration: ScanPipelineConfiguration) async -> NativeScanResult {
        modes.append(await acquisitionSessions.consumeForAcquisition())
        return NativeScanResult(
            process: results.isEmpty ? ProcessResult(exitStatus: 0) : results.removeFirst()
        )
    }
}

private actor RuntimeButtonRecoveryBlockingArmer: ScanSnapButtonArming {
    private(set) var armCallCount = 0
    private(set) var recoveryCallCount = 0
    private(set) var recoveryWasCancelled = false

    func arm(
        scanner: ScanSnapButtonScannerConfiguration,
        configuration: ScanSnapButtonConfiguration
    ) {
        armCallCount += 1
    }

    func recoverAndArm(
        scanner: ScanSnapButtonScannerConfiguration,
        configuration: ScanSnapButtonConfiguration
    ) async throws {
        recoveryCallCount += 1
        do {
            try await Task.sleep(for: .seconds(60))
        } catch is CancellationError {
            recoveryWasCancelled = true
            throw CancellationError()
        }
    }
}
