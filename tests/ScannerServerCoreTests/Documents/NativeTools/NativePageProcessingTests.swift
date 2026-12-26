import Foundation
@testable import ScannerServerCore
import Testing

@Suite("Native page processing")
struct NativePageProcessingTests {
    @Test("Blank and crop decisions preserve threshold boundaries")
    func decisionBoundaries() throws {
        let blankOptions = try NativeRemoveBlankPagesOptions(arguments: ["scan.pdf"])
        #expect(NativeBlankPageDecision.evaluate(
            nonwhiteRatio: 0.00299,
            mean: 248,
            options: blankOptions
        ).isBlank)
        #expect(!NativeBlankPageDecision.evaluate(
            nonwhiteRatio: 0.003,
            mean: 248,
            options: blankOptions
        ).isBlank)

        let cropOptions = try NativeCropPDFPagesOptions(arguments: ["scan.pdf"])
        #expect(cropOptions.marginPoints == 1.0)
        let image = NativeDocumentImageDimensions(width: 100, height: 100)
        #expect(NativeCropPageDecision.evaluate(
            image: image,
            boundingBox: .init(left: 0, top: 0, width: 80, height: 100),
            density: 0.08,
            options: cropOptions
        ).shouldCrop)
        #expect(!NativeCropPageDecision.evaluate(
            image: image,
            boundingBox: .init(left: 0, top: 0, width: 81, height: 81),
            density: 0.08,
            options: cropOptions
        ).shouldCrop)
        #expect(NativeCropPageDecision.evaluate(
            image: image,
            boundingBox: .init(left: 2, top: 2, width: 95, height: 96),
            density: 0.08,
            boundingBoxKind: .pageEdges,
            options: cropOptions
        ).shouldCrop)
    }

    @Test("Crop analysis detects a full sheet inside a noisy scanner border")
    func fullSheetBorderDetection() throws {
        let width = 200
        let height = 300
        let inset = 16
        var rgb = Data()
        rgb.reserveCapacity(width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let isPaper = (inset..<(width - inset)).contains(x)
                    && (inset..<(height - inset)).contains(y)
                let value: UInt8 = isPaper ? 245 : ((x + y).isMultiple(of: 3) ? 230 : 210)
                rgb.append(contentsOf: [value, value, value])
            }
        }

        let executor = NativeDocumentToolExecutor(
            executor: FakeNativeDocumentProcessExecutor(stubs: [])
        )
        let analysis = try executor.cropPixelAnalysis(
            rgb: rgb,
            width: width,
            height: height,
            border: 32,
            backgroundDelta: 8
        )

        #expect(analysis.boundingBoxKind == .pageEdges)
        #expect(analysis.boundingBox == NativeImageBoundingBox(
            left: inset,
            top: inset,
            width: width - 2 * inset,
            height: height - 2 * inset
        ))
    }

    @Test("Crop analysis detects a near-full sheet without requiring mask pixels at image zero")
    func nearFullSheetBorderDetection() throws {
        let width = 200
        let height = 300
        let inset = 40
        var rgb = Data()
        rgb.reserveCapacity(width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let isPaper = (inset..<(width - inset)).contains(x)
                    && (inset..<(height - inset)).contains(y)
                let isEdgeNoise = (x == 10 || x == width - 11) && y == height / 2
                    || (y == 10 || y == height - 11) && x == width / 2
                let value: UInt8 = isEdgeNoise ? 220 : (isPaper ? 248 : 237)
                rgb.append(contentsOf: [value, value, value])
            }
        }

        let executor = NativeDocumentToolExecutor(
            executor: FakeNativeDocumentProcessExecutor(stubs: [])
        )
        let analysis = try executor.cropPixelAnalysis(
            rgb: rgb,
            width: width,
            height: height,
            border: 64,
            backgroundDelta: 8
        )

        #expect(analysis.boundingBoxKind == .pageEdges)
        #expect(analysis.boundingBox == NativeImageBoundingBox(
            left: inset,
            top: inset,
            width: width - 2 * inset,
            height: height - 2 * inset
        ))
    }

    @Test("Blank analysis ignores a dark scanner border but retains real page content")
    func blankScannerBorderDetection() throws {
        let width = 200
        let height = 300
        let border = 6
        var grayscale = Data(repeating: 250, count: width * height)
        for y in 0..<height {
            for x in 0..<width where x < border || x >= width - border
                || y < border || y >= height - border
            {
                grayscale[y * width + x] = 210
            }
        }

        let executor = NativeDocumentToolExecutor(
            executor: FakeNativeDocumentProcessExecutor(stubs: [])
        )
        let blank = try executor.blankPixelAnalysis(
            grayscale: grayscale,
            width: width,
            height: height,
            whiteThreshold: 230
        )
        let options = try NativeRemoveBlankPagesOptions(arguments: ["scan.pdf"])
        #expect(NativeBlankPageDecision.evaluate(
            nonwhiteRatio: blank.nonwhiteRatio,
            mean: blank.mean,
            options: options
        ).isBlank)

        for y in 120..<180 {
            for x in 95..<105 {
                grayscale[y * width + x] = 80
            }
        }
        let content = try executor.blankPixelAnalysis(
            grayscale: grayscale,
            width: width,
            height: height,
            whiteThreshold: 230
        )
        #expect(!NativeBlankPageDecision.evaluate(
            nonwhiteRatio: content.nonwhiteRatio,
            mean: content.mean,
            options: options
        ).isBlank)
    }

    @Test("Faint strokes on gray paper and small marks in the scanner margin survive", arguments: [150, 300, 600])
    func sparseMarks(dpi: Int) throws {
        let executor = NativeDocumentToolExecutor(executor: FakeNativeDocumentProcessExecutor(stubs: []))
        let options = try NativeRemoveBlankPagesOptions(arguments: ["scan.pdf"])
        let width = dpi * 2, height = dpi * 4
        for (paper, ink, top) in [(245, 219, dpi), (252, 50, 2), (252, 232, dpi)] {
            var pixels = Data(repeating: UInt8(paper), count: width * height)
            for offset in 0..<(dpi / 10) {
                for stroke in 0..<max(2, dpi / 100) {
                    pixels[(top + offset) * width + dpi + offset + stroke] = UInt8(ink)
                }
            }
            let decision = try executor.blankPageDecision(
                grayscale: pixels, width: width, height: height, dpi: dpi, options: options
            )
            #expect(!decision.isBlank)
            #expect(decision.detail.contains("strokes"))
        }
    }

    @Test("Pale sheets, gradual lighting, frame, dust and feed streaks can be blank")
    func blankArtifacts() throws {
        let executor = NativeDocumentToolExecutor(executor: FakeNativeDocumentProcessExecutor(stubs: []))
        let width = 512, height = 768
        let options = try NativeRemoveBlankPagesOptions(arguments: ["scan.pdf"])
        func blank(_ pixels: Data, _ calibration: NativeRemoveBlankPagesOptions) throws -> Bool {
            try executor.blankPageDecision(
                grayscale: pixels, width: width, height: height, dpi: 150, options: calibration
            ).isBlank
        }

        var sheet = Data(repeating: 245, count: width * height)
        #expect(try blank(sheet, options))
        var custom = options
        custom.meanThreshold = 249
        #expect(try !blank(sheet, custom))
        for y in 0..<height {
            for x in 0..<width {
                sheet[y * width + x] = UInt8(222 + x * 30 / width)
            }
        }
        #expect(try blank(sheet, options))
        sheet = Data(repeating: 252, count: width * height)
        for y in 0..<height {
            sheet[y * width + 107] = 80
            for x in 0..<width where x < 8 || x >= width - 8 || y < 8 || y >= height - 8 {
                sheet[y * width + x] = 70
            }
        }
        sheet[203 * width + 211] = 0
        #expect(try blank(sheet, options))
    }

    @Test("Folded duplex backs require a scanner edge and no other marks", arguments: [false, true])
    func foldedDuplexBack(withCode: Bool) throws {
        let executor = NativeDocumentToolExecutor(executor: FakeNativeDocumentProcessExecutor(stubs: []))
        let width = 900, height = 1200
        var pixels = Data(repeating: 246, count: width * height)
        func decide(_ extra: [String] = ["--duplex-back"]) throws -> NativeBlankPageDecision {
            try executor.blankPageDecision(
                grayscale: pixels, width: width, height: height, dpi: 150,
                options: NativeRemoveBlankPagesOptions(arguments: ["scan.pdf"] + extra)
            )
        }
        // Two slightly skewed folds. These fail both factory sample checks.
        for x in 0..<width {
            for y in [405, 810] {
                for dy in 0..<3 {
                    pixels[(y + dy + x / 340) * width + x] = dy == 0 ? 190 : 216
                }
            }
        }
        #expect(try !decide().isBlank)
        for x in 20..<(width - 20) {
            for y in 1170...1173 { pixels[(y + x / 300) * width + x] = 85 }
        }
        if withCode {
            for y in 420..<780 where y % 8 < 6 {
                for x in 18...25 { pixels[y * width + x] = 90 }
            }
        }
        #expect(try decide().duplexArtifact == (withCode ? .edgeCode : .showThrough))
        #expect(try !decide([]).isBlank)
        #expect(try !decide(["--duplex-back", "--mean-threshold", "249"]).isBlank)

        let unmarked = pixels
        // Faint sloping pen stroke over a fold, a straight stroke in the body,
        // and a dark mark entirely in the margin must independently protect it.
        for (x, y, slope, ink) in [(200, 384, 1, 220), (400, 610, 0, 220), (6, 60, 0, 50)] {
            pixels = unmarked
            for i in 0..<48 {
                for j in 0..<3 { pixels[(y + i) * width + x + slope * i + j] = UInt8(ink) }
            }
            #expect(try !decide().isBlank)
        }
    }

    @Test("Only fragmented OCR or a confirmed marginal identifier can be ignored on backs")
    func duplexTextEvidence() {
        let ghost = DuplexBackArtifact.showThrough
        #expect(ghost.matchesOCR(""))
        #expect(ghost.matchesOCR(String(repeating: "a . K zS & d ", count: 10)))
        #expect(!ghost.matchesOCR("7"))
        #expect(!ghost.matchesOCR("Paid in full"))
        #expect(!ghost.matchesOCR(String(repeating: "This is readable text ", count: 12)))

        let code = DuplexBackArtifact.edgeCode
        func tsv(_ word: String, x: Int = 9) -> String {
            """
            level\tpage_num\tpar_num\tblock_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext
            1\t1\t0\t0\t0\t0\t0\t0\t600\t840\t-1\t###PAGE###
            5\t1\t1\t0\t0\t0\t9\t300\t8\t180\t100\tAB0192837465AB0192837465AB0192837465
            5\t1\t1\t0\t0\t1\t\(x)\t510\t8\t20\t100\t\(word)
            """
        }
        #expect(code.matchesOCR(tsv("123")))
        #expect(!code.matchesOCR(tsv("7", x: 290)))
        #expect(!code.matchesOCR(tsv("note", x: 55)))
        #expect(!code.matchesOCR(tsv("7", x: -1)))
        #expect(!code.matchesOCR(tsv("123") + "\ninvalid record"))
        #expect(!code.matchesOCR("AB0192837465"))
        #expect(!code.matchesOCR(""))
    }

    @Test("Text or an unsuccessful text check protects a blank-looking image", arguments: [true, false])
    func blankTextVeto(success: Bool) async throws {
        let table = """
        page num type width height color comp bpc enc interp object ID x-ppi y-ppi size ratio
        1 0 image 100 200 gray 1 8 image no 10 0 300 300 10K 5%
        """
        let ok = FakeNativeDocumentProcessExecutor.Stub.result(ProcessResult(exitStatus: 0))
        let underlying = FakeNativeDocumentProcessExecutor(stubs: [
            .result(ProcessResult(exitStatus: 0, standardOutput: String(decoding: try pdfJSON(), as: UTF8.self))),
            .result(ProcessResult(exitStatus: 0, standardOutput: table)),
            ok, ok, ok,
            .result(ProcessResult(exitStatus: success ? 0 : 1, standardOutput: success ? "private note" : "")),
        ])
        let fileSystem = FakeNativeDocumentFileSystem()
        let root = "/work/.native-document-tools-test-1"
        fileSystem.addPNG(root + "/blank-page-0001-000.png", width: 100, height: 200)
        fileSystem.addData(Data(repeating: 255, count: 20_000), at: root + "/blank-analysis-0001-gray.raw")
        let executor = NativeDocumentToolExecutor(executor: underlying, fileSystem: fileSystem)
        let result = try await executor.execute(ProcessRequest(
            executable: "remove-blank-pages", arguments: ["/work/raw.pdf", "--debug", "--no-keep-one"]
        ))
        #expect(result.succeeded)
        #expect(result.standardOutput.contains("page 1: keep"))
        #expect(!result.standardOutput.contains("private note"))
        #expect(await underlying.requests().last?.executable == "pdftotext")
    }

    @Test("Inherited MediaBox and direct image resources are resolved structurally")
    func inheritedPDFObjects() throws {
        let document = try NativePDFJSONDocument(data: pdfJSON())

        #expect(document.pageReferences == ["4 0 R"])
        #expect(try document.mediaBox(forPageAt: 0) == NativePDFBox(
            left: 0, bottom: 0, right: 612, top: 792
        ))
        #expect(try document.directImageReferences(forPageAt: 0) == ["10 0 R"])

        let updateData = try document.updateData(
            cropBoxes: [0: .init(left: 10, bottom: 20, right: 300, top: 700)],
            keepOriginalBoxes: false
        )
        let root = try #require(
            JSONSerialization.jsonObject(with: updateData) as? [String: Any]
        )
        let qpdf = try #require(root["qpdf"] as? [Any])
        let objects = try #require(qpdf[1] as? [String: Any])
        let page = try #require(objects["obj:4 0 R"] as? [String: Any])
        let value = try #require(page["value"] as? [String: Any])
        #expect(value["/CropBox"] as? [Double] == [10, 20, 300, 700])
        #expect(value["/MediaBox"] as? [Double] == [10, 20, 300, 700])

        let emptyData = try document.emptyPagesUpdateData()
        let emptyRoot = try #require(
            JSONSerialization.jsonObject(with: emptyData) as? [String: Any]
        )
        let emptyQPDF = try #require(emptyRoot["qpdf"] as? [Any])
        let emptyObjects = try #require(emptyQPDF[1] as? [String: Any])
        let pages = try #require(emptyObjects["obj:3 0 R"] as? [String: Any])
        let pagesValue = try #require(pages["value"] as? [String: Any])
        #expect((pagesValue["/Kids"] as? [Any])?.isEmpty == true)
        #expect((pagesValue["/Count"] as? NSNumber)?.intValue == 0)
    }

    @Test("pdfimages list rejects malformed output and retains object IDs")
    func pdfImagesListParsing() throws {
        let output = """
        page   num  type   width height color comp bpc  enc interp  object ID x-ppi y-ppi size ratio
        --------------------------------------------------------------------------------------------
           1     0 image    100    200  rgb     3   8  image  no        10  0    72    72 10K 5%
           1     1 smask    100    200  gray    1   8  image  no        12  0    72    72  1K 1%
        """
        let list = try NativePDFImagesList(output: output)
        #expect(list.rows.map(\.objectReference) == ["10 0 R", "12 0 R"])
        #expect(list.rows.first?.dpi == 72)
        #expect(throws: NativePDFImagesListError.self) {
            _ = try NativePDFImagesList(output: "not a table")
        }
    }

    @Test("A composite page cannot be discarded based on its background")
    func compositeImageVeto() async throws {
        let table = """
        page num type width height color comp bpc enc interp object ID x-ppi y-ppi size ratio
        1 0 image 100 200 gray 1 8 image no 10 0 300 300 10K 5%
        1 1 image 50 50 gray 1 8 image no 11 0 300 300 1K 5%
        """
        let underlying = FakeNativeDocumentProcessExecutor(stubs: [
            .result(ProcessResult(exitStatus: 0, standardOutput: String(decoding: try pdfJSON(), as: UTF8.self))),
            .result(ProcessResult(exitStatus: 0, standardOutput: table)),
        ])
        let executor = NativeDocumentToolExecutor(executor: underlying, fileSystem: FakeNativeDocumentFileSystem())
        let result = try await executor.execute(ProcessRequest(
            executable: "remove-blank-pages", arguments: ["/work/raw.pdf", "--debug", "--no-keep-one"]
        ))
        #expect(result.succeeded)
        #expect(result.standardOutput.contains("page 1: keep"))
        #expect(await underlying.requests().count == 2)
    }

    @Test("Cancellation reaches native blank-page inspection and cleans staging")
    func blankCancellation() async throws {
        let underlying = FakeNativeDocumentProcessExecutor(stubs: [
            .result(ProcessResult(
                exitStatus: 0,
                standardOutput: String(decoding: try pdfJSON(), as: UTF8.self)
            )),
            .suspended,
        ])
        let fileSystem = FakeNativeDocumentFileSystem()
        let executor = NativeDocumentToolExecutor(executor: underlying, fileSystem: fileSystem)
        let task = Task {
            try await executor.execute(ProcessRequest(
                executable: "remove-blank-pages",
                arguments: ["/work/raw.pdf"],
                workingDirectory: URL(fileURLWithPath: "/work", isDirectory: true)
            ))
        }

        await underlying.waitForRequestCount(2)
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fileSystem.recordedRemovedPaths() == [
            "/work/.native-document-tools-test-1",
        ])
    }

    @Test("Blank-page inspection uses the configured page worker budget")
    func blankPageConcurrency() async throws {
        let underlying = FakeNativeDocumentProcessExecutor(stubs: [
            .result(ProcessResult(
                exitStatus: 0,
                standardOutput: String(decoding: try twoPagePDFJSON(), as: UTF8.self)
            )),
            .suspended,
            .suspended,
        ])
        let fileSystem = FakeNativeDocumentFileSystem()
        let executor = NativeDocumentToolExecutor(executor: underlying, fileSystem: fileSystem)
        let task = Task {
            try await executor.execute(ProcessRequest(
                executable: "remove-blank-pages",
                arguments: ["/work/raw.pdf"],
                environment: ["SCAN_PROCESSING_CPU_LIMIT": "2"],
                workingDirectory: URL(fileURLWithPath: "/work", isDirectory: true)
            ))
        }

        await underlying.waitForRequestCount(3)
        let pageRequests = await underlying.requests().dropFirst()
        #expect(pageRequests.allSatisfy { $0.executable == "pdfimages" })
        #expect(Set(pageRequests.compactMap { request in
            guard let marker = request.arguments.firstIndex(of: "-f"),
                  request.arguments.indices.contains(marker + 1)
            else { return nil }
            return request.arguments[marker + 1]
        }) == Set(["1", "2"]))

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Failed atomic replacement leaves the destination intact")
    func replacementRollback() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("scan.pdf")
        let missingSource = directory.appendingPathComponent("missing.pdf")
        try Data("original".utf8).write(to: destination)

        #expect(throws: (any Error).self) {
            try FoundationNativeDocumentFileSystem().replaceFileAtomically(
                at: destination,
                with: missingSource
            )
        }
        #expect(try Data(contentsOf: destination) == Data("original".utf8))
    }

    private func pdfJSON() throws -> Data {
        let objects: [String: Any] = [
            "trailer": ["value": ["/Root": "1 0 R"]],
            "obj:1 0 R": ["value": ["/Type": "/Catalog", "/Pages": "3 0 R"]],
            "obj:3 0 R": ["value": [
                "/Type": "/Pages", "/Kids": ["4 0 R"], "/Count": 1,
                "/MediaBox": "9 0 R", "/Resources": "8 0 R",
            ]],
            "obj:4 0 R": ["value": ["/Type": "/Page", "/Parent": "3 0 R"]],
            "obj:8 0 R": ["value": ["/XObject": [
                "/Scan": "10 0 R", "/Nested": "11 0 R", "/Mask": "12 0 R",
            ]]],
            "obj:9 0 R": ["value": [0, 0, 612, 792]],
            "obj:10 0 R": ["stream": ["dict": ["/Subtype": "/Image"]]],
            "obj:11 0 R": ["stream": ["dict": ["/Subtype": "/Form"]]],
            "obj:12 0 R": ["stream": ["dict": [
                "/Subtype": "/Image", "/ImageMask": true,
            ]]],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "qpdf": [[
                "jsonversion": 2,
                "pdfversion": "1.7",
                "calledgetallpages": true,
                "pushedinheritedpageresources": false,
                "maxobjectid": 12,
            ], objects],
        ])
    }

    private func twoPagePDFJSON() throws -> Data {
        let objects: [String: Any] = [
            "trailer": ["value": ["/Root": "1 0 R"]],
            "obj:1 0 R": ["value": ["/Type": "/Catalog", "/Pages": "3 0 R"]],
            "obj:3 0 R": ["value": [
                "/Type": "/Pages", "/Kids": ["4 0 R", "5 0 R"], "/Count": 2,
                "/MediaBox": [0, 0, 612, 792], "/Resources": "8 0 R",
            ]],
            "obj:4 0 R": ["value": ["/Type": "/Page", "/Parent": "3 0 R"]],
            "obj:5 0 R": ["value": ["/Type": "/Page", "/Parent": "3 0 R"]],
            "obj:8 0 R": ["value": ["/XObject": ["/Scan": "10 0 R"]]],
            "obj:10 0 R": ["stream": ["dict": ["/Subtype": "/Image"]]],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "qpdf": [[
                "jsonversion": 2,
                "pdfversion": "1.7",
                "calledgetallpages": true,
                "pushedinheritedpageresources": false,
                "maxobjectid": 10,
            ], objects],
        ])
    }
}
