import Foundation

@main
enum ChatHistoryTests {
    static func message(_ number: Int, version: String = "", sender: String = "sender") throws -> Message {
        let data = Data("""
        {"seq":\(number),"conversation_id":"chat","client_id":"msg-\(number)\(version)",
         "sender":{"id":"\(sender)","name":"Sender"},"kind":"text","text":"Test","created_at":0}
        """.utf8)
        return try JSONDecoder().decode(Message.self, from: data)
    }

    static func reference(_ history: inout [Message], _ incoming: [Message]) {
        var bySequence = Dictionary(uniqueKeysWithValues: history.map { ($0.seq, $0) })
        for message in incoming {
            if let revision = bySequence[message.seq]?.checklist?.revision,
               (message.checklist?.revision ?? -1) < revision { continue }
            bySequence[message.seq] = message
        }
        history = bySequence.values.sorted { $0.seq < $1.seq }
    }

    static func main() throws {
        var actual: [Message] = []
        var expected: [Message] = []
        for batch in [[], [4], [8], [9], [8], [2], [5], [6, 3, 2, 6, 10], [], [12, 11]] {
            let incoming = try batch.enumerated().map { try message($0.element, version: "-\(actual.count)-\($0.offset)") }
            actual.mergeHistory(incoming)
            reference(&expected, incoming)
            precondition(actual.map(\.client_id) == expected.map(\.client_id))
            for sequence in 0...13 {
                let expectedIndex = actual.firstIndex { $0.seq >= sequence } ?? actual.endIndex
                precondition(actual.insertionIndex(forSequence: Int64(sequence)) == expectedIndex)
            }
        }
        func checklist(_ seq: Int, _ revision: Int) throws -> Message {
            let data = Data("""
            {"seq":\(seq),"conversation_id":"chat","client_id":"list-\(seq)",
             "sender":{"id":"sender","name":"Sender"},"kind":"text","text":"List","created_at":0,
             "checklist":{"title":"List","revision":\(revision),"items":[{"text":"Item","done":true}]}}
            """.utf8)
            return try JSONDecoder().decode(Message.self, from: data)
        }
        actual = try [checklist(2, 5), message(4)]
        actual.mergeHistory(try [checklist(2, 3)])
        precondition(actual[0].checklist?.revision == 5, "Single delayed checklist must not replace revision 5")
        actual.mergeHistory(try [checklist(2, 6), checklist(2, 2), message(3)])
        precondition(actual[0].checklist?.revision == 6, "Duplicated page must retain its newest revision")
        actual.mergeHistory(try [message(2), message(1)])
        precondition(actual[1].checklist?.revision == 6, "Legacy text representation must not erase a checklist")
        actual.mergeHistory(try [checklist(2, 4), message(5)])
        precondition(actual[1].checklist?.revision == 6, "Old page must not roll state back")
        print("History merges live inserts, replacement, duplicate and paged messages; preserves checklist revisions")

        let history = try [message(2), message(4, sender: "me"), message(9)]
        for sequence in [Int64.min, 2, 3, 4, 9, 10, .max] {
            precondition(history.message(withSequence: sequence)?.seq == history.first { $0.seq == sequence }?.seq)
            precondition(history.message(beforeSequence: sequence)?.seq == history.last { $0.seq < sequence }?.seq)
            precondition(history.firstIncoming(after: sequence, excluding: "me") ==
                history.first { $0.seq > sequence && $0.sender.id != "me" }?.seq)
        }
        for visible: Set<Int64> in [[], [3, 10], [4], [2, 4, 10], [2, 4, 9]] {
            precondition(history.lastVisibleIncoming(in: visible, excluding: "me") ==
                history.last { visible.contains($0.seq) && $0.sender.id != "me" }?.seq)
        }
        precondition([Message]().firstIncoming(after: 0, excluding: nil) == nil)
        precondition([Message]().lastVisibleIncoming(in: [2], excluding: nil) == nil)
        print("Read markers skip the current sender, missing sequences and messages at or before the cursor")

        if CommandLine.arguments.contains("--benchmark") {
            let loaded = try (1...10_000).map { try message($0) }
            let overlap = try (9_976...10_025).map { try message($0, version: "-new") }
            let timings = (0..<5).map { _ in
                var history = loaded
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<100 { history.mergeHistory(overlap) }
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(history.count == 10_025 && history.last?.client_id == "msg-10025-new")
                return Double(elapsed) / 1_000_000
            }.sorted()
            print("100 overlapping pages in 10,000-message history: median \(timings[2]) ms")
            let events = try (10_001...10_750).map { [try message($0)] }
            let workloads: [(String, (inout [Message], [Message]) -> Void)] = [
                ("baseline", reference), ("optimized", { $0.mergeHistory($1) })
            ]
            for (name, merge) in workloads {
                let measurements = (0..<3).map { _ in
                    var history = loaded
                    let start = DispatchTime.now().uptimeNanoseconds
                    for event in events { merge(&history, event) }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(history.count == 10_750 && history.last?.seq == 10_750)
                    return Double(elapsed) / 1_000_000
                }.sorted()
                print("\(name) 750 live messages in 10,000-message history: median \(String(format: "%.3f", measurements[1])) ms")
            }
        }
    }
}
