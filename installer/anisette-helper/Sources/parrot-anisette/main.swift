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
    "X-Mme-Client-Info": "deviceDescription",
]

guard let metadata = ParrotCatchAnisetteException({ getAOSAnisette() }) else {
    fail()
}

var headers: [String: String] = [:]
for (header, key) in headerKeys {
    guard let value = metadata[key] as? String, !value.isEmpty else { fail() }
    headers[header] = value
}

var system = utsname()
guard uname(&system) == 0 else { fail() }
let release = withUnsafeBytes(of: &system.release) {
    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
}
headers["User-Agent"] = "akd/1.0 Darwin/\(release)"

guard var json = try? JSONEncoder().encode(headers) else { fail() }
json.append(0x0a)
do {
    try FileHandle.standardOutput.write(contentsOf: json)
} catch {
    fail()
}
