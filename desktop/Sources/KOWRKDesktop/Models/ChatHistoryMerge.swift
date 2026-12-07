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

        var bySequence = [Int64: Message](minimumCapacity: incoming.count)
        for message in incoming {
            bySequence[message.seq] = bySequence[message.seq].map { updated($0, message) } ?? message
        }
        let page = bySequence.values.sorted { $0.seq < $1.seq }
        guard let latest = last else {
            self = page
            return
        }
        if latest.seq < page[0].seq {
            append(contentsOf: page)
        } else {
            var merged: [Message] = []
            merged.reserveCapacity(count + page.count)
            var i = 0
            var j = 0
            while i < count, j < page.count {
                if self[i].seq < page[j].seq {
                    merged.append(self[i])
                    i += 1
                } else {
                    if self[i].seq == page[j].seq {
                        merged.append(updated(self[i], page[j]))
                        i += 1
                    } else {
                        merged.append(page[j])
                    }
                    j += 1
                }
            }
            merged.append(contentsOf: self[i...])
            merged.append(contentsOf: page[j...])
            self = merged
        }
    }
}
