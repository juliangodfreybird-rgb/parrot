import Foundation

/// A versioned file with a sorted 0.01° grid directory followed by packed tower records.
/// Only the small directory is decoded eagerly. Records are read from the mapped file.
struct CellTowerIndex: Sendable {
    private static let magic: UInt32 = 0x58444943 // CIDX
    private static let version: UInt32 = 1
    private static let headerSize = 24
    private static let cellSize = 12
    private static let recordSize = 12
    private static let columns = 36_000
    private static let rows = 18_000
    private static let degreesPerMeter = 1 / (MovementGeodesy.earthRadius * .pi / 180)

    private struct Cell: Sendable {
        let key: Int
        let start: Int
        let count: Int
    }

    struct Observations {
        var count = 0
        var nearest = Double.infinity
        var isDenseAndClose: Bool { count >= 8 && nearest <= 750 }
    }

    private let data: Data
    private let cells: [Cell]
    private let coverage: Set<Int>
    private let recordsStart: Int
    let towerCount: Int
    let downloadedAt: Date

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let decoded = try data.withUnsafeBytes { bytes in
            guard bytes.count >= Self.headerSize, bytes.u32(at: 0) == Self.magic,
                  bytes.u32(at: 4) == Self.version else { throw Self.invalidExport }
            let cellCount = Int(bytes.u32(at: 8))
            let towerCount = Int(bytes.u32(at: 12))
            let downloadedAt = Date(timeIntervalSince1970: Double(bytes.u64(at: 16)))
            let recordsStart = Self.headerSize + cellCount * Self.cellSize
            guard cellCount > 0, towerCount >= cellCount,
                  bytes.count == recordsStart + towerCount * Self.recordSize else { throw Self.invalidExport }
            var cells: [Cell] = []
            cells.reserveCapacity(cellCount)
            var coverage: Set<Int> = []
            var previousKey = -1
            var previousEnd = 0
            for offset in stride(from: Self.headerSize, to: recordsStart, by: Self.cellSize) {
                let key = Int(bytes.u32(at: offset))
                let start = Int(bytes.u32(at: offset + 4))
                let count = Int(bytes.u32(at: offset + 8))
                guard key > previousKey, key < Self.rows * Self.columns, start == previousEnd,
                      count > 0, start + count <= towerCount else { throw Self.invalidExport }
                cells.append(Cell(key: key, start: start, count: count))
                coverage.insert(Self.coverageKey(row: key / Self.columns, column: key % Self.columns))
                previousKey = key
                previousEnd = start + count
            }
            guard previousEnd == towerCount else { throw Self.invalidExport }
            return (cells, coverage, recordsStart, towerCount, downloadedAt)
        }
        self.data = data
        (cells, coverage, recordsStart, towerCount, downloadedAt) = decoded
    }

    /// There are no country boundaries in the exports. Nearby 0.25° tiles
    /// approximate the area represented by each download, including gaps in service.
    func covers(_ point: Coordinate) -> Bool {
        let row = Self.row(point.latitude) / 25
        let column = Self.column(point.longitude) / 25
        let columns = Self.columns / 25
        for y in (row - 1)...(row + 1) {
            for x in (column - 1)...(column + 1) {
                if coverage.contains(y * columns + (x + columns) % columns) { return true }
            }
        }
        return false
    }

    func observations(near point: Coordinate) -> Observations {
        var observations = Observations()
        search(near: point, radius: 2_000, observations: &observations)
        if observations.count == 0 { search(near: point, radius: 9_000, observations: &observations) }
        return observations
    }

    private func search(near point: Coordinate, radius: Double, observations: inout Observations) {
        let latitudeDelta = radius * Self.degreesPerMeter
        let latitude = point.latitude * .pi / 180
        let longitudeDelta = abs(point.latitude) + latitudeDelta >= 90 ? 180 :
            asin(min(1, sin(radius / MovementGeodesy.earthRadius) / cos(latitude))) * 180 / .pi
        let firstRow = Self.row(point.latitude - latitudeDelta)
        let lastRow = Self.row(point.latitude + latitudeDelta)
        let west = Self.column(point.longitude - longitudeDelta)
        let east = Self.column(point.longitude + longitudeDelta)
        let columnRanges: [ClosedRange<Int>]
        if longitudeDelta == 180 {
            columnRanges = [0...(Self.columns - 1)]
        } else if west > east {
            columnRanges = [0...east, west...(Self.columns - 1)]
        } else {
            columnRanges = [west...east]
        }
        let radians = Double.pi / 180
        let longitude = point.longitude * radians
        let cosLatitude = cos(latitude)
        // Compare haversines directly, converting only a qualifying nearest value to metres.
        let threshold = pow(sin(radius / (2 * MovementGeodesy.earthRadius)), 2)
        let closeThreshold = pow(sin(750 / (2 * MovementGeodesy.earthRadius)), 2)
        var nearest = Double.infinity
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for row in firstRow...lastRow {
                for columns in columnRanges {
                    let rowKey = row * Self.columns
                    var index = firstCell(atOrAfter: rowKey + columns.lowerBound)
                    let lastKey = rowKey + columns.upperBound
                    while index < cells.count && cells[index].key <= lastKey {
                        let cell = cells[index]
                        let first = recordsStart + cell.start * Self.recordSize
                        let end = first + cell.count * Self.recordSize
                        for offset in stride(from: first, to: end, by: Self.recordSize) {
                            let lat = Double(Int32(bitPattern: bytes.u32(at: offset))) * 1e-6 * radians
                            let lon = Double(Int32(bitPattern: bytes.u32(at: offset + 4))) * 1e-6 * radians
                            let north = sin((lat - latitude) / 2)
                            let east = sin((lon - longitude) / 2)
                            let haversine = north * north + cosLatitude * cos(lat) * east * east
                            if haversine <= threshold {
                                nearest = min(nearest, haversine)
                                if radius == 2_000 { observations.count += 1 }
                                // Further records cannot change the strongest classification.
                                if observations.count >= 8 && nearest <= closeThreshold { return }
                            }
                        }
                        index += 1
                    }
                }
            }
        }
        if nearest.isFinite { observations.nearest = 2 * MovementGeodesy.earthRadius * asin(sqrt(nearest)) }
    }

    private func firstCell(atOrAfter key: Int) -> Int {
        var lower = 0
        var upper = cells.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if cells[middle].key < key { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private static func row(_ latitude: Double) -> Int {
        min(rows - 1, max(0, Int(floor((latitude + 90) * 100))))
    }

    private static func column(_ longitude: Double) -> Int {
        let column = Int(floor((longitude + 180) * 100))
        return (column % columns + columns) % columns
    }

    private static func coverageKey(row: Int, column: Int) -> Int {
        row / 25 * (columns / 25) + column / 25
    }

    static let invalidExport = ParrotError(code: "tower_invalid_export", message:
        "OpenCelliD did not provide a usable tower export. Try downloading the country again.")

    struct Builder {
        private struct Tower {
            let latitude: UInt32
            let longitude: UInt32
            // OpenCelliD radio identifier in the high byte, range in metres in the low 24 bits.
            let radioAndRange: UInt32
        }

        private var grid: [Int: [Tower]] = [:]
        private var towerCount = 0

        mutating func appendGzip(_ url: URL, mcc: Int) throws {
            // macOS gunzip handles the full gzip format (including headers and CRC).
            // Stream stdout through a pipe to avoid storing a second, much larger CSV file.
            let gunzip = Process()
            gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
            gunzip.arguments = ["-c"]
            let archive = try FileHandle(forReadingFrom: url)
            defer { try? archive.close() }
            gunzip.standardInput = archive
            let pipe = Pipe()
            gunzip.standardOutput = pipe
            gunzip.standardError = FileHandle.nullDevice
            try gunzip.run()
            defer {
                if gunzip.isRunning { gunzip.terminate() }
                try? pipe.fileHandleForReading.close()
                gunzip.waitUntilExit()
            }

            let previousCount = towerCount
            var pending = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                pending.append(chunk)
                var lineStart = pending.startIndex
                for index in pending.indices where pending[index] == 10 {
                    appendCSVLine(pending[lineStart..<index], mcc: mcc)
                    lineStart = index + 1
                }
                pending = Data(pending[lineStart...])
                // Export rows have numeric fields and a radio label and cannot span kilobytes.
                guard pending.count <= 8_192 else { throw CellTowerIndex.invalidExport }
            }
            if !pending.isEmpty { appendCSVLine(pending, mcc: mcc) }
            gunzip.waitUntilExit()
            try Task.checkCancellation()
            guard gunzip.terminationStatus == 0, towerCount > previousCount else { throw CellTowerIndex.invalidExport }
        }

        private mutating func appendCSVLine(_ line: Data, mcc: Int) {
            let fields = line.split(separator: 44, omittingEmptySubsequences: false)
            guard fields.count >= 9, Int(String(decoding: fields[1], as: UTF8.self)) == mcc,
                  let longitude = Double(String(decoding: fields[6], as: UTF8.self)),
                  let latitude = Double(String(decoding: fields[7], as: UTF8.self)),
                  Coordinate(latitude: latitude, longitude: longitude).isValid else { return }
            let radio: UInt32
            switch String(decoding: fields[0], as: UTF8.self) {
            case "GSM": radio = 1
            case "UMTS": radio = 2
            case "LTE": radio = 3
            case "CDMA": radio = 4
            case "NR": radio = 5
            default: radio = 0
            }
            let range = Int(String(decoding: fields[8], as: UTF8.self)) ?? 0
            let tower = Tower(
                latitude: UInt32(bitPattern: Int32((latitude * 1e6).rounded())),
                longitude: UInt32(bitPattern: Int32((longitude * 1e6).rounded())),
                radioAndRange: (radio << 24) | UInt32(min(0xFF_FFFF, max(0, range)))
            )
            let storedLatitude = Double(Int32(bitPattern: tower.latitude)) / 1e6
            let storedLongitude = Double(Int32(bitPattern: tower.longitude)) / 1e6
            let key = CellTowerIndex.row(storedLatitude) * CellTowerIndex.columns + CellTowerIndex.column(storedLongitude)
            grid[key, default: []].append(tower)
            towerCount += 1
        }

        func write(to url: URL) throws {
            guard towerCount > 0, towerCount <= Int(UInt32.max) else { throw CellTowerIndex.invalidExport }
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            let keys = grid.keys.sorted()
            var buffer = Data()
            buffer.appendLE(CellTowerIndex.magic)
            buffer.appendLE(CellTowerIndex.version)
            buffer.appendLE(UInt32(keys.count))
            buffer.appendLE(UInt32(towerCount))
            buffer.appendLE(UInt64(Date().timeIntervalSince1970))
            var start = 0
            for key in keys {
                try Task.checkCancellation()
                let count = grid[key]?.count ?? 0
                buffer.appendLE(UInt32(key))
                buffer.appendLE(UInt32(start))
                buffer.appendLE(UInt32(count))
                start += count
                if buffer.count >= 64 * 1024 {
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            for key in keys {
                for tower in grid[key] ?? [] {
                    buffer.appendLE(tower.latitude)
                    buffer.appendLE(tower.longitude)
                    buffer.appendLE(tower.radioAndRange)
                    if buffer.count >= 64 * 1024 {
                        try Task.checkCancellation()
                        try file.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
            }
            try file.write(contentsOf: buffer)
            try file.synchronize()
        }
    }
}

private extension UnsafeRawBufferPointer {
    func u32(at offset: Int) -> UInt32 {
        UInt32(littleEndian: loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    func u64(at offset: Int) -> UInt64 {
        UInt64(littleEndian: loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
