import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let gpx = UTType(filenameExtension: "gpx") ?? .xml
}

/// A GPX file handed to the system exporter.
struct RouteGPXDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.gpx]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
