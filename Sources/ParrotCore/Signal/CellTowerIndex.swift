import Foundation

/// A versioned header with MCC metadata, a sorted 0.01° grid directory, and packed tower records.
/// Only the small directory is decoded eagerly. Records are read from the mapped file.
struct CellTowerIndex: Sendable {
    private static let magic: UInt32 = 0x58444943 // CIDX
    private static let legacyVersion: UInt32 = 1
    private static let version: UInt32 = 2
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
    let missingMobileCountryCodes: [Int]?

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let decoded = try data.withUnsafeBytes { bytes in
            guard bytes.count >= Self.headerSize, bytes.u32(at: 0) == Self.magic else { throw Self.invalidExport }
            let missingMobileCountryCodes: [Int]?
            let cellsStart: Int
            switch bytes.u32(at: 4) {
            case Self.legacyVersion:
                missingMobileCountryCodes = nil
                cellsStart = Self.headerSize
            case Self.version:
                let codesStart = Self.headerSize + 4
                guard bytes.count >= codesStart else { throw Self.invalidExport }
                let count = Int(bytes.u32(at: Self.headerSize))
                cellsStart = codesStart + count * 4
                guard count <= 900, bytes.count >= cellsStart else { throw Self.invalidExport }
                let codes = stride(from: codesStart, to: cellsStart, by: 4).map { Int(bytes.u32(at: $0)) }
                guard codes.allSatisfy({ (100...999).contains($0) }), Set(codes).count == count else {
                    throw Self.invalidExport
                }
                missingMobileCountryCodes = codes
            default:
                throw Self.invalidExport
            }
            let cellCount = Int(bytes.u32(at: 8))
            let towerCount = Int(bytes.u32(at: 12))
            let downloadedAt = Date(timeIntervalSince1970: Double(bytes.u64(at: 16)))
            let recordsStart = cellsStart + cellCount * Self.cellSize
            guard cellCount > 0, towerCount >= cellCount,
                  bytes.count == recordsStart + towerCount * Self.recordSize else { throw Self.invalidExport }
            var cells: [Cell] = []
            cells.reserveCapacity(cellCount)
            var coverage: Set<Int> = []
            var previousKey = -1
            var previousEnd = 0
            for offset in stride(from: cellsStart, to: recordsStart, by: Self.cellSize) {
                try Task.checkCancellation()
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
            return (cells, coverage, recordsStart, towerCount, downloadedAt, missingMobileCountryCodes)
        }
        self.data = data
        (cells, coverage, recordsStart, towerCount, downloadedAt, missingMobileCountryCodes) = decoded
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
                guard !Task.isCancelled else { return }
                for columns in columnRanges {
                    let rowKey = row * Self.columns
                    var index = firstCell(atOrAfter: rowKey + columns.lowerBound)
                    let lastKey = rowKey + columns.upperBound
                    while index < cells.count && cells[index].key <= lastKey {
                        let cell = cells[index]
                        let first = recordsStart + cell.start * Self.recordSize
                        let end = first + cell.count * Self.recordSize
                        for offset in stride(from: first, to: end, by: Self.recordSize) {
                            guard !Task.isCancelled else { return }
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

    final class Builder {
        private struct Tower {
            let key: UInt32
            let latitude: UInt32
            let longitude: UInt32
            // OpenCelliD radio identifier in the high byte, range in metres in the low 24 bits.
            let radioAndRange: UInt32
        }

        private var towers: [Tower] = []
        var towerCount: Int { towers.count }
        private static let integerColumns = [2, 3, 4, 9, 10, 11, 12]

        func appendCSVLine(_ line: some Collection<UInt8>, mcc: Int) -> Bool {
            let fields = line.split(separator: 44, omittingEmptySubsequences: false)
            guard fields.count == 14, Int(String(decoding: fields[1], as: UTF8.self)) == mcc,
                  let radioPrefix = fields[0].first, (65...90).contains(radioPrefix),
                  fields[0].allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
                  Self.integerColumns.allSatisfy({ Self.isInteger(fields[$0]) }),
                  fields[5].isEmpty || Self.isInteger(fields[5]),
                  let longitude = Double(String(decoding: fields[6], as: UTF8.self)),
                  let latitude = Double(String(decoding: fields[7], as: UTF8.self)),
                  Coordinate(latitude: latitude, longitude: longitude).isValid,
                  let range = Int(String(decoding: fields[8], as: UTF8.self)),
                  fields[13].isEmpty || Double(String(decoding: fields[13], as: UTF8.self))?.isFinite == true
            else { return false }
            let radio: UInt32
            switch String(decoding: fields[0], as: UTF8.self) {
            case "GSM": radio = 1
            case "UMTS": radio = 2
            case "LTE": radio = 3
            case "CDMA": radio = 4
            case "NR": radio = 5
            default: radio = 0
            }
            let packedLatitude = Int32((latitude * 1e6).rounded())
            let packedLongitude = Int32((longitude * 1e6).rounded())
            let row = CellTowerIndex.row(Double(packedLatitude) / 1e6)
            let column = CellTowerIndex.column(Double(packedLongitude) / 1e6)
            towers.append(Tower(
                key: UInt32(row * CellTowerIndex.columns + column),
                latitude: UInt32(bitPattern: packedLatitude),
                longitude: UInt32(bitPattern: packedLongitude),
                radioAndRange: (radio << 24) | UInt32(min(0xFF_FFFF, max(0, range)))
            ))
            return true
        }

        private static func isInteger(_ field: some Collection<UInt8>) -> Bool {
            let digits = field.first == 45 ? field.dropFirst() : field[...]
            return !digits.isEmpty && digits.allSatisfy { (48...57).contains($0) }
        }

        func write(to url: URL, missingMobileCountryCodes: [Int]) throws {
            guard towerCount > 0, towerCount <= Int(UInt32.max) else { throw CellTowerIndex.invalidExport }
            defer { towers.removeAll() }

            // Keep parsed records packed even when an export has very few towers per cell.
            var comparisons = 0
            try towers.sort {
                if comparisons.isMultiple(of: 4_096) { try Task.checkCancellation() }
                comparisons += 1
                return $0.key < $1.key
            }
            var cellCount: UInt32 = 0
            var previousKey: UInt32?
            for tower in towers {
                if tower.key != previousKey {
                    try Task.checkCancellation()
                    cellCount += 1
                    previousKey = tower.key
                }
            }

            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { ParrotLog.optional(.network, "CellTowerIndex.write", operation: { try file.close() }) }
            var buffer = Data()
            buffer.appendLE(CellTowerIndex.magic)
            buffer.appendLE(CellTowerIndex.version)
            buffer.appendLE(cellCount)
            buffer.appendLE(UInt32(towerCount))
            buffer.appendLE(UInt64(Date().timeIntervalSince1970))
            buffer.appendLE(UInt32(missingMobileCountryCodes.count))
            for code in missingMobileCountryCodes { buffer.appendLE(UInt32(code)) }
            var start = 0
            while start < towers.count {
                let key = towers[start].key
                var end = start + 1
                while end < towers.count, towers[end].key == key {
                    if end.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    end += 1
                }
                buffer.appendLE(key)
                buffer.appendLE(UInt32(start))
                buffer.appendLE(UInt32(end - start))
                start = end
                if buffer.count >= 64 * 1024 {
                    try Task.checkCancellation()
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            for tower in towers {
                buffer.appendLE(tower.latitude)
                buffer.appendLE(tower.longitude)
                buffer.appendLE(tower.radioAndRange)
                if buffer.count >= 64 * 1024 {
                    try Task.checkCancellation()
                    try file.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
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
