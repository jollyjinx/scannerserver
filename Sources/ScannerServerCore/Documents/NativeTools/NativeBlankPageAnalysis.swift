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
        let palePaper = options.whiteThreshold == defaults.whiteThreshold
            && options.contentRatioThreshold == defaults.contentRatioThreshold
            && options.meanThreshold == defaults.meanThreshold
            && samples.mean >= 232 && samples.darkRatio < 0.0001
        guard raw.isBlank || palePaper else { return raw }
        guard min(width, height) >= 32 else { return raw }

        let marks = try grayscale.withUnsafeBytes { bytes in
            try PageStrokes.detect(
                pixels: bytes.bindMemory(to: UInt8.self), width: width, height: height, dpi: dpi
            )
        }
        let reason = marks ? "strokes" : (raw.isBlank ? "thresholds" : "pale paper")
        return NativeBlankPageDecision(isBlank: !marks, detail: raw.detail + " " + reason)
    }
}

/// Find connected groups of sharp, locally contrasting strokes, including marks in
/// the excluded scanner margin. Keep one byte per square millimetre, not per pixel.
private enum PageStrokes {
    static func detect(
        pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int, dpi: Int
    ) throws -> Bool {
        let side = min(24, max(6, dpi / 25))
        let columns = (width + side - 1) / side
        let rows = (height + side - 1) / side
        var tiles = [UInt8](repeating: 0, count: columns * rows)
        let minimumEdges = max(4, side / 2)

        for y in 1..<(height - 1) {
            if y.isMultiple(of: 128) { try Task.checkCancellation() }
            let row = y * width
            let tileRow = (y / side) * columns
            for x in 1..<(width - 1) {
                let i = row + x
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
            }
        }

        // A scanner frame and a crossing feed streak can be connected. Remove
        // full-length rows and columns first, leaving nearby writing intact.
        var horizontal = [Int](repeating: 0, count: rows)
        var vertical = [Int](repeating: 0, count: columns)
        for i in tiles.indices where tiles[i] >= minimumEdges {
            horizontal[i / columns] += 1
            vertical[i % columns] += 1
        }
        let longRows = horizontal.map { $0 * 10 >= columns * 9 }
        let longColumns = vertical.map { $0 * 10 >= rows * 9 }
        // A textured or ruled page is ambiguous. Only strip a few lines.
        if longRows.filter({ $0 }).count > 6 || longColumns.filter({ $0 }).count > 6 {
            return true
        }
        for i in tiles.indices where longRows[i / columns] || longColumns[i % columns] {
            tiles[i] = 0
        }

        // A short stroke can be just one tile wide. Cap each tile's contribution
        // at two edges per pixel of side length. Requiring 2¼ such tiles rejects
        // a pair of specks even when compression adds a halo across a tile border.
        let minimumStrokeEdges = 9 * side / 2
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
