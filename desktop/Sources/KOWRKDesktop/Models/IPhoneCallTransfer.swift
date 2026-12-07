import Foundation

struct IPhoneCallTransfer {
    let url: URL
    let identity: String
    let expires: ContinuousClock.Instant

    static func returnID(in url: URL) -> UUID? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "kowrk", parts.host == "handoff",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        return UUID(uuidString: String(parts.percentEncodedPath.dropFirst()))
    }

    var isExpired: Bool { ContinuousClock.now >= expires }

    func matches(_ participant: String?, microphone: Bool, now: ContinuousClock.Instant) -> Bool {
        // A scan at the end of the QR lifetime can still take a moment to establish media.
        microphone && participant == identity && now < expires + .seconds(90)
    }
}
