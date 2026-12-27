import Foundation

extension NativeDocumentToolExecutor {
    /// Preserve the user's raw thresholds. With the factory calibration we can also
    /// recognize pale, uneven paper if it passes the full-resolution stroke check.
    func blankPageDecision(
        grayscale: Data, width: Int, height: Int, dpi: Int,
        options: NativeRemoveBlankPagesOptions
    ) throws -> NativeBlankPageDecision {
        let samples = try blankPixelAnalysis(
            grayscale: grayscale, width: width, height: height,
            whiteThreshold: options.whiteThreshold
        )
        let raw = NativeBlankPageDecision.evaluate(
            nonwhiteRatio: samples.nonwhiteRatio, mean: samples.mean, options: options
        )
        let defaults = BlankPageSettings.standard
        let factorySettings = options.whiteThreshold == defaults.whiteThreshold
            && options.contentRatioThreshold == defaults.contentRatioThreshold
            && options.meanThreshold == defaults.meanThreshold
        let palePaper = factorySettings && samples.mean >= 232 && samples.darkRatio < 0.0001
        let checkBack = options.duplexBack && factorySettings && (150...600).contains(dpi)
            && samples.mean >= 240 && samples.nonwhiteRatio < 0.02 && samples.darkRatio < 0.002
        guard raw.isBlank || palePaper || checkBack else { return raw }
        guard min(width, height) >= 32 else { return raw }

        let strokes = try grayscale.withUnsafeBytes { bytes in
            try PageStrokes(
                pixels: bytes.bindMemory(to: UInt8.self), width: width, height: height,
                dpi: dpi, checkBack: checkBack
            )
        }
        if checkBack && strokes.looksLikeShowThrough() {
            return NativeBlankPageDecision(
                isBlank: true, detail: raw.detail + " show-through", isShowThroughCandidate: true
            )
        }
        guard raw.isBlank || palePaper else { return raw }
        let marks = strokes.hasStrokes()
        let reason = marks ? "strokes" : (raw.isBlank ? "thresholds" : "pale paper")
        return NativeBlankPageDecision(isBlank: !marks, detail: raw.detail + " " + reason)
    }
}

extension NativeBlankPageDecision {
    func textProtectsPage(_ text: String) -> Bool {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        guard isShowThroughCandidate else { return true }

        // Mirrored printing can produce many short fragments and stray punctuation.
        // Preserve identifiers even if OCR splits them into individual digits.
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 30,
              words.filter({ $0.count <= 2 }).count * 5 >= words.count * 3,
              words.filter({ !$0.contains(where: { $0.isLetter || $0.isNumber }) }).count * 10 >= words.count
        else { return true }
        return text.filter(\.isNumber).count * 2 >= text.filter(\.isLetter).count
    }
}

/// Collect a few counts per square millimetre, including in the scanner margin.
private struct PageStrokes {
    let side: Int
    let columns: Int
    let rows: Int
    var tiles: [UInt8]
    var dark: [UInt8]
    var corners: [UInt8]
    var minimumEdges: Int { max(4, side / 2) }

    init(
        pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int, dpi: Int, checkBack: Bool
    ) throws {
        side = min(24, max(6, dpi / 25))
        columns = (width + side - 1) / side
        rows = (height + side - 1) / side
        tiles = [UInt8](repeating: 0, count: columns * rows)
        dark = checkBack ? tiles : []
        corners = checkBack ? tiles : []

        for y in 1..<(height - 1) {
            if y.isMultiple(of: 128) { try Task.checkCancellation() }
            let row = y * width
            let tileRow = (y / side) * columns
            for x in 1..<(width - 1) {
                let i = row + x
                if checkBack && pixels[i] < 150 {
                    let tile = tileRow + x / side
                    if dark[tile] < 2 * side { dark[tile] += 1 }
                }
                let left = Int(pixels[i - 1])
                let right = Int(pixels[i + 1])
                let up = Int(pixels[i - width])
                let down = Int(pixels[i + width])
                // Compare against the nearby paper, averaging across the edge to
                // suppress speckle. Diffuse show-through has little short-range contrast.
                guard abs(left - right) >= 12 || abs(up - down) >= 12 else { continue }
                let a = Int(pixels[i - width - 1])
                let b = Int(pixels[i - width + 1])
                let c = Int(pixels[i + width - 1])
                let d = Int(pixels[i + width + 1])
                let dx = a + 2 * left + c - b - 2 * right - d
                let dy = a + 2 * up + b - c - 2 * down - d
                // Include diagonal pencil marks without favoring the grid axes.
                guard max(abs(dx), abs(dy)) + min(abs(dx), abs(dy)) / 2 >= 64 else { continue }
                let tile = tileRow + x / side
                if tiles[tile] < 2 * side { tiles[tile] += 1 }
                // A skewed paper edge or a fold usually changes brightness along
                // just one axis. Pen strokes and glyphs also have oblique edges.
                if checkBack && min(abs(dx), abs(dy)) >= 48 && corners[tile] < 2 * side {
                    corners[tile] += 1
                }
            }
        }
    }

    /// Require a near-continuous dark scanner shadow at the end of the sheet.
    /// Folds can cross several tile rows, so a single long-row test misses them.
    func looksLikeShowThrough() -> Bool {
        guard columns >= 100, rows >= 140 else { return false }
        var coverage = [Int](repeating: 0, count: rows)
        for i in dark.indices where dark[i] >= minimumEdges { coverage[i / columns] += 1 }
        guard let frame = coverage.indices.max(by: { coverage[$0] < coverage[$1] }),
              frame >= rows * 95 / 100 || frame < rows / 20 else { return false }
        let band = max(0, frame - 2)...min(rows - 1, frame + 2)
        var covered = 0
        for x in 0..<columns where band.contains(where: { dark[$0 * columns + x] >= minimumEdges }) {
            covered += 1
        }
        guard covered * 10 >= columns * 9 else { return false }

        // Ink anywhere outside the scanner shadow, including a narrow vertical
        // tracking code in the margin, rules out show-through even if OCR fails.
        guard coverage.indices.allSatisfy({ band.contains($0) || coverage[$0] == 0 }),
              !hasConnectedMarks(in: corners) else { return false }

        // Outside a frame or fold, protect straight pencil lines as well.
        // Avoid suppressing rules across the body of a form or table.
        var all = tiles
        let (horizontal, vertical) = coverageCounts(all)
        let folds = Self.bands(horizontal, threshold: (columns + 19) / 20)
        let borders = Self.bands(vertical, threshold: (rows + 9) / 10)
        guard folds.filter({ $0 }).count <= rows / 10 else { return false }
        for i in all.indices {
            let x = i % columns
            let nearEdge = x < columns / 15 || x >= columns - columns / 15
            if folds[i / columns] || (nearEdge && borders[x]) { all[i] = 0 }
        }
        // Scattered paper texture needs a slightly longer connected run.
        return !hasConnectedMarks(in: all, threshold: 6 * side)
    }

    private static func bands(_ counts: [Int], threshold: Int) -> [Bool] {
        counts.indices.map { index in
            let band = max(0, index - 1)...min(counts.count - 1, index + 1)
            return counts[band].contains { $0 >= threshold }
        }
    }

    private func coverageCounts(_ tiles: [UInt8]) -> ([Int], [Int]) {
        var horizontal = [Int](repeating: 0, count: rows)
        var vertical = [Int](repeating: 0, count: columns)
        for i in tiles.indices where tiles[i] >= minimumEdges {
            horizontal[i / columns] += 1
            vertical[i % columns] += 1
        }
        return (horizontal, vertical)
    }

    func hasStrokes() -> Bool {
        // A scanner frame and a crossing feed streak can be connected. Remove
        // full-length rows and columns first, leaving nearby writing intact.
        var tiles = tiles
        let (horizontal, vertical) = coverageCounts(tiles)
        let longRows = horizontal.map { $0 * 10 >= columns * 9 }
        let longColumns = vertical.map { $0 * 10 >= rows * 9 }
        // A textured or ruled page is ambiguous. Only strip a few lines.
        if longRows.filter({ $0 }).count > 6 || longColumns.filter({ $0 }).count > 6 {
            return true
        }
        for i in tiles.indices where longRows[i / columns] || longColumns[i % columns] {
            tiles[i] = 0
        }

        return hasConnectedMarks(in: tiles)
    }

    private func hasConnectedMarks(in counts: [UInt8], threshold: Int? = nil) -> Bool {
        var tiles = counts
        // A short stroke can be just one tile wide. Cap each tile's contribution
        // at two edges per pixel of side length. Requiring 2¼ such tiles rejects
        // a pair of specks even when compression adds a halo across a tile border.
        let minimumStrokeEdges = threshold ?? (9 * side / 2)
        var stack: [Int] = []
        for start in tiles.indices where tiles[start] >= minimumEdges {
            var edges = Int(tiles[start])
            stack.append(start)
            tiles[start] = 0
            while let index = stack.popLast() {
                if edges >= minimumStrokeEdges { return true }
                let x = index % columns, y = index / columns
                for ny in max(0, y - 1)...min(rows - 1, y + 1) {
                    for nx in max(0, x - 1)...min(columns - 1, x + 1) {
                        let next = ny * columns + nx
                        if tiles[next] >= minimumEdges {
                            edges += Int(tiles[next])
                            stack.append(next)
                            tiles[next] = 0
                        }
                    }
                }
            }
        }
        return false
    }
}
