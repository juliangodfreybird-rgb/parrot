import Foundation
import zlib

struct TowerExportLimits: Sendable {
    var compressedBytes = 600_000_000
    var decompressedBytes = 4_000_000_000
    var records = 20_000_000
}

/// The limits cover all MCC archives in a country. The only retained data is the
/// parsed cell index, a bounded partial CSV row, and the inflater's output buffer.
final class TowerExport {
    static let tooLarge = ParrotError(code: "tower_export_too_large", message:
        "OpenCelliD’s tower export is too large to install.")

    let builder = CellTowerIndex.Builder()
    private let limits: TowerExportLimits
    private var compressedBytes = 0
    private var decompressedBytes = 0
    private var records = 0

    init(limits: TowerExportLimits) { self.limits = limits }

    var remainingCompressedBytes: Int { limits.compressedBytes - compressedBytes }

    func receive(compressed count: Int) throws {
        guard count <= remainingCompressedBytes else { throw Self.tooLarge }
        compressedBytes += count
    }

    func receive(decompressed count: Int) throws {
        guard count <= limits.decompressedBytes - decompressedBytes else { throw Self.tooLarge }
        decompressedBytes += count
    }

    func countRecord() throws {
        guard records < limits.records else { throw Self.tooLarge }
        records += 1
    }
}

/// Inflates and checks gzip members as they arrive. Only decoded tower fields can reach the index file.
final class TowerArchiveParser {
    private static let rowLimit = 8_192
    private static let header = Array("radio,mcc,net,area,cell,unit,lon,lat,range,samples,changeable,created,updated,averageSignal".utf8)
    private static let requiredCleanRows = 16
    // zlib keeps the address of its stream between calls.
    private let stream: UnsafeMutablePointer<z_stream>
    private let export: TowerExport
    private let mcc: Int
    private var output = [UInt8](repeating: 0, count: 64 * 1024)
    private var pending = [UInt8]()
    private var ended = false
    private var sawHeader = false
    private var records = 0
    private var invalidRecords = 0

    init(export: TowerExport, mcc: Int) throws {
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let result = inflateInit2_(stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard result == Z_OK else {
            stream.deinitialize(count: 1)
            stream.deallocate()
            throw CellTowerIndex.invalidExport
        }
        self.stream = stream
        self.export = export
        self.mcc = mcc
    }

    deinit {
        inflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    func append(_ data: Data, checkCancellation: () throws -> Void) throws {
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.pointee.avail_in = UInt32(input.count)
            var produced: Int
            repeat {
                try checkCancellation()
                if ended {
                    if stream.pointee.avail_in == 0 { break }
                    guard inflateReset(stream) == Z_OK else { throw CellTowerIndex.invalidExport }
                    ended = false
                }
                let before = stream.pointee.avail_in
                let result = output.withUnsafeMutableBufferPointer { buffer in
                    stream.pointee.next_out = buffer.baseAddress
                    stream.pointee.avail_out = UInt32(buffer.count)
                    return inflate(stream, Z_NO_FLUSH)
                }
                guard result == Z_OK || result == Z_STREAM_END || result == Z_BUF_ERROR else {
                    throw CellTowerIndex.invalidExport
                }
                ended = result == Z_STREAM_END
                produced = output.count - Int(stream.pointee.avail_out)
                if produced > 0 {
                    try export.receive(decompressed: produced)
                    try output.withUnsafeBufferPointer { try parse($0.prefix(produced)) }
                } else if before == stream.pointee.avail_in && !ended {
                    guard before == 0 else { throw CellTowerIndex.invalidExport }
                    break
                }
            } while stream.pointee.avail_in > 0 || produced == output.count
        }
    }

    func finish() throws {
        guard ended else { throw CellTowerIndex.invalidExport }
        if !pending.isEmpty { try appendRow(pending[...]) }
        guard sawHeader, records > 0, invalidRecords <= records / 100 else {
            throw CellTowerIndex.invalidExport
        }
    }

    private func appendRow(_ bytes: some BidirectionalCollection<UInt8>) throws {
        let row = bytes.last == 13 ? bytes.dropLast() : bytes[...]
        try export.countRecord()
        if !sawHeader {
            let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
            let header = row.starts(with: bom) ? row.dropFirst(bom.count) : row
            guard header.elementsEqual(Self.header) else { throw CellTowerIndex.invalidExport }
            sawHeader = true
            return
        }

        records += 1
        if !export.builder.appendCSVLine(row, mcc: mcc) {
            guard records > Self.requiredCleanRows else { throw CellTowerIndex.invalidExport }
            invalidRecords += 1
        }
    }

    private func parse(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) throws {
        var start = bytes.startIndex
        for newline in bytes.indices where bytes[newline] == 10 {
            let row = bytes[start..<newline]
            guard pending.count + row.count <= Self.rowLimit else { throw CellTowerIndex.invalidExport }
            if pending.isEmpty {
                try appendRow(row)
            } else {
                pending.append(contentsOf: row)
                try appendRow(pending[...])
                pending.removeAll(keepingCapacity: true)
            }
            start = newline + 1
        }
        guard pending.count + bytes.endIndex - start <= Self.rowLimit else { throw CellTowerIndex.invalidExport }
        pending.append(contentsOf: bytes[start...])
    }
}
