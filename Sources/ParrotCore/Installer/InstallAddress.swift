import Darwin
import Foundation

public enum InstallAddress {
    public static func normalize(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isValid(_ address: String) -> Bool {
        guard !address.utf8.contains(0), !address.contains("%") else { return false }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 || inet_pton(AF_INET6, address, &ipv6) == 1 {
            return true
        }
        let hostname = address.hasSuffix(".") ? address.dropLast() : address[...]
        let bytes = hostname.utf8
        func isLetter(_ byte: UInt8) -> Bool {
            (65...90).contains(byte) || (97...122).contains(byte)
        }
        return bytes.count <= 253 && bytes.contains(where: isLetter)
            && hostname.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { isLetter($0) || (48...57).contains($0) || $0 == 45 }
            }
    }
}
