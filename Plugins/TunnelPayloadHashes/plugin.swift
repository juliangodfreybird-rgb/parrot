import Foundation
import PackagePlugin

@main
struct TunnelPayloadHashes: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let helper = context.package.directoryURL.appending(path: "App/TunnelHelper")
        let generator = helper.appending(path: "generate-payload-hashes.sh")
        let payload = ["install-connection.sh", "tunnel_daemon.py", "requirements.lock"]
            .map { helper.appending(path: $0) }
        let source = context.pluginWorkDirectoryURL.appending(path: "TunnelPayloadHashes.swift")
        return [.buildCommand(
            displayName: "Embed Parrot connection service payload hashes",
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [generator.path, source.path] + payload.map(\.path),
            inputFiles: [generator] + payload,
            outputFiles: [source]
        )]
    }
}
