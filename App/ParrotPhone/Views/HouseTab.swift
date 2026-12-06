import ParrotCore
import SwiftUI

struct HouseTab: View {
    let session: PhoneSession
    let ambient: AmbientModel
    let library: LibraryModel
    @Binding var area: HouseArea?
    let pin: Coordinate?

    var body: some View {
        ContentUnavailableView("House", systemImage: PhoneTab.house.symbol)
    }
}
