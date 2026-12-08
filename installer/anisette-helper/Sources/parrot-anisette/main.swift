import AnisetteException
import Darwin
import Foundation
import MacAnisette

func fail() -> Never {
    FileHandle.standardError.write(Data("anisette_unavailable\n".utf8))
    exit(EXIT_FAILURE)
}

if isatty(STDOUT_FILENO) == 1 {
    FileHandle.standardError.write(Data("parrot-anisette is meant to be run by parrot-signin-probe.\n".utf8))
    exit(EX_USAGE)
}

let headerKeys = [
    "X-Apple-I-MD": "oneTimePassword",
    "X-Apple-I-MD-M": "machineID",
    "X-Apple-I-MD-RINFO": "routingInfo",
    "X-Apple-I-MD-LU": "localUserID",
    "X-Mme-Device-Id": "deviceUniqueIdentifier",
]

guard let metadata = ParrotCatchAnisetteException({ getAOSAnisette() }) else {
    fail()
}

var headers: [String: String] = [:]
for (header, key) in headerKeys {
    guard let value = metadata[key] as? String, !value.isEmpty else { fail() }
    headers[header] = value
}

func readPlist(_ path: String) -> [String: Any]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
    else { return nil }
    return plist as? [String: Any]
}

var modelSize = 0
guard sysctlbyname("hw.model", nil, &modelSize, nil, 0) == 0, modelSize > 1 else { fail() }
var modelBytes = [UInt8](repeating: 0, count: modelSize)
guard sysctlbyname("hw.model", &modelBytes, &modelSize, nil, 0) == 0 else { fail() }
let model = String(decoding: modelBytes.prefix { $0 != 0 }, as: UTF8.self)
let systemVersion = readPlist("/System/Library/CoreServices/SystemVersion.plist")
guard !model.isEmpty,
      let productVersion = systemVersion?["ProductVersion"] as? String, !productVersion.isEmpty,
      let buildVersion = systemVersion?["ProductBuildVersion"] as? String, !buildVersion.isEmpty
else { fail() }
headers["X-Mme-Client-Info"] =
    "<\(model)> <Mac OS X;\(productVersion);\(buildVersion)> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"

var system = utsname()
guard uname(&system) == 0 else { fail() }
let release = withUnsafeBytes(of: &system.release) {
    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
}
let cfNetwork = readPlist("/System/Library/Frameworks/CFNetwork.framework/Resources/Info.plist")
var userAgent = "akd/1.0"
if let version = cfNetwork?["CFBundleVersion"] as? String, !version.isEmpty {
    userAgent += " CFNetwork/\(version)"
}
headers["User-Agent"] = userAgent + " Darwin/\(release)"

guard var json = try? JSONEncoder().encode(headers) else { fail() }
json.append(0x0a)
do {
    try FileHandle.standardOutput.write(contentsOf: json)
} catch {
    fail()
}
