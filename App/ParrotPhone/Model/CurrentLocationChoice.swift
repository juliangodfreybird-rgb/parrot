import Foundation
import Observation
import ParrotCore

/// Picks the coordinate for the search panel's "Current Location" row.
enum CurrentLocationChoice {
    static func resolve(isFaking: Bool, simulated: Coordinate?, real: Coordinate?,
                        isUpdating: Bool = false, isUncertain: Bool = false) -> Coordinate? {
        guard !isUpdating, !isUncertain else { return nil }
        return isFaking ? simulated : real
    }

    static func cachedFix(map: RestoreMapCenter.Fix?, manager: RestoreMapCenter.Fix?,
                          restoredAt: Date?, lastSimulated: Coordinate?) -> RestoreMapCenter.Fix? {
        func eligible(_ fix: RestoreMapCenter.Fix?) -> RestoreMapCenter.Fix? {
            guard let fix, fix.restoredAt == restoredAt, fix.coordinate.isValid,
                  fix.coordinate != lastSimulated else { return nil }
            return fix
        }
        return .newest(eligible(map), eligible(manager))
    }
}

/// The state of the fresh real-location read for a visible search panel.
@MainActor
@Observable
final class CurrentLocationRead {
    enum State: Equatable {
        case locating
        case ready(RestoreMapCenter.Fix)
        case unavailable

        var fix: RestoreMapCenter.Fix? {
            if case let .ready(fix) = self { return fix }
            return nil
        }
    }

    private(set) var state: State = .locating

    func refresh(cached: RestoreMapCenter.Fix? = nil,
                 _ read: (@MainActor () async -> RestoreMapCenter.Fix?)?) async {
        guard !Task.isCancelled else { return }
        state = cached.map(State.ready) ?? .locating
        guard let read, cached?.isRecent() != true else { return }
        let fix = await read()
        guard !Task.isCancelled else { return }
        state = RestoreMapCenter.Fix.newest(fix, cached).map(State.ready) ?? .unavailable
    }

    func reset() {
        state = .locating
    }
}

/// What the search panel needs to offer "Current Location".
struct CurrentLocationSource {
    let isFaking: Bool
    let simulated: Coordinate?
    let isUpdating: Bool
    let isUncertain: Bool
    /// Whether it is OK to read (and possibly prompt for) the real location right now.
    let canReadReal: Bool
    let cachedReal: RestoreMapCenter.Fix?
    let restoredAt: Date?
    private let canUseReal: Bool
    let readReal: @MainActor () async -> RestoreMapCenter.Fix?

    @MainActor
    init(session: PhoneSession, isActive: Bool) {
        let hasSeen = UserDefaults.standard.bool(forKey: TutorialPolicy.seenKey)
        let tutorialShowing = TutorialPolicy.shouldAutoShow(hasSeen: hasSeen, environment: ProcessInfo.processInfo.environment)
        isFaking = session.isFaking
        simulated = session.current
        isUpdating = session.isRestoring || session.isSubmittingLocation || session.teleportDestination != nil
        isUncertain = session.isLocationUncertain
        canReadReal = session.showsRealLocation && !tutorialShowing && isActive
        let restoredAt = session.realLocationRestoredAt
        self.restoredAt = restoredAt
        let locator = session.startSpots.coreLocation
        let lastSimulated = session.lastSimulatedLocationBeforeRestore
        canUseReal = canReadReal && locator?.isAuthorized != false
        cachedReal = canUseReal ? CurrentLocationChoice.cachedFix(
            map: session.lastRealFix, manager: locator?.cachedRealFix(restoredAt: restoredAt),
            restoredAt: restoredAt, lastSimulated: lastSimulated
        ) : nil
        readReal = {
            let coordinate = await session.startSpots.freshLocation()
            guard !Task.isCancelled, session.showsRealLocation, session.realLocationRestoredAt == restoredAt,
                  let coordinate, coordinate.isValid, coordinate != lastSimulated else { return nil }
            if let locator {
                // The one-shot coordinate alone carries no source information.
                return locator.cachedRealFix(restoredAt: restoredAt).flatMap {
                    $0.coordinate != lastSimulated ? $0 : nil
                }
            }
            return .init(coordinate: coordinate, timestamp: Date(), restoredAt: restoredAt)
        }
    }

    func realCoordinate(after read: RestoreMapCenter.Fix?) -> Coordinate? {
        guard canUseReal else { return nil }
        let matchingRead = read.flatMap { $0.restoredAt == restoredAt ? $0 : nil }
        return RestoreMapCenter.Fix.newest(cachedReal, matchingRead)?.coordinate
    }
}

/// What the "Home" row under "Current Location" needs.
struct HomeRowSource {
    let saved: SavedHome?
    /// Called when there is no saved Home yet: should open the setup sheet.
    let onAdd: () -> Void
}
