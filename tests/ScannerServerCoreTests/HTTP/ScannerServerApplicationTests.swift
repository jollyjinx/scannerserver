import Foundation
import Hummingbird
import HummingbirdTesting
@testable import ScannerServerCore
import Testing
import ZIPFoundation

@Suite("Scanner server HTTP application")
struct ScannerServerApplicationTests {
    @Test("Service configuration preserves the container environment contract")
    func environmentConfiguration() throws {
        let defaults = try ScannerServerServiceConfiguration(environment: [:])
        #expect(defaults.hostname == "0.0.0.0")
        #expect(defaults.port == 8080)

        let configured = try ScannerServerServiceConfiguration(
            environment: ["WEB_HOST": "127.0.0.1", "WEB_PORT": "9090"]
        )
        #expect(configured.hostname == "127.0.0.1")
        #expect(configured.port == 9090)
    }

    @Test("Invalid ports fail during startup validation", arguments: ["invalid", "0", "65536"])
    func invalidPort(value: String) {
        #expect(throws: ScannerServerConfigurationError.self) {
            try ScannerServerServiceConfiguration(environment: ["WEB_PORT": value])
        }
    }

    @Test("Health and functional index routes are available")
    func baselineRoutes() async throws {
        let fixture = try HTTPFixture(environment: [
            "SCAN_BACKEND": "sane",
            "SCANNERSERVER_VERSION": "2026.08.08.231742",
        ])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body) == "ok\n")
            }
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/html; charset=utf-8")
                #expect(body.contains("<h1>scannerserver</h1>"))
                #expect(body.contains(#"<link rel="icon" type="image/svg+xml" href="/favicon.svg?v=ix500">"#))
                #expect(body.contains(
                    "Version <a href=\"https://github.com/jollyjinx/scannerserver/releases\">2026.08.08.231742</a>"
                ))
                #expect(body.contains("action=\"/scan\""))
                #expect(body.contains("name=\"mode_id\""))
                #expect(body.contains("href=\"/documents\""))
                #expect(body.contains("href=\"/presets\""))
                #expect(body.contains("href=\"/workers\""))
                #expect(body.contains("href=\"/settings\""))
                #expect(body.contains(">Scan Settings</a>"))
                #expect(body.contains(">Network Setup</a>"))
                #expect(body.contains("`/updates?since=${revision}`"))
                #expect(body.contains("`/documents/updates?since=${revision}`"))
                #expect(!body.contains("SCANNER_SERVER_REVISION"))
                #expect(!body.contains("SCANNER_SERVER_VERSION"))
            }
            try await client.execute(uri: "/favicon.svg?v=ix500", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "image/svg+xml")
                #expect(String(buffer: response.body).contains("<title>ScanSnap iX500</title>"))
            }
            try await client.execute(uri: "/version", method: .get) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body) == "2026.08.08.231742\n")
            }
            try await client.execute(uri: "/health", method: .post) { response in
                #expect(response.status == .notFound || response.status == .methodNotAllowed)
            }
        }
    }

    @Test("Development builds and blank version overrides use a truthful fallback")
    func developmentVersionFallback() {
        #expect(ScannerServerBuildInformation(environment: [:]).version == "development")
        #expect(
            ScannerServerBuildInformation(environment: ["SCANNERSERVER_VERSION": "  "]).version
                == "development"
        )
    }

    @Test("Refreshing retries an unusable scan directory and recovers after it is repaired")
    func unusableScanDirectory() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.outputDirectory)
        try Data("not a directory".utf8).write(to: fixture.outputDirectory)
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .serviceUnavailable)
                #expect(response.headers[.contentType] == "text/html; charset=utf-8")
                #expect(body.contains("Scan directory is not accessible"))
                #expect(body.contains("SCAN_OUTPUT_DIR"))
                #expect(body.contains(fixture.outputDirectory.path))
                #expect(!body.contains("action=\"/scan\""))
            }

            try FileManager.default.removeItem(at: fixture.outputDirectory)
            try FileManager.default.createDirectory(
                at: fixture.outputDirectory,
                withIntermediateDirectories: true
            )

            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("action=\"/scan\""))
                #expect(!body.contains("Scan directory is not accessible"))
            }
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
            }
        }
    }

    @Test("The startup access check creates a missing scan directory and removes its probe")
    func scanDirectoryAccessCheck() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let scanDirectory = root.appendingPathComponent("scans", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let issue = ScanDirectoryAccessIssue.check(directory: scanDirectory)
        let contents = try FileManager.default.contentsOfDirectory(atPath: scanDirectory.path)

        #expect(issue == nil)
        #expect(contents.isEmpty)
    }

    @Test("Browser update request completes only after a server state revision")
    func browserUpdates() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()
        let revision = await fixture.scanJobs.webUpdates.notify()

        try await application.test(.router) { client in
            try await client.execute(uri: "/updates?since=0", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/plain; charset=utf-8")
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(String(buffer: response.body) == "\(revision)\n")
            }
            try await client.execute(uri: "/updates?since=invalid", method: .get) { response in
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test("Document updates return replaceable results without navigating the page")
    func documentUpdates() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let fileName = "2026-08-21.100003.pdf"
        try Data("pdf".utf8).write(to: fixture.outputDirectory.appendingPathComponent(fileName))
        let application = try fixture.application()
        let revision = await fixture.scanJobs.webUpdates.notify()

        try await application.test(.router) { client in
            try await client.execute(uri: "/documents/updates?since=0", method: .get) { response in
                let data = Data(buffer: response.body)
                let object = try #require(
                    try JSONSerialization.jsonObject(with: data) as? [String: Any]
                )
                let html = try #require(object["html"] as? String)

                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                #expect(object["revision"] as? Int == Int(revision))
                #expect(html.hasPrefix("<div data-document-results>"))
                #expect(html.contains(fileName))
                #expect(!html.contains("<html"))
                #expect(!html.contains("data-pdf-drop-zone"))
            }
            try await client.execute(
                uri: "/documents/updates?since=invalid",
                method: .get
            ) { response in
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test("OCR workers register, appear for approval, and heartbeat through the worker API")
    func ocrWorkers() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()
        let registration = OCRWorkerRegistrationRequest(
            workerID: "mac-studio-1",
            authenticationToken: String(repeating: "a", count: 64),
            displayName: "Mac Studio & OCR",
            hostname: "mac-studio.local",
            workerVersion: "development",
            architecture: "arm64",
            cpuCount: 12,
            maxConcurrentJobs: 1,
            ocrLanguages: ["deu", "eng"]
        )

        try await application.test(.router) { client in
            try await client.execute(
                uri: "/api/ocr-workers/register",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(registration))
            ) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body).contains(#""availability":"pending-approval""#))
            }
            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("Internal worker"))
                #expect(body.contains("action=\"/internal-worker/pause\""))
                #expect(body.contains("action=\"/internal-worker/settings\""))
                #expect(body.contains(#"<select name="cpu_limit">"#))
                #expect(body.contains(#"<select name="priority">"#))
                #expect(body.contains(#"data-workers-panel"#))
                #expect(body.contains(#"data-instant-worker-settings"#))
                #expect(!body.contains("Save worker settings"))
                #expect(!body.contains(#"<meta http-equiv="refresh""#))
                #expect(body.contains("Mac Studio &amp; OCR"))
                #expect(body.contains("12 CPUs · 1 concurrent page max"))
                #expect(body.contains("Approval required"))
                #expect(body.contains("action=\"/workers/mac-studio-1/approve\""))
            }
            try await client.execute(uri: "/internal-worker/pause", method: .post) { response in
                expectRedirect(response, to: "/workers")
            }
            #expect(await fixture.internalOCRWorker.isPaused)
            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Local OCR is stopped"))
                #expect(body.contains("action=\"/internal-worker/resume\""))
            }
            try await client.execute(uri: "/internal-worker/resume", method: .post) { response in
                expectRedirect(response, to: "/workers")
            }
            #expect(await fixture.internalOCRWorker.isPaused == false)
            try await postForm(
                client,
                uri: "/internal-worker/settings",
                body: "cpu_limit=2&priority=fallback-only"
            ) { response in
                expectRedirect(response, to: "/workers")
            }
            #expect(await fixture.internalOCRWorker.settings.configuredCPULimit == 2)
            #expect(await fixture.internalOCRWorker.settings.priority == .fallbackOnly)
            try await client.execute(
                uri: "/workers/mac-studio-1/approve",
                method: .post
            ) { response in
                expectRedirect(response, to: "/workers")
            }
            let heartbeat = OCRWorkerHeartbeatRequest(
                authenticationToken: registration.authenticationToken,
                runningJobs: 1
            )
            try await client.execute(
                uri: "/api/ocr-workers/mac-studio-1/heartbeat",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(heartbeat))
            ) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body).contains(#""availability":"busy""#))
            }
            try await client.execute(uri: "/api/ocr-workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains(#""workerID":"mac-studio-1""#))
                #expect(!body.contains(registration.authenticationToken))
            }
            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("action=\"/workers/mac-studio-1/pause\""))
                #expect(body.contains("action=\"/workers/mac-studio-1/delete\""))
            }
            try await client.execute(
                uri: "/workers/mac-studio-1/pause",
                method: .post
            ) { response in
                expectRedirect(response, to: "/workers")
            }
            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Paused"))
                #expect(body.contains("action=\"/workers/mac-studio-1/resume\""))
            }
            try await client.execute(
                uri: "/workers/mac-studio-1/resume",
                method: .post
            ) { response in
                expectRedirect(response, to: "/workers")
            }
            try await client.execute(
                uri: "/workers/mac-studio-1/delete",
                method: .post
            ) { response in
                expectRedirect(response, to: "/workers")
            }
            try await client.execute(uri: "/api/ocr-workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(!body.contains(#""workerID":"mac-studio-1""#))
            }
        }
    }

    @Test("Approved workers lease, download, renew, and atomically upload verified OCR jobs")
    func ocrWorkerJobTransfer() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()
        let token = String(repeating: "a", count: 64)
        let registration = OCRWorkerRegistrationRequest(
            workerID: "transfer-worker",
            authenticationToken: token,
            displayName: "Transfer Worker",
            hostname: "worker.local",
            workerVersion: "development",
            architecture: "arm64",
            cpuCount: 8,
            maxConcurrentJobs: 1,
            ocrLanguages: ["deu", "eng"]
        )
        let source = Data("%PDF-1.4\nsource\n".utf8)
        let result = Data("%PDF-1.4\nsearchable result\n".utf8)
        let workspace = fixture.outputDirectory.appendingPathComponent(
            ".ocr-work.test-transfer",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let sourceURL = workspace.appendingPathComponent("source.pdf")
        let outputURL = workspace.appendingPathComponent("result.ocr.pdf")
        try source.write(to: sourceURL)
        _ = try await fixture.ocrWorkerJobs.enqueue(OCRWorkerJobManifest(
            jobID: "transfer-job",
            sourcePath: sourceURL.path,
            outputPath: outputURL.path,
            sourceByteCount: Int64(source.count),
            sourceSHA256: OCRWorkerSHA256.hexDigest(source),
            ocrLanguages: ["deu", "eng"],
            ocrEnabled: true,
            removeBlankPages: false,
            cropPages: false,
            containerArguments: ["--language", "deu+eng", "/work/source.pdf", "/work/result.pdf"],
            metadata: OCRWorkerJobMetadata(
                documentName: "2026-08-15.143000.pdf",
                batchID: "stream-batch",
                pageNumber: 3,
                operations: ["remove blank pages", "trim/crop", "OCR (deu+eng)"]
            )
        ))

        try await application.test(.router) { client in
            try await client.execute(
                uri: "/api/ocr-workers/register",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(registration))
            ) { response in #expect(response.status == .ok) }
            try await client.execute(
                uri: "/workers/transfer-worker/approve",
                method: .post
            ) { response in expectRedirect(response, to: "/workers") }

            let poll = OCRWorkerJobPollRequest(authenticationToken: token, waitSeconds: 0)
            var capturedLease: OCRWorkerJobLease?
            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/lease",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(poll))
            ) { response in
                #expect(response.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                capturedLease = try decoder.decode(
                    OCRWorkerJobLease.self,
                    from: Data(response.body.readableBytesView)
                )
            }
            let lease = try #require(capturedLease)

            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("Processing now"))
                #expect(body.contains("2026-08-15.143000.pdf · page 3"))
                #expect(body.contains("remove blank pages · trim/crop · OCR (deu+eng)"))
                #expect(body.contains("Transfer Worker · attempt 1"))
                #expect(!body.contains("<h3>source.pdf</h3>"))
            }

            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/transfer-job/source",
                method: .get,
                headers: [
                    .authorization: "Bearer \(token)",
                    .ifMatch: lease.leaseToken,
                ]
            ) { response in
                #expect(response.status == .ok)
                #expect(Data(response.body.readableBytesView) == source)
                #expect(response.headers[.eTag] == OCRWorkerSHA256.hexDigest(source))
            }

            let renewal = OCRWorkerJobLeaseRequest(
                authenticationToken: token,
                leaseToken: lease.leaseToken
            )
            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/transfer-job/renew",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(renewal))
            ) { response in #expect(response.status == .ok) }

            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/transfer-job/result",
                method: .post,
                headers: [
                    .contentType: "application/pdf",
                    .authorization: "Bearer \(token)",
                    .ifMatch: lease.leaseToken,
                ],
                body: ByteBuffer(data: result)
            ) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body).contains(#""status":"succeeded""#))
            }
            try await client.execute(uri: "/workers", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("pages/min · 1 page"))
                #expect(body.contains("Recent completed jobs"))
                #expect(body.contains("Succeeded"))
            }

            let outsideURL = fixture.root.appendingPathComponent("outside.pdf")
            try source.write(to: outsideURL)
            let escapedSourceURL = workspace.appendingPathComponent("escaped-source.pdf")
            try FileManager.default.createSymbolicLink(
                at: escapedSourceURL,
                withDestinationURL: outsideURL
            )
            _ = try await fixture.ocrWorkerJobs.enqueue(OCRWorkerJobManifest(
                jobID: "escaped-source-job",
                sourcePath: escapedSourceURL.path,
                outputPath: fixture.outputDirectory.appendingPathComponent("escaped.ocr.pdf").path,
                sourceByteCount: Int64(source.count),
                sourceSHA256: OCRWorkerSHA256.hexDigest(source),
                ocrLanguages: ["deu", "eng"],
                ocrEnabled: true,
                removeBlankPages: false,
                cropPages: false
            ))
            var capturedEscapedLease: OCRWorkerJobLease?
            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/lease",
                method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(data: try JSONEncoder().encode(poll))
            ) { response in
                #expect(response.status == .ok)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                capturedEscapedLease = try decoder.decode(
                    OCRWorkerJobLease.self,
                    from: Data(response.body.readableBytesView)
                )
            }
            let escapedLease = try #require(capturedEscapedLease)
            try await client.execute(
                uri: "/api/ocr-workers/transfer-worker/jobs/escaped-source-job/source",
                method: .get,
                headers: [
                    .authorization: "Bearer \(token)",
                    .ifMatch: escapedLease.leaseToken,
                ]
            ) { response in
                #expect(response.status == .conflict)
                #expect(String(buffer: response.body).contains("outside the scan directory"))
            }
        }

        #expect(try Data(contentsOf: outputURL) == result)
        #expect(await fixture.ocrWorkerJobs.report().history.first { $0.jobID == "transfer-job" }?.status == .succeeded)
    }

    @Test("First-run discovery polling preserves manual form input")
    func discoveryRefresh() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let scannerSetup = RunningDiscoverySetupService()
        let application = try fixture.application(scannerSetup: scannerSetup)

        try await application.test(.router) { client in
            try await client.execute(uri: "/settings", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(!body.contains(#"<meta http-equiv="refresh""#))
                #expect(body.contains(#"fetch("/setup/scanners/state""#))
                #expect(body.contains("data-scanner-devices"))
                #expect(body.contains("You can use manual setup at the same time."))
                #expect(body.contains("Scanner IPv4 address or host name"))
                #expect(body.contains("Scanner password or product serial number"))
                #expect(body.contains("sessionStorage"))
                #expect(!body.contains(#"name="scanner_security_key""#))
            }
            try await client.execute(uri: "/setup/scanners/state", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                #expect(response.headers[.cacheControl] == "no-store")
                #expect(body.contains(#""discoveryInProgress":true"#))
                #expect(body.contains(#""ipAddress":"192.0.2.44""#))
                #expect(body.contains(#""needsPassword":false"#))
            }
        }
    }

    @Test("Manual scanner setup uses one unified credential field")
    func unifiedManualCredentialForm() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let application = try fixture.application(scannerSetup: PasswordNeededSetupService())

        try await application.test(.router) { client in
            try await client.execute(uri: "/settings", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("action=\"/setup/scanners/manual\""))
                #expect(body.contains("name=\"scanner_ip\""))
                #expect(body.contains("name=\"scanner_credential\""))
                #expect(body.contains("Scanner password or product serial number"))
                #expect(body.contains("If you never changed the scanner password"))
                #expect(!body.contains("name=\"scanner_serial\""))
                #expect(!body.contains("name=\"scanner_mac\""))
                #expect(!body.contains("name=\"scanner_password\""))
                #expect(!body.contains("name=\"scanner_security_key\""))
                #expect(body.contains("sessionStorage"))
                #expect(body.contains("restoreSubmittedIPAddress"))
            }
        }
    }

    @Test("Scan page shows a queued press until the session resets")
    func queuedButtonPress() async throws {
        let fixture = try HTTPFixture(environment: [
            "SCAN_BACKEND": "wifi", "SCANNER_IP": "192.168.1.44", "SCANSNAP_PAIRING_KEY": "fixture-key",
        ])
        defer { fixture.remove() }
        let changes = ScanSnapButtonConfigurationChangeCoordinator()
        let updates = fixture.scanJobs.webUpdates
        let lifecycle = ScanSnapButtonLifecycleActor(
            udpTransportFactory: ButtonFakeUDPFactory(),
            scannerProvider: ButtonFakeScannerProvider(),
            modeProvider: ButtonFakeModeProvider(),
            scanDispatcher: ButtonFakeScanDispatcher(),
            reachability: ButtonFakeReachability(),
            armer: ButtonFakeArmer(),
            webUpdates: updates,
            clock: ButtonFakeClock(1_000)
        )
        await changes.attach(lifecycle: lifecycle)
        await lifecycle.runMaintenance()
        try #require(await eventually { await lifecycle.state.isArmed })
        try #require(await lifecycle.processNotice(buttonNotice()) == .scanStarted(modeID: "button-default"))
        try #require(await lifecycle.scanDidStart(buttonNoticeConfirmsSession: true))
        let application = try fixture.application(buttonConfigurationChanges: changes)
        try await application.test(.router) { client in
            let revision = await updates.currentRevision
            try await client.execute(uri: "/", method: .get) { response in
                #expect(!String(buffer: response.body).contains("Next scan queued"))
            }
            try #require(await lifecycle.processNotice(buttonNotice(port: 49_995), atMilliseconds: 8_000) == .scanQueued)
            let queuedRevision = await updates.currentRevision
            #expect(queuedRevision > revision)
            try await client.execute(uri: "/", method: .get) { response in
                #expect(String(buffer: response.body).contains(#"role="status">Next scan queued"#))
            }
            await lifecycle.requestRearm()
            #expect(await updates.currentRevision > queuedRevision)
            try await client.execute(uri: "/", method: .get) { response in
                #expect(!String(buffer: response.body).contains("Next scan queued"))
            }
        }
        await lifecycle.stop()
    }

    @Test("Configured scanner setup is separate from scan controls")
    func configuredSetupIsSeparate() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let scannerStore = ScannerConfigStore(environment: fixture.environment)
        try await scannerStore.save(ScannerConfig(
            status: .configured,
            scannerIP: "192.0.2.8",
            mac: "84:25:3f:aa:bb:cc",
            serial: "ABC1234",
            name: "Office ScanSnap",
            pairingKey: "configured-key"
        ))
        let scannerReachability = ScanSnapReachabilityState(isReachable: true)
        let application = try fixture.application(scannerReachability: scannerReachability)

        try await application.test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                let summary = try #require(body.range(of: "<section class=\"scanner-summary\""))
                let summaryEnd = try #require(body.range(of: "</section>", range: summary.lowerBound..<body.endIndex))
                let reachability = try #require(body.range(of: "scanner-reachability reachable"))

                #expect(body.contains("action=\"/scan\""))
                #expect(body.contains("scanner-reachability-dot"))
                #expect(body.contains("Reachable</span>"))
                #expect(summary.lowerBound < reachability.lowerBound)
                #expect(reachability.lowerBound < summaryEnd.lowerBound)
                #expect(!body.contains("Network Setup</h2>"))
            }

            try await client.execute(uri: "/settings", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Network Setup</h2>"))
                #expect(body.contains(#"data-scanner-setup data-configured="true""#))
                #expect(body.contains(#"scannerSetup.dataset.configured !== "true""#))
                #expect(body.contains("action=\"/setup/scanners/clear\""))
            }

            await scannerReachability.update(isReachable: false)
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                let summary = try #require(body.range(of: "<section class=\"scanner-summary\""))
                #expect(body.contains("scanner-reachability unreachable"))
                #expect(body.contains("Not reachable</span>"))
                #expect(!body.contains("scanner-reachability reachable"))
                #expect(summary.lowerBound < body.endIndex)
            }
        }
    }

    @Test("Scan Settings edits blank-page thresholds shared by all presets")
    func blankPageThresholdSettings() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/settings", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("Network Setup"))
                #expect(body.contains(#"<a href="/settings" aria-current="page">Network Setup</a>"#))
                #expect(!body.contains("Blank-page detection"))
            }
            try await client.execute(uri: "/presets", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains(#"<a href="/presets" aria-current="page">Scan Settings</a>"#))
                #expect(body.contains("Scan presets"))
                #expect(body.contains("Blank-page detection"))
                #expect(body.contains("shared by every preset"))
                #expect(body.contains(#"action="/presets/blank-pages""#))
                #expect(body.contains(#"name="SCAN_BLANK_WHITE_THRESHOLD" value="230""#))
                #expect(body.contains(#"name="SCAN_BLANK_CONTENT_RATIO_THRESHOLD" value="0.003""#))
                #expect(body.contains(#"name="SCAN_BLANK_MEAN_THRESHOLD" value="248""#))
            }

            let form = [
                "SCAN_BLANK_WHITE_THRESHOLD=214",
                "SCAN_BLANK_CONTENT_RATIO_THRESHOLD=0.0045",
                "SCAN_BLANK_MEAN_THRESHOLD=242.5",
            ].joined(separator: "&")
            try await postForm(client, uri: "/presets/blank-pages", body: form) { response in
                expectRedirect(response, to: "/presets?blank_pages=saved")
            }
            #expect(try await fixture.settingsStore.load().blankPageSettings == BlankPageSettings(
                whiteThreshold: 214,
                contentRatioThreshold: 0.0045,
                meanThreshold: 242.5
            ))

            try await client.execute(uri: "/presets?blank_pages=saved", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Blank-page thresholds saved."))
                #expect(body.contains(#"name="SCAN_BLANK_WHITE_THRESHOLD" value="214""#))
                #expect(body.contains(#"name="SCAN_BLANK_CONTENT_RATIO_THRESHOLD" value="0.0045""#))
                #expect(body.contains(#"name="SCAN_BLANK_MEAN_THRESHOLD" value="242.5""#))
            }

            try await postForm(
                client,
                uri: "/presets/blank-pages",
                body: "SCAN_BLANK_WHITE_THRESHOLD=256&SCAN_BLANK_CONTENT_RATIO_THRESHOLD=0.0045&SCAN_BLANK_MEAN_THRESHOLD=242.5"
            ) { response in
                #expect(response.status == .badRequest)
            }
            #expect(try await fixture.settingsStore.load().blankPageSettings.whiteThreshold == 214)
        }
    }

    @Test("Mode forms preserve field names, persist settings, and redirect with 303")
    func modeForms() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await postForm(client, uri: "/modes/default", body: "mode_id=photo-png") { response in
                expectRedirect(response, to: "/presets")
            }
            var settings = try await fixture.settingsStore.load()
            #expect(settings.defaultModeID == "photo-png")

            let form = [
                "mode_id=",
                "name=%3Cscript%3Ealert%281%29%3C%2Fscript%3E",
                "SCAN_SIMPLEX=true",
                "SCAN_FORMAT=png",
                "SCAN_PAGE_MODE=single",
                "SCAN_RESOLUTION=600",
                "SCAN_MODE=Gray",
                "SCAN_LANGUAGE=eng",
                "SCAN_OCR_CPU_LIMIT=4",
                "SCAN_OCR_NICE=true",
                "SCAN_CROP_MARGIN_POINTS=2.5",
                "SCAN_OCR_ENABLED=on",
                "SCAN_CROP_PAGES=on",
                "set_default=on",
            ].joined(separator: "&")
            try await postForm(client, uri: "/modes/save", body: form) { response in
                #expect(response.status == .seeOther)
                #expect(response.headers[.location] == "/presets?edit_mode=script-alert-1-script")
            }

            settings = try await fixture.settingsStore.load()
            let mode = try #require(settings.mode(id: "script-alert-1-script"))
            #expect(mode.name == "<script>alert(1)</script>")
            #expect(mode.settings.simplex)
            #expect(mode.settings.source == "ADF Simplex")
            #expect(mode.settings.format == "png")
            #expect(mode.settings.pageMode == "single")
            #expect(mode.settings.ocrEnabled)
            #expect(mode.settings.ocrCPULimit == nil)
            #expect(!mode.settings.ocrNice)
            #expect(!mode.settings.removeBlankPages)
            #expect(mode.settings.cropPages)
            #expect(mode.settings.cropMarginPoints == 2.5)
            #expect(settings.defaultModeID == mode.id)

            try await client.execute(uri: "/presets?edit_mode=script-alert-1-script", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(!body.contains("<script>alert(1)</script>"))
                #expect(body.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
                #expect(body.contains(#"<select name="SCAN_LANGUAGE">"#))
                #expect(body.contains(#"<option value="deu+eng">German + English</option>"#))
                #expect(body.contains(#"<option value="deu">German</option>"#))
                #expect(body.contains(#"<option value="eng" selected>English</option>"#))
                #expect(!body.contains(#"<input name="SCAN_LANGUAGE""#))
                #expect(!body.contains(#"<select name="SCAN_OCR_CPU_LIMIT">"#))
                #expect(!body.contains(#"<select name="SCAN_OCR_NICE">"#))
                #expect(body.contains(#"name="SCAN_CROP_MARGIN_POINTS" value="2.5" min="0" step="0.1""#))
                #expect(body.contains(#"class="preset-layout""#))
                #expect(body.contains(#"class="mode-editor-form""#))
                #expect(body.contains("<legend>Document</legend>"))
                #expect(body.contains("<legend>Scan quality</legend>"))
                #expect(body.contains("<legend>Processing</legend>"))
                #expect(body.contains("<legend>Physical button</legend>"))
                #expect(body.components(separatedBy: #"class="setting-card""#).count - 1 == 3)
                #expect(body.contains("Extra space kept around detected content after autocropping"))
                #expect(body.contains("Duplex scans both sides; simplex scans only the front."))
                #expect(body.contains("The iX500 Wi-Fi backend does not expose this control."))
                #expect(body.contains("Create searchable text in the background for PDF output."))
                #expect(body.contains("Use this mode when the scanner&#39;s physical button is pressed."))
            }
            try await postForm(client, uri: "/modes/delete", body: "mode_id=script-alert-1-script") { response in
                expectRedirect(response, to: "/presets")
            }
            settings = try await fixture.settingsStore.load()
            #expect(settings.mode(id: "script-alert-1-script") == nil)
            #expect(settings.defaultModeID == settings.modes[0].id)
        }
    }

    @Test("Scan form dispatches the selected mode and remains single-flight")
    func scanFormAndSingleFlight() async throws {
        let executor = SlowCapturingExecutor()
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane"],
            executor: executor
        )
        defer { fixture.remove() }
        try await fixture.settingsStore.saveBlankPageSettings(BlankPageSettings(
            whiteThreshold: 211,
            contentRatioThreshold: 0.005,
            meanThreshold: 241
        ))
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await postForm(client, uri: "/scan", body: "mode_id=photo-png") { response in
                expectRedirect(response, to: "/")
            }
            try await postForm(client, uri: "/scan", body: "mode_id=duplex-pdf-ocr") { response in
                expectRedirect(response, to: "/")
            }

            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("action=\"/scan/cancel\""))
                #expect(body.contains("data-preset-select"))
                #expect(body.contains("data-preset-summary"))
            }
            try await postForm(client, uri: "/scan/cancel", body: "") { response in
                expectRedirect(response, to: "/")
            }

            await Task.yield()
            let state = await fixture.scanJobs.state
            #expect(state.status == "cancelled")
            let requests = await executor.requests
            #expect(requests.count == 1)
            #expect(requests.first?.environment?["SCAN_PROFILE_ID"] == "photo-png")
            #expect(requests.first?.environment?["SCAN_TRIGGER"] == "web")
            #expect(requests.first?.environment?["SCAN_FORMAT"] == "png")
            #expect(requests.first?.environment?["SCAN_BLANK_WHITE_THRESHOLD"] == "211")
            #expect(requests.first?.environment?["SCAN_BLANK_CONTENT_RATIO_THRESHOLD"] == "0.005")
            #expect(requests.first?.environment?["SCAN_BLANK_MEAN_THRESHOLD"] == "241")
        }
        await fixture.scanJobs.cancel()
    }

    @Test("An empty feeder is shown as an actionable scan notice")
    func emptyFeederNotice() async throws {
        let executor = SlowCapturingExecutor(
            delay: .zero,
            result: ProcessResult(
                exitStatus: 2,
                standardError: "No pages were scanned. Check that paper is loaded.\n"
            )
        )
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane"],
            executor: executor
        )
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await postForm(client, uri: "/scan", body: "mode_id=duplex-pdf-ocr") { response in
                expectRedirect(response, to: "/")
            }
            await fixture.scanJobs.waitUntilIdle()

            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("No paper was detected in the feeder. Load paper, then start a new scan."))
                #expect(body.contains("role=\"alert\""))
                #expect(body.contains("Technical details"))
            }
        }
    }

    @Test("Preset descriptions show actual backend quality while preserving saved SANE values",
          arguments: ["wifi", "sane"])
    func backendCapabilityDescriptions(backend: String) async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": backend])
        defer { fixture.remove() }
        var settings = try await fixture.settingsStore.load()
        settings.modes[0].settings.resolution = "600"
        settings.modes[0].settings.mode = "Gray"
        let saved = try await fixture.settingsStore.save(settings)
        let settingsURL = await fixture.settingsStore.fileURL
        let storedBytes = try Data(contentsOf: settingsURL)
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/presets", method: .get) { response in
                #expect(response.status == .ok)
                let body = String(buffer: response.body)
                #expect(body.contains(#"<option value="600" selected>600 dpi</option>"#))
                #expect(body.contains(#"<option value="Gray" selected>Gray</option>"#))
                if backend == "wifi" {
                    #expect(body.contains("The ScanSnap iX500 Wi-Fi backend captures 300 dpi RGB color pages."))
                    #expect(body.contains("Resolution and color selections below apply to the SANE backend."))
                    #expect(body.contains("Duplex keeps both sides; simplex keeps only the front pages."))
                    #expect(!body.contains("600 dpi Gray"))
                } else {
                    #expect(body.contains("600 dpi Gray"))
                    #expect(!body.contains("Wi-Fi backend captures"))
                    #expect(body.contains("Duplex scans both sides; simplex scans only the front."))
                }
            }
        }

        #expect(try await fixture.settingsStore.load() == saved)
        #expect(try Data(contentsOf: settingsURL) == storedBytes)
    }

    @Test("Wi-Fi scans require truthful setup state")
    func scanRequiresSetup() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await postForm(client, uri: "/scan", body: "mode_id=duplex-pdf-ocr") { response in
                expectRedirect(response, to: "/settings?setup=setup-required")
            }
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Open network setup"))
                #expect(!body.contains("action=\"/scan\""))
            }
            try await client.execute(uri: "/settings", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Live scanner discovery and pairing are not available"))
                #expect(body.contains("action=\"/setup/scanners/discover\""))
                #expect(body.contains("action=\"/setup/scanners/manual\""))
                #expect(body.contains("name=\"scanner_credential\""))
                #expect(!body.contains("name=\"scanner_mac\""))
                #expect(!body.contains("name=\"scanner_serial\""))
                #expect(!body.contains("name=\"scanner_security_key\""))
                #expect(!body.contains("security key cannot be derived from the Ethernet address"))
                #expect(body.contains("action=\"/setup/scanners/clear\""))
            }
        }
        #expect(await fixture.executor.requests.isEmpty)
    }

    @Test("OCR can be cancelled from the web page and records elapsed jobs")
    func cancelOCR() async throws {
        let executor = SlowCapturingExecutor(delay: .seconds(30))
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane"],
            executor: executor
        )
        defer { fixture.remove() }
        let application = try fixture.application()

        await fixture.ocrQueue.enqueue("/scans/page-0001.pdf")
        while await executor.requests.isEmpty { await Task.yield() }

        try await application.test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                #expect(String(buffer: response.body).contains("action=\"/ocr/cancel\""))
            }
            try await postForm(client, uri: "/ocr/cancel", body: "") { response in
                expectRedirect(response, to: "/")
            }
            try await client.execute(uri: "/", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Recent processing jobs"))
                #expect(body.contains("page-0001.pdf"))
                #expect(body.contains("cancelled in "))
            }
        }

        #expect(await fixture.ocrQueue.state.status == "cancelled")
        #expect(await fixture.ocrQueue.state.queued == 0)
    }

    @Test("Deleting a source scan cancels its active OCR job")
    func deleteCancelsActiveOCR() async throws {
        let executor = SlowCapturingExecutor(delay: .seconds(30))
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane"],
            executor: executor
        )
        defer { fixture.remove() }
        let fileName = "2026-07-10.120000.pdf"
        let fileURL = fixture.outputDirectory.appendingPathComponent(fileName)
        try Data("pdf bytes".utf8).write(to: fileURL)
        let application = try fixture.application()

        await fixture.ocrQueue.enqueue(fileURL.path)
        while await executor.requests.isEmpty { await Task.yield() }

        try await application.test(.router) { client in
            try await postForm(client, uri: "/files/\(fileName)/delete", body: "") { response in
                expectRedirect(response, to: "/documents")
            }
        }

        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(await fixture.ocrQueue.state.status == "cancelled")
        #expect(await fixture.ocrQueue.state.recentJobs.first?.input == fileURL.path)
    }

    @Test("Setup routes preserve fields and report unavailable services without fake success")
    func setupRoutes() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await postForm(client, uri: "/setup/scanners/discover", body: "") { response in
                expectRedirect(response, to: "/settings?setup=unavailable")
            }
            try await postForm(client, uri: "/setup/scanners/select", body: "device_id=") { response in
                expectRedirect(response, to: "/settings?setup=no-device")
            }
            try await postForm(client, uri: "/setup/scanners/manual", body: "scanner_ip=&scanner_credential=") { response in
                expectRedirect(response, to: "/settings?setup=manual-missing")
            }
            try await postForm(client, uri: "/setup/scanners/manual", body: "scanner_ip=192.0.2.8&scanner_credential=") { response in
                expectRedirect(response, to: "/settings?setup=manual-missing")
            }
            try await postForm(client, uri: "/setup/scanners/manual", body: "scanner_ip=192.0.2.8&scanner_credential=secret") { response in
                expectRedirect(response, to: "/settings?setup=unavailable")
            }
            try await postForm(client, uri: "/setup/scanners/clear", body: "") { response in
                expectRedirect(response, to: "/settings?setup=cleared")
            }
        }
    }

    @Test("Unified manual setup POST forwards the credential without exposing protocol keys")
    func unifiedManualSetupCredential() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "wifi"])
        defer { fixture.remove() }
        let scannerSetup = CapturingManualSetupService()
        let application = try fixture.application(scannerSetup: scannerSetup)

        try await application.test(.router) { client in
            try await postForm(
                client,
                uri: "/setup/scanners/manual",
                body: "scanner_ip=office-scanner.example&scanner_credential=AWRHC08122"
            ) { response in
                expectRedirect(response, to: "/settings?setup=configured")
            }
        }

        let request = try #require(await scannerSetup.unifiedRequests.first)
        #expect(request.ipAddress == "office-scanner.example")
        #expect(request.credential == "AWRHC08122")
    }

    @Test("File routes download, view, preview, reject traversal, and delete files")
    func fileRoutes() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let fileName = "2026-07-10.120000.pdf"
        let contents = Data("pdf bytes".utf8)
        try contents.write(to: fixture.outputDirectory.appendingPathComponent(fileName))
        _ = try await fixture.ocrWorkerJobs.enqueue(OCRWorkerJobManifest(
            sourcePath: fixture.outputDirectory
                .appendingPathComponent(".scan-work.test/page-0001.pdf").path,
            outputPath: fixture.outputDirectory
                .appendingPathComponent(".scan-work.test/page-0001.ocr.pdf").path,
            sourceByteCount: 1_024,
            sourceSHA256: String(repeating: "a", count: 64),
            ocrLanguages: ["eng"],
            ocrEnabled: true,
            removeBlankPages: false,
            cropPages: false,
            metadata: OCRWorkerJobMetadata(documentName: fileName)
        ))
        _ = try await fixture.ocrWorkerJobs.leaseNext(
            workerID: "worker",
            ocrLanguages: ["eng"]
        )
        try Data("outside".utf8).write(to: fixture.outputDirectory.deletingLastPathComponent().appendingPathComponent("outside.pdf"))
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/files/\(fileName)", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/pdf")
                #expect(response.headers[.contentDisposition] == "attachment; filename=\(fileName)")
                #expect(Data(buffer: response.body) == contents)
            }
            try await client.execute(uri: "/view/\(fileName)", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentDisposition] == "inline; filename=\(fileName)")
            }
            try await client.execute(uri: "/files/\(fileName)/preview", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "image/jpeg")
                #expect(response.body.readableBytes > 100)
            }
            try await client.execute(uri: "/files/%2E%2E%2Foutside.pdf", method: .get) { response in
                #expect(response.status == .notFound)
            }
            try await postForm(client, uri: "/files/\(fileName)/delete", body: "") { response in
                expectRedirect(response, to: "/documents")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.outputDirectory.appendingPathComponent(fileName).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.outputDirectory.appendingPathComponent(".previews/\(fileName).jpg").path))
        #expect(await fixture.ocrWorkerJobs.report().history.first?.status == .cancelled)
    }

    @Test("Documents and live updates mark only searchable PDFs for OCR selection")
    func documentSelectionControls() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        for name in ["invoice.pdf", "invoice.ocr.pdf", "other.ocr.pdf", "page.png"] {
            try Data(name.utf8).write(to: fixture.outputDirectory.appendingPathComponent(name))
        }
        let application = try fixture.application()
        await fixture.scanJobs.webUpdates.notify()

        @Sendable func checkControls(_ html: String) {
            #expect(html.contains("data-select-ocr> Select OCR PDFs only"))
            #expect(html.contains(#"value="invoice.ocr.pdf" data-ocr"#))
            #expect(html.contains(#"value="other.ocr.pdf" data-ocr"#))
            #expect(!html.contains(#"value="invoice.pdf" data-ocr"#))
            #expect(!html.contains(#"value="page.png" data-ocr"#))
            #expect(html.contains(#"action="/files/download-selected""#))
            #expect(html.contains(">Download selected</button>"))
            #expect(html.contains(#"formaction="/files/delete-selected" data-confirm="#))
        }
        try await application.test(.router) { client in
            try await client.execute(uri: "/documents", method: .get) { response in
                checkControls(String(buffer: response.body))
            }
            try await client.execute(uri: "/documents/updates?since=0", method: .get) { response in
                let json = try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any]
                checkControls(try #require(json?["html"] as? String))
            }
        }
    }

    @Test("Download selected returns one original or a ZIP of just the distinct checked files")
    func downloadSelected() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let pdf = "März + April & May.ocr.pdf"
        let png = "page.png"
        for name in [pdf, png, "unselected.pdf"] {
            try Data(name.utf8).write(to: fixture.outputDirectory.appendingPathComponent(name))
        }
        let application = try fixture.application()
        let route = "/files/download-selected"
        let field = "files=M%C3%A4rz+%2B+April+%26+May.ocr.pdf"
        try await application.test(.router) { client in
            try await postForm(client, uri: route, body: field) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/pdf")
                #expect(response.headers[.contentDisposition] == "attachment; filename*=UTF-8''M%C3%A4rz%20%2B%20April%20%26%20May.ocr.pdf")
                #expect(Data(buffer: response.body) == Data(pdf.utf8))
            }
            try await postForm(client, uri: route, body: "files=page.png") { response in
                #expect(response.headers[.contentType] == "image/png")
                #expect(response.headers[.contentDisposition] == "attachment; filename=page.png")
                #expect(Data(buffer: response.body) == Data(png.utf8))
            }
            try await postForm(client, uri: route, body: "\(field)&files=page.png&\(field)") { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/zip")
                #expect(response.headers[.contentDisposition] == "attachment; filename=scans.zip")
                let archive = try Archive(data: Data(buffer: response.body), accessMode: .read)
                #expect(archive.map(\.path) == [pdf, png])
                for entry in archive {
                    var contents = Data()
                    let checksum = try archive.extract(entry) { contents.append($0) }
                    #expect(checksum == entry.checksum)
                    #expect(contents == Data(entry.path.utf8))
                }
            }
        }
    }

    @Test("Empty or unavailable selections never download a partial archive")
    func invalidDownloadSelection() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        for name in ["ok.pdf", ".hidden.pdf", "..\\outside.pdf"] {
            try Data(name.utf8).write(to: fixture.outputDirectory.appendingPathComponent(name))
        }
        try Data().write(to: fixture.root.appendingPathComponent("outside.pdf"))
        let application = try fixture.application()
        try await application.test(.router) { client in
            try await postForm(client, uri: "/files/download-selected", body: "") { response in
                #expect(response.status == .badRequest)
            }
            for name in ["missing.pdf", ".hidden.pdf", "..%2Foutside.pdf", "..%5Coutside.pdf"] {
                try await postForm(client, uri: "/files/download-selected", body: "files=ok.pdf&files=\(name)") { response in
                    #expect(response.status == .notFound)
                    #expect(response.headers[.contentDisposition] == nil)
                }
            }
        }
    }

    @Test("Bulk delete accepts repeated browser form fields")
    func bulkDelete() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let names = ["2026-07-10.120000.pdf", "page + 1.png"]
        for name in names {
            try Data(name.utf8).write(to: fixture.outputDirectory.appendingPathComponent(name))
        }
        let application = try fixture.application()

        try await application.test(.router) { client in
            let body = "files=2026-07-10.120000.pdf&files=page+%2B+1.png"
            try await postForm(client, uri: "/files/delete-selected", body: body) { response in
                expectRedirect(response, to: "/documents")
            }
        }
        for name in names {
            #expect(!FileManager.default.fileExists(atPath: fixture.outputDirectory.appendingPathComponent(name).path))
        }
    }

    @Test("Index groups files and escapes every dynamic filename")
    func indexFileStateIsEscaped() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let fileName = "2026-07-10.<script>.pdf"
        try Data("pdf".utf8).write(to: fixture.outputDirectory.appendingPathComponent(fileName))
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/documents", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(body.contains("Friday, 2026-07-10"))
                #expect(body.contains("2026-07-10.&lt;script&gt;.pdf"))
                #expect(!body.contains("2026-07-10.<script>.pdf"))
                #expect(body.contains("/files/2026-07-10.%3Cscript%3E.pdf"))
                #expect(body.contains(#"<input type="checkbox" data-select-all> Select all"#))
                #expect(body.contains(#"root.querySelectorAll('input[name="files"]')"#))
                #expect(body.contains("data-document-results"))
                #expect(body.contains("replaceDocumentResults(update.html)"))
                #expect(body.contains("window.scrollTo(scrollPosition.x, scrollPosition.y)"))
            }
        }
    }

    @Test("Documents page offers PDF drag and drop import")
    func documentsPageOffersPDFImport() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/documents", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains("data-pdf-drop-zone"))
                #expect(body.contains(#"accept="application/pdf,.pdf""#))
                #expect(body.contains(#"fetch(`/documents/import?${parameters}`"#))
            }
        }
    }

    @Test("PDF import preserves the source and queues every page independently")
    func importsPDFAndQueuesEveryPage() async throws {
        let executor = SlowCapturingExecutor(delay: .seconds(30))
        let documentExecutor = ImportedPDFDocumentExecutor(pageCount: 3)
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane", "SCAN_LANGUAGE": "eng"],
            executor: executor,
            documentExecutor: documentExecutor
        )
        defer { fixture.remove() }
        let application = try fixture.application()
        let pdf = Data("%PDF-1.7\nimported document\n".utf8)
        let filename64 = Data("Quarterly Report.PDF".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        try await application.test(.router) { client in
            try await client.execute(
                uri: "/documents/import?filename64=\(filename64)",
                method: .post,
                headers: [.contentType: "application/pdf"],
                body: ByteBuffer(data: pdf)
            ) { response in
                #expect(response.status == .accepted)
                #expect(String(buffer: response.body).contains(#""filename":"Quarterly Report.pdf""#))
                #expect(String(buffer: response.body).contains(#""pages":3"#))
            }
        }

        let importedURL = fixture.outputDirectory.appendingPathComponent("Quarterly Report.pdf")
        #expect(try Data(contentsOf: importedURL) == pdf)
        let state = await fixture.ocrQueue.state
        let pageJobs = state.processingJobs + state.waitingJobs
        #expect(pageJobs.count == 3)
        #expect(Set(pageJobs.compactMap(\.pageNumber)) == Set([1, 2, 3]))
        await fixture.ocrQueue.cancelAll()
    }

    @Test("PDF import rejects unsafe, invalid, and conflicting files")
    func rejectsInvalidPDFImports() async throws {
        let fixture = try HTTPFixture(environment: ["SCAN_BACKEND": "sane"])
        defer { fixture.remove() }
        let application = try fixture.application()
        let existingURL = fixture.outputDirectory.appendingPathComponent("existing.pdf")
        try Data("original".utf8).write(to: existingURL)

        try await application.test(.router) { client in
            try await client.execute(
                uri: "/documents/import?filename64=Li4vb3V0c2lkZS5wZGY",
                method: .post,
                headers: [.contentType: "application/pdf"],
                body: ByteBuffer(string: "%PDF-1.7")
            ) { response in
                #expect(response.status == .badRequest)
            }
            try await client.execute(
                uri: "/documents/import?filename64=bm90ZXMucGRm",
                method: .post,
                headers: [.contentType: "application/pdf"],
                body: ByteBuffer(string: "not a PDF")
            ) { response in
                #expect(response.status == .unsupportedMediaType)
            }
            try await client.execute(
                uri: "/documents/import?filename64=ZXhpc3RpbmcucGRm",
                method: .post,
                headers: [.contentType: "application/pdf"],
                body: ByteBuffer(string: "%PDF-1.7")
            ) { response in
                #expect(response.status == .conflict)
            }
        }

        #expect(try Data(contentsOf: existingURL) == Data("original".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("outside.pdf").path))
    }

    @Test("OCR API exposes OpenAPI, presets, asynchronous status, PDF, text, and deletion")
    func ocrAPIWorkflow() async throws {
        let executor = SlowCapturingExecutor(delay: .seconds(30))
        let fixture = try HTTPFixture(
            environment: ["SCAN_BACKEND": "sane", "SCAN_LANGUAGE": "eng"],
            executor: executor,
            documentExecutor: ImportedPDFDocumentExecutor(pageCount: 2),
            ocrTextExtractor: StubOCRTextExtractor(text: "Invoice 42\nTotal: 19.95\n")
        )
        defer { fixture.remove() }
        let application = try fixture.application()
        let filename = "LLM Input.pdf"
        let jobID = Data(filename.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        try await application.test(.router) { client in
            try await client.execute(uri: "/api/v1/openapi.json", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                let document = try JSONSerialization.jsonObject(with: Data(body.utf8))
                let root = try #require(document as? [String: Any])
                #expect(root["openapi"] as? String == "3.1.0")
                #expect(body.contains(#""operationId": "createOCRJob""#))
                #expect(body.contains("/api/v1/ocr/jobs/{job}/text"))
            }

            try await client.execute(uri: "/api/v1/ocr/presets", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains(#""id":"duplex-pdf-ocr""#))
                #expect(body.contains(#""language":"eng""#))
            }

            try await client.execute(
                uri: "/api/v1/ocr/jobs?filename=LLM%20Input.pdf",
                method: .post,
                headers: [.contentType: "application/pdf"],
                body: ByteBuffer(string: "%PDF-1.7\nAPI upload\n")
            ) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .accepted)
                #expect(response.headers[.location] == "/api/v1/ocr/jobs/\(jobID)")
                #expect(body.contains(#""state":"processing""#))
                #expect(body.contains(#""filename":"LLM Input.pdf""#))
                #expect(body.contains(#""page_count":2"#))
                #expect(body.contains(jobID))
            }

            try await client.execute(uri: "/api/v1/ocr/jobs/\(jobID)", method: .get) { response in
                let body = String(buffer: response.body)
                #expect(response.status == .ok)
                #expect(body.contains(#""state":"processing""#))
                #expect(body.contains(#""processing_pages":"#))
                #expect(body.contains(#""queued_pages":"#))
            }

            let ocrRequest = try #require(await executor.requests.first {
                $0.executable == "ocrmypdf"
            })
            #expect(ocrRequest.arguments.contains("--force-ocr"))

            try await client.execute(
                uri: "/api/v1/ocr/jobs/\(jobID)/text",
                method: .get
            ) { response in
                #expect(response.status == .conflict)
                #expect(String(buffer: response.body).contains("OCR output is not ready"))
            }

            let outputURL = fixture.outputDirectory.appendingPathComponent("LLM Input.ocr.pdf")
            try Data("%PDF-1.7\nsearchable\n".utf8).write(to: outputURL)

            try await client.execute(uri: "/api/v1/ocr/jobs/\(jobID)", method: .get) { response in
                #expect(String(buffer: response.body).contains(#""state":"completed""#))
            }
            try await client.execute(
                uri: "/api/v1/ocr/jobs/\(jobID)/document",
                method: .get
            ) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/pdf")
                #expect(String(buffer: response.body).contains("searchable"))
            }
            try await client.execute(uri: "/api/v1/ocr/jobs/\(jobID)/text", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/plain; charset=utf-8")
                #expect(String(buffer: response.body) == "Invoice 42\nTotal: 19.95\n")
            }
            try await client.execute(uri: "/api/v1/ocr/jobs/\(jobID)", method: .delete) { response in
                #expect(response.status == .noContent)
            }
        }

        #expect(!FileManager.default.fileExists(
            atPath: fixture.outputDirectory.appendingPathComponent(filename).path
        ))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.outputDirectory.appendingPathComponent("LLM Input.ocr.pdf").path
        ))
        await fixture.ocrQueue.cancelAll()
    }

    @Test("OCR API optionally requires a bearer token")
    func ocrAPIBearerToken() async throws {
        let fixture = try HTTPFixture(environment: [
            "SCAN_BACKEND": "sane",
            "SCAN_OCR_API_TOKEN": "test-secret-token",
        ])
        defer { fixture.remove() }
        let application = try fixture.application()

        try await application.test(.router) { client in
            try await client.execute(uri: "/api/v1/ocr/presets", method: .get) { response in
                #expect(response.status == .unauthorized)
                #expect(response.headers[.wwwAuthenticate] == "Bearer")
            }
            try await client.execute(
                uri: "/api/v1/ocr/presets",
                method: .get,
                headers: [.authorization: "Bearer test-secret-token"]
            ) { response in
                #expect(response.status == .ok)
            }
        }
    }
}

private struct HTTPFixture: Sendable {
    let root: URL
    let outputDirectory: URL
    let settingsStore: ScanSettingsStore
    let scanJobs: ScanJobActor
    let ocrQueue: OCRQueueActor
    let internalOCRWorker: InternalOCRWorkerControl
    let ocrWorkerRegistry: OCRWorkerRegistry
    let ocrWorkerJobs: OCRWorkerJobStore
    let executor: SlowCapturingExecutor
    let ocrTextExtractor: any OCRTextExtracting
    let environment: [String: String]

    init(
        environment additions: [String: String],
        executor: SlowCapturingExecutor = SlowCapturingExecutor(delay: .zero),
        documentExecutor: (any ProcessExecutor)? = nil,
        ocrTextExtractor: any OCRTextExtracting = StubOCRTextExtractor(text: "")
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        outputDirectory = root.appendingPathComponent("scans", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        var environment = additions
        environment["SCAN_OUTPUT_DIR"] = outputDirectory.path
        environment["SCAN_SETTINGS_PATH"] = outputDirectory.appendingPathComponent(".scanner-settings.json").path
        environment["SCANNER_CONFIG_PATH"] = outputDirectory.appendingPathComponent(".scannerserver-scanner.json").path
        self.environment = environment
        settingsStore = ScanSettingsStore(environment: environment)
        let webUpdates = WebUpdateNotifier()
        scanJobs = ScanJobActor(
            nativeScanner: ProcessBackedTestScanner(executor),
            webUpdates: webUpdates
        )
        ocrQueue = OCRQueueActor(
            ocrExecutor: ProcessBackedOCRExecutor(executor),
            documentExecutor: documentExecutor,
            webUpdates: webUpdates
        )
        internalOCRWorker = InternalOCRWorkerControl(
            fileURL: outputDirectory.appendingPathComponent(".test-internal-ocr-worker.json"),
            maximumCPUs: 4,
            defaultReducedPriority: false,
            webUpdates: webUpdates
        )
        ocrWorkerRegistry = OCRWorkerRegistry(
            fileURL: outputDirectory.appendingPathComponent(".test-ocr-workers.json"),
            webUpdates: webUpdates
        )
        ocrWorkerJobs = OCRWorkerJobStore(
            fileURL: outputDirectory.appendingPathComponent(".test-ocr-jobs.json"),
            leaseTokenProvider: { "test-lease-token" }
        )
        self.executor = executor
        self.ocrTextExtractor = ocrTextExtractor
    }

    func application(
        scannerSetup: (any ScannerSetupServing)? = nil,
        scannerReachability: ScanSnapReachabilityState? = nil,
        buttonConfigurationChanges: ScanSnapButtonConfigurationChangeCoordinator? = nil
    ) throws -> some ApplicationProtocol {
        let dependencies = ScannerServerDependencies(
            settingsStore: settingsStore,
            scanJobs: scanJobs,
            ocrQueue: ocrQueue,
            internalOCRWorker: internalOCRWorker,
            ocrWorkerRegistry: ocrWorkerRegistry,
            ocrWorkerJobs: ocrWorkerJobs,
            ocrWorkerResultValidator: AcceptingOCRWorkerResultValidator(),
            outputPathResolver: ScanOutputPathResolver(outputDirectory: outputDirectory),
            scannerSetup: scannerSetup ?? StoredScannerSetupService(
                store: ScannerConfigStore(environment: environment)
            ),
            ocrTextExtractor: ocrTextExtractor,
            scannerReachability: scannerReachability,
            environment: environment,
            buttonConfigurationChanges: buttonConfigurationChanges
        )
        return try ScannerServerApplication.make(
            configuration: ScannerServerServiceConfiguration(hostname: "127.0.0.1", port: 8080),
            dependencies: dependencies
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private struct AcceptingOCRWorkerResultValidator: OCRWorkerResultValidating {
    func validate(fileURL: URL) async throws {}
}

private struct StubOCRTextExtractor: OCRTextExtracting {
    let text: String

    func extractText(from pdfURL: URL) async throws -> String {
        text
    }
}

private actor RunningDiscoverySetupService: ScannerSetupServing {
    func state() -> ScannerSetupState {
        ScannerSetupState(
            serviceAvailable: true,
            devices: [ScannerSetupDevice(
                id: "84:25:3f:aa:bb:cc",
                name: "Office ScanSnap",
                ipAddress: "192.0.2.44",
                macAddress: "84:25:3f:aa:bb:cc",
                serial: "AWRHC08122"
            )]
        )
    }

    func discoveryInProgress() -> Bool { true }
    func ensureDiscoveryStarted() {}
    func shutdown() {}
    func discover() -> ScannerSetupOutcome { .discoveryStarted }
    func select(deviceID: String) -> ScannerSetupOutcome { .unavailable }

    func configureManually(ipAddress: String, credential: String) -> ScannerSetupOutcome { .unavailable }
    func clear() -> ScannerSetupOutcome { .cleared }
}

private actor PasswordNeededSetupService: ScannerSetupServing {
    func state() -> ScannerSetupState {
        ScannerSetupState(
            serviceAvailable: true,
            needsPassword: true,
            name: "Office ScanSnap",
            ipAddress: "192.0.2.44",
            serial: "AWRHC08122",
            lastError: "Default password was rejected."
        )
    }

    func discover() -> ScannerSetupOutcome { .discoveryStarted }
    func select(deviceID: String) -> ScannerSetupOutcome { .unavailable }
    func configureManually(ipAddress: String, credential: String) -> ScannerSetupOutcome { .passwordFailed }
    func clear() -> ScannerSetupOutcome { .cleared }
}

private actor CapturingManualSetupService: ScannerSetupServing {
    struct UnifiedRequest: Sendable {
        let ipAddress: String
        let credential: String
    }

    private(set) var unifiedRequests: [UnifiedRequest] = []

    func state() -> ScannerSetupState {
        ScannerSetupState(serviceAvailable: true)
    }

    func discover() -> ScannerSetupOutcome { .discoveryStarted }
    func select(deviceID: String) -> ScannerSetupOutcome { .unavailable }

    func configureManually(ipAddress: String, credential: String) -> ScannerSetupOutcome {
        unifiedRequests.append(UnifiedRequest(ipAddress: ipAddress, credential: credential))
        return .configured
    }

    func clear() -> ScannerSetupOutcome { .cleared }
}

private actor SlowCapturingExecutor: ProcessExecutor {
    private(set) var requests: [ProcessRequest] = []
    private let delay: Duration
    private let result: ProcessResult

    init(delay: Duration = .seconds(30), result: ProcessResult = ProcessResult(exitStatus: 0)) {
        self.delay = delay
        self.result = result
    }

    func execute(_ request: ProcessRequest) async throws -> ProcessResult {
        requests.append(request)
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        return result
    }
}

private actor ImportedPDFDocumentExecutor: ProcessExecutor {
    private let pageCount: Int

    init(pageCount: Int) {
        self.pageCount = pageCount
    }

    func execute(_ request: ProcessRequest) async throws -> ProcessResult {
        if request.executable == "qpdf", request.arguments.first == "--show-npages" {
            return ProcessResult(exitStatus: 0, standardOutput: "\(pageCount)\n")
        }
        if request.executable == "qpdf", request.arguments.count >= 6,
           let outputPath = request.arguments.last {
            try Data("%PDF-1.7\npage\n".utf8).write(to: URL(fileURLWithPath: outputPath))
            return ProcessResult(exitStatus: 0)
        }
        return ProcessResult(exitStatus: 64, standardError: "Unexpected document request")
    }
}

private func postForm(
    _ client: TestClientProtocol,
    uri: String,
    body: String,
    test: @escaping (TestResponse) async throws -> Void
) async throws {
    try await client.execute(
        uri: uri,
        method: .post,
        headers: [.contentType: "application/x-www-form-urlencoded"],
        body: ByteBuffer(string: body),
        testCallback: test
    )
}

private func expectRedirect(_ response: TestResponse, to location: String) {
    #expect(response.status == .seeOther)
    #expect(response.headers[.location] == location)
}
