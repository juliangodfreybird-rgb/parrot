import Foundation
import ParrotCore

// Small types used by BOTH the Mac app and the iPhone app.
// The Mac's AmbientModel and LibraryModel are compiled into both apps and rely on these.

struct MapPin: Equatable {
    let coordinate: Coordinate
    let name: String
}

enum SavedLoad {
    static let blockedMessage = "Stop the current session before loading a saved item."
}
