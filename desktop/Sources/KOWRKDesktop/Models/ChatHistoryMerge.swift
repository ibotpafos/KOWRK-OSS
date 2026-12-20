// History is ordered by sequence number, including when filtered for local search.
extension Array where Element == Message {
    func insertionIndex(forSequence sequence: Int64) -> Index {
        var low = startIndex
        var high = endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if self[middle].seq < sequence { low = middle + 1 }
            else { high = middle }
        }
        return low
    }

    func containsSequence(_ sequence: Int64) -> Bool {
        guard let last, sequence <= last.seq else { return false }
        return message(withSequence: sequence) != nil
    }

    func message(withSequence sequence: Int64) -> Message? {
        let index = insertionIndex(forSequence: sequence)
        guard index < count, self[index].seq == sequence else { return nil }
        return self[index]
    }

    func message(beforeSequence sequence: Int64) -> Message? {
        let index = insertionIndex(forSequence: sequence)
        return index > 0 ? self[index - 1] : nil
    }

    func lastVisibleIncoming(in visible: Set<Int64>, excluding sender: String?) -> Int64? {
        var latest: Int64?
        for sequence in visible {
            if let latest, sequence <= latest { continue }
            guard let message = message(withSequence: sequence), message.sender.id != sender else { continue }
            latest = sequence
        }
        return latest
    }

    func firstIncoming(after cursor: Int64, excluding sender: String?) -> Int64? {
        self[insertionIndex(forSequence: cursor)...].first { $0.seq > cursor && $0.sender.id != sender }?.seq
    }

    // History stays ordered; delayed checklist revisions never replace newer state.
    mutating func mergeHistory(_ incoming: [Message]) {
        guard let first = incoming.first else { return }
        func updated(_ old: Message, _ new: Message) -> Message {
            if let revision = old.checklist?.revision,
               (new.checklist?.revision ?? -1) < revision { return old }
            return new
        }
        if incoming.count == 1 {
            if last.map({ $0.seq < first.seq }) ?? true {
                append(first)
                return
            }

            let index = insertionIndex(forSequence: first.seq)
            if index < count, self[index].seq == first.seq { self[index] = updated(self[index], first) }
            else { insert(first, at: index) }
            return
        }

        // Server pages are already strictly ordered. Normalize only out-of-order or duplicate batches.
        let page: [Message]
        if zip(incoming, incoming.dropFirst()).allSatisfy({ $0.seq < $1.seq }) {
            page = incoming
        } else {
            var bySequence = [Int64: Message](minimumCapacity: incoming.count)
            for message in incoming {
                bySequence[message.seq] = bySequence[message.seq].map { updated($0, message) } ?? message
            }
            page = bySequence.values.sorted { $0.seq < $1.seq }
        }
        if isEmpty || self[count - 1].seq < page[0].seq {
            append(contentsOf: page)
            return
        }

        // Replace only the intersecting range, keeping gaps and newer checklist revisions.
        let start = insertionIndex(forSequence: page[0].seq)
        var index = start
        var merged: [Message] = []
        merged.reserveCapacity(page.count)
        for message in page {
            while index < count, self[index].seq < message.seq {
                merged.append(self[index])
                index += 1
            }
            if index < count, self[index].seq == message.seq {
                merged.append(updated(self[index], message))
                index += 1
            } else {
                merged.append(message)
            }
        }
        replaceSubrange(start..<index, with: merged)
    }
}
