import ParrotCore
import SwiftUI

struct RouteTab: View {
    let session: PhoneSession
    let library: LibraryModel
    @Binding var plannedRoute: PlannedRoute?
    let pin: Coordinate?

    var body: some View {
        ContentUnavailableView("Route", systemImage: PhoneTab.route.symbol)
    }
}
