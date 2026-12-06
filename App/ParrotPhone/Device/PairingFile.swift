import Foundation

struct PairingFile: Sendable, Equatable {
    enum Kind: Sendable {
        case rppairing
        case lockdown
    }

    let data: Data
    let kind: Kind
    let udid: String
}
