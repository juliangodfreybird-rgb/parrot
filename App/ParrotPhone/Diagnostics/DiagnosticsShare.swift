import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DiagnosticsExport: Transferable {
    let header: String

    @MainActor static var deviceHeader: String {
        let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        var device = utsname()
        uname(&device)
        let model = withUnsafeBytes(of: device.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let identifier = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? model
        return "Parrot \(release) (\(build)) | iOS \(UIDevice.current.systemVersion) | \(UIDevice.current.model) \(identifier)"
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { diagnostics in
            do {
                guard let file = ParrotLog.file else { throw CocoaError(.fileNoSuchFile) }
                return try file.snapshot(header: diagnostics.header)
            } catch {
                ParrotLog.write(.ui, "Diagnostics export failed (\(ParrotLog.errorCode(error)))", level: .error)
                throw error
            }
        }
        .suggestedFileName("Parrot-Activity-Log.txt")
    }
}
