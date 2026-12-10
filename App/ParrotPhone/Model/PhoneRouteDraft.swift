import Foundation
import Observation
import ParrotCore

struct PhoneRouteWaypoint: Identifiable, Equatable {
    let id = UUID()
    var coordinate: Coordinate
    var name: String
    var isCurrentLocation = false
}

/// The route being built on the Route tab: stops, travel mode and the debounced plan.
/// Mirrors the Mac's `RouteModel` editing rules, without any playback of its own.
@Observable @MainActor
final class PhoneRouteDraft {
    typealias Planner = @MainActor (TravelMode, [Coordinate]) async throws(ParrotError) -> PlannedRoute

    static let maxPoints = LibraryModel.maxRoutePoints
    static let limitMessage = "A route can have up to \(maxPoints) points."

    private let planner: Planner
    private let canPlan: @MainActor () -> Bool
    private let canEditNow: @MainActor () -> Bool
    private let debounce: Duration
    @ObservationIgnored private var planTask: Task<Void, Never>?

    var mode: TravelMode = .walk {
        didSet { if mode != oldValue { replan() } }
    }
    private(set) var waypoints: [PhoneRouteWaypoint] = []
    /// Repeat / wobble options and Advanced speed %, kept with the draft so they survive tab switches.
    var movement = MovementSettings()
    var speedPercent = 100
    /// The route shown on the map. Kept (stale) while a new plan is computed.
    private(set) var plannedRoute: PlannedRoute?
    private(set) var isPlanning = false
    private(set) var planningError: ParrotError?
    /// Why the last add or load didn't happen.
    private(set) var notice: String?

    init(debounce: Duration = .milliseconds(500),
         canEdit: @escaping @MainActor () -> Bool = { true },
         canPlan: @escaping @MainActor () -> Bool = { true },
         planner: @escaping Planner) {
        self.debounce = debounce
        self.canEditNow = canEdit
        self.planner = planner
        self.canPlan = canPlan
    }

    var canEdit: Bool { canEditNow() }
    var isFull: Bool { waypoints.count >= Self.maxPoints }
    var points: [Coordinate] { waypoints.map(\.coordinate) }

    @discardableResult
    func add(_ coordinate: Coordinate, name: String = "Dropped pin") -> Bool {
        guard canEdit, coordinate.isValid else { return false }
        guard !isFull else { notice = Self.limitMessage; return false }
        notice = nil
        waypoints.append(PhoneRouteWaypoint(coordinate: coordinate, name: name))
        replan()
        return true
    }

    func remove(atOffsets offsets: IndexSet) {
        guard canEdit else { return }
        waypoints.remove(atOffsets: offsets)
        notice = nil
        replan()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard canEdit else { return }
        waypoints.move(fromOffsets: source, toOffset: destination)
        replan()
    }

    func move(_ id: PhoneRouteWaypoint.ID, by offset: Int) {
        guard canEdit, offset != 0, let index = waypoints.firstIndex(where: { $0.id == id }),
              waypoints.indices.contains(index + offset) else { return }
        let item = waypoints.remove(at: index)
        waypoints.insert(item, at: index + offset)
        replan()
    }

    func clear() {
        guard canEdit else { return }
        waypoints = []
        notice = nil
        replan()
    }

    /// Replaces the stops (saved route or GPX import). Blocked while a session is active.
    @discardableResult
    func load(mode newMode: TravelMode, points: [Coordinate]) -> Bool {
        let valid = Array(points.filter(\.isValid).prefix(Self.maxPoints))
        return load(mode: newMode, waypoints: valid.enumerated().map {
            PhoneRouteWaypoint(coordinate: $1, name: "Point \($0 + 1)")
        })
    }

    @discardableResult
    func load(mode newMode: TravelMode, waypoints newWaypoints: [PhoneRouteWaypoint]) -> Bool {
        guard canEdit else { notice = SavedLoad.blockedMessage; return false }
        waypoints = Array(newWaypoints.filter { $0.coordinate.isValid }.prefix(Self.maxPoints))
        notice = nil
        if mode == newMode { replan() } else { mode = newMode }
        return true
    }

    func setNotice(_ message: String?) { notice = message }

    func replan() {
        planTask?.cancel()
        planningError = nil
        let points = points
        let mode = mode
        guard points.count >= 2, canPlan() else {
            plannedRoute = nil
            isPlanning = false
            return
        }
        isPlanning = true
        let debounce = debounce
        planTask = Task { [weak self, planner] in
            do { try await Task.sleep(for: debounce) } catch {
                ParrotLog.failure(.ui, "PhoneRouteDraft.replan", error)
                return
            }
            do throws(ParrotError) {
                let result = try await planner(mode, points)
                guard !Task.isCancelled, let self else { return }
                plannedRoute = result
            } catch {
                ParrotLog.failure(.ui, "PhoneRouteDraft.replan", error)
                guard !Task.isCancelled, let self else { return }
                plannedRoute = nil
                planningError = error
            }
            self?.isPlanning = false
        }
    }

    func waitForPlanning() async { await planTask?.value }
    func cancel() { planTask?.cancel() }
}
