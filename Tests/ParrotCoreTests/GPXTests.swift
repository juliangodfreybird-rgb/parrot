import Foundation
import Testing
@testable import ParrotCore

private func gpx(_ body: String, version: String = "1.1", ns: String = "http://www.topografix.com/GPX/1/1") -> Data {
    Data("<?xml version=\"1.0\"?><gpx version=\"\(version)\" creator=\"t\" xmlns=\"\(ns)\">\(body)</gpx>".utf8)
}

@Test func gpxParsesTrackWithTwoSegmentsRouteAndWaypoints() throws {
    let d = gpx("""
    <wpt lat="1" lon="2"><name>Home</name></wpt>
    <rte><name>R</name><rtept lat="3" lon="4"/><rtept lat="5" lon="6"/></rte>
    <trk><name>T</name><extensions><foo:x xmlns:foo="u"/></extensions>
    <trkseg><trkpt lat="10" lon="20"><name>ignored</name></trkpt><trkpt lat="11" lon="21"/></trkseg>
    <trkseg><trkpt lat="12" lon="22"/></trkseg></trk>
    """)
    let c = try GPX().parse(d)
    #expect(c.waypoints == [.init(name: "Home", coordinate: Coordinate(latitude: 1, longitude: 2))])
    #expect(c.tracks.count == 2)
    #expect(c.tracks[0].name == "R" && c.tracks[0].points.count == 2)
    #expect(c.tracks[1].name == "T" && c.tracks[1].points.count == 3)
    #expect(c.tracks[1].points[2] == Coordinate(latitude: 12, longitude: 22))
}

@Test func gpxParsesVersion10() throws {
    let d = gpx("<trk><trkseg><trkpt lat=\"1.5\" lon=\"2.5\"/></trkseg></trk>", version: "1.0", ns: "http://www.topografix.com/GPX/1/0")
    let c = try GPX().parse(d)
    #expect(c.tracks.first?.points == [Coordinate(latitude: 1.5, longitude: 2.5)])
    #expect(c.tracks.first?.name == nil)
}

@Test func gpxRejectsDoctypeAndEntities() {
    let d = Data("""
    <?xml version="1.0"?><!DOCTYPE gpx [<!ENTITY x SYSTEM "file:///etc/passwd">]>
    <gpx version="1.1"><wpt lat="1" lon="2"><name>&x;</name></wpt></gpx>
    """.utf8)
    #expect(throws: GPXError.invalid(message: "This file isn't a GPX file Parrot can read.")) { try GPX().parse(d) }
}

@Test func gpxRejectsNonGPX() {
    #expect(throws: GPXError.self) { try GPX().parse(Data("hello".utf8)) }
    #expect(throws: GPXError.self) { try GPX().parse(Data("<kml/>".utf8)) }
}

@Test func gpxSkipsInvalidCoordinates() throws {
    let d = gpx("""
    <trk><trkseg><trkpt lat="91" lon="0"/><trkpt lat="0" lon="181"/><trkpt lat="nan" lon="0"/>
    <trkpt lat="abc" lon="0"/><trkpt lat="1" lon="1"/></trkseg></trk><wpt lat="100" lon="0"/>
    """)
    let c = try GPX().parse(d)
    #expect(c.tracks[0].points == [Coordinate(latitude: 1, longitude: 1)])
    #expect(c.waypoints.isEmpty)
}

@Test func gpxEmptyIsInvalid() {
    #expect(throws: GPXError.invalid(message: "No route or track found in this file.")) {
        try GPX().parse(gpx("<trk><trkseg><trkpt lat=\"99\" lon=\"0\"/></trkseg></trk>"))
    }
}

@Test func gpxLimits() {
    #expect(throws: GPXError.tooLarge(message: "This GPX file is too big (max 20 MB / 200,000 points).")) {
        try GPX().parse(Data(count: 20 * 1024 * 1024 + 1))
    }
    let pts = String(repeating: "<trkpt lat=\"1\" lon=\"1\"/>", count: 200_001)
    #expect(throws: GPXError.tooLarge(message: "This GPX file is too big (max 20 MB / 200,000 points).")) {
        try GPX().parse(gpx("<trk><trkseg>\(pts)</trkseg></trk>"))
    }
}

@Test func gpxExportRoundTrip() throws {
    let pts = [Coordinate(latitude: 37.1234567, longitude: -122.7654321), Coordinate(latitude: -33.5, longitude: 151.25)]
    let name = "A & <B> \"q\""
    let plain = try GPX().parse(GPX().export(name: name, points: pts, times: nil))
    #expect(plain.tracks == [.init(name: name, points: pts)])
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let data = GPX().export(name: "x", points: pts, times: [t0, t0.addingTimeInterval(5)])
    let s = String(decoding: data, as: UTF8.self)
    #expect(s.contains("<time>2023-11-14T22:13:20Z</time>"))
    #expect(s.contains("lat=\"37.1234567\""))
    #expect(try GPX().parse(data).tracks[0].points == pts)
    let mismatch = String(decoding: GPX().export(name: "x", points: pts, times: [t0]), as: UTF8.self)
    #expect(!mismatch.contains("<time>"))
}

@Test func gpxSimplify() {
    let g = GPX()
    // Straight line east with a sharp corner north at index 50.
    var pts: [Coordinate] = (0...50).map { Coordinate(latitude: 0, longitude: Double($0) * 0.0001) }
    pts += (1...50).map { Coordinate(latitude: Double($0) * 0.0001, longitude: 0.005) }
    let out = g.simplifyForRouting(pts, maxWaypoints: 5)
    #expect(out.count == 5)
    #expect(out.first == pts.first && out.last == pts.last)
    #expect(out.contains(Coordinate(latitude: 0, longitude: 0.005)))
    #expect(g.simplifyForRouting(pts, maxWaypoints: 2) == [pts.first!, pts.last!])
    let few = [pts[0], pts[0], pts[1]]
    #expect(g.simplifyForRouting(few, maxWaypoints: 10) == [pts[0], pts[1]])
}

@Test func gpxSimplifyHugeZigzagIsFast() {
    let g = GPX()
    let pts = (0..<200_000).map {
        Coordinate(latitude: ($0 % 2 == 0 ? 0 : 0.001) + Double($0) * 1e-9, longitude: Double($0) * 1e-6)
    }
    let start = Date()
    let out = g.simplifyForRouting(pts, maxWaypoints: 25)
    #expect(Date().timeIntervalSince(start) < 5.0) // generous: debug build under parallel test load; O(n^2) would take minutes
    #expect(out.count <= 25)
    #expect(out.first == pts.first && out.last == pts.last)
}
