import ParrotCore
import SwiftUI

struct WanderTab: View {
    let session: PhoneSession
    let ambient: AmbientModel
    let library: LibraryModel
    @Binding var area: WanderArea?
    let pin: Coordinate?

    var body: some View {
        ContentUnavailableView("Wander", systemImage: PhoneTab.wander.symbol)
    }
}
