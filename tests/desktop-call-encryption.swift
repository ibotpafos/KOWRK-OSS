import Foundation

@main
enum CallEncryptionTests {
    static func main() {
        let first = CallEncryptionKey.generateCode()
        let second = CallEncryptionKey.generateCode()
        precondition(first != second && first.utf8.count == 46)
        guard let sender = CallEncryptionKey(first),
              let receiver = CallEncryptionKey("  " + first + "\n"),
              let other = CallEncryptionKey(second) else { preconditionFailure("The generated code must round-trip") }
        for bad in ["123456", "", first + "=", "K2-" + first.dropFirst(3), frontFilled(first)] {
            precondition(CallEncryptionKey(bad) == nil)
        }
        let callID = UUID()
        let key = sender.mediaKey(callID: callID)
        precondition(key.count == 32 && key == receiver.mediaKey(callID: callID))
        precondition(key != other.mediaKey(callID: callID))
        precondition(key != sender.mediaKey(callID: UUID()))
        let secure = CallEncryptionKey.roomPrefix + "fixture"
        precondition(CallEncryptionKey.permitsMedia(expectedEncrypted: true, ticketEncrypted: true, room: secure))
        precondition(!CallEncryptionKey.permitsMedia(expectedEncrypted: true, ticketEncrypted: false, room: secure))
        precondition(!CallEncryptionKey.permitsMedia(expectedEncrypted: true, ticketEncrypted: true, room: "legacy"))
        precondition(!CallEncryptionKey.permitsMedia(expectedEncrypted: true, ticketEncrypted: true, room: nil))
        precondition(!CallEncryptionKey.permitsMedia(expectedEncrypted: false, ticketEncrypted: false, room: secure))
        precondition(CallEncryptionKey.permitsMedia(expectedEncrypted: false, ticketEncrypted: false, room: "legacy"))
        print("Call encryption: random code, call-bound key, and no downgrade")
    }

    static func frontFilled(_ code: String) -> String {
        "K1-!" + code.dropFirst(4)
    }
}
