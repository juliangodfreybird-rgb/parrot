import Foundation

/// GPX 1.0 / 1.1 reader and writer. No network, no DTDs, capped work.
public struct GPX: GPXCoding {
    public static let maxBytes = 20 * 1024 * 1024
    public static let maxPoints = 200_000

    public init() {}

    static let invalidMessage = "This file isn't a GPX file Parrot can read."
    static let emptyMessage = "No route or track found in this file."
    static let tooLargeMessage = "This GPX file is too big (max 20 MB / 200,000 points)."

    // MARK: Parse

    public func parse(_ data: Data) throws(GPXError) -> GPXContents {
        if data.count > Self.maxBytes { throw .tooLarge(message: Self.tooLargeMessage) }
        if Self.containsDTD(data) { throw .invalid(message: Self.invalidMessage) }

        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        let reader = GPXReader()
        parser.delegate = reader
        let ok = parser.parse()
        if reader.tooLarge { throw .tooLarge(message: Self.tooLargeMessage) }
        if !ok || reader.rejected || !reader.sawGPXRoot { throw .invalid(message: Self.invalidMessage) }
        let contents = GPXContents(tracks: reader.tracks, waypoints: reader.waypoints)
        if contents.tracks.isEmpty && contents.waypoints.isEmpty {
            throw .invalid(message: Self.emptyMessage)
        }
        return contents
    }

    /// XMLParser has no DOCTYPE callback, so look for it in the raw bytes
    /// (also catches UTF-16 by ignoring NUL bytes).
    static func containsDTD(_ data: Data) -> Bool {
        let stripped = data.filter { $0 != 0 }
        for needle in ["<!doctype", "<!entity"] {
            let n = Array(needle.utf8)
            let bytes = Array(stripped)
            if bytes.count < n.count { continue }
            var i = 0
            while i <= bytes.count - n.count {
                var j = 0
                while j < n.count {
                    var b = bytes[i + j]
                    if b >= 65 && b <= 90 { b += 32 }
                    if b != n[j] { break }
                    j += 1
                }
                if j == n.count { return true }
                i += 1
            }
        }
        return false
    }

    // MARK: Export

    public func export(name: String, points: [Coordinate], times: [Date]?) -> Data {
        let useTimes = times.map { $0.count == points.count } ?? false
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(identifier: "UTC")!
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Parrot" xmlns="http://www.topografix.com/GPX/1/1">
        <trk><name>\(Self.escape(name))</name><trkseg>

        """
        for (i, p) in points.enumerated() {
            out += "<trkpt lat=\"\(String(format: "%.7f", p.latitude))\" lon=\"\(String(format: "%.7f", p.longitude))\">"
            if useTimes, let t = times?[i] { out += "<time>\(iso.string(from: t))</time>" }
            out += "</trkpt>\n"
        }
        out += "</trkseg></trk>\n</gpx>\n"
        return Data(out.utf8)
    }

    static func escape(_ s: String) -> String {
        var r = ""
        for ch in s.unicodeScalars {
            switch ch {
            case "&": r += "&amp;"
            case "<": r += "&lt;"
            case ">": r += "&gt;"
            case "\"": r += "&quot;"
            case "'": r += "&apos;"
            default:
                // Drop characters illegal in XML 1.0.
                if ch.value < 0x20 && ch != "\t" && ch != "\n" && ch != "\r" { continue }
                r.unicodeScalars.append(ch)
            }
        }
        return r
    }

    // MARK: Simplify

    public func simplifyForRouting(_ points: [Coordinate], maxWaypoints: Int) -> [Coordinate] {
        var pts: [Coordinate] = []
        for p in points where pts.last != p { pts.append(p) }
        let limit = max(2, maxWaypoints)
        if pts.count <= limit { return pts }

        // Local equirectangular metres.
        let lat0 = pts.map(\.latitude).reduce(0, +) / Double(pts.count)
        let mx = 111_320.0 * cos(lat0 * .pi / 180)
        let my = 110_540.0
        let xy = pts.map { (x: $0.longitude * mx, y: $0.latitude * my) }

        // Douglas-Peucker with importance ordering (Visvalingam-like via recursion):
        // record each point's deviation at the time it is split off, then take the top ones.
        var importance = [Double](repeating: 0, count: pts.count)
        importance[0] = .infinity
        importance[pts.count - 1] = .infinity
        var stack: [(Int, Int)] = [(0, pts.count - 1)]
        while let (a, b) = stack.popLast() {
            if b - a < 2 { continue }
            var best = -1.0, bi = a
            let ax = xy[a].x, ay = xy[a].y, dx = xy[b].x - ax, dy = xy[b].y - ay
            let len2 = dx * dx + dy * dy
            for i in (a + 1)..<b {
                let px = xy[i].x - ax, py = xy[i].y - ay
                let d: Double
                if len2 == 0 {
                    d = (px * px + py * py).squareRoot()
                } else {
                    let t = max(0, min(1, (px * dx + py * dy) / len2))
                    let cx = t * dx - px, cy = t * dy - py
                    d = (cx * cx + cy * cy).squareRoot()
                }
                if d > best { best = d; bi = i }
            }
            importance[bi] = best
            stack.append((a, bi))
            stack.append((bi, b))
        }
        let keep = (0..<pts.count).sorted {
            importance[$0] != importance[$1] ? importance[$0] > importance[$1] : $0 < $1
        }.prefix(limit)
        return keep.sorted().map { pts[$0] }
    }
}

// MARK: - XML reader

private final class GPXReader: NSObject, XMLParserDelegate {
    var tracks: [GPXContents.Track] = []
    var waypoints: [GPXContents.Waypoint] = []
    var rejected = false
    var tooLarge = false
    var sawGPXRoot = false

    private var stack: [String] = []
    private var pointCount = 0
    private var curName: String?
    private var curPoints: [Coordinate] = []
    private var curWpt: Coordinate?
    private var wptName: String?
    private var text = ""
    private var capturing = false

    private func local(_ n: String) -> String {
        (n.split(separator: ":").last.map(String.init) ?? n).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = local(elementName)
        let parent = stack.last
        if stack.isEmpty {
            guard name == "gpx" else { rejected = true; parser.abortParsing(); return }
            sawGPXRoot = true
        }
        stack.append(name)
        switch name {
        case "trk", "rte":
            if parent == "gpx" { curName = nil; curPoints = [] }
        case "trkpt", "rtept", "wpt":
            let validParent = (name == "trkpt" && parent == "trkseg") || (name == "rtept" && parent == "rte")
                || (name == "wpt" && parent == "gpx")
            guard validParent else { return }
            pointCount += 1
            if pointCount > GPX.maxPoints { tooLarge = true; parser.abortParsing(); return }
            var coord: Coordinate?
            if let la = attributeDict["lat"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
               let lo = attributeDict["lon"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) {
                let c = Coordinate(latitude: la, longitude: lo)
                if c.isValid { coord = c }
            }
            if name == "wpt" { curWpt = coord; wptName = nil } else if let c = coord { curPoints.append(c) }
        case "name":
            if parent == "trk" || parent == "rte" || parent == "wpt" { capturing = true; text = "" }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if capturing, let s = String(data: CDATABlock, encoding: .utf8) { text += s }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = local(elementName)
        defer { _ = stack.popLast() }
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil
        switch name {
        case "name":
            if capturing {
                capturing = false
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let v = t.isEmpty ? nil : t
                if parent == "wpt" { wptName = v } else { curName = v }
            }
        case "trk", "rte":
            if parent == "gpx" {
                if !curPoints.isEmpty { tracks.append(.init(name: curName, points: curPoints)) }
                curPoints = []; curName = nil
            }
        case "wpt":
            if parent == "gpx", let c = curWpt { waypoints.append(.init(name: wptName, coordinate: c)) }
            curWpt = nil; wptName = nil
        default: break
        }
    }
}
