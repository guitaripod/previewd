import Foundation

/// A picture as plain bytes, four to the pixel, so comparing two of them needs no graphics
/// framework and can be tested on any machine.
public struct PixelBuffer: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var bytes: [UInt8]

    public init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    public init(width: Int, height: Int, fill: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8)) {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                let offset = (y * width + x) * 4
                bytes[offset] = r
                bytes[offset + 1] = g
                bytes[offset + 2] = b
            }
        }
        self.init(width: width, height: height, bytes: bytes)
    }
}

public struct DiffRegion: Codable, Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var changed: Double

    public init(x: Int, y: Int, width: Int, height: Int, changed: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.changed = changed
    }
}

public struct DiffReport: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var changed: Double
    public var regions: [DiffRegion]
    public var sameSize: Bool

    public init(width: Int, height: Int, changed: Double, regions: [DiffRegion], sameSize: Bool) {
        self.width = width
        self.height = height
        self.changed = changed
        self.regions = regions
        self.sameSize = sameSize
    }
}

/// Says where two pictures of the same screen differ, in the terms a person would use: a few
/// rectangles, largest first, rather than a count of pixels. Differences are gathered in small
/// cells so that edge smoothing and a ticking clock do not become regions of their own, and cells
/// close to each other are joined so one button that grew is one region, not twelve.
public enum ImageDiff {
    public static func compare(
        _ before: PixelBuffer, _ after: PixelBuffer, tolerance: Int = 24, cell: Int = 8, reach: Int = 2,
        ignoringTop: Double = 0.07, limit: Int = 12
    ) -> DiffReport {
        guard before.width == after.width, before.height == after.height, before.bytes.count == after.bytes.count,
            before.width > 0, before.height > 0
        else {
            return DiffReport(
                width: after.width, height: after.height, changed: 1,
                regions: [DiffRegion(x: 0, y: 0, width: after.width, height: after.height, changed: 1)], sameSize: false)
        }
        let columns = (before.width + cell - 1) / cell
        let rows = (before.height + cell - 1) / cell
        let skipRows = Int((Double(before.height) * ignoringTop) / Double(cell))
        var marked = [Bool](repeating: false, count: columns * rows)
        var totalChanged = 0
        for row in skipRows..<rows {
            for column in 0..<columns {
                let changed = changedPixels(before, after, column: column, row: row, cell: cell, tolerance: tolerance)
                totalChanged += changed
                let area = min(cell, before.width - column * cell) * min(cell, before.height - row * cell)
                if Double(changed) / Double(max(1, area)) > 0.02 { marked[row * columns + column] = true }
            }
        }
        let regions = Self.regions(marked: marked, columns: columns, rows: rows, cell: cell, reach: reach, width: before.width, height: before.height)
        let fraction = Double(totalChanged) / Double(before.width * before.height)
        return DiffReport(
            width: before.width, height: before.height, changed: fraction,
            regions: Array(regions.sorted { $0.width * $0.height > $1.width * $1.height }.prefix(limit)), sameSize: true)
    }

    private static func changedPixels(
        _ a: PixelBuffer, _ b: PixelBuffer, column: Int, row: Int, cell: Int, tolerance: Int
    ) -> Int {
        let startX = column * cell
        let startY = row * cell
        let endX = min(startX + cell, a.width)
        let endY = min(startY + cell, a.height)
        var count = 0
        for y in startY..<endY {
            var offset = (y * a.width + startX) * 4
            for _ in startX..<endX {
                let dr = abs(Int(a.bytes[offset]) - Int(b.bytes[offset]))
                let dg = abs(Int(a.bytes[offset + 1]) - Int(b.bytes[offset + 1]))
                let db = abs(Int(a.bytes[offset + 2]) - Int(b.bytes[offset + 2]))
                if max(dr, dg, db) > tolerance { count += 1 }
                offset += 4
            }
        }
        return count
    }

    private static func regions(
        marked: [Bool], columns: Int, rows: Int, cell: Int, reach: Int, width: Int, height: Int
    ) -> [DiffRegion] {
        var seen = [Bool](repeating: false, count: marked.count)
        var found: [DiffRegion] = []
        for start in 0..<marked.count where marked[start] && !seen[start] {
            var stack = [start]
            seen[start] = true
            var minColumn = columns
            var maxColumn = 0
            var minRow = rows
            var maxRow = 0
            var members = 0
            while let index = stack.popLast() {
                let column = index % columns
                let row = index / columns
                minColumn = min(minColumn, column)
                maxColumn = max(maxColumn, column)
                minRow = min(minRow, row)
                maxRow = max(maxRow, row)
                members += 1
                for dy in -reach...reach {
                    for dx in -reach...reach {
                        let nc = column + dx
                        let nr = row + dy
                        guard nc >= 0, nc < columns, nr >= 0, nr < rows else { continue }
                        let neighbour = nr * columns + nc
                        if marked[neighbour] && !seen[neighbour] {
                            seen[neighbour] = true
                            stack.append(neighbour)
                        }
                    }
                }
            }
            let x = minColumn * cell
            let y = minRow * cell
            let w = min(width, (maxColumn + 1) * cell) - x
            let h = min(height, (maxRow + 1) * cell) - y
            let boxCells = (maxColumn - minColumn + 1) * (maxRow - minRow + 1)
            found.append(DiffRegion(x: x, y: y, width: w, height: h, changed: Double(members) / Double(max(1, boxCells))))
        }
        return found
    }
}
