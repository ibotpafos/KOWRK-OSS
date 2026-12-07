import Foundation
import LiveKit

enum ProtectedMedia {
    static func options(for key: Data) -> EncryptionOptions {
        let provider = BaseKeyProvider(options: KeyProviderOptions(discardFrameWhenCryptorNotReady: true,
                                                                   keyDerivationAlgorithm: .hkdf))
        provider.setKey(keyData: key)
        return EncryptionOptions(keyProvider: provider)
    }

    /// Clear the LiveKit server-injected-frame trailer before subscribing to any media.
    static func disableServerFrames(in room: Room) {
        room.e2eeManager?.keyProvider.setSifTrailer(trailer: Data())
    }
}
