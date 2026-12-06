// SignalContracts.swift: cell-signal estimation and the local OpenCelliD tower store.
//
//   App (SwiftUI)  ──uses──▶  SignalEstimator  (sets RouteSegment.signalEstimate)
//                  ──uses──▶  CellTowerData    (token, country downloads, status)
//
// Implemented in Sources/ParrotCore/Signal/. Route points are NEVER sent to
// OpenCelliD: Parrot downloads a country's tower list once and looks up locally.
// Changing this file is an architecture decision: coordinate it.

import Foundation

/// Fills in `signalEstimate` on every segment of a route, from road type and,
/// when tower data is installed for the area, nearby cell-tower density/distance.
/// Must be fast enough to run after every re-plan (well under a second for a
/// 50,000-point route) and must never touch the network.
public protocol SignalEstimator: Sendable {
    func annotate(_ route: PlannedRoute) async -> PlannedRoute
}

public struct CellTowerCountry: Codable, Sendable, Hashable, Identifiable {
    /// ISO 3166-1 alpha-2, e.g. "US".
    public var isoCode: String
    public var name: String
    /// Mobile country codes covered (e.g. US = 310...316).
    public var mobileCountryCodes: [Int]
    /// Filled in once downloaded.
    public var towerCount: Int?
    public var downloadedAt: Date?
    /// MCCs explicitly unavailable at download time. Nil for legacy or uninstalled data.
    public var missingMobileCountryCodes: [Int]?
    public var id: String { isoCode }

    public init(isoCode: String, name: String, mobileCountryCodes: [Int],
                towerCount: Int? = nil, downloadedAt: Date? = nil, missingMobileCountryCodes: [Int]? = nil) {
        self.isoCode = isoCode
        self.name = name
        self.mobileCountryCodes = mobileCountryCodes
        self.towerCount = towerCount
        self.downloadedAt = downloadedAt
        self.missingMobileCountryCodes = missingMobileCountryCodes
    }
}

/// The user's local copy of OpenCelliD tower data (CC BY-SA 4.0; the UI must
/// show "Cell data © OpenCelliD" wherever tower-based estimates are used).
public protocol CellTowerData: AnyObject, Sendable {
    /// Countries Parrot knows how to download (static list).
    var availableCountries: [CellTowerCountry] { get }
    /// Countries currently installed on this Mac.
    func installedCountries() async -> [CellTowerCountry]

    /// Whether an OpenCelliD access token is saved (in the Keychain).
    func hasToken() async -> Bool
    /// Saves (or with nil, deletes) the token in the Keychain. Never logged,
    /// never written to files or UserDefaults.
    func setToken(_ token: String?) async throws(ParrotError)

    /// Downloads and indexes one country's towers. Reports 0...1 (nil = unknown).
    /// Cancellable. Errors are plain English (bad token, daily download limit
    /// reached, no internet, not enough disk space).
    func download(countryCode: String,
                  progress: @escaping @Sendable (Double?) -> Void) async throws(ParrotError)
    func remove(countryCode: String) async
}
