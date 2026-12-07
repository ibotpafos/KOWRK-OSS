import CryptoKit
import Foundation

/// A random, out-of-band secret. The signaling server never receives it.
struct CallEncryptionKey {
    static let roomPrefix = "kowrk-e2ee-"
    private let bytes: Data

    init?(_ code: String) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.hasPrefix("K1-"), code.utf8.count == 46,
              let data = Data(base64Encoded: String(code.dropFirst(3))
                  .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="),
              data.count == 32, Self.code(for: data) == code else { return nil }
        bytes = data
    }

    static func generateCode() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { code(for: Data($0)) }
    }

    private static func code(for data: Data) -> String {
        "K1-" + data.base64EncodedString().dropLast()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    func mediaKey(callID: UUID) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes),
                              salt: Data(callID.uuidString.utf8),
                              info: Data("KOWRK/LiveKit/frame-encryption/v1".utf8),
                              outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    static func permitsMedia(expectedEncrypted: Bool, ticketEncrypted: Bool, room: String?) -> Bool {
        expectedEncrypted == ticketEncrypted && (room?.hasPrefix(roomPrefix) == true) == expectedEncrypted
    }
}
