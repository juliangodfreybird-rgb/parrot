import Foundation
import ParrotCore
import Testing
@testable import ParrotPhone

@MainActor
@Suite struct PhoneAmbientTests {
    private let a = Coordinate(latitude: 37.0, longitude: -122.0)
    private let b = Coordinate(latitude: 37.0, longitude: -121.9995)
    private let c = Coordinate(latitude: 37.0005, longitude: -121.9997)

    private func ambient() -> AmbientModel {
        AmbientModel(defaults: makeDefaults())
    }

    private func library() -> LibraryModel {
        LibraryModel(file: URL.temporaryDirectory.appending(path: "lib-\(UUID()).json"), gpx: GPX())
    }

    @Test func wanderPinsFollowTheSelectedTool() {
        let model = ambient()
        #expect(AmbientGlue.route(pin: a, kind: .wander, ambient: model, locked: false))
        #expect(model.wanderCenter == a)
        model.wanderTool = .addFavorite
        AmbientGlue.route(pin: b, kind: .wander, ambient: model, locked: false)
        #expect(model.favorites.count == 1)
        #expect(model.wanderCenter == a)
    }

    @Test func townStartPointReachesTheWanderArea() {
        let defaults = makeDefaults()
        let model = AmbientModel(defaults: defaults)
        model.wanderMapTap(at: a)
        model.wanderTool = .setStartPoint
        #expect(model.wanderMapTap(at: b) == nil)
        #expect(model.wanderArea?.startPoint == b)

        model.wanderMapTap(at: c)
        #expect(model.wanderArea?.startPoint == c)
        #expect(AmbientModel(defaults: defaults).wanderArea?.startPoint == c)

        let farAway = Coordinate(latitude: 38, longitude: -122)
        model.wanderMapTap(at: farAway)
        #expect(model.wanderEditMessage == "Start point must be within half a mile of the wander area")
        #expect(model.wanderArea?.startPoint == c)

        let outsideArea = Coordinate(latitude: 37.01, longitude: -122)
        model.wanderMapTap(at: outsideArea)
        #expect(model.wanderArea?.startPoint == outsideArea)
        model.setRadius(100)
        #expect(model.wanderArea?.startPoint == nil)

        model.wanderMapTap(at: c)
        model.wanderCenter = farAway
        #expect(model.wanderArea?.startPoint == nil)
    }

    @Test func housePinsFollowTheSelectedTool() {
        let model = ambient()
        for p in [a, b, c] { AmbientGlue.route(pin: p, kind: .house, ambient: model, locked: false) }
        #expect(model.houseOutline == [a, b, c])
        model.houseTool = .bedroom
        AmbientGlue.route(pin: Coordinate(latitude: 37.0002, longitude: -121.9998), kind: .house, ambient: model, locked: false)
        #expect(model.bedroom != nil)
        #expect(model.houseOutline.count == 3)
    }

    @Test func pinsAreIgnoredWhileLocked() {
        let model = ambient()
        #expect(!AmbientGlue.route(pin: a, kind: .wander, ambient: model, locked: true))
        AmbientGlue.route(pin: a, kind: .house, ambient: model, locked: true)
        #expect(model.wanderCenter == nil && model.houseOutline.isEmpty)
    }

    @Test func startIsBlockedWithoutAPlan() async {
        let (session, _, _) = makeSession()
        let model = ambient()
        #expect(AmbientGlue.plan(for: .house, ambient: model, session: session) == nil)
        #expect(AmbientGlue.plan(for: .wander, ambient: model, session: session) == nil)
        #expect(await !AmbientGlue.start(.house, ambient: model, session: session))
        #expect(session.playingAmbient == nil)
        for p in [a, b, c] { model.houseClick(MapPin(coordinate: p, name: "x")) }
        #expect(AmbientGlue.plan(for: .house, ambient: model, session: session) != nil)
    }

    @Test func townNeedsRealRoads() {
        let (session, _, _) = makeSession()
        let model = ambient()
        model.wanderClick(MapPin(coordinate: a, name: "x"))
        #expect(AmbientGlue.townNeedsRoads(ambient: model, session: session))
        session.settings.followRealRoads = false
        #expect(AmbientGlue.plan(for: .wander, ambient: model, session: session) == nil)
        session.settings.followRealRoads = true
        #expect(AmbientGlue.plan(for: .wander, ambient: model, session: session) != nil)
    }

    @Test func loadingIsBlockedWhilePlaying() async {
        let (session, _, _) = makeSession()
        let model = ambient()
        let lib = library()
        AmbientGlue.wireLoading(ambient: model, library: lib, session: session)
        let house = HouseArea(outline: [a, b, c], bedroom: nil, activityLevel: 3)
        model.load(house)
        #expect(model.houseOutline.count == 3)
        model.clearHouse()

        await session.startAmbient(plan: .house(house), settings: AmbientGlue.movement(session))
        #expect(AmbientGlue.isBusy(session))
        model.load(house)
        #expect(model.houseOutline.isEmpty)
        #expect(lib.loadMessage == SavedLoad.blockedMessage)
        await session.stop()
    }
}
