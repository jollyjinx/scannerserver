import ScannerServerCore
import Testing

@Test("Button notices require configured source IP and VENS marker")
func buttonNoticeFiltering() async {
    let scannerProvider = ButtonFakeScannerProvider()
    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(scannerProvider: scannerProvider, dispatcher: dispatcher)

    #expect(await lifecycle.processNotice(
        buttonNotice(source: "192.168.1.99"),
        atMilliseconds: 10_000
    ) == .ignored(.unexpectedSource))
    #expect(await lifecycle.processNotice(
        buttonNotice(bytes: [UInt8](repeating: 0, count: 12)),
        atMilliseconds: 10_000
    ) == .ignored(.invalidNotice))

    await scannerProvider.set(nil)
    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 10_000
    ) == .ignored(.scannerNotConfigured))
    #expect(await dispatcher.startedModes.isEmpty)
}

@Test("Only event type 1 (scan button) starts a scan; feed-guide close and startup notices are ignored")
func buttonNoticeEventTypeFiltering() async {
    // 48-byte notices captured from an iX500 over Wi-Fi: length, "VENS", event type, 0, data byte.
    func capturedNotice(type: UInt8, data: UInt8) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 48)
        bytes[3] = 0x30
        bytes.replaceSubrange(4..<8, with: Array("VENS".utf8))
        bytes[11] = type
        bytes[16] = data
        return bytes
    }
    #expect(ScanSnapButtonLifecycleActor.isButtonNotice(capturedNotice(type: 0x01, data: 0x02)))
    #expect(!ScanSnapButtonLifecycleActor.isButtonNotice(capturedNotice(type: 0x10, data: 0x03)))
    #expect(!ScanSnapButtonLifecycleActor.isButtonNotice(capturedNotice(type: 0x21, data: 0x01)))

    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(dispatcher: dispatcher)
    #expect(await lifecycle.processNotice(
        buttonNotice(bytes: capturedNotice(type: 0x10, data: 0x03)),
        atMilliseconds: 10_000
    ) == .ignored(.invalidNotice))
    #expect(await dispatcher.startedModes.isEmpty)
}

@Test("Accepted notice dispatches default mode and enforces debounce and cooldown")
func acceptedButtonScanDebounceAndCooldown() async {
    let mode = buttonMode(id: "receipts")
    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(
        configuration: ScanSnapButtonConfiguration(
            debounceMilliseconds: 3_000,
            cooldownMilliseconds: 1_000
        ),
        modeProvider: ButtonFakeModeProvider(mode: mode),
        dispatcher: dispatcher
    )

    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 10_000
    ) == .scanStarted(modeID: "receipts"))
    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 12_000
    ) == .ignored(.debounce))

    await lifecycle.scanDidFinish(atMilliseconds: 14_000)
    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 14_500
    ) == .ignored(.cooldown))
    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 15_000
    ) == .scanStarted(modeID: "receipts"))

    #expect(await dispatcher.startedModes.map(\.id) == ["receipts", "receipts"])
    #expect(await lifecycle.state.buttonScanInFlight)
}

@Test("A new press while publishing the previous document starts one follow-up scan",
      arguments: [1_325, 241, 3_249, 2_229] as [UInt64])
func pressDuringFinalization(leadMilliseconds: UInt64) async throws {
    // Measured arrival times relative to the previous job finishing. Each press
    // sends three notices, sometimes straddling completion and the cooldown.
    let dispatcher = ButtonFakeScanDispatcher()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(dispatcher: dispatcher, clock: clock)
    await lifecycle.runMaintenance()
    try #require(await eventually { await lifecycle.state.isArmed })
    try #require(await lifecycle.processNotice(buttonNotice()) == .scanStarted(modeID: "button-default"))
    try #require(await lifecycle.scanDidStart(buttonNoticeConfirmsSession: true))
    await lifecycle.feederDidEmpty()

    let finish: UInt64 = 12_000
    let packets = [0, 505, 1_010].map { finish - leadMilliseconds + UInt64($0) }
    for time in packets where time < finish {
        let result = await lifecycle.processNotice(buttonNotice(), atMilliseconds: time)
        #expect(result == (time == packets.first ? .scanQueued : .ignored(.debounce)))
    }
    #expect(await dispatcher.startedModes.count == 1)
    await clock.set(finish)
    await lifecycle.scanDidFinish()
    #expect(await dispatcher.startedModes.count == 2)
    for time in packets where time >= finish {
        _ = await lifecycle.processNotice(buttonNotice(), atMilliseconds: time)
    }
    await clock.set(22_000)
    await lifecycle.scanDidFinish()
    #expect(await dispatcher.startedModes.count == 2)
    await lifecycle.stop()
}

@Test("A distinct button burst can precede the last Wi-Fi image or straddle the empty status",
      arguments: [1_230, 3_631, 839] as [UInt64])
func pressDuringImageTransfer(leadMilliseconds: UInt64) async throws {
    let dispatcher = ButtonFakeScanDispatcher()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(dispatcher: dispatcher, clock: clock)
    await lifecycle.runMaintenance()
    try #require(await eventually { await lifecycle.state.isArmed })
    let first = buttonNotice(port: 50_027)
    let next = buttonNotice(port: 49_995)
    try #require(await lifecycle.processNotice(first) == .scanStarted(modeID: "button-default"))
    try #require(await lifecycle.scanDidStart(buttonNoticeConfirmsSession: true))
    for time: UInt64 in [1_505, 2_010] {
        #expect(await lifecycle.processNotice(first, atMilliseconds: time) == .ignored(.debounce))
    }

    // On the iX500 the motor stops while the server is still receiving images.
    let empty: UInt64 = 12_000
    let burst = [0, 505, 1_010].map { empty - leadMilliseconds + UInt64($0) }
    for time in burst where time < empty {
        let result = await lifecycle.processNotice(next, atMilliseconds: time)
        #expect(result == (time == burst.first ? .scanQueued : .ignored(.debounce)))
    }
    await lifecycle.feederDidEmpty()
    for time in burst where time >= empty {
        #expect(await lifecycle.processNotice(next, atMilliseconds: time) == .ignored(.debounce))
    }
    #expect(await dispatcher.startedModes.count == 1)
    await clock.set(15_000)
    await lifecycle.scanDidFinish()
    #expect(await dispatcher.startedModes.count == 2)
    await lifecycle.stop()
}

@Test("A press during a web scan cannot queue a scan through a trailing packet or an invalid notice")
func busyPressCrossesFeederBoundary() async throws {
    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(dispatcher: dispatcher)
    await lifecycle.runMaintenance()
    try #require(await eventually { await lifecycle.state.isArmed })
    try #require(await lifecycle.scanDidStart())
    #expect(await lifecycle.processNotice(buttonNotice(), atMilliseconds: 10_000) == .ignored(.scanRunning))
    await lifecycle.feederDidEmpty()
    #expect(await lifecycle.processNotice(buttonNotice(), atMilliseconds: 10_500) == .ignored(.debounce))
    #expect(await lifecycle.processNotice(
        buttonNotice(source: "192.168.1.99"), atMilliseconds: 14_000
    ) == .ignored(.unexpectedSource))
    #expect(await lifecycle.processNotice(
        buttonNotice(bytes: []), atMilliseconds: 14_000
    ) == .ignored(.invalidNotice))
    await lifecycle.scanDidFinish(atMilliseconds: 16_000)
    #expect(await dispatcher.startedModes.isEmpty)
    await lifecycle.stop()
}

@Test("Each handoff remembers the initiating UDP source even with time filters disabled")
func repeatedButtonBurstsAcrossScans() async throws {
    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(
        configuration: ScanSnapButtonConfiguration(debounceMilliseconds: 0, cooldownMilliseconds: 0),
        dispatcher: dispatcher
    )
    await lifecycle.runMaintenance()
    try #require(await eventually { await lifecycle.state.isArmed })
    let first = buttonNotice(port: 50_027)
    let next = buttonNotice(port: 49_995)
    try #require(await lifecycle.processNotice(first) == .scanStarted(modeID: "button-default"))
    try #require(await lifecycle.scanDidStart(buttonNoticeConfirmsSession: true))
    #expect(await lifecycle.processNotice(first) == .ignored(.scanRunning))
    #expect(await lifecycle.processNotice(next) == .scanQueued)
    #expect(await lifecycle.processNotice(buttonNotice(port: 58_675)) == .ignored(.debounce))
    await lifecycle.feederDidEmpty()
    await lifecycle.scanDidFinish()
    try #require(await lifecycle.scanDidStart(buttonNoticeConfirmsSession: true))
    #expect(await lifecycle.processNotice(next) == .ignored(.scanRunning))
    await lifecycle.feederDidEmpty()
    await lifecycle.scanDidFinish()
    #expect(await dispatcher.startedModes.count == 2)
    await lifecycle.stop()
}

@Test("A queued press is discarded when the scanner changes, restarts or stops",
      arguments: ["change", "restart", "stop"])
func pendingPressInvalidation(reason: String) async throws {
    let provider = ButtonFakeScannerProvider()
    let dispatcher = ButtonFakeScanDispatcher()
    let lifecycle = makeLifecycle(scannerProvider: provider, dispatcher: dispatcher)
    await lifecycle.runMaintenance()
    try #require(await eventually { await lifecycle.state.isArmed })
    try #require(await lifecycle.scanDidStart())
    await lifecycle.feederDidEmpty()
    #expect(await lifecycle.processNotice(buttonNotice(), atMilliseconds: 10_000) == .scanQueued)
    switch reason {
    case "change":
        var scanner = buttonScannerConfiguration()
        scanner.scannerIPAddress = "192.168.1.99"
        await provider.set(scanner)
    case "restart": await lifecycle.requestRearm()
    default: await lifecycle.stop()
    }
    await lifecycle.scanDidFinish(atMilliseconds: 11_000)
    #expect(await dispatcher.startedModes.isEmpty)
    await lifecycle.stop()
}

@Test("Busy scans defer arming; unreachable scanners retry and post-scan hook rearms")
func busyReachabilityRetryAndRearm() async {
    let dispatcher = ButtonFakeScanDispatcher()
    await dispatcher.setBusy(true)
    let reachability = ButtonFakeReachability([false, true, true])
    let armer = ButtonFakeArmer()
    let clock = ButtonFakeClock(0)
    let configuration = ScanSnapButtonConfiguration(
        armIntervalMilliseconds: 60_000,
        reachabilityPort: 53_219,
        reachabilityTimeoutMilliseconds: 700,
        reachabilityIntervalMilliseconds: 3_000
    )
    let lifecycle = makeLifecycle(
        configuration: configuration,
        dispatcher: dispatcher,
        reachability: reachability,
        armer: armer,
        clock: clock
    )

    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 1_000
    ) == .ignored(.scanRunning))
    await lifecycle.runMaintenance(atMilliseconds: 0)
    #expect(await reachability.calls.isEmpty)

    await dispatcher.setBusy(false)
    await lifecycle.runMaintenance(atMilliseconds: 0)
    #expect(await reachability.calls.count == 1)
    #expect(await lifecycle.state.nextReachabilityAtMilliseconds == 3_000)

    await lifecycle.runMaintenance(atMilliseconds: 2_999)
    #expect(await reachability.calls.count == 1)
    await clock.set(3_000)
    await lifecycle.runMaintenance(atMilliseconds: 3_000)
    #expect(await eventually { await lifecycle.state.isArmed })
    #expect(await armer.calls.count == 1)
    #expect(await reachability.calls.last?.port == 53_219)
    #expect(await reachability.calls.last?.timeoutMilliseconds == 700)

    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 10_000
    ) == .scanStarted(modeID: "button-default"))
    await lifecycle.scanDidFinish(atMilliseconds: 12_000)
    #expect(await lifecycle.state.rearmRequested)
    await clock.set(12_000)
    await lifecycle.runMaintenance(atMilliseconds: 12_000)
    #expect(await eventually { await armer.calls.count == 2 })
    #expect(await eventually { await lifecycle.state.isArmed })
}

@Test("Failed scans recover the scanner session before re-arming")
func failedScanRecoversBeforeRearming() async {
    let reachability = ButtonFakeReachability([true])
    let armer = ButtonFakeArmer()
    let clock = ButtonFakeClock(12_000)
    let lifecycle = makeLifecycle(reachability: reachability, armer: armer, clock: clock)

    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 10_000
    ) == .scanStarted(modeID: "button-default"))
    await lifecycle.scanDidFinish(succeeded: false, atMilliseconds: 12_000)

    await lifecycle.runMaintenance(atMilliseconds: 12_000)

    #expect(await eventually { await armer.recoveryCalls.count == 1 })
    #expect(await armer.calls.isEmpty)
    #expect(await eventually { await lifecycle.state.isArmed })
}

@Test("Configuration-change hook disarms and schedules an immediate reachable rearm")
func configurationChangeRearmHook() async {
    let reachability = ButtonFakeReachability([true, true])
    let armer = ButtonFakeArmer()
    let clock = ButtonFakeClock(2_000)
    let lifecycle = makeLifecycle(reachability: reachability, armer: armer, clock: clock)

    await lifecycle.runMaintenance(atMilliseconds: 2_000)
    #expect(await eventually { await lifecycle.state.isArmed })

    await lifecycle.scannerConfigurationDidChange()
    #expect(await lifecycle.state.isArmed)
    #expect(await armer.calls.count == 2)
}

@Test("Fresh setup waits for the first button session to become armed")
func freshSetupWaitsForInitialButtonArming() async {
    let scannerProvider = ButtonFakeScannerProvider(nil)
    let reachability = ButtonFakeReachability([true])
    let armer = ButtonFakeArmer()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(
        scannerProvider: scannerProvider,
        reachability: reachability,
        armer: armer,
        clock: clock
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await lifecycle.state.nextReachabilityAtMilliseconds == 4_000)

    await scannerProvider.set(buttonScannerConfiguration())
    await lifecycle.scannerConfigurationDidChange()

    #expect(await lifecycle.state.isArmed)
    #expect(await reachability.calls.count == 1)
    #expect(await armer.calls.count == 1)
}

@Test("Startup advertisements re-arm once per boot advertisement burst")
func startupAdvertisementRearmsAfterPowerOn() async {
    let reachability = ButtonFakeReachability([true, true, true])
    let armer = ButtonFakeArmer()
    let heartbeat = ButtonFakeHeartbeat()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(
        configuration: ScanSnapButtonConfiguration(startupRearmDebounceMilliseconds: 3_000),
        reachability: reachability,
        armer: armer,
        heartbeat: heartbeat,
        clock: clock
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await eventually { await armer.calls.count == 1 })
    #expect(await eventually { await heartbeat.startCalls.count == 1 })

    let advertisement = ScanSnapStartupAdvertisement(
        scannerIPAddress: "192.168.1.44",
        scannerMACAddress: "02:11:22:33:44:55"
    )
    await clock.set(10_000)
    await lifecycle.scannerDidAdvertiseStartup(advertisement)
    #expect(await eventually { await armer.calls.count == 2 })
    #expect(await lifecycle.state.lastStartupAdvertisementAtMilliseconds == 10_000)

    await clock.set(11_000)
    await lifecycle.scannerDidAdvertiseStartup(advertisement)
    #expect(await armer.calls.count == 2)

    await clock.set(15_000)
    await lifecycle.scannerDidAdvertiseStartup(advertisement)
    #expect(await eventually { await armer.calls.count == 3 })
}

@Test("A successful scan resumes the handed-off button session without registering again")
func successfulScanResumesHandedOffSession() async {
    let reachability = ButtonFakeReachability([true, true])
    let armer = ButtonFakeArmer()
    let heartbeat = ButtonFakeHeartbeat()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(
        reachability: reachability,
        armer: armer,
        heartbeat: heartbeat,
        clock: clock
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await eventually { await lifecycle.state.isArmed })
    #expect(await lifecycle.scanDidStart())
    #expect(!(await lifecycle.state.isArmed))
    #expect(await armer.releaseCalls.count == 1)

    await clock.set(2_000)
    await lifecycle.scanDidFinish()

    #expect(await armer.calls.count == 1)
    #expect(await eventually { await heartbeat.startCalls.count == 2 })
    #expect(await lifecycle.state.isArmed)
}

@Test("Full safety re-arm finalizes the retained button session first")
func fullSafetyRearmFinalizesRetainedSession() async {
    let armer = ButtonFakeArmer()
    let clock = ButtonFakeClock(1_000)
    let lifecycle = makeLifecycle(
        configuration: ScanSnapButtonConfiguration(
            armIntervalMilliseconds: 1_000,
            healthCheckIntervalMilliseconds: 10_000
        ),
        reachability: ButtonFakeReachability([true]),
        armer: armer,
        clock: clock
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await eventually { await lifecycle.state.isArmed })

    await clock.set(2_000)
    await lifecycle.runMaintenance(atMilliseconds: 2_000)

    #expect(await eventually { await armer.calls.count == 2 })
    #expect(await armer.releaseCalls.count == 1)
}

@Test("Healthy sessions are not periodically replaced by default")
func healthySessionHasNoDefaultSafetyRearm() async {
    let armer = ButtonFakeArmer()
    let lifecycle = makeLifecycle(
        reachability: ButtonFakeReachability([true, true]),
        armer: armer
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await eventually { await lifecycle.state.isArmed })
    #expect(await lifecycle.state.nextArmAtMilliseconds == nil)

    await lifecycle.runMaintenance(atMilliseconds: 3_600_000)

    #expect(await armer.calls.count == 1)
    #expect(await armer.releaseCalls.isEmpty)
    #expect(await lifecycle.state.isArmed)
}

@Test("Stop cancels listener and in-progress arming and closes UDP transport")
func buttonLifecycleCancellationAndShutdown() async throws {
    let transport = ButtonFakeUDPTransport(boundPort: 50_555)
    let factory = ButtonFakeUDPFactory(transport: transport)
    let armer = ButtonFakeArmer(behavior: .waitForCancellation)
    let lifecycle = makeLifecycle(
        configuration: ScanSnapButtonConfiguration(listenerPort: 50_001),
        udpFactory: factory,
        reachability: ButtonFakeReachability([true]),
        armer: armer
    )

    #expect(try await lifecycle.start())
    #expect(await eventually { await lifecycle.state.isArming })
    #expect(await lifecycle.state.boundPort == 50_555)
    #expect(await transport.bindCalls == [.anyIPv4(port: 50_001)])

    await lifecycle.stop()

    #expect(await transport.isClosed)
    #expect(await armer.wasCancelled)
    let state = await lifecycle.state
    #expect(!state.isRunning)
    #expect(!state.isArming)
    #expect(state.boundPort == nil)
}

@Test("Stop invalidates suspended notice processing and restart accepts new work")
func stopInvalidatesSuspendedNoticeProcessing() async throws {
    let gate = ButtonAsyncGate()
    let scannerProvider = ButtonGatedScannerProvider(gate: gate)
    let dispatcher = ButtonFakeScanDispatcher()
    let transport = ButtonFakeUDPTransport(boundPort: 55_265)
    let lifecycle = makeLifecycle(
        udpFactory: ButtonFakeUDPFactory(transport: transport),
        scannerProvider: scannerProvider,
        dispatcher: dispatcher
    )

    let noticeTask = Task {
        await lifecycle.processNotice(buttonNotice(), atMilliseconds: 10_000)
    }
    #expect(await eventually { await gate.waiterCount == 1 })

    await lifecycle.stop()
    await gate.releaseAll()

    #expect(await noticeTask.value == .ignored(.disabled))
    #expect(await dispatcher.startedModes.isEmpty)

    #expect(try await lifecycle.start())
    #expect(await lifecycle.processNotice(
        buttonNotice(),
        atMilliseconds: 20_000
    ) == .scanStarted(modeID: "button-default"))
    #expect(await dispatcher.startedModes.map(\.id) == ["button-default"])
    await lifecycle.stop()
}

@Test("Stop invalidates suspended maintenance without poisoning restart arming")
func stopInvalidatesSuspendedMaintenance() async throws {
    let gate = ButtonAsyncGate()
    let scannerProvider = ButtonGatedScannerProvider(gate: gate)
    let armer = ButtonFakeArmer()
    let lifecycle = makeLifecycle(
        udpFactory: ButtonFakeUDPFactory(),
        scannerProvider: scannerProvider,
        armer: armer
    )

    let maintenanceTask = Task {
        await lifecycle.runMaintenance(atMilliseconds: 1_000)
    }
    #expect(await eventually { await gate.waiterCount == 1 })

    await lifecycle.stop()
    await gate.releaseAll()
    await maintenanceTask.value

    #expect(await armer.calls.isEmpty)
    #expect(try await lifecycle.start())
    #expect(await eventually(attempts: 500) { await armer.calls.count == 1 })
    #expect(await eventually { await lifecycle.state.isArmed })
    await lifecycle.stop()
}

@Test("A stale arming completion cannot poison a restarted lifecycle")
func staleArmingCompletionCannotPoisonRestart() async throws {
    let gate = ButtonAsyncGate()
    let armer = ButtonGatedArmer(firstCallGate: gate)
    let lifecycle = makeLifecycle(
        udpFactory: ButtonFakeUDPFactory(),
        reachability: ButtonFakeReachability([true, true]),
        armer: armer
    )

    await lifecycle.runMaintenance(atMilliseconds: 1_000)
    #expect(await eventually { await gate.waiterCount == 1 })
    #expect(await lifecycle.state.isArming)

    let stopTask = Task { await lifecycle.stop() }
    #expect(await eventually { !(await lifecycle.state.isArming) })
    await gate.releaseAll()
    await stopTask.value

    var state = await lifecycle.state
    #expect(!state.isArmed)
    #expect(!state.isArming)

    #expect(try await lifecycle.start())
    await armer.waitForCallCount(2)
    #expect(await eventually { await lifecycle.state.isArmed })
    state = await lifecycle.state
    #expect(state.isRunning)
    #expect(!state.isArming)
    await lifecycle.stop()
}

@Test("Listener retries transient failures with bounded backoff and a fresh transport")
func listenerRetriesTransientFailures() async throws {
    let failedTransports = (0..<8).map {
        ButtonFakeUDPTransport(boundPort: UInt16(50_000 + $0), receiveBehavior: .fail)
    }
    let replacement = ButtonFakeUDPTransport(boundPort: 55_265)
    let factory = ButtonFakeUDPFactory(transports: failedTransports + [replacement])
    let sleeper = ButtonFakeSleeper()
    let lifecycle = makeLifecycle(udpFactory: factory, sleeper: sleeper)

    #expect(try await lifecycle.start())
    await factory.waitForMakeCalls(9)
    await replacement.waitUntilBound()
    #expect(await lifecycle.state.boundPort == 55_265)
    #expect(await sleeper.delays == [100, 200, 400, 800, 1_600, 3_000, 3_000, 3_000])
    for transport in failedTransports {
        #expect(await transport.isClosed)
    }

    await lifecycle.stop()
    #expect(await replacement.isClosed)
}

@Test("Stopping during listener backoff cancels retry supervision")
func stopCancelsListenerBackoff() async throws {
    let failedTransport = ButtonFakeUDPTransport(boundPort: 50_001, receiveBehavior: .fail)
    let unusedReplacement = ButtonFakeUDPTransport(boundPort: 50_002)
    let factory = ButtonFakeUDPFactory(transports: [failedTransport, unusedReplacement])
    let sleeper = ButtonFakeSleeper(behavior: .waitForCancellation)
    let lifecycle = makeLifecycle(udpFactory: factory, sleeper: sleeper)

    #expect(try await lifecycle.start())
    await sleeper.waitForDelayCount(1)
    #expect(await sleeper.delays == [100])

    await lifecycle.stop()

    #expect(await sleeper.wasCancelled)
    #expect(await factory.makeCalls == 1)
    #expect(!(await lifecycle.state.isRunning))
}

private func makeLifecycle(
    configuration: ScanSnapButtonConfiguration = ScanSnapButtonConfiguration(),
    udpFactory: any ScanSnapUDPTransportFactory = ButtonFakeUDPFactory(),
    scannerProvider: any ScanSnapButtonScannerConfigurationProviding = ButtonFakeScannerProvider(),
    modeProvider: any ScanSnapButtonModeProviding = ButtonFakeModeProvider(),
    dispatcher: any ScanSnapButtonScanDispatching = ButtonFakeScanDispatcher(),
    reachability: any ScanSnapButtonReachabilityChecking = ButtonFakeReachability(),
    armer: any ScanSnapButtonArming = ButtonFakeArmer(),
    heartbeat: any ScanSnapButtonHeartbeatControlling = NoopScanSnapButtonHeartbeat(),
    clock: any ScanSnapButtonClock = ButtonFakeClock(),
    sleeper: any ScanSnapSleeper = ButtonFakeSleeper()
) -> ScanSnapButtonLifecycleActor {
    ScanSnapButtonLifecycleActor(
        configuration: configuration,
        udpTransportFactory: udpFactory,
        scannerProvider: scannerProvider,
        modeProvider: modeProvider,
        scanDispatcher: dispatcher,
        reachability: reachability,
        armer: armer,
        heartbeat: heartbeat,
        clock: clock,
        sleeper: sleeper
    )
}
