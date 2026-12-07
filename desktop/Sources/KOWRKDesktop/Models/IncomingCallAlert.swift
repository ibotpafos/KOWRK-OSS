struct IncomingCallAlert {
    private(set) var conversationID: String?

    mutating func receive(_ id: String, active: Bool, incoming: Bool, currentCall: String?) -> Bool {
        if !active {
            if conversationID == id { clear() }
            return false
        }
        guard incoming, currentCall != id, conversationID != id else { return false }
        conversationID = id
        return true
    }

    mutating func connectionChanged(connected: Bool) {
        if !connected { clear() }
    }

    mutating func clear() {
        conversationID = nil
    }
}
